require "test_helper"
require "rake"

class Webhooks::Outgoing::DeliveryHistoryRetentionTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  Delivery = Webhooks::Outgoing::Delivery
  DeliveryAttempt = Webhooks::Outgoing::DeliveryAttempt
  Event = Webhooks::Outgoing::Event
  EXHAUSTED = Webhooks::Outgoing::Delivery::ATTEMPT_SCHEDULE.keys.max + 1

  setup do
    freeze_time
    @team = Team.create!(name: "retention-team")
    @endpoint = Webhooks::Outgoing::Endpoint.create!(url: "https://example.com/webhook", name: "test", team: @team)
    @config = Rails.application.config.outgoing_webhooks
    @original_config = @config.slice(:delivery_retention_period, :failed_delivery_retention_period, :retention_batch_size)
  end

  teardown do
    @config.merge!(@original_config)
  end

  def prune
    BulletTrain::OutgoingWebhooks::DeliveryHistoryRetention.prune
  end

  def preview
    BulletTrain::OutgoingWebhooks::DeliveryHistoryRetention.preview
  end

  def rake_task(name)
    Rails.application.load_tasks unless Rake::Task.task_defined?("bullet_train:outgoing_webhooks:#{name}")
    Rake::Task["bullet_train:outgoing_webhooks:#{name}"]
  end

  def create_event(age:)
    Event.create!(team: @team, subject: @team, api_version: 1).tap { |event| event.update_columns(created_at: age.ago) }
  end

  # `attempts` failed attempts, plus a successful one when `delivered`.
  def create_delivery(age:, delivered: false, attempts: 0, event: nil, endpoint: @endpoint, duplicate_of: nil)
    event ||= create_event(age: age)
    delivery = Delivery.create!(endpoint: endpoint, event: event, endpoint_url: endpoint.url, duplicate_of: duplicate_of)
    attempts.times { delivery.delivery_attempts.create!(response_code: 500, response_body: "error") }
    delivery.delivery_attempts.create!(response_code: 200, response_body: "ok") if delivered
    delivery.update_columns(created_at: age.ago, updated_at: age.ago, delivered_at: (delivered ? age.ago : nil))
    delivery
  end

  def assert_kept(*records)
    records.each { |record| assert record.class.exists?(record.id), "expected #{record.class.name} #{record.id} to be kept" }
  end

  def assert_pruned(*records)
    records.each { |record| assert_not record.class.exists?(record.id), "expected #{record.class.name} #{record.id} to be pruned" }
  end

  def assert_no_orphans
    assert_equal 0, DeliveryAttempt.where.not(delivery_id: Delivery.select(:id)).count, "attempts without a delivery"
    assert_equal 0, Delivery.where.not(event_id: Event.select(:id)).count, "deliveries without an event"
  end

  test "defaults: 7 days for delivered history, 30 days for failed history, batches of 1000" do
    assert_equal 7.days, @config[:delivery_retention_period]
    assert_equal 30.days, @config[:failed_delivery_retention_period]
    assert_equal 1000, @config[:retention_batch_size]
  end

  test "delivered deliveries are pruned only once strictly older than the delivered retention period" do
    inside = create_delivery(age: 7.days - 1.second, delivered: true, attempts: 2)
    at_cutoff = create_delivery(age: 7.days, delivered: true)
    outside = create_delivery(age: 7.days + 1.second, delivered: true, attempts: 2)

    result = prune

    assert_kept inside, at_cutoff, inside.event, at_cutoff.event
    assert_equal 3, inside.delivery_attempts.count
    assert_pruned outside, outside.event
    assert_equal 0, DeliveryAttempt.where(delivery_id: outside.id).count
    assert_equal({deliveries: 1, delivery_attempts: 3, events: 1}, result)
    assert_no_orphans
  end

  test "failed deliveries are kept for the failed retention period, not the delivered one" do
    eight_days = create_delivery(age: 8.days, attempts: EXHAUSTED)
    inside = create_delivery(age: 30.days - 1.second, attempts: EXHAUSTED)
    outside = create_delivery(age: 30.days + 1.second, attempts: EXHAUSTED)

    prune

    assert_kept eight_days, inside, eight_days.event, inside.event
    assert_equal EXHAUSTED, inside.delivery_attempts.count
    assert_pruned outside, outside.event
    assert_equal 0, DeliveryAttempt.where(delivery_id: outside.id).count
  end

  test "undelivered deliveries untouched for the failed period are pruned, whatever their attempt count" do
    never_attempted = create_delivery(age: 30.days + 1.second)
    lost_retry_chain = create_delivery(age: 30.days + 1.second, attempts: 3)
    exhausted = create_delivery(age: 30.days + 1.second, attempts: EXHAUSTED)
    recent = [create_delivery(age: 30.days - 1.second), create_delivery(age: 30.days - 1.second, attempts: 3)]
    # Every event also goes to a deactivated endpoint, which is never attempted.
    deactivated = Webhooks::Outgoing::Endpoint.create!(url: "https://example.com/off", name: "off", team: @team, deactivated_at: 1.year.ago)
    delivered = create_delivery(age: 30.days + 1.second, delivered: true)
    to_deactivated = create_delivery(age: 30.days + 1.second, event: delivered.event, endpoint: deactivated)
    recently_delivered = create_delivery(age: 8.days, delivered: true)
    recently_to_deactivated = create_delivery(age: 8.days, event: recently_delivered.event, endpoint: deactivated)

    prune

    assert_pruned never_attempted, lost_retry_chain, exhausted, never_attempted.event, lost_retry_chain.event
    assert_pruned delivered, to_deactivated, delivered.event
    assert_kept(*recent, recently_to_deactivated, recently_delivered.event)
    assert_pruned recently_delivered
    assert_no_orphans
  end

  test "a retention period that isn't a positive duration raises before anything is deleted" do
    delivered = create_delivery(age: 1.minute, delivered: true)
    failed = create_delivery(age: 1.year, attempts: EXHAUSTED)

    [7, 0, 7.0, "7.days", 0.days, -1.day].each do |period|
      @config[:delivery_retention_period] = period
      error = assert_raises(ArgumentError) { prune }
      assert_match "config.outgoing_webhooks[:delivery_retention_period] must be nil or a duration", error.message
      assert_raises(ArgumentError) { preview }
    end

    @config[:delivery_retention_period] = 7.days
    # The failed period must also outlast the retry schedule, so no scheduled retry is deleted.
    [30, -30.days, 3.days].each do |period|
      @config[:failed_delivery_retention_period] = period
      error = assert_raises(ArgumentError) { prune }
      assert_match "failed_delivery_retention_period", error.message
    end

    assert_kept delivered, failed, delivered.event, failed.event
  end

  test "failed retention must outlast the configured retry schedule" do
    with_webhooks_config(reattempt_schedule: [10.days, 20.days]) do
      assert_raises(ArgumentError) { prune }
    end
    with_webhooks_config(reattempt_schedule: [30, 1.minute], failed_delivery_retention_period: 91.seconds) do
      assert_nothing_raised { prune }
    end
  end

  test "a delivery touched recently, for example by a manual redelivery, is kept for another full period" do
    touched_failed = create_delivery(age: 31.days, attempts: EXHAUSTED)
    touched_failed.update_columns(updated_at: 30.days.ago + 1.second)
    touched_delivered = create_delivery(age: 8.days, delivered: true)
    touched_delivered.update_columns(updated_at: 7.days.ago + 1.second)
    untouched = create_delivery(age: 31.days, attempts: EXHAUSTED)

    prune

    assert_kept touched_failed, touched_delivered, touched_failed.event
    assert_pruned untouched
  end

  test "app config overrides are read when the cleanup runs" do
    @config[:delivery_retention_period] = 1.day
    @config[:failed_delivery_retention_period] = 4.days
    delivered_inside = create_delivery(age: 1.day - 1.second, delivered: true)
    delivered_outside = create_delivery(age: 1.day + 1.second, delivered: true)
    failed_inside = create_delivery(age: 4.days - 1.second, attempts: EXHAUSTED)
    failed_outside = create_delivery(age: 4.days + 1.second, attempts: EXHAUSTED)

    Webhooks::Outgoing::DeliveryHistoryCleanupJob.perform_now

    assert_kept delivered_inside, failed_inside
    assert_pruned delivered_outside, failed_outside
  end

  test "a longer delivered period keeps history the default would prune" do
    @config[:delivery_retention_period] = 14.days
    kept = create_delivery(age: 10.days, delivered: true)
    pruned = create_delivery(age: 14.days + 1.second, delivered: true)

    prune

    assert_kept kept
    assert_pruned pruned
  end

  test "nil keeps that kind of history forever" do
    @config[:delivery_retention_period] = nil
    delivered = create_delivery(age: 1.year, delivered: true)
    failed = create_delivery(age: 1.year, attempts: EXHAUSTED)

    prune

    assert_kept delivered, delivered.event
    assert_pruned failed

    @config[:failed_delivery_retention_period] = nil
    failed = create_delivery(age: 1.year, attempts: EXHAUSTED)
    empty_event = create_event(age: 1.year)

    assert_equal({deliveries: 0, delivery_attempts: 0, events: 0}, prune)
    assert_kept failed, empty_event
  end

  test "deletes in batches of the configured size" do
    @config[:retention_batch_size] = 2
    old = 5.times.map { create_delivery(age: 8.days, delivered: true) }
    recent = create_delivery(age: 1.day, delivered: true)

    delivery_deletes = 0
    callback = ->(*, payload) { delivery_deletes += 1 if payload[:sql].start_with?(%(DELETE FROM "webhooks_outgoing_deliveries")) }
    result = ActiveSupport::Notifications.subscribed(callback, "sql.active_record") { prune }

    assert_equal 3, delivery_deletes # 2 + 2 + 1
    assert_equal 5, result[:deliveries]
    assert_equal 5, result[:events]
    assert_pruned(*old)
    assert_kept recent
  end

  test "events are kept while any delivery remains, and events without deliveries age out" do
    other_endpoint = Webhooks::Outgoing::Endpoint.create!(url: "https://example.com/other", name: "other", team: @team)
    shared_event = create_event(age: 10.days)
    old_delivered = create_delivery(age: 10.days, delivered: true, event: shared_event)
    still_retrying = create_delivery(age: 10.days, attempts: 3, event: shared_event, endpoint: other_endpoint)
    old_empty_event = create_event(age: 7.days + 1.second)
    recent_empty_event = create_event(age: 7.days - 1.second)

    prune

    assert_pruned old_delivered, old_empty_event
    assert_kept shared_event, still_retrying, recent_empty_event
    assert_equal 3, still_retrying.delivery_attempts.count
    assert_no_orphans
  end

  test "marked duplicates are pruned first, and a delivery duplicates point at is kept until they are gone" do
    canonical = create_delivery(age: 31.days, delivered: true)
    duplicate = create_delivery(age: 31.days, attempts: 1, event: canonical.event, duplicate_of: canonical)

    recent_duplicate_target = create_delivery(age: 31.days, delivered: true)
    recent_duplicate = create_delivery(age: 1.day, event: recent_duplicate_target.event, duplicate_of: recent_duplicate_target)

    undelivered_target = create_delivery(age: 31.days, attempts: 2)
    duplicate_of_undelivered = create_delivery(age: 1.day, event: undelivered_target.event, duplicate_of: undelivered_target)

    retrying = create_delivery(age: 8.days, attempts: 2)
    duplicate_of_retrying = create_delivery(age: 31.days, event: retrying.event, duplicate_of: retrying)

    prune

    assert_pruned duplicate, canonical, canonical.event, duplicate_of_retrying
    assert_kept recent_duplicate_target, recent_duplicate, undelivered_target, duplicate_of_undelivered, retrying, retrying.event
    assert_equal 0, Delivery.where.not(duplicate_of_id: nil).where.not(duplicate_of_id: Delivery.select(:id)).count
    assert_no_orphans
  end

  test "marked duplicates are kept for the failed period, counted from when they were marked" do
    target = create_delivery(age: 1.year, delivered: true)
    marked_8_days_ago = create_delivery(age: 1.year, event: target.event, duplicate_of: target)
    marked_8_days_ago.update_columns(updated_at: 8.days.ago)
    other_target = create_delivery(age: 1.year, delivered: true)
    marked_31_days_ago = create_delivery(age: 1.year, event: other_target.event, duplicate_of: other_target)
    marked_31_days_ago.update_columns(updated_at: 31.days.ago)

    prune

    assert_kept marked_8_days_ago, target
    assert_pruned marked_31_days_ago, other_target, other_target.event
  end

  test "running it again deletes nothing more" do
    create_delivery(age: 8.days, delivered: true, attempts: 1)
    create_delivery(age: 31.days, attempts: EXHAUSTED)
    kept = [create_delivery(age: 1.day, delivered: true), create_delivery(age: 1.day, attempts: 1)]

    first = prune
    snapshot = [Delivery.ids.sort, DeliveryAttempt.ids.sort, Event.ids.sort]

    assert_equal({deliveries: 2, delivery_attempts: 2 + EXHAUSTED, events: 2}, first)
    assert_equal({deliveries: 0, delivery_attempts: 0, events: 0}, prune)
    assert_equal snapshot, [Delivery.ids.sort, DeliveryAttempt.ids.sort, Event.ids.sort]
    assert_kept(*kept)
  end

  test "preview counts without deleting" do
    pruned = create_delivery(age: 8.days, delivered: true, attempts: 1)
    create_event(age: 8.days)

    assert_equal({deliveries: 1, delivery_attempts: 2, events: 2}, preview)
    assert_kept pruned
  end

  test "preview counts exactly what the next run deletes" do
    other_endpoint = Webhooks::Outgoing::Endpoint.create!(url: "https://example.com/other", name: "other", team: @team)
    3.times { create_delivery(age: 8.days, delivered: true, attempts: 1) }
    with_old_duplicate = create_delivery(age: 31.days, delivered: true)
    create_delivery(age: 31.days, attempts: 2, event: with_old_duplicate.event, duplicate_of: with_old_duplicate)
    with_recent_duplicate = create_delivery(age: 31.days, delivered: true)
    create_delivery(age: 1.day, event: with_recent_duplicate.event, duplicate_of: with_recent_duplicate)
    partly_pruned = create_delivery(age: 10.days, delivered: true, attempts: 2)
    create_delivery(age: 10.days, attempts: 3, event: partly_pruned.event, endpoint: other_endpoint)
    create_delivery(age: 31.days, attempts: 4)
    create_event(age: 8.days)
    create_delivery(age: 1.day, delivered: true)
    before = [Delivery.count, DeliveryAttempt.count, Event.count]

    expected = preview

    assert_equal before, [Delivery.count, DeliveryAttempt.count, Event.count]
    assert_equal expected, prune
    assert_equal({deliveries: 7, delivery_attempts: 16, events: 6}, expected)
  end

  test "prune_delivery_history is a dry run unless CONFIRM=1, like deduplicate_deliveries" do
    task = rake_task(:prune_delivery_history)
    old = create_delivery(age: 8.days, delivered: true)

    out, _ = capture_io { task.execute }
    assert_match "Dry run: would delete {deliveries: 1, delivery_attempts: 1, events: 1}", out
    assert_match "re-run with CONFIRM=1", out
    assert_kept old

    ENV["CONFIRM"] = "1"
    out, _ = capture_io { task.execute }
    assert_match "Deleted: {deliveries: 1, delivery_attempts: 1, events: 1}", out
    assert_pruned old
  ensure
    ENV.delete("CONFIRM")
  end

  test "the cleanup job uses the configured outgoing webhooks queue" do
    original_queue = @config[:queue]
    @config[:queue] = :webhooks
    assert_equal "webhooks", Webhooks::Outgoing::DeliveryHistoryCleanupJob.new.queue_name
  ensure
    original_queue.nil? ? @config.delete(:queue) : @config[:queue] = original_queue
  end
end
