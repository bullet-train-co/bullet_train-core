require "resolv"
require "socket"
require "timeout"
require "public_suffix"

module Webhooks::Outgoing::UriFiltering
  extend ActiveSupport::Concern

  # WEBHOOK SECURITY PRIMER
  # =============================================================================
  # Outgoing webhooks can be dangerous. By allowing your users to set
  # up outgoing webhooks, you're giving them permission to call arbitrary
  # URLs from your server, including URLs that could represent resources
  # internal to your company. Malicious actors can use this permission to
  # examine your infrastructure, call internal APIs, and generally cause
  # havoc.

  # An endpoint URL is checked when it is saved new or changed, and again
  # before every delivery attempt, with this algorithm:
  #   1. Block anything but the `allowed_schemes` (only https in production,
  #      http and https in development and test).
  #   2. Block URLs with a username or password, and ports that aren't in
  #      `allowed_ports` (80 and 443 by default). In the test environment,
  #      loopback hosts may use any port.
  #   3. Block hostnames with an empty label (`a..b`, `host..`), then block or
  #      allow defined hostnames, both regex and strings.
  #   4. Allow if `custom_allow_callback` returns true (args: self, uri).
  #   5. Block if `custom_block_callback` returns true (args: self, uri).
  #   6. Resolve every address for the host (A and AAAA records) with the
  #      configured `resolver`. A host that doesn't resolve is blocked.
  #   7. Unless the host was allowed in steps 3 or 4, every resolved address
  #      must pass `allowed_ip?`: it must be public (see
  #      BulletTrain::OutgoingWebhooks::IpClassification) or inside
  #      `allowed_cidrs`, and outside `blocked_cidrs` unless it is inside
  #      `allowed_cidrs`.
  # The delivery then connects to one of the checked addresses, not to whatever
  # the hostname resolves to later, so DNS rebinding can't bypass the check. TLS
  # still uses the hostname for SNI and certificate verification.
  #
  # `check_destination` makes this decision for both the validation and every
  # delivery attempt. Override it, or use the callbacks, to change the rules.

  # When a URI is blocked by these rules we call `audit_callback` (args: self,
  # uri) so it can be logged for auditing. URIs that don't parse or don't
  # resolve aren't reported.

  # Users of this gem are _strongly_ encouraged to add additional cidr ranges
  # and hostnames to the appropriate lists and/or implement `custom_block_callback`.
  # At the very least you should add the public hostname that your
  # application uses to the blocked_hostnames list.

  # The result of `check_destination`. `addresses` are the IP addresses (Strings)
  # a delivery may connect to, in the order to try them. `reason` is nil when the
  # destination is allowed, and otherwise says why it isn't: :invalid, :scheme,
  # :credentials, :port, :blocked_hostname, :blocked_by_callback, :unresolvable
  # or :blocked_address.
  Destination = Data.define(:addresses, :reason) do
    def allowed? = reason.nil?
  end

  # The reasons that are policy decisions, which `audit_callback` hears about.
  POLICY_BLOCKS = %i[scheme credentials port blocked_hostname blocked_by_callback blocked_address].freeze

  class AllowedUriValidator < ActiveModel::EachValidator
    ERRORS = {invalid: :invalid_uri, unresolvable: :unresolvable_uri}.freeze

    def validate_each(record, attribute, value)
      return if Webhooks::Outgoing::UriFiltering.unsafe_destinations_allowed?

      reason = record.check_destination(URI.parse(value.to_s)).reason
      record.errors.add(attribute, ERRORS.fetch(reason, :not_allowed_uri)) if reason
    rescue URI::InvalidURIError
      record.errors.add(attribute, :invalid_uri)
    end
  end

  # The development-only opt-out from every destination check.
  def self.unsafe_destinations_allowed?
    Rails.env.development? && Rails.configuration.outgoing_webhooks[:allow_unsafe_destinations] == true
  end

  # Whether `Addrinfo.getaddrinfo` can time a lookup out itself. Ruby before 4.0 ignores its `timeout:`, and Ruby 4.0.0
  # to 4.0.4 can crash when that timeout runs out (CVE-2026-46727), which endpoint owners can arrange: they choose the
  # hostnames.
  def self.getaddrinfo_timeout_supported?(ruby_version = RUBY_VERSION)
    Gem::Version.new(ruby_version) >= Gem::Version.new("4.0.5")
  end

  def allowed_uri?(uri)
    check_destination(uri).allowed?
  end

  # Decides whether `uri` may receive deliveries, and which addresses a delivery may connect to.
  # Returns a `Destination`. The URL validation and every delivery attempt both call this.
  def check_destination(uri)
    destination = _check_destination(uri)
    config = Rails.configuration.outgoing_webhooks
    if POLICY_BLOCKS.include?(destination.reason) && config[:audit_callback].present?
      config[:audit_callback].call(self, uri)
    end
    destination
  end

  # The single place that decides whether a resolved address may be connected to.
  def allowed_ip?(ip)
    config = Rails.configuration.outgoing_webhooks
    candidates = [ip, ip.native].uniq

    # Addresses that aren't public need an `allowed_cidrs` exception, and some can never be allowed.
    return false unless BulletTrain::OutgoingWebhooks::IpClassification.allowed?(ip, exceptions: config[:allowed_cidrs])
    # An `allowed_cidrs` entry wins over `blocked_cidrs`, as it always has.
    return true if cidrs_include?(config[:allowed_cidrs], candidates)
    !cidrs_include?(config[:blocked_cidrs], candidates)
  rescue ArgumentError # IPAddr::Error included. Both lists are checked at boot, so they were changed since.
    false
  end

  # Returns every address (as IPAddr) the hostname resolves to, or [] when it can't be resolved.
  def resolve_addresses(hostname)
    return [IPAddr.new(hostname)] if ip_literal?(hostname)

    config = Rails.configuration.outgoing_webhooks
    resolver = config[:resolver] || :system
    addresses = case resolver
    when :system
      system_addresses(hostname, config[:dns_timeout])
    when :authoritative
      [resolve_ip_from_authoritative(hostname)]
    else
      resolver.call(hostname)
    end

    Array(addresses).compact.uniq.map { |address| IPAddr.new(address.to_s) }
  rescue SocketError, Resolv::ResolvError, Timeout::Error, IPAddr::Error
    # Lookup failures, and answers that aren't IP addresses. Anything else a custom resolver raises is a bug, so it isn't hidden.
    []
  end

  # Opt-in resolver (`config.outgoing_webhooks[:resolver] = :authoritative`).
  # This is sort of a half-recursive DNS resolver: it asks a public cache for the NS record
  # of the domain, then asks the authoritative nameserver directly for the A record and caches
  # it according to the returned TTL. It doesn't follow CNAMEs, doesn't resolve AAAA records,
  # and needs outbound DNS to the public resolvers.
  def resolve_ip_from_authoritative(hostname)
    return IPAddr.new(hostname).to_s if ip_literal?(hostname)

    cache_key = "#{cache_key_with_version}/uri_ip/#{Digest::SHA2.hexdigest(hostname)}"

    cached = Rails.cache.read(cache_key)
    if cached
      return (cached == "invalid") ? nil : cached
    end

    begin
      config = Rails.configuration.outgoing_webhooks
      ns_resolver = Resolv::DNS.new(nameserver: config[:public_resolvers])
      ns_resolver.timeouts = 1

      domain = PublicSuffix.domain(hostname)
      authoritative = ns_resolver.getresource(domain, Resolv::DNS::Resource::IN::NS)

      authoritative_resolver = Resolv::DNS.new(nameserver: [authoritative.name.to_s])
      authoritative_resolver.timeouts = 1

      resource = authoritative_resolver.getresource(hostname, Resolv::DNS::Resource::IN::A)
      Rails.cache.write(cache_key, resource.address.to_s, expires_in: resource.ttl, race_condition_ttl: 5)
      resource.address.to_s
    rescue ArgumentError, Resolv::ResolvError
      Rails.cache.write(cache_key, "invalid", expires_in: 10.minutes, race_condition_ttl: 5)
      nil
    end
  end

  private

  def _check_destination(uri)
    return blocked(:invalid) unless uri.respond_to?(:hostname) && uri.scheme.present?

    config = Rails.configuration.outgoing_webhooks

    # The scheme comes first, so `file:` and `javascript:` URLs are reported to `audit_callback`.
    return blocked(:scheme) unless config[:allowed_schemes].include?(uri.scheme)
    return blocked(:invalid) if uri.hostname.blank?
    return blocked(:credentials) if uri.userinfo.present?
    return blocked(:port) unless Array(config[:allowed_ports]).map(&:to_i).include?(uri.port) || loopback_in_test?(uri)

    # One trailing dot makes a fully qualified name. Any other empty label isn't a valid name, and `host..` would
    # get past `blocked_hostnames` while still resolving to `host`.
    hostname = uri.hostname.downcase.delete_suffix(".")
    return blocked(:blocked_hostname) if hostname.empty? || hostname.split(".", -1).any?(&:empty?)
    return blocked(:blocked_hostname) if hostname_listed?(config[:blocked_hostnames], hostname)

    trusted = hostname_listed?(config[:allowed_hostnames], hostname) ||
      (config[:custom_allow_callback].present? && config[:custom_allow_callback].call(self, uri))

    if !trusted && config[:custom_block_callback].present?
      return blocked(:blocked_by_callback) if config[:custom_block_callback].call(self, uri)
    end

    addresses = resolve_addresses(hostname)
    return blocked(:unresolvable) if addresses.empty?
    return blocked(:blocked_address) unless trusted || addresses.all? { |ip| allowed_ip?(ip) }

    # IPv4 first, because IPv6 egress is often missing. A delivery tries the next address when one can't be reached.
    Destination.new(addresses: addresses.partition(&:ipv4?).flatten.map(&:to_s), reason: nil)
  end

  def blocked(reason)
    Destination.new(addresses: [], reason: reason)
  end

  # In the test environment a loopback host (localhost, 127.0.0.0/8, ::1) may use any port, so system tests can deliver
  # to the app's own test server, which listens on a random port. It's still blocked unless the app trusts it, as the
  # starter app's webhooks system test does with `allowed_hostnames`.
  def loopback_in_test?(uri)
    return false unless Rails.env.test?

    hostname = uri.hostname.downcase.delete_suffix(".")
    hostname == "localhost" || (ip_literal?(hostname) && IPAddr.new(hostname).loopback?)
  end

  def system_addresses(hostname, timeout)
    addresses = if Webhooks::Outgoing::UriFiltering.getaddrinfo_timeout_supported?
      Addrinfo.getaddrinfo(hostname, nil, nil, :STREAM, timeout: timeout)
    else
      # Since Ruby 3.3 a lookup can be interrupted, and interrupting it doesn't reach the code CVE-2026-46727 is in.
      # `resolve_addresses` rescues the Timeout::Error.
      Timeout.timeout(timeout) { Addrinfo.getaddrinfo(hostname, nil, nil, :STREAM) }
    end
    addresses.map(&:ip_address)
  rescue ArgumentError, IO::TimeoutError
    # When `timeout:` runs out, Ruby 4.0 raises `ArgumentError: NULL pointer given`, and Ruby's master branch raises
    # IO::TimeoutError.
    []
  end

  def hostname_listed?(list, hostname)
    Array(list).any? do |entry|
      entry.is_a?(Regexp) ? entry.match?(hostname) : entry == hostname
    end
  end

  def cidrs_include?(cidrs, candidates)
    Array(cidrs).any? do |cidr|
      range = IPAddr.new(cidr)
      candidates.any? { |ip| ip.family == range.family && range.include?(ip) }
    end
  end

  def ip_literal?(hostname)
    IPAddr.new(hostname)
    true
  rescue IPAddr::InvalidAddressError
    false
  end
end
