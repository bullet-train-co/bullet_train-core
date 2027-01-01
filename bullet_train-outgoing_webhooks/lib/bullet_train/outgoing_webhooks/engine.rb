module BulletTrain
  module OutgoingWebhooks
    class Engine < ::Rails::Engine
      # Runs after the app's config/initializers, so it sees `bundled_account_ui` and `bundled_api` and defaults the
      # ones they didn't set, and before Zeitwerk is set up, so ignored controllers are never autoloaded or eager loaded.
      initializer "bullet_train-outgoing_webhooks.optional_controllers", after: :load_config_initializers do
        bullet_train = !!defined?(::BulletTrain::Engine)
        BulletTrain::OutgoingWebhooks.bundled_account_ui = bullet_train if BulletTrain::OutgoingWebhooks.bundled_account_ui.nil?
        BulletTrain::OutgoingWebhooks.bundled_api = bullet_train if BulletTrain::OutgoingWebhooks.bundled_api.nil?

        ignored = []
        ignored << root.join("app/controllers/account") unless BulletTrain::OutgoingWebhooks.bundled_account_ui
        unless BulletTrain::OutgoingWebhooks.bundled_api
          ignored << root.join("app/controllers/api") << root.join("app/controllers/concerns/api")
        end
        Rails.autoloaders.main.ignore(*ignored) if ignored.any?
      end

      # Limits on each delivery attempt. When a key is missing from `config.outgoing_webhooks` or set to nil, its
      # default applies, so replacing the whole hash can't remove a limit.
      DELIVERY_LIMIT_DEFAULTS = {
        # Seconds. Net::HTTP applies `http_open_timeout` to the TCP connect and again to the TLS handshake.
        http_open_timeout: 5,
        http_read_timeout: 10,
        http_write_timeout: 10,
        # Seconds. Hard cap on a whole delivery attempt (checking the destination, connect, TLS, send, and reading
        # the response), so a server that trickles bytes just inside the read timeout can't hold a worker thread.
        delivery_attempt_timeout: 15,
        # Only this many bytes of the response body are read and stored; the rest is dropped unread.
        max_response_body_bytes: 4.kilobytes
      }.freeze

      config.before_configuration do
        default_blocked_cidrs = %w[
          10.0.0.0/8
          172.16.0.0/12
          192.168.0.0/16
          100.64.0.0/10
          127.0.0.0/8
          169.254.169.254/32
          fc00::/7
          ::1
        ]

        config.outgoing_webhooks = {
          # Deliveries only go to public addresses (see IpClassification). `allowed_cidrs` are exceptions for known
          # internal receivers, at most a /16 (IPv4) or /48 (IPv6) each, and win over `blocked_cidrs`. Add public
          # ranges you also want to block, such as your cloud provider's internal services, to `blocked_cidrs`.
          blocked_cidrs: default_blocked_cidrs,
          allowed_cidrs: [],
          blocked_hostnames: %w[localhost],
          allowed_hostnames: [],
          # The only ports endpoint URLs may use. To add one: `config.outgoing_webhooks[:allowed_ports] += [8443]`.
          # In the test environment, loopback hosts may also use any other port, for system tests' test servers.
          allowed_ports: [80, 443],
          # How endpoint hostnames are resolved before every check and delivery.
          #   :system        - the system resolver (A and AAAA records). The default.
          #   :authoritative - ask the domain's authoritative nameserver (found via `public_resolvers`) for A records.
          #   a callable     - `->(hostname) { ["203.0.113.10", "2001:db8::10"] }`, returning every address for the host.
          resolver: :system,
          # How many seconds the system resolver waits for an answer before the host counts as unresolvable.
          dns_timeout: 3,
          # Used only by the :authoritative resolver, to find a domain's nameservers.
          public_resolvers: %w[8.8.8.8 1.1.1.1],
          # Deliver through this outbound HTTP proxy, such as "http://proxy.internal:3128". The environment's proxy
          # settings (`http_proxy`, `https_proxy`) are never used. https deliveries CONNECT to the checked address;
          # plain http deliveries are resolved by the proxy.
          proxy: nil,
          # Only https in production; http and https in development and test.
          allowed_schemes: BulletTrain::OutgoingWebhooks.default_allowed_schemes,
          # Development only: set to true to skip all destination checks (for example, to deliver to localhost).
          # This setting is ignored in every other environment.
          allow_unsafe_destinations: false,
          custom_block_callback: nil,
          custom_allow_callback: nil,
          audit_callback: ->(obj, uri) { Rails.logger.error("BlockedURI obj=#{obj.persisted? ? obj.to_global_id : "New #{obj.class}"} uri=#{uri}") },
          webhook_headers_namespace: "X-Webhook-Bullet-Train",
          event_verification_tolerance_seconds: 600, # 5-10 minutes is industry-default.
          # How far in the future a timestamp may be when verifying, in seconds. nil (for now) keeps the previous
          # symmetric window (event_verification_tolerance_seconds) and logs a deprecation warning when it accepts a
          # timestamp more than 60s ahead; the next major version defaults to 60. Set 60 to opt in now.
          # See Signature::STRICT_FUTURE_TOLERANCE_BY_DEFAULT.
          event_verification_future_tolerance_seconds: nil,
          # Prepended to newly generated webhook secrets, e.g. "whsec_". Existing secrets keep working unchanged.
          webhook_secret_prefix: nil,
          # Encrypt webhook secrets at rest with Active Record encryption; needs Rails 8.1. :auto (default) encrypts
          # whenever encryption keys exist on Rails 8.1 or later, and otherwise keeps plaintext with a boot warning; true
          # raises at boot without keys or before Rails 8.1; false turns it off. It's read when the model loads, so set it
          # in config/application.rb or config/environments/*.rb. Existing rows:
          # `rails bullet_train:outgoing_webhooks:encrypt_webhook_secrets`. See docs/webhooks/outgoing/secrets.md.
          encrypt_webhook_secrets: :auto,
          # After a rotation, deliveries to endpoints on the current signature are also signed with the previous secret
          # for this long, so receivers can switch secrets without rejecting webhooks. 0 revokes the old secret immediately.
          webhook_secret_rotation_overlap: 24.hours,
          # While true, rows written before encryption was turned on are still readable. Set it to false once
          # `encrypt_webhook_secrets` has run. Applies only to webhook secrets, unlike the global
          # `config.active_record.encryption.support_unencrypted_data`.
          support_unencrypted_webhook_secrets: true,
          # Send a ping when an active endpoint is registered or its settings change. Manual pings are always available.
          automatic_pings_enabled: true,
          # Deactivates an endpoint whose deliveries keep failing, after emailing its owner. See
          # docs/webhooks/outgoing/endpoint-deactivation.md. Set to false to keep sending to failing endpoints.
          automatic_endpoint_deactivation_enabled: true,
          automatic_endpoint_deactivation_settings: {
            max_limit: 50,
            deactivation_in: 3.days
          },
          # Delays between automatic attempts. nil uses Delivery::ATTEMPT_SCHEDULE, [] sends just once.
          reattempt_schedule: nil,
          # Delivery history retention, applied by `Webhooks::Outgoing::DeliveryHistoryCleanupJob`. Deliveries, their
          # attempts (with stored response bodies) and events are deleted once they were created and last updated more
          # than these periods ago. Each period is a duration, or `nil` to keep that history forever.
          # Delivered deliveries:
          delivery_retention_period: 7.days,
          # Deliveries never delivered, whatever their attempt count, and deliveries marked as duplicates. Must be
          # longer than the sum of the retry delays, so no scheduled retry is deleted:
          failed_delivery_retention_period: 30.days,
          # Rows deleted per short transaction.
          retention_batch_size: 1000,
          # Active Job queue for `Webhooks::Outgoing::DeliveryJob`, which makes the HTTP requests.
          # Your worker (e.g. `config/sidekiq.yml`) must consume it.
          delivery_queue: :webhooks,
          # Active Job queue for `Webhooks::Outgoing::GenerateJob`, which builds each payload from the record when it
          # runs. It stays on `default` so payloads are built soon after the change, not behind slow deliveries.
          generate_queue: :default,
          # When a Sidekiq process that consumes `default`, where these jobs ran before, boots without the queues
          # above (e.g. an older `config/sidekiq.yml`), log a warning and add them right after `default`, so webhooks
          # don't stall. Set to `false` if webhooks are deliberately consumed only by a dedicated Sidekiq process.
          sidekiq_queue_fallback: true,
          **DELIVERY_LIMIT_DEFAULTS
        }
      end

      # `encrypt_webhook_secrets: true` before Rails 8.1 stops every process at boot (server, console, rake tasks and
      # asset builds), not just the first one that loads the endpoint model. After config/initializers, which may set it.
      initializer "bullet_train.outgoing_webhooks.secret_encryption", after: :load_config_initializers do |app|
        if app.config.outgoing_webhooks[:encrypt_webhook_secrets] == true
          BulletTrain::OutgoingWebhooks::SecretEncryption.ensure_supported_rails!
        end
      end

      # So the app's deprecation settings (config.active_support.deprecation, `report`, `silence`) apply.
      initializer "bullet_train.outgoing_webhooks.deprecator" do |app|
        app.deprecators[:bullet_train_outgoing_webhooks] = BulletTrain::OutgoingWebhooks::Signature::DEPRECATOR if app.respond_to?(:deprecators)
      end

      # Stop the boot, rather than a request or a delivery job later, when a setting can't work.
      config.after_initialize do
        BulletTrain::OutgoingWebhooks.validate_configuration!
      end

      config.after_initialize do
        if defined?(::Sidekiq) && ActiveJob::Base.queue_adapter_name == "sidekiq"
          ::Sidekiq.configure_server { |sidekiq_config| Engine.check_sidekiq_queues_at_startup(sidekiq_config) }
        end
      end

      # Sidekiq fires :startup after every `configure_server` and `configure_embed` block has run, and before its
      # fetchers copy the queue lists, so the check sees the final queues and a fallback still takes effect.
      def self.check_sidekiq_queues_at_startup(sidekiq_config)
        sidekiq_config.on(:startup) do
          queue_names = [Webhooks::Outgoing::GenerateJob, Webhooks::Outgoing::DeliveryJob].map { |job| job.new.queue_name }
          ensure_sidekiq_consumes(queue_names, sidekiq_config)
        end
      end

      # Warns when this Sidekiq process doesn't consume a queue the webhook jobs use, other than the `default` queue
      # they used before. With the fallback on, a capsule that consumes `default` also takes
      # the missing queues, right after `default` and with its weight, so webhooks are delivered by the same
      # processes as before and with about the same priority. Other capsules, such as `sidekiq -q critical`, only
      # get the warning. This runs while Sidekiq boots, so it never raises.
      def self.ensure_sidekiq_consumes(queue_names, sidekiq_config)
        previous = Webhooks::Outgoing::DeliveryJob.queue_name_from_part(:default)
        # Sidekiq 6.x has no capsules, and 7.0.0's capsules have no weights: both end up in the rescue below.
        capsules = sidekiq_config.capsules.values
        missing = queue_names.uniq - [previous] - capsules.flat_map { |capsule| capsule.weights.keys }
        return if missing.empty?

        message = "Outgoing webhook jobs are enqueued on #{missing.join(", ")}, but this Sidekiq process doesn't consume " \
          "#{missing.one? ? "that queue" : "those queues"}. Add #{missing.one? ? "it" : "them"} to `config/sidekiq.yml` " \
          "(see https://bullettrain.co/docs/webhooks/outgoing/delivery)."

        if Rails.configuration.outgoing_webhooks[:sidekiq_queue_fallback]
          adopting = capsules.select { |capsule| capsule.weights.key?(previous) }
          adopting.each do |capsule|
            weights = capsule.weights.to_a
            position = weights.index { |name, _| name == previous } + 1
            capsule.queues = weights.insert(position, *missing.map { |name| [name, capsule.weights[previous]] })
          end
          message += if adopting.any?
            " Until then, #{missing.one? ? "it has" : "they have"} been added right after #{previous}, with the same weight."
          else
            " This process doesn't consume #{previous} either, so it was left as is."
          end
        end

        sidekiq_config.logger.warn(message)
      rescue => error
        sidekiq_config.logger.warn("Outgoing webhooks could not check this Sidekiq process's queues (#{error.class}: #{error.message}). " \
          "Make sure a Sidekiq process consumes #{queue_names.uniq.join(", ")}.")
      end
    end
  end
end
