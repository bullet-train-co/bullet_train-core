require "test_helper"

# The legacy and the current signature method, verification of both, and the timestamp window.
class BulletTrain::OutgoingWebhooks::SignatureMethodsTest < ActiveSupport::TestCase
  Signature = BulletTrain::OutgoingWebhooks::Signature
  NOW = Time.at(1_700_000_000)

  setup do
    @old = SecureRandom.hex(32)
    @new = SecureRandom.hex(32)
    @body = {"event_id" => "evt-1", "data" => {"name" => "<b>ü</b>"}}.to_json
    @id = "evt-1"
  end

  def legacy(timestamp: NOW.to_i.to_s, secrets: [@new])
    Signature.sign_request(@body, secrets, id: @id, version: Signature::LEGACY, timestamp: timestamp)
  end

  def current(timestamp: NOW.to_i.to_s, secrets: [@new])
    Signature.sign_request(@body, secrets, id: @id, version: Signature::CURRENT, timestamp: timestamp)
  end

  test "legacy signatures are computed exactly as before" do
    signed = legacy(timestamp: "1700000000")

    assert_equal OpenSSL::HMAC.hexdigest("SHA256", @new, "1700000000.#{@body}"), signed[:signature]
    assert_match(/\A\h{64}\z/, signed[:signature])
    assert Signature.verify(@body, signed[:signature], signed[:timestamp], @new, now: NOW)
  end

  test "legacy uses only the current secret, even during a rotation overlap" do
    signed = legacy(secrets: [@new, @old])

    assert_equal legacy(secrets: [@new])[:signature], signed[:signature]
    assert_not Signature.verify(@body, signed[:signature], signed[:timestamp], @old, now: NOW)
  end

  test "generate still accepts a hash payload and verifies against its JSON" do
    data = Signature.generate(JSON.parse(@body), @new)

    assert Signature.verify(@body, data[:signature], data[:timestamp], @new)
  end

  test "the current method carries a v2= value per active secret and verifies with either" do
    signed = current(secrets: [@new, @old])
    values = signed[:signature].split(",")

    assert_equal 2, values.size
    assert values.all? { it.match?(/\Av2=\h{64}\z/) }
    assert_equal "v2=#{OpenSSL::HMAC.hexdigest("SHA256", @new, "#{@id}.#{NOW.to_i}.#{@body}")}", values.first
    assert Signature.verify_current(@body, signed[:signature], signed[:timestamp], @id, @new, now: NOW)
    assert Signature.verify_current(@body, signed[:signature], signed[:timestamp], @id, @old, now: NOW)
    assert_not Signature.verify_current(@body, signed[:signature], signed[:timestamp], @id, SecureRandom.hex(32), now: NOW)
  end

  test "the current method binds the event id, the body bytes and the timestamp" do
    signed = current

    assert_not Signature.verify_current(@body, signed[:signature], signed[:timestamp], "evt-2", @new, now: NOW)
    assert_not Signature.verify_current(JSON.pretty_generate(JSON.parse(@body)), signed[:signature], signed[:timestamp], @id, @new, now: NOW)
    assert_not Signature.verify_current(@body, signed[:signature], (NOW.to_i - 1).to_s, @id, @new, now: NOW)
  end

  test "the two methods can't be mistaken for each other" do
    assert Signature.current?(current[:signature])
    assert_not Signature.current?(legacy[:signature])
    assert_not Signature.verify_current(@body, legacy[:signature], NOW.to_i.to_s, @id, @new, now: NOW)
    assert_not Signature.verify(@body, current[:signature], NOW.to_i.to_s, @new, now: NOW)
  end

  # Verifies a request signed `offset` seconds from NOW with both methods, and checks they agree.
  def accepted?(offset, **options)
    timestamp = (NOW.to_i + offset).to_s
    by_current = Signature.verify_current(@body, current(timestamp: timestamp)[:signature], timestamp, @id, @new, now: NOW, **options)
    by_legacy = Signature.verify(@body, legacy(timestamp: timestamp)[:signature], timestamp, @new, now: NOW, **options)
    assert_equal by_current, by_legacy, "current and legacy disagree at #{offset}s"
    by_current
  end

  def with_config(**settings)
    config = Rails.configuration.outgoing_webhooks
    saved = settings.keys.index_with { config[it] }
    config.merge!(settings)
    yield
  ensure
    config.merge!(saved)
  end

  def with_strict_future_default
    silence_warnings { Signature.const_set(:STRICT_FUTURE_TOLERANCE_BY_DEFAULT, true) }
    yield
  ensure
    silence_warnings { Signature.const_set(:STRICT_FUTURE_TOLERANCE_BY_DEFAULT, false) }
  end

  test "past boundary: accepts 600 seconds old, rejects 601" do
    assert_not_deprecated(Signature::DEPRECATOR) do
      assert accepted?(-600)
      assert_not accepted?(-601)
    end
  end

  test "future boundary when opted in: accepts 60 seconds ahead, rejects 61, without warnings" do
    with_config(event_verification_future_tolerance_seconds: 60) do
      assert_not_deprecated(Signature::DEPRECATOR) do
        assert accepted?(60)
        assert_not accepted?(61)
        assert accepted?(-600), "the past window is unchanged"
      end
    end
    assert accepted?(60, future_tolerance: 60)
    assert_not accepted?(61, future_tolerance: 60)
  end

  test "future boundary with the next major's default: accepts 60 seconds ahead, rejects 61" do
    with_strict_future_default do
      assert_not_deprecated(Signature::DEPRECATOR) do
        assert accepted?(60)
        assert_not accepted?(61)
        assert accepted?(-600)
      end
    end
  end

  test "current default: still accepts up to 600 seconds ahead, warning beyond 60" do
    assert_not_deprecated(Signature::DEPRECATOR) { assert accepted?(60) }
    assert_deprecated(/61 seconds in the future.*rejected in the next major version/, Signature::DEPRECATOR) { assert accepted?(61) }
    assert_deprecated(/600 seconds in the future/, Signature::DEPRECATOR) { assert accepted?(600) }
    assert_not_deprecated(Signature::DEPRECATOR) { assert_not accepted?(601) }
  end

  test "custom tolerances from config and from arguments" do
    with_config(event_verification_tolerance_seconds: 300, event_verification_future_tolerance_seconds: 5) do
      assert accepted?(-300)
      assert_not accepted?(-301)
      assert accepted?(5)
      assert_not accepted?(6)
      assert accepted?(30, future_tolerance: 30), "arguments win over config"
      assert_not accepted?(-301, tolerance: 200)
    end

    # Without a future setting, the compatibility window follows a custom past tolerance.
    with_config(event_verification_tolerance_seconds: 120) do
      assert_deprecated(Signature::DEPRECATOR) { assert accepted?(120) }
      assert_not accepted?(121)
    end
  end

  test "malformed timestamps are rejected" do
    assert_not Signature.verify(@body, legacy[:signature], "#{NOW.to_i}x", @new, now: NOW)
    assert_not Signature.verify_current(@body, current[:signature], "-#{NOW.to_i}", @id, @new, now: NOW)
  end

  def request_for(signed, body: @body, namespace: "X-Webhook-Bullet-Train")
    headers = {"#{namespace}-Timestamp" => signed[:timestamp], "#{namespace}-Id" => @id, "#{namespace}-Signature" => signed[:signature]}
    ActionDispatch::Request.new(Rack::MockRequest.env_for("/", method: "POST", input: body).merge(headers.transform_keys { "HTTP_#{it.upcase.tr("-", "_")}" }))
  end

  test "standard verification checks only the standard headers and rejects stale, altered or replayed messages" do
    timestamp = Time.now.to_i.to_s
    digest = OpenSSL::HMAC.base64digest("SHA256", Base64.strict_decode64(@new), "#{@id}.#{timestamp}.#{@body}")
    signed = {timestamp: timestamp, signature: "v1,other v1,#{digest}"}
    request = request_for(signed, namespace: "Webhook")
    store = ActiveSupport::Cache::MemoryStore.new

    assert_not Signature.verify_request(request, @new)
    assert_not Signature.verify_request(request, @old, standard: true)
    assert_not Signature.verify_request(request_for(signed, namespace: "Webhook", body: @body + " "), @new, standard: true)
    assert Signature.verify_request(request, @new, standard: true, replay_store: store)
    assert_not Signature.verify_request(request, @new, standard: true, replay_store: store)
    travel 11.minutes do
      assert_not Signature.verify_request(request, @new, standard: true)
    end
    request.headers["Webhook-Id"] = "another-event"
    assert_not Signature.verify_request(request, @new, standard: true)
  end

  test "verify_request verifies both methods, and require_current_signature refuses legacy" do
    now_signed = ->(signed) { signed.merge(timestamp: Time.now.to_i.to_s) }
    current_signed = Signature.sign_request(@body, [@new, @old], id: @id, version: Signature::CURRENT)
    legacy_signed = Signature.sign_request(@body, [@new], id: @id, version: Signature::LEGACY)

    assert_not_deprecated(Signature::DEPRECATOR) do
      assert Signature.verify_request(request_for(current_signed), @new)
      assert Signature.verify_request(request_for(current_signed), @old), "during an overlap either secret verifies"
      assert Signature.verify_request(request_for(legacy_signed), @new), "legacy-only receivers keep working"
      assert Signature.verify_request(request_for(current_signed), @new, require_current_signature: true)
      assert_not Signature.verify_request(request_for(legacy_signed), @new, require_current_signature: true)
    end
    assert_not Signature.verify_request(request_for(current_signed, body: @body + " "), @new)
    assert_not Signature.verify_request(request_for(now_signed.call(legacy_signed)), SecureRandom.hex(32))
  end

  test "verify_request with a replay store accepts each event once" do
    store = ActiveSupport::Cache::MemoryStore.new
    signed = Signature.sign_request(@body, [@new], id: @id)

    assert Signature.verify_request(request_for(signed), @new, replay_store: store)
    assert_not Signature.verify_request(request_for(signed), @new, replay_store: store)
    assert Signature.verify_request(request_for(signed), @new), "without a store, behavior is unchanged"
  end

  test "replay_store is independent of the future tolerance: same window, still one delivery per event" do
    window = nil
    store = ActiveSupport::Cache::MemoryStore.new
    store.define_singleton_method(:write) do |key, value, **options|
      window = options[:expires_in]
      super(key, value, **options)
    end
    signed = Signature.sign_request(@body, [@new], id: @id)

    with_config(event_verification_future_tolerance_seconds: 60) do
      assert Signature.verify_request(request_for(signed), @new, replay_store: store)
      assert_not Signature.verify_request(request_for(signed), @new, replay_store: store)
    end
    assert_equal 1200, window, "the replay window is still twice the past tolerance"
  end

  test "a request rejected for its timestamp doesn't consume the replay slot" do
    store = ActiveSupport::Cache::MemoryStore.new
    signed = Signature.sign_request(@body, [@new], id: @id, timestamp: (Time.now.to_i + 120).to_s)

    assert_not Signature.verify_request(request_for(signed), @new, replay_store: store, future_tolerance: 60)
    assert_deprecated(Signature::DEPRECATOR) { assert Signature.verify_request(request_for(signed), @new, replay_store: store) }
  end

  test "a forged request doesn't consume the replay slot" do
    store = ActiveSupport::Cache::MemoryStore.new
    signed = Signature.sign_request(@body, [@new], id: @id)

    assert_not Signature.verify_request(request_for(signed), SecureRandom.hex(32), replay_store: store)
    assert Signature.verify_request(request_for(signed), @new, replay_store: store)
  end
end
