require "test_helper"
require "minitest/mock"
require "setup/create_webhooks_test_helper"

class Webhooks::Outgoing::EndpointDeactivatableTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper
  include CreateWebhooksTestHelpers

  def set_config(config)
    BulletTrain::OutgoingWebhooks::Engine.config.define_singleton_method(:outgoing_webhooks) { config }
  end

  def test_enabled_config
    {
      automatic_endpoint_deactivation_enabled: true,
      automatic_endpoint_deactivation_settings: {
        max_limit: 5, # lowered for testing
        deactivation_in: 3.days,
      }
    }
  end

  def test_disabled_config
    {automatic_endpoint_deactivation_enabled: false}
  end

  setup do
    @team = Team.create!(name: "test-team")
  end

  teardown do
    config = BulletTrain::OutgoingWebhooks::Engine.config
    config.singleton_class.remove_method(:outgoing_webhooks) if config.singleton_methods.include?(:outgoing_webhooks)
  end

  test "#handle_exhausted_delivery_attempts does nothing when feature is disabled" do
    set_config(test_disabled_config)
    endpoint = create_endpoint

    endpoint.stub(:deactivate!, -> { raise "deactivate! should not be called" }) do
      endpoint.stub(:mark_for_deactivation!, -> { raise "mark_for_deactivation! should not be called" }) do
        assert_nil endpoint.handle_exhausted_delivery_attempts
      end
    end
  end

  test "#handle_exhausted_delivery_attempts does nothing when endpoint is already deactivated" do
    set_config(test_enabled_config)
    endpoint = create_endpoint(deactivated_at: 1.hour.ago)

    assert endpoint.deactivated?

    endpoint.stub(:deactivate!, -> { raise "deactivate! should not be called" }) do
      endpoint.stub(:mark_for_deactivation!, -> { raise "mark_for_deactivation! should not be called" }) do
        endpoint.stub(:increment!, -> { raise "increment! should not be called" }) do
          assert_nil endpoint.handle_exhausted_delivery_attempts
        end
      end
    end
  end

  test "#handle_exhausted_delivery_attempts deactivates endpoint when deactivation_in period has passed" do
    set_config(test_enabled_config)
    endpoint = create_endpoint(deactivation_limit_reached_at: 4.days.ago, consecutive_failed_deliveries: 5)

    assert endpoint.should_be_deactivated?
    assert_not endpoint.deactivated?
    assert_equal 5, endpoint.consecutive_failed_deliveries

    notify_deactivated_called = false
    endpoint.stub(:notify_deactivated, -> { notify_deactivated_called = true }) do
      assert_changes -> { endpoint.deactivated_at }, from: nil, to: ->(v) { v.present? } do
        assert_changes -> { endpoint.consecutive_failed_deliveries }, from: 5, to: 6 do
          endpoint.handle_exhausted_delivery_attempts
        end
      end
    end

    assert endpoint.deactivated?
    assert notify_deactivated_called, "notify_deactivated should be called when endpoint is deactivated"
  end

  test "#handle_exhausted_delivery_attempts marks for deactivation when created enough failed deliveries" do
    set_config(test_enabled_config)
    endpoint = create_endpoint(consecutive_failed_deliveries: 4)

    assert_not endpoint.marked_for_deactivation?

    notify_deactivation_limit_reached_called = false
    endpoint.stub(:notify_deactivation_limit_reached, -> { notify_deactivation_limit_reached_called = true }) do
      assert_changes -> { endpoint.deactivation_limit_reached_at }, from: nil, to: ->(v) { v.present? } do
        assert_changes -> { endpoint.consecutive_failed_deliveries }, from: 4, to: 5 do
          endpoint.handle_exhausted_delivery_attempts
        end
      end
    end

    assert endpoint.marked_for_deactivation?
    assert notify_deactivation_limit_reached_called, "notify_deactivation_limit_reached should be called when endpoint is marked for deactivation"
  end

  test "#handle_exhausted_delivery_attempts does nothing when neither deactivation condition is met" do
    set_config(test_enabled_config)
    endpoint = create_endpoint

    assert_not endpoint.should_be_deactivated?
    assert_not endpoint.should_be_marked_for_deactivation?

    assert_no_changes -> { endpoint.deactivated_at } do
      assert_no_changes -> { endpoint.deactivation_limit_reached_at } do
        assert_changes -> { endpoint.consecutive_failed_deliveries }, from: 0, to: 1 do
          endpoint.handle_exhausted_delivery_attempts
        end
      end
    end
  end

  test "#should_be_deactivated? returns false when deactivation_limit_reached_at is nil" do
    set_config(test_enabled_config)
    endpoint = create_endpoint

    assert_nil endpoint.deactivation_limit_reached_at
    assert_not endpoint.should_be_deactivated?
  end

  test "#should_be_deactivated? returns false when already deactivated" do
    set_config(test_enabled_config)
    endpoint = create_endpoint(
      deactivation_limit_reached_at: 2.days.ago,
      deactivated_at: 1.hour.ago
    )

    assert endpoint.deactivated?
    assert_not endpoint.should_be_deactivated?
  end

  test "#should_be_deactivated? returns false when deactivation_in period has not passed" do
    set_config(test_enabled_config)
    endpoint = create_endpoint(deactivation_limit_reached_at: 5.minutes.ago)

    assert_not endpoint.should_be_deactivated?
  end

  test "#should_be_deactivated? returns true when deactivation_in period has passed" do
    set_config(test_enabled_config)
    endpoint = create_endpoint(deactivation_limit_reached_at: 4.days.ago)

    assert endpoint.should_be_deactivated?
  end

  test "#should_be_marked_for_deactivation? returns false when endpoint is deactivated" do
    set_config(test_enabled_config)
    endpoint = create_endpoint(deactivated_at: 1.hour.ago)

    assert endpoint.deactivated?
    assert_not endpoint.should_be_marked_for_deactivation?
  end

  test "#should_be_marked_for_deactivation? returns false when already marked for deactivation" do
    set_config(test_enabled_config)
    endpoint = create_endpoint(deactivation_limit_reached_at: 1.hour.ago)

    assert endpoint.marked_for_deactivation?
    assert_not endpoint.should_be_marked_for_deactivation?
  end

  test "#should_be_marked_for_deactivation? returns false when consecutive_failed_deliveries is below threshold" do
    set_config(test_enabled_config)
    endpoint = create_endpoint(consecutive_failed_deliveries: 4)

    assert_not endpoint.should_be_marked_for_deactivation?
  end

  test "#should_be_marked_for_deactivation? returns true when consecutive_failed_deliveries meets threshold" do
    set_config(test_enabled_config)
    endpoint = create_endpoint(consecutive_failed_deliveries: 5)

    assert endpoint.should_be_marked_for_deactivation?
  end

  test "#should_be_marked_for_deactivation? returns true when consecutive_failed_deliveries much more than threshold" do
    set_config(test_enabled_config)
    endpoint = create_endpoint(consecutive_failed_deliveries: 100)

    assert endpoint.should_be_marked_for_deactivation?
  end

  test "#mark_for_deactivation! sets deactivation_limit_reached_at" do
    endpoint = create_endpoint(deactivation_limit_reached_at: nil)

    freeze_time do
      assert_changes -> { endpoint.deactivation_limit_reached_at }, from: nil, to: Time.current do
        endpoint.mark_for_deactivation!
      end
    end
  end

  test "#mark_for_deactivation! does nothing when already marked for deactivation" do
    endpoint = create_endpoint(deactivation_limit_reached_at: 1.hour.ago)

    assert endpoint.marked_for_deactivation?

    assert_no_changes -> { endpoint.deactivation_limit_reached_at } do
      endpoint.mark_for_deactivation!
    end
  end

  test "#mark_for_deactivation! does nothing when already deactivated" do
    endpoint = create_endpoint(deactivated_at: 1.hour.ago)

    assert endpoint.deactivated?

    assert_no_changes -> { endpoint.deactivation_limit_reached_at } do
      endpoint.mark_for_deactivation!
    end
  end

  test "#deactivate! sets deactivated_at" do
    endpoint = create_endpoint(deactivated_at: nil)

    freeze_time do
      assert_changes -> { endpoint.deactivated_at }, from: nil, to: Time.current do
        endpoint.deactivate!
      end
    end
  end

  # The endpoint pages report a falsy result as a failure.
  test "#deactivate! does nothing when already deactivated, and succeeds" do
    endpoint = create_endpoint(deactivated_at: 1.hour.ago)

    assert endpoint.deactivated?

    assert_no_changes -> { endpoint.deactivated_at } do
      assert endpoint.deactivate!
    end
  end

  test "#reactivate! does nothing when already active, and succeeds" do
    endpoint = create_endpoint(deactivated_at: nil)

    assert_no_changes -> { endpoint.reload.updated_at } do
      assert endpoint.reactivate!
    end
  end

  # Integration tests combining multiple methods
  test "full deactivation workflow: mark then deactivate" do
    set_config(test_enabled_config)
    endpoint = create_endpoint(consecutive_failed_deliveries: 3)

    # Step 1: Not enough failed deliveries to mark for deactivation so just increment the counter
    assert_changes -> { endpoint.consecutive_failed_deliveries }, from: 3, to: 4 do
      endpoint.handle_exhausted_delivery_attempts
    end

    # Step 2: Now handle_exhausted_delivery_attempts should mark for deactivation
    notify_deactivation_limit_reached_called = false
    endpoint.stub(:notify_deactivation_limit_reached, -> { notify_deactivation_limit_reached_called = true }) do
      assert_changes -> { endpoint.deactivation_limit_reached_at }, from: nil, to: ->(v) { v.present? } do
        assert_changes -> { endpoint.consecutive_failed_deliveries }, from: 4, to: 5 do
          endpoint.handle_exhausted_delivery_attempts
        end
      end
    end
    assert notify_deactivation_limit_reached_called, "notify_deactivation_limit_reached should be called when marking for deactivation"

    # Step 3: Move time forward past deactivation_in period
    travel 4.days do
      # Step 4: Second handle_exhausted_delivery_attempts should deactivate
      notify_deactivated_called = false
      endpoint.stub(:notify_deactivated, -> { notify_deactivated_called = true }) do
        assert_changes -> { endpoint.deactivated_at }, from: nil, to: ->(v) { v.present? } do
          assert_changes -> { endpoint.consecutive_failed_deliveries }, from: 5, to: 6 do
            endpoint.handle_exhausted_delivery_attempts
          end
        end
      end

      assert endpoint.deactivated?
      assert notify_deactivated_called, "notify_deactivated should be called when endpoint is deactivated"
    end
  end

  # Two workers finishing failed deliveries at the same time each hold a copy of the endpoint loaded before either ran.
  test "concurrent failures count every failure and send the warning email once" do
    set_config(test_enabled_config)
    endpoint = create_endpoint(consecutive_failed_deliveries: 4)
    first, second = Array.new(2) { Webhooks::Outgoing::Endpoint.find(endpoint.id) }

    assert_enqueued_jobs 1, only: ActionMailer::MailDeliveryJob do
      first.handle_exhausted_delivery_attempts
      second.handle_exhausted_delivery_attempts
    end
    assert_equal 6, endpoint.reload.consecutive_failed_deliveries
    assert endpoint.marked_for_deactivation?
  end

  test "concurrent failures after the grace period send the deactivation email once" do
    set_config(test_enabled_config)
    endpoint = create_endpoint(consecutive_failed_deliveries: 5, deactivation_limit_reached_at: 4.days.ago)
    first, second = Array.new(2) { Webhooks::Outgoing::Endpoint.find(endpoint.id) }

    assert_enqueued_jobs 1, only: ActionMailer::MailDeliveryJob do
      first.handle_exhausted_delivery_attempts
      second.handle_exhausted_delivery_attempts
    end
    assert endpoint.reload.deactivated?
  end

  # The API reactivates an endpoint by setting `deactivated_at` to nil.
  test "clearing deactivated_at starts failure tracking over, as reactivate! does" do
    endpoint = create_endpoint(consecutive_failed_deliveries: 7, deactivation_limit_reached_at: 5.days.ago, deactivated_at: 1.day.ago)

    endpoint.update!(deactivated_at: nil)

    endpoint.reload
    assert endpoint.active?
    assert_nil endpoint.deactivation_limit_reached_at
    assert_equal 0, endpoint.consecutive_failed_deliveries
  end

  test "a settings hash without one of the settings uses the default for it" do
    set_config(automatic_endpoint_deactivation_enabled: true, automatic_endpoint_deactivation_settings: {max_limit: 2})
    endpoint = create_endpoint(consecutive_failed_deliveries: 1)
    endpoint.handle_exhausted_delivery_attempts
    assert endpoint.reload.marked_for_deactivation?
    travel(3.days + 1.minute) { endpoint.handle_exhausted_delivery_attempts }
    assert endpoint.reload.deactivated?

    set_config(automatic_endpoint_deactivation_enabled: true, automatic_endpoint_deactivation_settings: {deactivation_in: 1.day})
    endpoint = create_endpoint(url: "https://example.com/other", consecutive_failed_deliveries: 48)
    endpoint.handle_exhausted_delivery_attempts
    assert_not endpoint.reload.marked_for_deactivation?
    endpoint.handle_exhausted_delivery_attempts
    assert endpoint.reload.marked_for_deactivation?
  end
end
