require "base64"

module BulletTrain
  module OutgoingWebhooks
    # Provides methods for webhook signatures. This module also serves as an
    # example that can be used by receiving applications to verify webhook
    # authenticity; it works without Rails configuration when you pass the options explicitly.
    #
    # Alongside Standard Webhooks' `Webhook-Signature`, each endpoint signs with one Bullet Train method
    # (`Webhooks::Outgoing::Endpoint#signature_version`) in the `<namespace>-Signature` header:
    #
    # - Current (every endpoint created from this version on): "v2=<hex>" for each active secret, comma separated, where
    #   each <hex> is the HMAC-SHA256 of "#{event_id}.#{timestamp}.#{body}". It covers the event ID (the
    #   `<namespace>-Id` header), so receivers can trust it for deduplication, and it carries the previous secret's
    #   signature during a rotation.
    # - Legacy (endpoints created before): a bare hex HMAC-SHA256 of "#{timestamp}.#{body}" with the current secret,
    #   exactly as before. Supported permanently.
    #
    # The two can't be confused: a legacy value is 64 hex characters, a current one starts with "v2=".
    module Signature
      DEFAULT_TOLERANCE = 600
      # How far in the future a signed timestamp may be (clock skew), in the next major version.
      DEFAULT_FUTURE_TOLERANCE = 60
      # TODO(next major): set to true (see CHANGELOG). While false and no future tolerance is configured, timestamps up to
      # `tolerance` in the future are still accepted, as before, with a deprecation warning beyond
      # DEFAULT_FUTURE_TOLERANCE. Opt in now with `event_verification_future_tolerance_seconds: 60`
      # (or `future_tolerance: 60`).
      STRICT_FUTURE_TOLERANCE_BY_DEFAULT = false
      DEPRECATOR = ActiveSupport::Deprecation.new("the next major version", "BulletTrain::OutgoingWebhooks")

      # Stored in `webhooks_outgoing_endpoints.signature_version`.
      LEGACY = "legacy"
      CURRENT = "v2"
      VERSIONS = [LEGACY, CURRENT].freeze
      CURRENT_PREFIX = "#{CURRENT}="

      # Verifies a legacy signature.
      #
      # @param payload [String] The raw request body as a string.
      # @param signature [String] The signature from the Signature request header.
      # @param timestamp [String] The timestamp from the Timestamp request header.
      # @param secret [String, Array<String>] The webhook secret(s) attached to the endpoint the event comes from.
      # @param tolerance [Integer] Maximum age of the timestamp in seconds (default 600).
      # @param future_tolerance [Integer] How far in the future the timestamp may be (clock skew). Default:
      #   `event_verification_future_tolerance_seconds`, else `tolerance` with a deprecation warning beyond 60 seconds
      #   (60 in the next major version).
      # @return [Boolean] True if the signature is valid, false otherwise.
      def self.verify(payload, signature, timestamp, secret, tolerance: nil, future_tolerance: nil, now: Time.now)
        return false if payload.blank? || signature.blank? || secret.blank?
        return false unless fresh?(timestamp, tolerance: tolerance, future_tolerance: future_tolerance, now: now)

        Array(secret).any? { |s| s.present? && secure_compare(sign("#{timestamp}.#{payload}", s), signature) }
      end

      # Verifies a current signature header, which may hold several `v2=` values (one per active secret).
      #
      # @param id [String] The event ID from the `<namespace>-Id` header.
      def self.verify_current(payload, signature_header, timestamp, id, secret, tolerance: nil, future_tolerance: nil, now: Time.now)
        return false if payload.blank? || signature_header.blank? || id.blank? || secret.blank?
        return false unless fresh?(timestamp, tolerance: tolerance, future_tolerance: future_tolerance, now: now)

        candidates = parse_current(signature_header)
        return false if candidates.empty?

        Array(secret).any? do |s|
          next false if s.blank?
          expected = sign("#{id}.#{timestamp}.#{payload}", s)
          candidates.any? { |candidate| secure_compare(expected, candidate) }
        end
      end

      # Whether a `<namespace>-Signature` value uses the current method (rather than the legacy one).
      def self.current?(signature_header)
        signature_header.to_s.lstrip.start_with?(CURRENT_PREFIX)
      end

      # A Rails controller helper example. Verify only the chosen headers, never fall back to another signature.
      #
      # @param request [ActionDispatch::Request] The Rails request object.
      # @param secret [String, Array<String>] The webhook secret(s) shared with the sender.
      # @param replay_store [#write, nil] Optional cache (e.g. `Rails.cache`). When given, each event ID is accepted
      #   once within the tolerance window and replays are rejected.
      # @param namespace [String] The header namespace; defaults to the sender's configuration when available.
      # @param require_current_signature [Boolean] Reject requests signed with the legacy method.
      # @param standard [Boolean] Verify the Standard Webhooks headers instead of the namespaced ones.
      # @return [Boolean] True if the signature is valid, false otherwise.
      def self.verify_request(request, secret, replay_store: nil, namespace: nil, require_current_signature: false, standard: false, tolerance: nil, future_tolerance: nil)
        return false if request.blank? || secret.blank?

        namespace = "Webhook" if standard
        namespace ||= config_value(:webhook_headers_namespace, "X-Webhook-Bullet-Train")
        timestamp = request.headers["#{namespace}-Timestamp"]
        id = request.headers["#{namespace}-Id"]
        signature = request.headers["#{namespace}-Signature"]
        payload = request.raw_post
        options = {tolerance: tolerance, future_tolerance: future_tolerance}

        valid = if standard
          return false if payload.blank? || signature.blank? || id.blank? || id.include?(".")
          return false unless fresh?(timestamp, **options, now: Time.now)

          candidates = signature.split
          Array(secret).compact_blank.any? do |s|
            expected = standard_signature(payload, s, id: id, timestamp: timestamp)
            candidates.any? { |candidate| secure_compare(expected, candidate) }
          end
        elsif current?(signature)
          verify_current(payload, signature, timestamp, id, secret, **options)
        elsif !require_current_signature
          verify(payload, signature, timestamp, secret, **options)
        else
          false
        end
        return false unless valid

        replay_store.nil? || first_delivery?(replay_store, id, tolerance: tolerance)
      end

      # Builds the `<namespace>-Signature` value for a request body.
      #
      # @param body [String] The exact request body bytes.
      # @param secrets [Array<String>] Active secrets, current first. The legacy method uses only the first.
      # @param id [String] The event ID.
      # @param version [String] LEGACY or CURRENT.
      # @return [Hash] `timestamp:` and `signature:`.
      def self.sign_request(body, secrets, id:, version: CURRENT, timestamp: Time.now.to_i.to_s)
        secrets = Array(secrets).compact_blank
        signature = if version.to_s == LEGACY
          sign("#{timestamp}.#{body}", secrets.first)
        else
          secrets.map { |s| "#{CURRENT_PREFIX}#{sign("#{id}.#{timestamp}.#{body}", s)}" }.join(",")
        end
        {timestamp: timestamp, signature: signature}
      end

      # Standard Webhooks SDKs decode the secret as Base64 with an optional whsec_ prefix. The default
      # 64 hex characters are already valid Base64. Custom prefixes outside that alphabet use raw bytes.
      def self.standard_signature(body, secret, id:, timestamp:)
        key = begin
          Base64.strict_decode64(secret.delete_prefix("whsec_"))
        rescue ArgumentError
          secret
        end
        raise ArgumentError, "Missing signing key" if key.empty?
        digest = OpenSSL::HMAC.digest("SHA256", key, "#{id}.#{timestamp}.#{body}")
        "v1,#{Base64.strict_encode64(digest)}"
      end

      # Algorithm to generate the legacy signature. Kept for existing callers.
      #
      # @payload [Hash, String] The payload, or the exact body string, to sign.
      # @secret [String] The secret stored on each webhook endpoint.
      def self.generate(payload, secret)
        timestamp = Time.now.to_i.to_s
        body = payload.is_a?(String) ? payload : payload.to_json

        {
          signature: sign("#{timestamp}.#{body}", secret),
          timestamp: timestamp
        }
      end

      def self.sign(string, secret)
        OpenSSL::HMAC.hexdigest("SHA256", secret, string)
      end

      def self.parse_current(header)
        header.to_s.split(",").filter_map do |part|
          version, value = part.strip.split("=", 2)
          value if version == CURRENT && value.present?
        end
      end

      def self.fresh?(timestamp, tolerance:, future_tolerance:, now:)
        return false unless timestamp.to_s.match?(/\A\d+\z/)
        tolerance ||= config_value(:event_verification_tolerance_seconds, DEFAULT_TOLERANCE)
        future_tolerance ||= config_value(:event_verification_future_tolerance_seconds, nil)
        future_tolerance ||= DEFAULT_FUTURE_TOLERANCE if STRICT_FUTURE_TOLERANCE_BY_DEFAULT
        age = now.to_i - timestamp.to_i
        return false if age > tolerance
        return -age <= future_tolerance if future_tolerance

        # Compatibility: no future tolerance configured, so the window is symmetric as before.
        return false if -age > tolerance
        if -age > DEFAULT_FUTURE_TOLERANCE
          DEPRECATOR.warn("Accepted a webhook timestamp #{-age} seconds in the future. Timestamps more than " \
            "#{DEFAULT_FUTURE_TOLERANCE} seconds in the future will be rejected in the next major version of " \
            "BulletTrain::OutgoingWebhooks. Check the sender's clock, or set " \
            "config.outgoing_webhooks[:event_verification_future_tolerance_seconds] (or pass future_tolerance:) " \
            "to choose a window and silence this warning.")
        end
        true
      end

      def self.first_delivery?(store, id, tolerance:)
        return false if id.blank?
        window = (tolerance || config_value(:event_verification_tolerance_seconds, DEFAULT_TOLERANCE)).to_i * 2
        store.write("outgoing_webhooks:seen:#{id}", true, unless_exist: true, expires_in: window) ? true : false
      end

      def self.secure_compare(a, b)
        ActiveSupport::SecurityUtils.secure_compare(a.to_s, b.to_s)
      end

      def self.config_value(key, default)
        config = (defined?(Rails) && Rails.respond_to?(:configuration) && Rails.configuration.respond_to?(:outgoing_webhooks)) ? Rails.configuration.outgoing_webhooks : {}
        config.fetch(key, default)
      end

      private_class_method :parse_current, :fresh?, :first_delivery?, :secure_compare, :config_value
    end
  end
end
