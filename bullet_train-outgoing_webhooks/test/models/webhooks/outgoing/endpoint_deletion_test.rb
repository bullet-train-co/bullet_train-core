require "test_helper"
require "setup/create_webhooks_test_helper"

class Webhooks::Outgoing::EndpointDeletionTest < ActiveSupport::TestCase
  include CreateWebhooksTestHelpers

  setup do
    @team = Team.create!(name: "test-team")
  end

  def create_history(endpoint, deliveries:)
    deliveries.times do
      delivery = create_delivery(endpoint: endpoint, event: create_event(subject: @team))
      create_delivery_attempts(delivery, 2)
    end
  end

  def count_statements(&block)
    count = 0
    counter = ->(*, payload) { count += 1 unless payload[:name] == "SCHEMA" || payload[:sql].match?(/\A\s*(BEGIN|COMMIT|SAVEPOINT|RELEASE)/) }
    ActiveSupport::Notifications.subscribed(counter, "sql.active_record", &block)
    count
  end

  test "destroying an endpoint deletes only its own history, with the same number of statements for any amount of it" do
    small, large, kept = Array.new(3) { |i| create_endpoint(url: "https://example.com/#{i}") }
    create_history(small, deliveries: 1)
    create_history(large, deliveries: 5)
    create_history(kept, deliveries: 1)

    statements = [small, large].map { |endpoint| count_statements { endpoint.destroy! } }

    assert_equal statements.first, statements.last
    assert_equal [kept.id], Webhooks::Outgoing::Delivery.distinct.pluck(:endpoint_id)
    assert_equal kept.deliveries.ids.sort, Webhooks::Outgoing::DeliveryAttempt.distinct.pluck(:delivery_id).sort
  end

  # Which API versions are listening is cached under the team's cache key.
  test "destroying the last listening endpoint stops event generation" do
    original_cache = Rails.cache
    Rails.cache = ActiveSupport::Cache::MemoryStore.new
    event_type = Webhooks::Outgoing::EventType.all.first
    endpoint = create_endpoint(event_type_ids: [event_type.id])
    assert_equal [1], @team.reload.endpoint_api_versions_listening_for_event_type(event_type)

    endpoint.destroy!

    assert_empty @team.reload.endpoint_api_versions_listening_for_event_type(event_type)
  ensure
    Rails.cache = original_cache
  end
end
