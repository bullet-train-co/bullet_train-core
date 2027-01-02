# Dependencies that Bullet Train apps happen to load through other gems.
require "net/http"
require "active_hash"
require "bullet_train/outgoing_webhooks/version"
require "bullet_train/outgoing_webhooks/engine"

# This gem's `config/routes.rb` uses the `model` DSL, so make sure it's installed.
require "bullet_train/routes"
require "bullet_train/outgoing_webhooks/signature"
require "bullet_train/outgoing_webhooks/secret_encryption"
require "bullet_train/outgoing_webhooks/ip_classification"
require "bullet_train/outgoing_webhooks/delivery_deduplication"
require "bullet_train/outgoing_webhooks/delivery_history_retention"

module BulletTrain
  module OutgoingWebhooks
    def self.default_for(klass, method, default_value)
      klass.respond_to?(method) ? klass.send(method) || default_value : default_value
    end

    mattr_accessor :parent_class, default: default_for(BulletTrain, :parent_class, "Team")
    mattr_accessor :base_class, default: default_for(BulletTrain, :base_class, "ApplicationRecord")
    # Deprecated and ignored: endpoint URLs are now always checked when saved and before every delivery.
    # Use `config.outgoing_webhooks[:resolver] = :authoritative` for the old authoritative-nameserver lookup,
    # or `config.outgoing_webhooks[:allow_unsafe_destinations] = true` to skip the checks in development.
    mattr_reader :advanced_hostname_security

    def self.advanced_hostname_security=(value)
      deprecator.warn("BulletTrain::OutgoingWebhooks.advanced_hostname_security is ignored: endpoint URLs are now always " \
        "checked when saved and before every delivery. Remove the setting.")
      @@advanced_hostname_security = value
    end

    # TLS verification mode for deliveries, such as `OpenSSL::SSL::VERIFY_NONE` for a local receiver.
    # Honored only in development and test.
    mattr_accessor :http_verify_mode

    def self.deprecator
      @deprecator ||= ActiveSupport::Deprecation.new("2.0", "BulletTrain::OutgoingWebhooks")
    end

    # Checks the settings that would otherwise fail in the first request or delivery job that uses them.
    # The engine runs this once the app has booted.
    def self.validate_configuration!(config = Rails.configuration.outgoing_webhooks)
      resolver = config[:resolver]
      unless resolver.nil? || resolver == :system || resolver == :authoritative || callable_with_one_argument?(resolver)
        raise ArgumentError, "config.outgoing_webhooks[:resolver] must be :system, :authoritative, or a callable that " \
          "takes a hostname, not #{resolver.inspect}"
      end

      timeout = config[:dns_timeout]
      if !timeout.nil? && !(timeout.is_a?(Numeric) && timeout.positive?)
        raise ArgumentError, "config.outgoing_webhooks[:dns_timeout] must be a positive number of seconds, not #{timeout.inspect}"
      end

      schedule = config[:reattempt_schedule]
      valid_delays = schedule.is_a?(Array) && schedule.all? do |delay|
        delay.is_a?(Numeric) && delay.real? && delay.to_f.finite? && delay.positive?
      end
      unless schedule.nil? || valid_delays
        raise ArgumentError, "config.outgoing_webhooks[:reattempt_schedule] must be an array of positive delays, such as [30.seconds, 5.minutes]"
      end

      if config[:proxy].present?
        proxy = begin
          URI.parse(config[:proxy].to_s)
        rescue URI::InvalidURIError
          nil
        end
        # The value isn't printed: it can hold the proxy's password.
        unless proxy.instance_of?(URI::HTTP) && proxy.hostname.present?
          raise ArgumentError, "config.outgoing_webhooks[:proxy] must be an http:// URL with a host, such as \"http://proxy.internal:3128\""
        end
      end

      # Raises for an `allowed_cidrs` entry that is invalid or too broad.
      IpClassification.parse_exceptions(config[:allowed_cidrs])
      Array(config[:blocked_cidrs]).each do |cidr|
        IPAddr.new(cidr.to_s)
      rescue IPAddr::Error
        raise ArgumentError, "config.outgoing_webhooks[:blocked_cidrs] entry #{cidr.to_s.inspect} is not a valid IP address or range"
      end

      if http_verify_mode && !(Rails.env.development? || Rails.env.test?)
        deprecator.warn("BulletTrain::OutgoingWebhooks.http_verify_mode is ignored outside development and test: " \
          "certificates are always verified against the endpoint's hostname. Remove the setting.")
      end
    end

    def self.callable_with_one_argument?(object)
      return false unless object.respond_to?(:call)
      return true if object.is_a?(Proc) && !object.lambda? # Procs ignore extra or missing arguments.

      arity = object.respond_to?(:arity) ? object.arity : object.method(:call).arity
      arity == 1 || arity == -1 || arity == -2
    end
    private_class_method :callable_with_one_argument?

    # Plain HTTP endpoints are only allowed in development and test.
    def self.default_allowed_schemes
      (Rails.env.development? || Rails.env.test?) ? %w[http https] : %w[https]
    end

    def self.parent_association
      parent_class.underscore.to_sym
    end

    def self.parent_resource
      parent_class.underscore.pluralize.to_sym
    end

    def self.parent_class_specified?
      parent_class != "Team"
    end

    def self.current_parent_method
      "current_#{parent_association}"
    end

    def self.parent_association_id
      :"#{parent_association}_id"
    end

    # The engine's account pages and REST API are built on Bullet Train's controllers, views and authorization.
    # Each is on by default when the bullet_train gem is loaded and off otherwise (see the engine's initializer);
    # an app can set them in an initializer. Off skips its routes and Zeitwerk ignores its controllers, so the app
    # doesn't need `Account::ApplicationController` or `Api::V1::ApplicationController`.
    mattr_accessor :bundled_account_ui
    mattr_accessor :bundled_api
  end
end
