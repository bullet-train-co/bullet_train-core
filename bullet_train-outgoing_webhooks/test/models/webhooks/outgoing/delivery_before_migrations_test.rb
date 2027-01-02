require "test_helper"
require "setup/create_webhooks_test_helper"

# The state between upgrading the gem and running its new migrations: deliveries to existing endpoints must keep
# going out, because apps deploy the code and migrate in either order.
class Webhooks::Outgoing::DeliveryBeforeMigrationsTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper
  include CreateWebhooksTestHelpers

  URL = "https://example.com/webhook"

  NEW_COLUMNS = {
    Webhooks::Outgoing::Endpoint => %i[
      webhook_secret_last4 previous_webhook_secret previous_webhook_secret_expires_at webhook_secret_rotated_at
      webhook_secret_rotated_by_id signature_version signature_upgraded_at signature_upgraded_by_id
    ],
    Webhooks::Outgoing::Delivery => %i[duplicate_of_id retry_schedule_ends_at],
    Webhooks::Outgoing::DeliveryAttempt => %i[manual]
  }

  setup do
    @team = Team.create!(name: "test-team")
    @endpoint = create_endpoint(team: @team, url: URL)
    @event = create_event(team: @team, subject: @team)

    # DDL is transactional on PostgreSQL, so the test's rollback restores the columns and their indexes.
    NEW_COLUMNS.each do |model, columns|
      columns.each { |column| ActiveRecord::Base.connection.remove_column model.table_name, column }
    end
    reset_webhook_models
  end

  def after_teardown
    super
    reset_webhook_models
  end

  # The tables changed. Also drop the statements this connection prepared against them: PostgreSQL refuses to run them
  # once their result columns differ ("cached plan must not change result type").
  def reset_webhook_models
    ActiveRecord::Base.connection.clear_cache!
    NEW_COLUMNS.each_key(&:reset_column_information)
  end

  test "an event is delivered to an existing endpoint, retries included, with the signature it always had" do
    stub_request(:post, URL).to_return({status: 500, headers: {"Retry-After" => "120"}}, {status: 200})

    assert_enqueued_jobs 1, only: Webhooks::Outgoing::DeliveryJob do
      Webhooks::Outgoing::Event.find(@event.id).deliver
    end
    # The first attempt fails and schedules the next one, which succeeds.
    2.times { perform_enqueued_jobs(only: Webhooks::Outgoing::DeliveryJob) }

    assert_requested(:post, URL, times: 2) do |request|
      assert_match(/\A\h{64}\z/, request.headers["X-Webhook-Bullet-Train-Signature"])
    end
    delivery = Webhooks::Outgoing::Delivery.find_by!(event_id: @event.id)
    assert delivery.delivered?
    assert_equal [500, 200], delivery.delivery_attempts.order(:id).pluck(:response_code)
  end
end
