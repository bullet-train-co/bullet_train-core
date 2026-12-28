require "test_helper"
require "minitest/mock"

# Uses throwaway keys generated per run. `encrypts` is applied when a model class loads, so each test builds an
# endpoint subclass with the settings it needs instead of reloading Webhooks::Outgoing::Endpoint.
class BulletTrain::OutgoingWebhooks::SecretEncryptionTest < ActiveSupport::TestCase
  SecretEncryption = BulletTrain::OutgoingWebhooks::SecretEncryption
  OLD_KEY = SecureRandom.alphanumeric(32)
  NEW_KEY = SecureRandom.alphanumeric(32)
  # The engine default, read before any test changes it (the dummy app doesn't set it).
  BOOT_SETTING = Rails.configuration.outgoing_webhooks[:encrypt_webhook_secrets]

  setup do
    @team = Team.create!(name: "Test team")
    @config = ActiveRecord::Encryption.config
    @saved = %i[primary_key deterministic_key key_derivation_salt].index_with do |key|
      @config.public_send(key)
    rescue ActiveRecord::Encryption::Errors::Configuration
      nil
    end
    SecretEncryption.instance_variable_set(:@warned, nil)
    use_keys(OLD_KEY)
    @config.deterministic_key = SecureRandom.alphanumeric(32)
    @config.key_derivation_salt = SecureRandom.alphanumeric(32)
  end

  teardown do
    @saved.each { |k, v| @config.public_send(:"#{k}=", v) }
    ActiveRecord::Encryption.reset_default_context
    Rails.configuration.outgoing_webhooks[:encrypt_webhook_secrets] = :auto
    Rails.configuration.outgoing_webhooks[:support_unencrypted_webhook_secrets] = true
    SecretEncryption.instance_variable_set(:@warned, nil)
  end

  # As if the app ran this Rails version. SecretEncryption reads it from Active Record.
  def on_rails(version, &block)
    ActiveRecord.stub(:gem_version, Gem::Version.new(version), &block)
  end

  def remove_keys
    @config.primary_key = nil
    ActiveRecord::Encryption.reset_default_context
  end

  # Builds the endpoint model the way the app does at boot: `included` decides from the settings and keys.
  def booted_model
    Class.new(ActiveRecord::Base) do
      self.table_name = "webhooks_outgoing_endpoints"
      def self.name = "Webhooks::Outgoing::Endpoint"
      include Webhooks::Outgoing::EndpointSupport
    end
  end

  def use_keys(*keys)
    @config.primary_key = (keys.one? ? keys.first : keys)
    ActiveRecord::Encryption.reset_default_context
  end

  def encrypted_model(support_unencrypted: true)
    Rails.configuration.outgoing_webhooks[:support_unencrypted_webhook_secrets] = support_unencrypted
    Class.new(Webhooks::Outgoing::Endpoint) do
      def self.name = "Webhooks::Outgoing::Endpoint"
      encrypts_webhook_secrets
    end
  end

  def stored(endpoint)
    Webhooks::Outgoing::Endpoint.connection.select_value(
      "SELECT webhook_secret FROM webhooks_outgoing_endpoints WHERE id = #{endpoint.id.to_i}"
    )
  end

  def create_plaintext_endpoint
    Webhooks::Outgoing::Endpoint.create!(team: @team, name: "legacy", url: "https://example.com/hook")
  end

  test "encrypted secrets are ciphertext at rest and read back unchanged" do
    model = encrypted_model
    endpoint = model.create!(team: @team, name: "new", url: "https://example.com/hook")

    assert_not_equal endpoint.webhook_secret, stored(endpoint)
    assert SecretEncryption.encrypted?(stored(endpoint))
    assert_equal endpoint.webhook_secret, model.find(endpoint.id).webhook_secret
    assert_match(/\A\h{64}\z/, model.find(endpoint.id).webhook_secret)
  end

  test "equal secrets don't produce equal ciphertexts" do
    model = encrypted_model
    a = model.create!(team: @team, name: "a", url: "https://example.com/hook", webhook_secret: "x" * 64)
    b = model.create!(team: @team, name: "b", url: "https://example.com/hook", webhook_secret: "x" * 64)

    assert_not_equal stored(a), stored(b)
  end

  test "legacy plaintext rows stay readable during the transition and the backfill encrypts them" do
    legacy = create_plaintext_endpoint
    secret = legacy.webhook_secret
    model = encrypted_model(support_unencrypted: true)

    assert_equal secret, model.find(legacy.id).webhook_secret
    assert_equal({encrypted: 0, plaintext: 1}, SecretEncryption.status(model: model))

    dry = SecretEncryption.encrypt_all(model: model, dry_run: true, io: StringIO.new)
    assert_equal 1, dry[:plaintext]
    assert_equal secret, stored(legacy), "dry run must not write"

    after = SecretEncryption.encrypt_all(model: model, io: StringIO.new)
    assert_equal 0, after[:plaintext]
    assert SecretEncryption.encrypted?(stored(legacy))

    strict = encrypted_model(support_unencrypted: false)
    assert_equal secret, strict.find(legacy.id).webhook_secret
  end

  test "without the transition setting, a plaintext row is not silently accepted" do
    legacy = create_plaintext_endpoint
    strict = encrypted_model(support_unencrypted: false)

    assert_raises(ActiveRecord::Encryption::Errors::Decryption) { strict.find(legacy.id).webhook_secret }
  end

  test "the backfill re-encrypts with the newest key when it is listed last" do
    model = encrypted_model
    endpoint = model.create!(team: @team, name: "e", url: "https://example.com/hook")
    secret = endpoint.webhook_secret

    use_keys(OLD_KEY, NEW_KEY)
    SecretEncryption.encrypt_all(model: model, io: StringIO.new)
    use_keys(NEW_KEY)

    assert_equal secret, model.find(endpoint.id).webhook_secret
  end

  test "listing the new key first keeps encrypting with the old key" do
    model = encrypted_model
    endpoint = model.create!(team: @team, name: "e", url: "https://example.com/hook")

    use_keys(NEW_KEY, OLD_KEY)
    SecretEncryption.encrypt_all(model: model, io: StringIO.new)
    use_keys(NEW_KEY)

    assert_raises(ActiveRecord::Encryption::Errors::Decryption) { model.find(endpoint.id).webhook_secret }
  end

  test "an undecryptable secret raises even while legacy plaintext is still accepted" do
    model = encrypted_model(support_unencrypted: true)
    endpoint = model.create!(team: @team, name: "e", url: "https://example.com/hook")
    ciphertext = stored(endpoint)
    use_keys(NEW_KEY) # the key that encrypted the row is gone

    assert_raises(ActiveRecord::Encryption::Errors::Decryption) { model.find(endpoint.id).webhook_secret }
    assert_raises(ActiveRecord::Encryption::Errors::Decryption) { SecretEncryption.encrypt_all(model: model, io: StringIO.new) }
    assert_equal ciphertext, stored(endpoint), "must not re-encrypt the ciphertext"
  end

  test "decrypt_all writes plaintext back so the unencrypted model works again" do
    model = encrypted_model
    endpoint = model.create!(team: @team, name: "e", url: "https://example.com/hook")
    secret = endpoint.webhook_secret

    SecretEncryption.decrypt_all(model: model, io: StringIO.new)

    assert_equal secret, stored(endpoint)
    assert_equal secret, Webhooks::Outgoing::Endpoint.find(endpoint.id).webhook_secret
  end

  test "signatures are the same whether or not the secret is encrypted" do
    legacy = create_plaintext_endpoint
    payload = {"event_id" => "abc"}
    model = encrypted_model
    SecretEncryption.encrypt_all(model: model, io: StringIO.new)

    expected = OpenSSL::HMAC.hexdigest("SHA256", legacy.webhook_secret, "1.#{payload.to_json}")
    actual = OpenSSL::HMAC.hexdigest("SHA256", model.find(legacy.id).webhook_secret, "1.#{payload.to_json}")
    assert_equal expected, actual
  end

  test "by default (:auto), encryption is on whenever keys exist" do
    assert_equal :auto, BOOT_SETTING
    assert SecretEncryption.enabled?

    model = booted_model
    endpoint = model.create!(team: @team, name: "new", url: "https://example.com/hook")
    assert SecretEncryption.encrypted?(stored(endpoint)), "the raw column must hold ciphertext"
    assert_not_includes stored(endpoint), endpoint.webhook_secret
    assert_equal endpoint.webhook_secret.last(4), model.where(id: endpoint.id).pick(:webhook_secret_last4)
  end

  test "keyless apps keep plaintext secrets, keep signing, and get one loud warning" do
    remove_keys
    log = StringIO.new
    previous_logger = Rails.logger
    Rails.logger = ActiveSupport::Logger.new(log)

    assert_not SecretEncryption.enabled?
    assert_not SecretEncryption.enabled?
    model = booted_model
    endpoint = model.create!(team: @team, name: "new", url: "https://example.com/hook")

    assert_equal endpoint.webhook_secret, stored(endpoint)
    assert_equal 64, model.find(endpoint.id).webhook_secret.length
    assert_equal 1, log.string.scan("stored in PLAINTEXT").size
  ensure
    Rails.logger = previous_logger
  end

  test "encrypt_webhook_secrets: true refuses to boot without keys, false never encrypts or warns" do
    Rails.configuration.outgoing_webhooks[:encrypt_webhook_secrets] = true
    assert SecretEncryption.enabled?
    remove_keys
    assert_raises(SecretEncryption::MissingKeysError) { SecretEncryption.enabled? }

    Rails.configuration.outgoing_webhooks[:encrypt_webhook_secrets] = false
    use_keys(OLD_KEY)
    assert_not SecretEncryption.enabled?
    assert_not SecretEncryption.instance_variable_get(:@warned)
  end

  test "Rails 8.1 is the first version that can encrypt webhook secrets" do
    {"7.0.10" => false, "8.0.5.2" => false, "8.1.0.rc1" => true, "8.1.0" => true}.each do |version, supported|
      on_rails(version) { assert_equal supported, SecretEncryption.supported_rails?, "Rails #{version}" }
    end
  end

  test "before Rails 8.1, :auto keeps secrets in plaintext even with keys, and says why once" do
    legacy = create_plaintext_endpoint
    log = StringIO.new
    previous_logger = Rails.logger
    Rails.logger = ActiveSupport::Logger.new(log)

    on_rails("8.0.5.2") do
      assert_not SecretEncryption.enabled?
      model = booted_model
      endpoint = model.create!(team: @team, name: "new", url: "https://example.com/hook")
      assert_equal endpoint.webhook_secret, stored(endpoint), "new secrets are stored as before"

      existing = model.find(legacy.id)
      assert_equal legacy.webhook_secret, existing.webhook_secret
      existing.update!(name: "renamed")
      assert_equal legacy.webhook_secret, stored(legacy)
    end

    assert_equal 1, log.string.scan("needs Rails 8.1 or later, and this app runs Rails 8.0.5.2, so they are stored in PLAINTEXT").size
  ensure
    Rails.logger = previous_logger
  end

  test "before Rails 8.1, encrypt_webhook_secrets: true refuses to boot" do
    boot_check = Rails.application.initializers.find { |initializer| initializer.name == "bullet_train.outgoing_webhooks.secret_encryption" }
    Rails.configuration.outgoing_webhooks[:encrypt_webhook_secrets] = true

    on_rails("8.0.5.2") do
      error = assert_raises(SecretEncryption::UnsupportedRailsError) { boot_check.run(Rails.application) }
      assert_includes error.message, "needs Rails 8.1 or later, and this app runs Rails 8.0.5.2"
      assert_raises(SecretEncryption::UnsupportedRailsError) { booted_model }
    end
    on_rails("8.1.0") { boot_check.run(Rails.application) }

    Rails.configuration.outgoing_webhooks[:encrypt_webhook_secrets] = :auto
    on_rails("8.0.5.2") { boot_check.run(Rails.application) }
  end

  test "before Rails 8.1, the encrypt and decrypt tasks refuse and change nothing" do
    legacy = create_plaintext_endpoint

    on_rails("8.0.5.2") do
      assert_raises(SecretEncryption::UnsupportedRailsError) { SecretEncryption.encrypt_all(io: StringIO.new) }
      assert_raises(SecretEncryption::UnsupportedRailsError) { SecretEncryption.decrypt_all(io: StringIO.new) }
      assert_raises(SecretEncryption::UnsupportedRailsError) { encrypted_model }
    end
    assert_equal legacy.webhook_secret, stored(legacy)
  end

  test "with encryption off, a ciphertext left in the column raises instead of being used as the secret" do
    endpoint = encrypted_model.create!(team: @team, name: "e", url: "https://example.com/hook")
    Rails.configuration.outgoing_webhooks[:encrypt_webhook_secrets] = false

    assert_raises(ActiveRecord::Encryption::Errors::Decryption) { booted_model.find(endpoint.id).webhook_secret }
  end

  test "the backfill fills in webhook_secret_last4 for rows that predate it" do
    legacy = create_plaintext_endpoint
    legacy.update_column(:webhook_secret_last4, nil)

    SecretEncryption.encrypt_all(model: encrypted_model, io: StringIO.new)

    assert_equal legacy.webhook_secret.last(4), Webhooks::Outgoing::Endpoint.where(id: legacy.id).pick(:webhook_secret_last4)
  end

  test "task output is counts only, never secret values" do
    legacy = create_plaintext_endpoint
    io = StringIO.new
    SecretEncryption.encrypt_all(model: encrypted_model, dry_run: true, io: io)
    SecretEncryption.encrypt_all(model: encrypted_model, io: io)
    SecretEncryption.decrypt_all(model: encrypted_model, io: io)

    assert_not_includes io.string, legacy.webhook_secret
    assert_not_includes io.string, legacy.webhook_secret.last(4)
  end

  test "the tasks refuse to run while encryption is off" do
    remove_keys
    assert_raises(ArgumentError) { SecretEncryption.encrypt_all(io: StringIO.new) }
    assert_raises(ArgumentError) { SecretEncryption.decrypt_all(io: StringIO.new) }
  end

  test "without encryption, endpoints are created with plaintext secrets as before" do
    remove_keys
    endpoint = create_plaintext_endpoint

    assert_equal endpoint.webhook_secret, stored(endpoint)
  end

  test "the previous secret kept during a rotation overlap is encrypted too, and both still sign" do
    model = encrypted_model
    endpoint = model.create!(team: @team, name: "e", url: "https://example.com/hook")
    original = endpoint.webhook_secret
    endpoint.rotate_webhook_secret!(overlap: 1.hour)

    raw_previous = model.connection.select_value("SELECT previous_webhook_secret FROM webhooks_outgoing_endpoints WHERE id = #{endpoint.id.to_i}")
    assert SecretEncryption.encrypted?(raw_previous)
    assert SecretEncryption.encrypted?(stored(endpoint))
    assert_equal [endpoint.webhook_secret, original], model.find(endpoint.id).active_signing_secrets

    assert model.find(endpoint.id).rollback_webhook_secret!
    reloaded = model.find(endpoint.id)
    assert_equal original, reloaded.webhook_secret
    assert_equal original.last(4), reloaded[:webhook_secret_last4]
    assert SecretEncryption.encrypted?(stored(endpoint))
  end

  test "a legacy plaintext previous secret stays readable and the backfill encrypts it" do
    legacy = create_plaintext_endpoint
    original = legacy.webhook_secret
    legacy.rotate_webhook_secret!(overlap: 1.hour)
    model = encrypted_model

    assert_equal original, model.find(legacy.id).previous_webhook_secret
    assert_equal({encrypted: 0, plaintext: 1}, SecretEncryption.status(model: model))
    SecretEncryption.encrypt_all(model: model, io: StringIO.new)

    raw_previous = model.connection.select_value("SELECT previous_webhook_secret FROM webhooks_outgoing_endpoints WHERE id = #{legacy.id.to_i}")
    assert SecretEncryption.encrypted?(raw_previous)
    assert_equal original, encrypted_model(support_unencrypted: false).find(legacy.id).previous_webhook_secret

    SecretEncryption.decrypt_all(model: model, io: StringIO.new)
    assert_equal original, model.connection.select_value("SELECT previous_webhook_secret FROM webhooks_outgoing_endpoints WHERE id = #{legacy.id.to_i}")
  end
end
