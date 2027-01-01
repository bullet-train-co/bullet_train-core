require "net/http"
require "time"

module Webhooks::Outgoing::DeliveryAttemptSupport
  extend ActiveSupport::Concern
  include Webhooks::Outgoing::UriFiltering

  SUCCESS_RESPONSE_CODES = [200, 201, 202, 203, 204, 205, 206, 207, 226].freeze

  # When a connection to one checked address fails with one of these, nothing was sent, so the next address is tried.
  UNREACHABLE_ERRORS = [Errno::ECONNREFUSED, Errno::EHOSTUNREACH, Errno::ENETUNREACH, Errno::EADDRNOTAVAIL, Net::OpenTimeout].freeze

  # A 2xx response counts as delivered even when its body doesn't finish within the limits,
  # because the receiver has accepted the event and a retry would deliver it twice. Set this to false to record such
  # an attempt as failed (code 0) and retry it.
  UNFINISHED_SUCCESS_IS_DELIVERED = true

  # The status line and headers may take this many bytes on top of `max_response_body_bytes`. Net::HTTP reads them
  # before the body cap applies, with no limit of its own.
  MAX_RESPONSE_HEADER_BYTES = 64.kilobytes

  # `response_message` and `error_message` are cut to this length before they're stored.
  MAX_STORED_MESSAGE_BYTES = 1.kilobyte

  # Raised when a whole attempt takes longer than `config.outgoing_webhooks[:delivery_attempt_timeout]`. It isn't a
  # `Timeout::Error`, so code that rescues those, such as a hostname resolver, can't swallow it.
  class DeliveryAttemptTimeout < StandardError; end

  # Raised when more of the response than its limit arrives on the socket.
  class ResponseTooLarge < IOError; end

  # Counts every byte Net::HTTP reads from the socket: the status line, headers and chunk framing as well as the body.
  module ResponseByteLimit
    attr_accessor :response_byte_limit

    def read_nonblock(...)
      result = super
      if result.is_a?(String) && (@response_bytes_read = @response_bytes_read.to_i + result.bytesize) > response_byte_limit
        raise ResponseTooLarge, "Response too large: stopped reading after #{response_byte_limit} bytes"
      end
      result
    end
  end

  included do
    belongs_to :delivery
    has_one BulletTrain::OutgoingWebhooks.parent_association, through: :delivery
    scope :successful, -> { where(response_code: SUCCESS_RESPONSE_CODES) }
    # Every attempt except manual redeliveries: the first one, and one after each delay in
    # `Delivery.reattempt_schedule`. Only these use up the schedule.
    scope :automatic, -> { manual_tracked? ? where(manual: false) : all }

    # A new attempt shows the next number, but the stored one is taken when the row is inserted: attempts that
    # overlap would otherwise both use the count from before either was saved.
    after_initialize do
      self.attempt_number = delivery.attempt_count + 1 if new_record?
    end

    before_create do
      # Locked until the insert commits, so attempts on one delivery are numbered one at a time.
      Webhooks::Outgoing::Delivery.lock.find(delivery_id)
      self.attempt_number = self.class.where(delivery_id: delivery_id).maximum(:attempt_number).to_i + 1
    end

    validates :response_code, presence: true
  end

  class_methods do
    # False between upgrading the gem and running the migration that adds `manual`. Until then a redelivery is
    # recorded and counted like an automatic attempt, as it was before the column existed.
    def manual_tracked?
      column_names.include?("manual")
    end
  end

  # Made by `Delivery#redeliver` rather than by the schedule.
  def manual?
    has_attribute?(:manual) && self[:manual]
  end

  def still_attempting?
    error_message.nil? && response_code.nil?
  end

  # No result yet, and claimed recently enough that its worker may still be sending it.
  def in_flight?
    still_attempting? && updated_at > Webhooks::Outgoing::Delivery::ABANDONED_ATTEMPT_AFTER.ago
  end

  def successful?
    SUCCESS_RESPONSE_CODES.include?(response_code)
  end

  def failed?
    !(successful? || still_attempting?)
  end

  # A receiver can ask us to wait up to a day, in seconds or until an HTTP date. Treat malformed values as absent.
  def retry_after
    return unless @retry_after
    seconds = /\A[0-9]+\z/.match?(@retry_after) ? @retry_after.to_i : Time.httpdate(@retry_after) - Time.current
    [seconds, 24.hours.to_i].min if seconds.positive?
  rescue ArgumentError
    nil
  end

  def attempt
    deadline = monotonic_now + limit(:delivery_attempt_timeout)
    uri = begin
      URI.parse(delivery.endpoint_url.to_s)
    rescue URI::InvalidURIError
      nil
    end

    # Check the destination again right before sending, and connect only to the addresses that passed the check.
    # The check resolves the hostname, so the attempt's deadline covers it too.
    begin
      destination = within_deadline(deadline) do
        if Webhooks::Outgoing::UriFiltering.unsafe_destinations_allowed? && uri.is_a?(URI::HTTP) && uri.hostname.present?
          # The development-only `allow_unsafe_destinations` opt-out: connect to whatever the hostname resolves to.
          Webhooks::Outgoing::UriFiltering::Destination.new(addresses: [nil], reason: nil)
        else
          check_destination(uri)
        end
      end
    rescue DeliveryAttemptTimeout => exception
      record_error(exception)
      save_attempt
      return false
    end

    unless destination.allowed?
      self.response_code = 0
      self.error_message = if destination.reason == :unresolvable
        "URI could not be resolved: #{delivery.endpoint_url}"
      else
        "URI is not allowed: #{delivery.endpoint_url}"
      end
      save_attempt
      return false
    end

    # Net::HTTP will consider the url invalid (and not deliver the webhook) unless it ends with a '/'
    if uri.path == ""
      uri.path = "/"
    end

    request = Net::HTTP::Post.new(uri.request_uri)
    request.add_field("Content-Type", "application/json")

    # Serialize once and sign exactly the bytes we send.
    body = delivery.event.payload.to_json
    add_signature_headers(request, body)
    request.body = body

    destination.addresses.each do |ip|
      # Forget a failure to reach the previous address.
      self.response_code = nil
      self.error_message = nil
      within_deadline(deadline) { request_with_capped_body(http_client(uri, ip), request) }
      # Redirects are never followed; they count as failed attempts.
      self.error_message = "Redirect not followed" if (300..399).cover?(response_code)
      break
    rescue *UNREACHABLE_ERRORS => exception
      # Nothing was sent to this address, so the next checked address can be tried.
      record_error(exception)
    rescue => exception
      record_error(exception)
      break
    end
    # Lets the caller act on the result before it's saved (see `Delivery#deliver`).
    yield self if block_given?

    save_attempt
    successful?
  end

  def label_string
    manual? ? "#{attempt_number.ordinalize} Attempt (Manual)" : "#{attempt_number.ordinalize} Attempt"
  end

  # Keep the endpoint's existing headers, and sign the same bytes, ID and timestamp for Standard Webhooks.
  def add_signature_headers(request, body)
    namespace = Rails.configuration.outgoing_webhooks[:webhook_headers_namespace]
    endpoint = delivery.endpoint
    secrets = endpoint.active_signing_secrets
    id = delivery.event.uuid
    signed = BulletTrain::OutgoingWebhooks::Signature.sign_request(body, secrets, id: id, version: endpoint.signature_method)

    request.add_field("#{namespace}-Signature", signed[:signature])
    request.add_field("#{namespace}-Timestamp", signed[:timestamp])
    request.add_field("#{namespace}-Id", id)

    # An app may already be using these case-insensitive names for its Bullet Train signatures.
    return if namespace.to_s.casecmp?("Webhook")

    signatures = secrets.map do |secret|
      BulletTrain::OutgoingWebhooks::Signature.standard_signature(body, secret, id: id, timestamp: signed[:timestamp])
    end
    request.add_field("Webhook-Signature", signatures.join(" "))
    request.add_field("Webhook-Timestamp", signed[:timestamp])
    request.add_field("Webhook-Id", id)
  end

  private

  # A client for one delivery attempt to `uri` that opens its socket to `ip` (nil connects to the hostname).
  def http_client(uri, ip)
    proxy = Rails.configuration.outgoing_webhooks[:proxy].presence&.then { |url| URI.parse(url.to_s) }
    # Use the real hostname so TLS sends it as SNI and verifies the certificate against it, and so the Host header
    # carries it (with any non-default port). Without a `proxy` setting, passing `nil` ignores the environment's proxy.
    http = if proxy
      user = proxy.user && URI.decode_uri_component(proxy.user)
      password = proxy.password && URI.decode_uri_component(proxy.password)
      Net::HTTP.new(uri.hostname, uri.port, proxy.hostname, proxy.port, user, password)
    else
      Net::HTTP.new(uri.hostname, uri.port, nil)
    end
    # Open the socket to the checked IP. Through a proxy, https deliveries CONNECT to it; plain http deliveries are
    # resolved by the proxy.
    http.ipaddr = ip if ip
    if uri.scheme == "https"
      http.use_ssl = true
      # Developers might need `OpenSSL::SSL::VERIFY_NONE` for a local receiver. Ignored outside development and test.
      verify_mode = BulletTrain::OutgoingWebhooks.http_verify_mode
      http.verify_mode = verify_mode if verify_mode && (Rails.env.development? || Rails.env.test?)
    end

    http.open_timeout = limit(:http_open_timeout)
    http.read_timeout = limit(:http_read_timeout)
    http.write_timeout = limit(:http_write_timeout)
    # Net::HTTP retries idempotent requests once after a timeout. This is a POST, and a retry would outlast the deadline.
    http.max_retries = 0

    response_byte_limit = limit(:max_response_body_bytes) + MAX_RESPONSE_HEADER_BYTES
    # Net::HTTP calls this private hook once the connection is open.
    http.define_singleton_method(:on_connect) do
      @socket.io.extend(ResponseByteLimit).response_byte_limit = response_byte_limit
    end
    http
  end

  # Streams the response body into `response_body`, keeping at most `max_response_body_bytes`. Once the cap is
  # exceeded we stop reading and drop the connection instead of buffering the rest of the body. The status is recorded
  # as soon as the headers arrive, and the body read so far is kept when an error, such as a timeout, cuts it short.
  def request_with_capped_body(http, request)
    max_bytes = limit(:max_response_body_bytes)
    body = "".b # Binary, like the chunks Net::HTTP yields.

    truncated = catch(:response_body_truncated) do
      http.request(request) do |response|
        self.response_code = response.code
        self.response_message = storable(response.message, MAX_STORED_MESSAGE_BYTES)
        @retry_after = response["Retry-After"]&.strip
        response.read_body do |chunk|
          remaining = max_bytes - body.bytesize
          if chunk.bytesize > remaining
            body << chunk.byteslice(0, remaining)
            # Leaves `http.request` without reading the rest; Net::HTTP closes the socket on the way out.
            throw :response_body_truncated, true
          end
          body << chunk
        end
      end
      false
    end
  ensure
    if response_code
      self.response_body = storable(body)
      response_body << "\n[truncated: response body exceeded #{max_bytes} bytes]" if truncated
    end
  end

  # Runs the block with what is left of the attempt's deadline. `Timeout.timeout` can interrupt the block at any
  # point, so it should only wait on the network. The destination check runs in it to bound the hostname lookup, so
  # the URI callbacks and the resolver's Rails.cache calls run in it too and should stay fast.
  def within_deadline(deadline, &block)
    remaining = deadline - monotonic_now
    raise DeliveryAttemptTimeout unless remaining.positive?
    Timeout.timeout(remaining, DeliveryAttemptTimeout, &block)
  end

  def record_error(exception)
    description = case exception
    when DeliveryAttemptTimeout then "Timed out: the attempt took longer than #{limit(:delivery_attempt_timeout)} seconds"
    when Net::OpenTimeout then "Timed out: no connection within #{limit(:http_open_timeout)} seconds"
    when Net::ReadTimeout then "Timed out: no data received for #{limit(:http_read_timeout)} seconds"
    when Net::WriteTimeout then "Timed out: the request wasn't sent within #{limit(:http_write_timeout)} seconds"
    else exception.message
    end

    if successful?
      # The receiver accepted the event before the body was cut short. See UNFINISHED_SUCCESS_IS_DELIVERED.
      description = "The response body didn't finish: #{description}"
      self.response_code = 0 unless UNFINISHED_SUCCESS_IS_DELIVERED
    elsif response_code.nil?
      self.response_code = 0
    end
    self.error_message = storable(description, MAX_STORED_MESSAGE_BYTES)
  end

  # The webhook has been sent. A failed save would raise and make the job send it again, so if the response can't be
  # stored, store the attempt without it.
  def save_attempt
    self.class.transaction(requires_new: true) { save }
  rescue ActiveRecord::StatementInvalid, ArgumentError, EncodingError => error
    self.response_body = nil
    self.response_message = nil
    self.error_message = "The response could not be stored (#{error.class.name})"
    save
  end

  # Postgres rejects invalid UTF-8 and NUL bytes in text columns.
  def storable(text, max_bytes = nil)
    return if text.nil?
    text = text.to_s.dup.force_encoding(Encoding::UTF_8).scrub("").delete("\u0000")
    max_bytes ? text.truncate_bytes(max_bytes) : text
  end

  # A missing or nil setting falls back to its default, so it can't remove a limit.
  def limit(key)
    Rails.configuration.outgoing_webhooks[key] || BulletTrain::OutgoingWebhooks::Engine::DELIVERY_LIMIT_DEFAULTS.fetch(key)
  end

  def monotonic_now
    Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end
end
