require "test_helper"
require "setup/create_webhooks_test_helper"

class Webhooks::Outgoing::EndpointSecretRotationTest < ActiveSupport::TestCase
  include CreateWebhooksTestHelpers

  setup do
    @team = Team.create!(name: "Test team")
    @endpoint = create_endpoint(team: @team)
    @original = @endpoint.webhook_secret
  end

  test "rotation keeps the previous secret for the overlap window, then drops it" do
    freeze_time do
      @endpoint.rotate_webhook_secret!(overlap: 2.hours)

      assert_not_equal @original, @endpoint.webhook_secret
      assert_equal [@endpoint.webhook_secret, @original], @endpoint.reload.active_signing_secrets
      assert_equal 2.hours.from_now, @endpoint.previous_webhook_secret_expires_at
      assert_equal Time.current, @endpoint.webhook_secret_rotated_at

      travel 2.hours + 1.second
      assert_equal [@endpoint.webhook_secret], @endpoint.active_signing_secrets
    end
  end

  test "the default overlap comes from config" do
    @endpoint.rotate_webhook_secret!

    assert_in_delta 24.hours.from_now, @endpoint.previous_webhook_secret_expires_at, 5
  end

  test "overlap: 0 revokes the old secret immediately" do
    @endpoint.rotate_webhook_secret!(overlap: 0)

    assert_nil @endpoint.reload.previous_webhook_secret
    assert_equal [@endpoint.webhook_secret], @endpoint.active_signing_secrets
  end

  test "rotating twice during an overlap keeps only the latest previous secret" do
    @endpoint.rotate_webhook_secret!
    second = @endpoint.webhook_secret
    @endpoint.rotate_webhook_secret!

    assert_equal second, @endpoint.reload.previous_webhook_secret
    assert_not_includes @endpoint.active_signing_secrets, @original
  end

  test "rollback restores the previous secret and keeps the newer one during the overlap" do
    @endpoint.rotate_webhook_secret!(overlap: 1.hour)
    newer = @endpoint.webhook_secret

    assert @endpoint.rollback_webhook_secret!
    @endpoint.reload
    assert_equal @original, @endpoint.webhook_secret
    assert_equal [@original, newer], @endpoint.active_signing_secrets
  end

  test "rollback is refused after the overlap ends or without a previous secret" do
    assert_not @endpoint.rollback_webhook_secret!

    @endpoint.rotate_webhook_secret!(overlap: 1.hour)
    travel 1.hour + 1.second do
      assert_not @endpoint.rollback_webhook_secret!
      assert_not_equal @original, @endpoint.reload.webhook_secret
    end
  end

  test "revoking the previous secret ends the overlap" do
    @endpoint.rotate_webhook_secret!(overlap: 1.hour)

    assert @endpoint.revoke_previous_webhook_secret!
    assert_equal [@endpoint.reload.webhook_secret], @endpoint.active_signing_secrets
    assert_not @endpoint.rollback_webhook_secret!
  end

  test "a secret can be rotated even when the stored URL no longer passes validation" do
    @endpoint.update_column(:url, "")
    assert_not @endpoint.valid?

    assert @endpoint.rotate_webhook_secret!
    assert_not_equal @original, @endpoint.reload.webhook_secret
  end

  test "each change is instrumented with the actor and never the secret" do
    actor = create_user(email: "rotator@example.com")
    events = []
    callback = ->(*, payload) { events << payload }

    ActiveSupport::Notifications.subscribed(callback, "webhook_secret_changed.outgoing_webhooks") do
      @endpoint.rotate_webhook_secret!(overlap: 1.hour, rotated_by: actor)
      @endpoint.rollback_webhook_secret!(rotated_by: actor)
      @endpoint.revoke_previous_webhook_secret!(rotated_by: actor)
    end

    assert_equal %i[rotated rolled_back previous_revoked], events.map { it[:action] }
    assert events.all? { it[:endpoint_id] == @endpoint.id && it[:actor_id] == actor.id }
    assert_equal actor.id, @endpoint.reload.webhook_secret_rotated_by_id
    secrets = [@original, @endpoint.webhook_secret, @endpoint.previous_webhook_secret].compact
    assert secrets.none? { |secret| events.to_s.include?(secret) }
  end
end
