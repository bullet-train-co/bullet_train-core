require "test_helper"
require "minitest/mock"
require "rake"
require_relative "../../../setup/create_webhooks_test_helper"
require_relative "../../../../db/migrate/20261119000002_add_unique_index_to_webhooks_outgoing_deliveries"

# These tests use real threads, real row locks, and real DDL, so they can't run inside a test transaction.
class Webhooks::Outgoing::DeliveryDeduplicationTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper
  include CreateWebhooksTestHelpers

  self.use_transactional_tests = false

  Dedup = BulletTrain::OutgoingWebhooks::DeliveryDeduplication
  TABLES = %w[webhooks_outgoing_delivery_attempts webhooks_outgoing_deliveries webhooks_outgoing_events webhooks_outgoing_endpoints scaffolding_absolutely_abstract_creative_concepts memberships users teams]

  setup do
    @team = Team.create!(name: "dedup-team")
    @endpoints = 3.times.map { |i| create_endpoint(url: "https://example.com/hook-#{i}", name: "hook-#{i}") }
    @event = create_event
  end

  teardown do
    TABLES.each { |table| ActiveRecord::Base.connection.execute("DELETE FROM #{table}") }
    capture_io { Dedup.enforce_unique_index }
  end

  def drop_unique_index
    ActiveRecord::Base.connection.remove_index Dedup::TABLE, name: Dedup::UNIQUE_INDEX_NAME, if_exists: true
  end

  # What a failed or interrupted `CREATE UNIQUE INDEX CONCURRENTLY` leaves behind: an index that exists but
  # is invalid, so it enforces nothing. Duplicates make the build fail; they're removed again afterwards.
  def leave_invalid_unique_index
    drop_unique_index
    duplicates = 2.times.map { create_delivery(endpoint: @endpoints.first, event: @event) }
    assert_raises(ActiveRecord::RecordNotUnique) do
      ActiveRecord::Base.connection.add_index Dedup::TABLE, [:endpoint_id, :event_id], unique: true,
        where: "duplicate_of_id IS NULL", name: Dedup::UNIQUE_INDEX_NAME, algorithm: :concurrently
    end
    Webhooks::Outgoing::Delivery.where(id: duplicates.map(&:id)).delete_all
    refute Dedup.unique_index.valid?
  end

  def run_unique_index_migration(direction = :up, migration = AddUniqueIndexToWebhooksOutgoingDeliveries.new)
    out, _ = capture_io do
      ActiveRecord::Migration.verbose = true
      migration.migrate(direction)
    ensure
      ActiveRecord::Migration.verbose = false
    end
    out
  end

  def sql_statements(&block)
    statements = []
    ActiveSupport::Notifications.subscribed(->(*, payload) { statements << payload[:sql] }, "sql.active_record", &block)
    statements
  end

  def rake_task(name)
    Rails.application.load_tasks unless Rake::Task.task_defined?("bullet_train:outgoing_webhooks:#{name}")
    Rake::Task["bullet_train:outgoing_webhooks:#{name}"]
  end

  # Legacy data from before this upgrade: three deliveries for one endpoint and event.
  # The second one was delivered; the others failed. Each has attempts.
  def create_legacy_duplicates
    drop_unique_index
    endpoint = @endpoints.first
    first = create_delivery(endpoint: endpoint, event: @event)
    create_delivery_attempts(first, 2)
    delivered = create_delivery(endpoint: endpoint, event: @event, delivered_at: 1.hour.ago)
    create_delivery_attempts(delivered, 1, response_code: 200)
    third = create_delivery(endpoint: endpoint, event: @event)
    create_delivery_attempts(third, 3)
    [first, delivered, third]
  end

  def deliver_from_threads(count)
    ready = Queue.new
    go = Queue.new
    threads = count.times.map do
      Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          event = Webhooks::Outgoing::Event.find(@event.id)
          ready << true
          go.pop
          event.deliver
        end
      end
    end
    count.times { ready.pop }
    count.times { go << true }
    threads.each(&:join)
  end

  def deliveries_per_endpoint
    Webhooks::Outgoing::Delivery.where(event: @event).group(:endpoint_id).count
  end

  # The state between upgrading the gem and running 20261119000001. DDL is transactional on
  # PostgreSQL, so rolling back restores the column and the indexes that depend on it.
  def without_duplicate_of_id_column
    Webhooks::Outgoing::Delivery.transaction do
      ActiveRecord::Base.connection.remove_column Dedup::TABLE, :duplicate_of_id
      Webhooks::Outgoing::Delivery.reset_column_information
      yield
      raise ActiveRecord::Rollback
    end
  ensure
    Webhooks::Outgoing::Delivery.reset_column_information
  end

  test "a deleted webhook for a creative concept is delivered after the record is gone" do
    endpoint = create_endpoint(url: "https://example.com/concepts", name: "concepts",
      event_type_ids: ["scaffolding/absolutely_abstract/creative_concept.deleted"])
    concept = Scaffolding::AbsolutelyAbstract::CreativeConcept.create!(team: @team, name: "Gone soon")

    # What `destroy` does, minus its dependent tangible things, which the dummy app has no table for:
    # the row is gone by the time the after_commit callback generates the `deleted` event.
    concept.delete
    assert_enqueued_jobs 1, only: Webhooks::Outgoing::DeliveryJob do
      concept.generate_deleted_webhook
    end
    event = Webhooks::Outgoing::Event.find_by!(event_type_id: "scaffolding/absolutely_abstract/creative_concept.deleted")
    assert_equal [endpoint.id], event.deliveries.pluck(:endpoint_id)
  end

  test "deliveries fan out and send before the duplicate_of_id migration has run" do
    stub_request(:post, %r{\Ahttps://example.com/}).to_return(status: 200)
    queued = create_delivery(endpoint: @endpoints.first, event: create_event(subject: @event.subject))

    without_duplicate_of_id_column do
      assert_enqueued_jobs 3, only: Webhooks::Outgoing::DeliveryJob do
        @event.deliver
      end
      assert_no_enqueued_jobs { @event.deliver }

      # A retry queued before the upgrade still sends.
      Webhooks::Outgoing::DeliveryJob.perform_now(Webhooks::Outgoing::Delivery.find(queued.id))
      assert Webhooks::Outgoing::Delivery.find(queued.id).delivered?
    end
  end

  test "concurrent Event#deliver calls create one delivery and one job per endpoint" do
    assert_enqueued_jobs 3, only: Webhooks::Outgoing::DeliveryJob do
      deliver_from_threads(4)
    end
    assert_equal @endpoints.to_h { |endpoint| [endpoint.id, 1] }, deliveries_per_endpoint
  end

  test "concurrent Event#deliver calls are also deduplicated before the unique index exists" do
    drop_unique_index

    assert_enqueued_jobs 3, only: Webhooks::Outgoing::DeliveryJob do
      deliver_from_threads(4)
    end
    assert_equal @endpoints.to_h { |endpoint| [endpoint.id, 1] }, deliveries_per_endpoint
  end

  test "Event#deliver run again creates nothing for endpoints that already have a delivery" do
    existing = create_delivery(endpoint: @endpoints.first, event: @event)

    assert_enqueued_jobs 2, only: Webhooks::Outgoing::DeliveryJob do
      @event.deliver
    end
    assert_no_enqueued_jobs { @event.deliver }
    assert_equal 3, Webhooks::Outgoing::Delivery.count
    assert_equal existing, @endpoints.first.deliveries.sole
  end

  test "Event#deliver run again after a failed enqueue sends to every endpoint" do
    enqueues = 0
    set = Webhooks::Outgoing::DeliveryJob.method(:set)
    failing_set = ->(**options) do
      raise "Redis is unavailable" if (enqueues += 1) == 2
      set.call(**options)
    end

    assert_enqueued_jobs 1, only: Webhooks::Outgoing::DeliveryJob do
      Webhooks::Outgoing::DeliveryJob.stub(:set, failing_set) do
        assert_raises(RuntimeError) { @event.deliver }
      end
    end
    assert_equal 1, Webhooks::Outgoing::Delivery.where(event: @event).count

    assert_enqueued_jobs 2, only: Webhooks::Outgoing::DeliveryJob do
      @event.deliver
    end
    assert_equal @endpoints.to_h { |endpoint| [endpoint.id, 1] }, deliveries_per_endpoint
  end

  test "Event#deliver enqueues only after the deliveries are committed" do
    open_transactions = ActiveRecord::Base.connection.open_transactions
    transactions_at_enqueue = []
    set = Webhooks::Outgoing::DeliveryJob.method(:set)
    recording_set = ->(**options) do
      transactions_at_enqueue << ActiveRecord::Base.connection.open_transactions
      set.call(**options)
    end

    Webhooks::Outgoing::DeliveryJob.stub(:set, recording_set) { @event.deliver }

    assert_equal [open_transactions] * 3, transactions_at_enqueue
  end

  test "Event#deliver doesn't add another delivery next to legacy duplicates" do
    create_legacy_duplicates

    assert_enqueued_jobs 2, only: Webhooks::Outgoing::DeliveryJob do
      @event.deliver
    end
    assert_equal 3, @endpoints.first.deliveries.count
  end

  test "the unique index rejects a second delivery but allows deliveries marked as duplicates" do
    kept = create_delivery(endpoint: @endpoints.first, event: @event)

    assert_raises(ActiveRecord::RecordNotUnique) { create_delivery(endpoint: @endpoints.first, event: @event) }
    Webhooks::Outgoing::Delivery.create!(endpoint: @endpoints.first, event: @event, endpoint_url: "https://example.com", duplicate_of: kept)
    assert_equal 2, @endpoints.first.deliveries.count
  end

  test "the migration doesn't fail or delete anything when duplicates already exist" do
    create_legacy_duplicates
    attempts_before = Webhooks::Outgoing::DeliveryAttempt.order(:id).pluck(:id, :delivery_id)

    out = run_unique_index_migration

    assert_match "WARNING: 1 endpoint/event pairs have more than one delivery", out
    refute Dedup.unique_index_exists?
    assert_equal 3, Webhooks::Outgoing::Delivery.count
    assert_equal attempts_before, Webhooks::Outgoing::DeliveryAttempt.order(:id).pluck(:id, :delivery_id)

    # After cleanup the same migration adds the index, and it rolls back without locking the table.
    capture_io { Dedup.deduplicate(confirm: true) }
    run_unique_index_migration
    assert Dedup.unique_index_exists?
    rollback = sql_statements { run_unique_index_migration(:down) }
    assert rollback.any? { |sql| sql.start_with?("DROP INDEX CONCURRENTLY") && sql.include?(Dedup::UNIQUE_INDEX_NAME) }, rollback.inspect
    refute Dedup.unique_index
  end

  test "an invalid unique index left by a failed build is rebuilt, and not reported as present" do
    leave_invalid_unique_index

    refute Dedup.unique_index_exists?
    out, _ = capture_io { Dedup.deduplicate }
    assert_match "The unique index #{Dedup::UNIQUE_INDEX_NAME} is missing", out

    build = sql_statements { capture_io { assert Dedup.enforce_unique_index } }
    assert Dedup.unique_index.valid?
    assert build.any? { |sql| sql.start_with?("CREATE UNIQUE INDEX CONCURRENTLY") }, build.inspect
    create_delivery(endpoint: @endpoints.first, event: @event)
    assert_raises(ActiveRecord::RecordNotUnique) { create_delivery(endpoint: @endpoints.first, event: @event) }

    # The migration repairs it the same way.
    Webhooks::Outgoing::Delivery.delete_all
    leave_invalid_unique_index
    run_unique_index_migration
    assert Dedup.unique_index.valid?
  end

  test "a duplicate created while the index is being built leaves no index and is reported" do
    drop_unique_index
    2.times { create_delivery(endpoint: @endpoints.first, event: @event) }

    # The duplicate count ran before the duplicate existed.
    Dedup.stub(:duplicate_groups, {}) do
      out, _ = capture_io { refute Dedup.enforce_unique_index }
      assert_match "was created while the unique index", out
    end
    assert_nil Dedup.unique_index

    migration = AddUniqueIndexToWebhooksOutgoingDeliveries.new
    out = migration.stub(:duplicate_pairs, 0) { run_unique_index_migration(:up, migration) }
    assert_match "WARNING: a delivery for the same endpoint and event was created while the unique index", out
    assert_nil Dedup.unique_index
  end

  test "cleanup dry run reports what it would do and changes nothing" do
    first, delivered, third = create_legacy_duplicates

    out = nil
    statements = sql_statements do
      out, _ = capture_io do
        assert_equal({groups: 1, duplicates: 2}, Dedup.deduplicate)
      end
    end

    refute statements.any? { |sql| sql.include?("FOR UPDATE") }, "the dry run shouldn't lock rows"
    assert_match "Dry run: 1 endpoint/event pairs", out
    assert_match "keep delivery #{delivered.id} (delivered at", out
    assert_match "#{first.id} (not delivered, 2 attempts), #{third.id} (not delivered, 3 attempts)", out
    assert_match "re-run with CONFIRM=1", out
    assert_equal 0, Webhooks::Outgoing::Delivery.where.not(duplicate_of_id: nil).count
    assert_equal 1, Dedup.duplicate_groups.size
  end

  test "confirmed cleanup marks duplicates, keeps every row and attempt, and lets the index be enforced" do
    first, delivered, third = create_legacy_duplicates
    attempts_before = Webhooks::Outgoing::DeliveryAttempt.order(:id).pluck(:id, :delivery_id, :response_code)

    capture_io { refute Dedup.enforce_unique_index }
    log = StringIO.new
    logger = Rails.logger
    Rails.logger = ActiveSupport::Logger.new(log)
    out = nil
    statements = travel(1.day) do
      sql_statements { out, _ = capture_io { Dedup.deduplicate(confirm: true) } }
    ensure
      Rails.logger = logger
    end

    assert_match "Marked 2 deliveries as duplicates. No rows or attempts were deleted.", out
    assert_match "The unique index #{Dedup::UNIQUE_INDEX_NAME} is missing", out
    assert_match(/\[outgoing_webhooks\] deduplicate_deliveries endpoint=#{first.endpoint_id} event=#{@event.id}: keep delivery #{delivered.id}/, log.string)
    assert statements.any? { |sql| sql.match?(/ORDER BY .*"id" ASC FOR UPDATE/) }, "the confirmed run locks what it marks"
    assert_nil delivered.reload.duplicate_of_id
    assert_equal [delivered.id, delivered.id], [first.reload.duplicate_of_id, third.reload.duplicate_of_id]
    # Marking counts as an update, so retention keeps a marked duplicate for its full period from now.
    assert_in_delta 1.day.from_now, first.updated_at, 60
    assert_equal 3, Webhooks::Outgoing::Delivery.count
    assert_equal attempts_before, Webhooks::Outgoing::DeliveryAttempt.order(:id).pluck(:id, :delivery_id, :response_code)
    assert_equal [2, 3], [first.delivery_attempts.count, third.delivery_attempts.count]

    assert_empty Dedup.duplicate_groups
    capture_io { assert Dedup.enforce_unique_index }
    assert Dedup.unique_index_exists?
  end

  test "cleanup keeps the oldest delivery when none was delivered" do
    drop_unique_index
    oldest, newer = 2.times.map { create_delivery(endpoint: @endpoints.first, event: @event) }

    capture_io { Dedup.deduplicate(confirm: true) }

    assert_nil oldest.reload.duplicate_of_id
    assert_equal oldest.id, newer.reload.duplicate_of_id
  end

  test "cleanup keeps a delivery that is still retrying over an older one that ran out of attempts" do
    drop_unique_index
    exhausted, retrying = 2.times.map { create_delivery(endpoint: @endpoints.first, event: @event) }
    create_delivery_attempts(exhausted, Webhooks::Outgoing::Delivery::ATTEMPT_SCHEDULE.size + 1)
    create_delivery_attempts(retrying, 2)

    capture_io { Dedup.deduplicate(confirm: true) }

    assert_nil retrying.reload.duplicate_of_id
    assert_equal retrying.id, exhausted.reload.duplicate_of_id
  end

  test "enforce_unique_deliveries fails while duplicates remain" do
    create_legacy_duplicates

    error = assert_raises(SystemExit) { capture_io { rake_task(:enforce_unique_deliveries).execute } }
    refute error.success?
    assert_nil Dedup.unique_index
  end

  test "the rake task is a dry run unless CONFIRM=1" do
    task = rake_task(:deduplicate_deliveries)
    _first, delivered, _third = create_legacy_duplicates

    capture_io { task.execute }
    assert_equal 0, Webhooks::Outgoing::Delivery.where.not(duplicate_of_id: nil).count

    ENV["CONFIRM"] = "1"
    capture_io { task.execute }
    assert_equal 2, Webhooks::Outgoing::Delivery.where(duplicate_of_id: delivered.id).count
  ensure
    ENV.delete("CONFIRM")
  end

  test "a delivery marked as a duplicate never sends, even from a job that was already enqueued" do
    first, _delivered, _third = create_legacy_duplicates
    capture_io { Dedup.deduplicate(confirm: true) }

    assert_no_changes -> { first.delivery_attempts.count } do
      Webhooks::Outgoing::DeliveryJob.perform_now(first.reload)
    end
    assert_not_requested :post, "https://example.com/webhook"
  end

  test "retries keep adding attempts to the one delivery" do
    @event.deliver
    delivery = @endpoints.first.deliveries.sole
    stub_request(:post, "https://example.com/hook-0").to_return({status: 500}, {status: 500}, {status: 200})

    3.times { delivery.reload.deliver }

    assert_equal [500, 500, 200], delivery.delivery_attempts.order(:id).pluck(:response_code)
    assert delivery.reload.delivered?
    assert_equal 1, @endpoints.first.deliveries.count
  end
end
