module BulletTrain
  module OutgoingWebhooks
    # Turns Active Record encryption on for webhook secrets and moves existing rows into or out of it.
    # Docs: bullet_train/docs/webhooks/outgoing/secrets.md.
    module SecretEncryption
      class MissingKeysError < StandardError; end
      class UnsupportedRailsError < StandardError; end

      # Rows written before encryption was turned on stay readable through `support_unencrypted_data: true` on the
      # secret columns alone. Rails 8.1 is the first version where that works without the global
      # `config.active_record.encryption.support_unencrypted_data`, which would let every encrypted attribute accept
      # plaintext. Rails 7.1 to 8.0 would raise on every existing secret, and Rails 7.0 doesn't have the option.
      MINIMUM_RAILS_VERSION = Gem::Version.new("8.1")

      MISSING_KEYS_WARNING = "[outgoing_webhooks] WARNING: Active Record encryption has no keys, so outgoing webhook " \
        "secrets are stored in PLAINTEXT. Webhooks still sign normally. To encrypt them, run `bin/secrets` (new apps) " \
        "or `bin/rails db:encryption:init` and add the keys to your credentials, then run " \
        "`bin/rails bullet_train:outgoing_webhooks:encrypt_webhook_secrets`. To silence this, set " \
        "config.outgoing_webhooks[:encrypt_webhook_secrets] = false. See https://bullettrain.co/docs/webhooks/outgoing/secrets."

      # `config.outgoing_webhooks[:encrypt_webhook_secrets]`:
      # - `:auto` (default): encrypt whenever Active Record encryption keys exist on Rails 8.1 or later. Otherwise
      #   secrets stay in plaintext (signing keeps working) and a warning is logged once, when the model loads.
      # - `true`: require encryption; raises at boot before Rails 8.1 (see the engine) or without keys.
      # - `false`: never encrypt, no warning.
      def self.enabled?
        setting = Rails.configuration.outgoing_webhooks.fetch(:encrypt_webhook_secrets, :auto)
        return false if setting == false

        unless supported_rails?
          ensure_supported_rails! if setting == true
          warn_once("[outgoing_webhooks] WARNING: #{unsupported_rails_message}, so they are stored in PLAINTEXT. " \
            "Webhooks still sign normally. Upgrade Rails to encrypt them. To silence this, set " \
            "config.outgoing_webhooks[:encrypt_webhook_secrets] = false. See https://bullettrain.co/docs/webhooks/outgoing/secrets.")
          return false
        end

        return true if keys_configured?

        if setting == true
          raise MissingKeysError, "config.outgoing_webhooks[:encrypt_webhook_secrets] is true, but Active Record " \
            "encryption has no primary key. Run `bin/rails db:encryption:init` and add the keys to your credentials, " \
            "or set it to :auto (the default) to fall back to plaintext."
        end

        warn_once(MISSING_KEYS_WARNING)
        false
      end

      def self.supported_rails?
        ActiveRecord.gem_version.release >= MINIMUM_RAILS_VERSION
      end

      # Called wherever encryption would be turned on or used: at boot when the setting is `true`, in
      # `encrypts_webhook_secrets`, and by the encrypt and decrypt tasks.
      def self.ensure_supported_rails!
        return if supported_rails?
        raise UnsupportedRailsError, "#{unsupported_rails_message}. Upgrade Rails to encrypt them; until then " \
          "config.outgoing_webhooks[:encrypt_webhook_secrets] must be :auto (the default) or false, which keep them in " \
          "plaintext. See https://bullettrain.co/docs/webhooks/outgoing/secrets."
      end

      def self.unsupported_rails_message
        "Encrypting outgoing webhook secrets needs Rails #{MINIMUM_RAILS_VERSION} or later, and this app runs " \
          "Rails #{ActiveRecord.version}"
      end

      # One warning per process: on an older Rails, the missing-keys case is never reached.
      def self.warn_once(message)
        return if @warned
        @warned = true
        Rails.logger&.warn(message)
        Kernel.warn(message) unless Rails.env.test?
      end

      def self.keys_configured?
        ActiveRecord::Encryption.config.primary_key.present?
      rescue ActiveRecord::Encryption::Errors::Configuration
        false
      end

      # Counts rows by how each secret column is stored. Never reads or prints secret values.
      def self.status(model: Webhooks::Outgoing::Endpoint)
        counts = {encrypted: 0, plaintext: 0}
        each_record(model) do |record|
          stored = model.webhook_secret_attributes.map { |attribute| record.read_attribute_before_type_cast(attribute) }.compact
          counts[(stored.all? { |value| encrypted?(value) }) ? :encrypted : :plaintext] += 1
        end
        counts
      end

      # Encrypts every row with the current key (the last `primary_key`), including rows still in plaintext and rows
      # encrypted with an older key. Idempotent. Writes with `update_columns`, so no validations, callbacks or timestamps.
      def self.encrypt_all(model: Webhooks::Outgoing::Endpoint, dry_run: false, io: $stdout)
        ensure_encrypted!(model)
        before = status(model: model)
        io.puts "[outgoing_webhooks] #{before[:plaintext]} endpoint(s) have plaintext secrets, #{before[:encrypted]} are encrypted."
        return before if dry_run

        each_record(model) do |record|
          # Reading through the attribute raises if a row can't be decrypted with the configured keys, so we never
          # encrypt a ciphertext a second time.
          model.webhook_secret_attributes.each { |attribute| record.public_send(attribute) }
          record.encrypt
          # Rows from before `webhook_secret_last4` existed: fill it in now that we've read the secret.
          if record.has_attribute?(:webhook_secret_last4) && record[:webhook_secret_last4].blank? && record.webhook_secret.present?
            record.update_column(:webhook_secret_last4, record.webhook_secret.last(Webhooks::Outgoing::EndpointSupport::LAST4_LENGTH))
          end
        end
        after = status(model: model)
        io.puts "[outgoing_webhooks] Encrypted. #{after[:plaintext]} plaintext, #{after[:encrypted]} encrypted."
        after
      end

      # Rollback: writes every secret back as plaintext. Run this *before* turning `encrypt_webhook_secrets` off or
      # downgrading Rails below 8.1, while the keys are still configured, or the app will sign webhooks with ciphertext.
      def self.decrypt_all(model: Webhooks::Outgoing::Endpoint, dry_run: false, io: $stdout)
        ensure_encrypted!(model)
        before = status(model: model)
        io.puts "[outgoing_webhooks] #{before[:encrypted]} endpoint(s) have encrypted secrets, #{before[:plaintext]} are plaintext."
        return before if dry_run

        each_record(model, &:decrypt)
        after = status(model: model)
        io.puts "[outgoing_webhooks] Decrypted. #{after[:plaintext]} plaintext, #{after[:encrypted]} encrypted."
        after
      end

      def self.encrypted?(value)
        ActiveRecord::Encryption.encryptor.encrypted?(value)
      end

      def self.ensure_encrypted!(model)
        ensure_supported_rails!
        return if model.webhook_secret_attributes.all? { |attribute| model.encrypted_attributes&.include?(attribute) }
        raise ArgumentError, "Webhook secrets aren't encrypted: configure Active Record encryption keys (and don't set " \
          "config.outgoing_webhooks[:encrypt_webhook_secrets] = false) first."
      end

      def self.each_record(model, &block)
        model.find_each(batch_size: 500, &block)
      end

      private_class_method :ensure_encrypted!, :each_record, :warn_once, :unsupported_rails_message
    end
  end
end
