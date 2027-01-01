require "test_helper"

class Webhooks::Outgoing::DeliveryTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  setup do
    @team = Team.create!(name: "test-team")
    @endpoint = Webhooks::Outgoing::Endpoint.create!(url: "https://example.com/webhook", name: "test", team: @team)
    @subject = @team
    @event = Webhooks::Outgoing::Event.create!(team: @team, subject: @subject, api_version: "1")
  end

  test "the default schedule makes ten attempts over about three days" do
    freeze_time
    stub_request(:post, @endpoint.url).to_return(status: 500)
    delivery = @endpoint.deliveries.create!(event: @event, endpoint_url: @endpoint.url)

    assert_enqueued_with(job: Webhooks::Outgoing::DeliveryJob, at: nil) { delivery.deliver_async }
    [5.seconds, 5.minutes, 30.minutes, 2.hours, 5.hours, 10.hours, 14.hours, 20.hours, 24.hours].each do |delay|
      perform_enqueued_jobs(only: Webhooks::Outgoing::DeliveryJob, at: Time.current)
      assert_enqueued_with(job: Webhooks::Outgoing::DeliveryJob, at: delay.from_now)
      travel delay
    end

    refute delivery.reload.failed_or_not_attempted_or_elapsed?
    perform_enqueued_jobs(only: Webhooks::Outgoing::DeliveryJob, at: Time.current)
    assert_requested :post, @endpoint.url, times: 10
    assert_equal 10, delivery.max_attempts
    assert delivery.reload.failed?
    assert_no_enqueued_jobs only: Webhooks::Outgoing::DeliveryJob
  end

  test "a custom schedule sets the wait after each failure, the elapsed period and the last automatic attempt" do
    freeze_time
    stub_request(:post, @endpoint.url).to_return(status: 500)
    delivery = @endpoint.deliveries.create!(event: @event, endpoint_url: @endpoint.url)

    with_webhooks_config(reattempt_schedule: [37, 3.minutes]) do
      assert_equal 3, delivery.max_attempts
      assert_enqueued_with(job: Webhooks::Outgoing::DeliveryJob, at: nil) { delivery.deliver_async }
      perform_enqueued_jobs(only: Webhooks::Outgoing::DeliveryJob)
      assert_enqueued_with(job: Webhooks::Outgoing::DeliveryJob, at: 37.seconds.from_now)
      travel 37.seconds
      perform_enqueued_jobs(only: Webhooks::Outgoing::DeliveryJob)
      assert_enqueued_with(job: Webhooks::Outgoing::DeliveryJob, at: 3.minutes.from_now)
      refute delivery.attempts_schedule_period_elapsed?

      travel 181.seconds
      assert delivery.attempts_schedule_period_elapsed?
      perform_enqueued_jobs(only: Webhooks::Outgoing::DeliveryJob)
      assert_requested :post, @endpoint.url, times: 3
      assert delivery.reload.failed?
      assert_equal 1, @endpoint.reload.consecutive_failed_deliveries
      assert_no_enqueued_jobs only: Webhooks::Outgoing::DeliveryJob
    end
  end

  test "Retry-After delays an existing retry, in seconds or until an HTTP date, and keeps it in history" do
    freeze_time
    stub_request(:post, @endpoint.url).to_return(
      {status: 429, headers: {"Retry-After" => "600"}},
      {status: 503, headers: {"Retry-After" => 30.minutes.from_now.httpdate}},
      {status: 503, headers: {"Retry-After" => "600"}}
    )
    delivery = @endpoint.deliveries.create!(event: @event, endpoint_url: @endpoint.url)
    with_webhooks_config(reattempt_schedule: [10, 20], failed_delivery_retention_period: 1.minute) do
      assert_enqueued_with(job: Webhooks::Outgoing::DeliveryJob, at: 10.minutes.from_now) { delivery.deliver }
      travel 5.minutes
      refute delivery.reload.failed_or_not_attempted_or_elapsed?
      assert_equal 0, BulletTrain::OutgoingWebhooks::DeliveryHistoryRetention.prune[:deliveries]
      travel 5.minutes
      perform_enqueued_jobs(only: Webhooks::Outgoing::DeliveryJob)
      assert_enqueued_with(job: Webhooks::Outgoing::DeliveryJob, at: 20.minutes.from_now)
      travel 20.minutes
      perform_enqueued_jobs(only: Webhooks::Outgoing::DeliveryJob)
      assert_no_enqueued_jobs only: Webhooks::Outgoing::DeliveryJob
      assert delivery.reload.failed?
      travel 61.seconds
      assert_equal 1, BulletTrain::OutgoingWebhooks::DeliveryHistoryRetention.prune[:deliveries]
    end
  end

  test "Retry-After can't shorten a scheduled wait, postpone it indefinitely, or retry a success" do
    freeze_time
    headers = ["1", "-60", "120 seconds", 1.hour.ago.httpdate, "9999999999"]
    stub_request(:post, @endpoint.url).to_return(
      *headers.map { |value| {status: 503, headers: {"Retry-After" => value}} },
      {status: 200, headers: {"Retry-After" => "9999999"}}
    )
    delivery = @endpoint.deliveries.create!(event: @event, endpoint_url: @endpoint.url)
    [5.seconds, 5.minutes, 30.minutes, 2.hours, 24.hours].each do |delay|
      assert_enqueued_with(job: Webhooks::Outgoing::DeliveryJob, at: delay.from_now) { delivery.deliver }
    end
    assert_no_enqueued_jobs { delivery.deliver }
    assert delivery.delivered?
  end

  test "an empty schedule sends once and ignores a retry queued under a longer schedule" do
    stub_request(:post, @endpoint.url).to_return(status: 500)
    delivery = @endpoint.deliveries.create!(event: @event, endpoint_url: @endpoint.url)
    delivery.deliver
    with_webhooks_config(reattempt_schedule: []) do
      perform_enqueued_jobs(only: Webhooks::Outgoing::DeliveryJob)
      assert_requested :post, @endpoint.url, times: 1
      assert delivery.reload.failed?

      another = Webhooks::Outgoing::Event.create!(team: @team, subject: @subject, api_version: 1)
      perform_enqueued_jobs { @endpoint.deliveries.create!(event: another, endpoint_url: @endpoint.url).deliver_async }
      assert_requested :post, @endpoint.url, times: 2
      assert_no_enqueued_jobs only: Webhooks::Outgoing::DeliveryJob
    end
  end

  test "#deliver does not attempt delivery when endpoint is deactivated" do
    @endpoint.update!(deactivated_at: 1.hour.ago)
    delivery = Webhooks::Outgoing::Delivery.create!(endpoint: @endpoint, event: @event, endpoint_url: @endpoint.url)

    assert @endpoint.deactivated?
    assert_no_changes -> { delivery.delivery_attempts.count } do
      delivery.deliver
    end
    assert_nil delivery.reload.delivered_at
    assert_no_enqueued_jobs only: Webhooks::Outgoing::DeliveryJob
  end

  test "#deliver processes normally when endpoint is active" do
    assert @endpoint.active?

    delivery = Webhooks::Outgoing::Delivery.create!(endpoint: @endpoint, event: @event, endpoint_url: @endpoint.url)

    stub_request(:post, "https://example.com/webhook").to_return(status: 200, body: "", headers: {})

    assert_changes -> { delivery.delivery_attempts.count }, from: 0, to: 1 do
      delivery.deliver
    end

    assert_not_nil delivery.reload.delivered_at, "delivery should be marked as delivered"
    assert_no_enqueued_jobs only: Webhooks::Outgoing::DeliveryJob # do not schedule an another attempt
  end

  test "#deliver does not mark as delivered when delivery attempt fails" do
    delivery = Webhooks::Outgoing::Delivery.create!(endpoint: @endpoint, event: @event, endpoint_url: @endpoint.url)

    stub_request(:post, "https://example.com/webhook").to_return(status: 500, body: "", headers: {})

    assert_changes -> { delivery.delivery_attempts.count }, from: 0, to: 1 do
      delivery.deliver
    end

    assert_nil delivery.reload.delivered_at, "delivery should not be marked as delivered when attempt fails"
    assert_enqueued_jobs 1, only: Webhooks::Outgoing::DeliveryJob # should schedule retry
  end

  test "#deliver respects deactivated endpoint even with existing delivery attempts" do
    delivery = Webhooks::Outgoing::Delivery.create!(endpoint: @endpoint, event: @event, endpoint_url: @endpoint.url)

    delivery.delivery_attempts.create!(attempt_number: 1, response_code: 500, error_message: "Server error")

    @endpoint.update!(deactivated_at: 1.hour.ago)

    assert_no_changes -> { delivery.delivery_attempts.count } do
      delivery.deliver
    end
    assert_nil delivery.reload.delivered_at, "delivery should not be marked as delivered"
    assert_no_enqueued_jobs only: Webhooks::Outgoing::DeliveryJob
  end

  test "does not clear endpoint deactivation_limit_reached_at when delivery is not delivered" do
    @endpoint.update!(deactivation_limit_reached_at: 1.hour.ago)
    delivery = Webhooks::Outgoing::Delivery.create!(endpoint: @endpoint, event: @event, endpoint_url: @endpoint.url)

    assert_not_nil @endpoint.deactivation_limit_reached_at

    # Update delivery but don't mark as delivered
    delivery.update!(created_at: 1.minute.ago)

    assert_not_nil @endpoint.reload.deactivation_limit_reached_at
  end

  test "#failed_or_not_attempted_or_elapsed? returns true when delivery has failed" do
    delivery = Webhooks::Outgoing::Delivery.create!(endpoint: @endpoint, event: @event, endpoint_url: @endpoint.url)

    delivery.max_attempts.times do |i|
      delivery.delivery_attempts.create!(attempt_number: i + 1, response_code: 500, error_message: "Server error")
    end

    assert delivery.failed?, "Delivery should be failed"
    assert delivery.failed_or_not_attempted_or_elapsed?, "Should return true for failed delivery"
  end

  test "#failed_or_not_attempted_or_elapsed? returns true when delivery has not been attempted" do
    delivery = Webhooks::Outgoing::Delivery.create!(endpoint: @endpoint, event: @event, endpoint_url: @endpoint.url)

    assert delivery.not_attempted?, "Delivery should not be attempted"
    assert delivery.failed_or_not_attempted_or_elapsed?, "Should return true for not attempted delivery"
  end

  test "#failed_or_not_attempted_or_elapsed? returns true when attempts schedule period has elapsed" do
    delivery = Webhooks::Outgoing::Delivery.create!(endpoint: @endpoint, event: @event, endpoint_url: @endpoint.url)

    old_created_at = Webhooks::Outgoing::Delivery::ATTEMPT_SCHEDULE.values.sum.ago - 1.hour
    delivery.update!(created_at: old_created_at)

    assert delivery.attempts_schedule_period_elapsed?, "Schedule period should have elapsed"
    assert delivery.failed_or_not_attempted_or_elapsed?, "Should return true when schedule period elapsed"
  end

  test "#failed_or_not_attempted_or_elapsed? returns false when delivery is delivered" do
    delivery = Webhooks::Outgoing::Delivery.create!(endpoint: @endpoint, event: @event, endpoint_url: @endpoint.url, delivered_at: Time.current)

    delivery.delivery_attempts.create!(attempt_number: 1, response_code: 200)

    assert delivery.delivered?, "Delivery should be delivered"
    refute delivery.failed_or_not_attempted_or_elapsed?, "Should return false for delivered delivery"
  end

  test "#failed_or_not_attempted_or_elapsed? returns false when delivery is still attempting" do
    delivery = Webhooks::Outgoing::Delivery.create!(endpoint: @endpoint, event: @event, endpoint_url: @endpoint.url)

    # Create some attempts but not more than max allowed, and not delivered
    delivery.delivery_attempts.create!(attempt_number: 1, response_code: 500, error_message: "Server error")
    delivery.delivery_attempts.create!(attempt_number: 2, response_code: 500, error_message: "Server error")

    assert delivery.still_attempting?, "Delivery should still be attempting"
    refute delivery.failed_or_not_attempted_or_elapsed?, "Should return false when still attempting"
  end
end
