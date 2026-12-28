require "test_helper"

# Runs on real, separate database connections, so it commits its rows and removes them in teardown.
# Assertions read with `uncached`: the test's query cache doesn't see deletes made on the other connections.
class Webhooks::Outgoing::DeliveryHistoryRetentionConcurrencyTest < ActiveSupport::TestCase
  self.use_transactional_tests = false

  setup do
    @team = Team.create!(name: "retention-concurrency-team")
    @endpoint = Webhooks::Outgoing::Endpoint.create!(url: "https://example.com/webhook", name: "test", team: @team)
    @config = Rails.application.config.outgoing_webhooks
    @original_batch_size = @config[:retention_batch_size]
  end

  teardown do
    @config[:retention_batch_size] = @original_batch_size
    delivery_ids = Webhooks::Outgoing::Delivery.where(endpoint: @endpoint).ids
    Webhooks::Outgoing::DeliveryAttempt.where(delivery_id: delivery_ids).delete_all
    Webhooks::Outgoing::Delivery.where(id: delivery_ids).delete_all
    Webhooks::Outgoing::Event.where(team: @team).delete_all
    @endpoint.delete
    @team.delete
  end

  def create_old_delivered_delivery
    event = Webhooks::Outgoing::Event.create!(team: @team, subject: @team, api_version: 1)
    event.update_columns(created_at: 8.days.ago)
    delivery = Webhooks::Outgoing::Delivery.create!(endpoint: @endpoint, event: event, endpoint_url: @endpoint.url)
    delivery.delivery_attempts.create!(response_code: 200)
    delivery.update_columns(created_at: 8.days.ago, updated_at: 8.days.ago, delivered_at: 8.days.ago)
    delivery
  end

  def prune_on_own_connection
    Thread.new do
      ActiveRecord::Base.connection_pool.with_connection { BulletTrain::OutgoingWebhooks::DeliveryHistoryRetention.prune }
    end
  end

  test "skips rows another transaction has locked instead of waiting, and prunes them on the next run" do
    ActiveRecord::Base.uncached { skips_locked_rows }
  end

  def skips_locked_rows
    locked, other = 2.times.map { create_old_delivered_delivery }
    lock_taken = Queue.new
    release = Queue.new
    holder = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        Webhooks::Outgoing::Delivery.transaction do
          Webhooks::Outgoing::Delivery.lock.find(locked.id)
          lock_taken << true
          release.pop
        end
      end
    end
    lock_taken.pop

    first = prune_on_own_connection.join(10)&.value
    release << true
    holder.join

    assert first, "pruning blocked on a locked row"
    assert_equal 1, first[:deliveries]
    assert_not Webhooks::Outgoing::Delivery.exists?(other.id)
    assert Webhooks::Outgoing::Delivery.exists?(locked.id)
    assert_equal 1, locked.delivery_attempts.count, "a skipped delivery keeps its attempts"

    assert_equal 1, prune_on_own_connection.value[:deliveries]
    assert_not Webhooks::Outgoing::Delivery.exists?(locked.id)
    assert_equal 0, Webhooks::Outgoing::DeliveryAttempt.where(delivery_id: locked.id).count
  end

  test "concurrent runs together delete each row once" do
    ActiveRecord::Base.uncached { concurrent_runs }
  end

  def concurrent_runs
    @config[:retention_batch_size] = 3
    deliveries = 20.times.map { create_old_delivered_delivery }

    results = 3.times.map { prune_on_own_connection }.map(&:value)

    assert_equal 20, results.sum { |result| result[:deliveries] }
    assert_equal 20, results.sum { |result| result[:delivery_attempts] }
    assert_equal 20, results.sum { |result| result[:events] }
    assert_equal 0, Webhooks::Outgoing::Delivery.where(id: deliveries.map(&:id)).count
    assert_equal 0, Webhooks::Outgoing::DeliveryAttempt.where(delivery_id: deliveries.map(&:id)).count
  end
end
