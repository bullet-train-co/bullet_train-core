require "test_helper"
require_relative "../../../../db/migrate/20261119000003_add_retention_indexes_to_webhooks_outgoing"

# Builds indexes CONCURRENTLY, which can't run inside a test transaction. Teardown runs the migration,
# which leaves every index in place, as the schema has them.
class Webhooks::Outgoing::RetentionIndexesMigrationTest < ActiveSupport::TestCase
  self.use_transactional_tests = false

  INDEXES = {
    "webhooks_outgoing_deliveries" => %w[
      index_webhooks_outgoing_deliveries_on_created_at
      index_webhooks_outgoing_deliveries_on_event_id
      index_webhooks_outgoing_deliveries_on_duplicate_of_id
    ],
    "webhooks_outgoing_events" => %w[index_webhooks_outgoing_events_on_created_at],
    "webhooks_outgoing_delivery_attempts" => %w[index_webhooks_outgoing_delivery_attempts_on_delivery_id]
  }

  teardown do
    Webhooks::Outgoing::Delivery.delete_all
    migrate(:up)
  end

  def connection
    ActiveRecord::Base.connection
  end

  def migrate(direction)
    statements = []
    callback = ->(*, payload) { statements << payload[:sql] }
    capture_io do
      ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
        AddRetentionIndexesToWebhooksOutgoing.new.migrate(direction)
      end
    end
    statements
  end

  def index(table, name)
    connection.indexes(table).find { |index| index.name == name }
  end

  def assert_all_valid
    INDEXES.each do |table, names|
      names.each { |name| assert index(table, name)&.valid?, "expected #{name} to exist and be valid" }
    end
  end

  test "runs again after stopping part-way, rebuilding the index that was interrupted" do
    # It stopped while building the duplicate_of_id index, so that one is invalid and the last one is missing.
    connection.remove_index :webhooks_outgoing_events, name: "index_webhooks_outgoing_events_on_created_at"
    connection.remove_index :webhooks_outgoing_deliveries, name: "index_webhooks_outgoing_deliveries_on_duplicate_of_id"
    now = Time.current
    Webhooks::Outgoing::Delivery.insert_all(2.times.map { {duplicate_of_id: 1, created_at: now, updated_at: now} })
    assert_raises(ActiveRecord::RecordNotUnique) do
      connection.add_index :webhooks_outgoing_deliveries, :duplicate_of_id, unique: true, where: "duplicate_of_id IS NOT NULL",
        name: "index_webhooks_outgoing_deliveries_on_duplicate_of_id", algorithm: :concurrently
    end
    refute index("webhooks_outgoing_deliveries", "index_webhooks_outgoing_deliveries_on_duplicate_of_id").valid?

    statements = migrate(:up)

    assert_all_valid
    rebuilt = index("webhooks_outgoing_deliveries", "index_webhooks_outgoing_deliveries_on_duplicate_of_id")
    refute rebuilt.unique
    assert_equal "(duplicate_of_id IS NOT NULL)", rebuilt.where
    builds = statements.grep(/\ACREATE (UNIQUE )?INDEX/)
    assert_equal 2, builds.size, builds.inspect
    assert builds.all? { |sql| sql.include?("INDEX CONCURRENTLY") }, builds.inspect

    assert_empty migrate(:up).grep(/\A(CREATE|DROP) /), "nothing to do on a second run"
  end

  test "rolls back without locking tables or dropping the attempts index the app may have had before" do
    statements = migrate(:down)

    refute index("webhooks_outgoing_deliveries", "index_webhooks_outgoing_deliveries_on_created_at")
    refute index("webhooks_outgoing_events", "index_webhooks_outgoing_events_on_created_at")
    assert index("webhooks_outgoing_delivery_attempts", "index_webhooks_outgoing_delivery_attempts_on_delivery_id")
    drops = statements.grep(/\ADROP INDEX/)
    assert_equal 4, drops.size, drops.inspect
    assert drops.all? { |sql| sql.include?("DROP INDEX CONCURRENTLY") }, drops.inspect
    migrate(:down)
  end
end
