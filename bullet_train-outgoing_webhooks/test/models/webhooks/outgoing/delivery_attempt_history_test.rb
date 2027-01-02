require "test_helper"
require "setup/create_webhooks_test_helper"

class Webhooks::Outgoing::DeliveryAttemptHistoryTest < ActiveSupport::TestCase
  include CreateWebhooksTestHelpers

  setup do
    @team = Team.create!(name: "test-team")
    @delivery = create_delivery
  end

  test "reloaded attempts keep their stored attempt numbers" do
    create_delivery_attempts(@delivery, 4)

    assert_equal [1, 2, 3, 4], Webhooks::Outgoing::DeliveryAttempt.where(delivery: @delivery).order(:id).map(&:attempt_number)
    assert_equal [1, 2, 3, 4], @delivery.reload.delivery_attempts.order(:id).map(&:attempt_number)
    assert_equal [1, 2, 3, 4], Webhooks::Outgoing::Delivery.includes(:delivery_attempts).find(@delivery.id).delivery_attempts.map(&:attempt_number).sort
  end

  test "a new attempt gets the next attempt number" do
    create_delivery_attempts(@delivery, 3)

    assert_equal 4, Webhooks::Outgoing::Delivery.find(@delivery.id).delivery_attempts.new.attempt_number

    preloaded = Webhooks::Outgoing::Delivery.includes(:delivery_attempts).find(@delivery.id)
    assert_equal 4, preloaded.delivery_attempts.new.attempt_number
  end

  test "reading a delivery's history runs the same number of queries for 1 and 6 attempts" do
    few = create_delivery(event: create_event(subject: @team))
    create_delivery_attempts(few, 1)
    many = create_delivery(event: create_event(subject: @team))
    create_delivery_attempts(many, 6)

    # The delivery, its attempts, and one COUNT for its status, however many attempts there are.
    assert_equal 3, history_queries(few)
    assert_equal 3, history_queries(many)
  end

  test "the endpoint page's delivery list counts attempts in SQL and reads no attempt rows" do
    endpoint = @delivery.endpoint
    create_delivery_attempts(@delivery, 2)
    exhausted = create_delivery(endpoint: endpoint, event: create_event(subject: @team))
    create_delivery_attempts(exhausted, exhausted.max_attempts)
    untried = create_delivery(endpoint: endpoint, event: create_event(subject: @team))

    statements = []
    collect = ->(*, payload) { statements << payload[:sql] unless payload[:name] == "SCHEMA" || payload[:cached] }
    listed = ActiveSupport::Notifications.subscribed(collect, "sql.active_record") do
      endpoint.deliveries.with_attempt_count.includes(:event).to_a.each do |delivery|
        delivery.event.short_uuid
        delivery.still_attempting?
        delivery.failed_or_not_attempted_or_elapsed?
      end
    end

    # One query for the deliveries with their counts and one for their events.
    assert_equal 2, statements.size
    assert_empty statements.grep(/"webhooks_outgoing_delivery_attempts"\.\*/)
    statuses = listed.index_by(&:id).values_at(@delivery.id, exhausted.id, untried.id)
      .map { |delivery| [delivery.attempt_count, delivery.still_attempting?, delivery.failed?, delivery.not_attempted?] }
    assert_equal [[2, true, false, false], [exhausted.max_attempts, false, true, false], [0, true, false, true]], statuses
  end

  test "the attempt count does not depend on which attempts were preloaded" do
    create_delivery_attempts(@delivery, 3)
    filtered = Webhooks::Outgoing::Delivery.includes(:delivery_attempts)
      .where(webhooks_outgoing_delivery_attempts: {attempt_number: 1}).find(@delivery.id)

    assert_equal 1, filtered.delivery_attempts.size
    assert_equal 3, filtered.attempt_count
    assert_equal Webhooks::Outgoing::Delivery::ATTEMPT_SCHEDULE[3], filtered.next_reattempt_delay
  end

  test "a new attempt is numbered after the highest stored number, also after an attempt was deleted" do
    create_delivery_attempts(@delivery, 3)
    @delivery.delivery_attempts.find_by!(attempt_number: 1).destroy
    stub_request(:post, @delivery.endpoint_url).to_return(status: 500)

    Webhooks::Outgoing::Delivery.find(@delivery.id).delivery_attempts.new.attempt

    assert_equal [2, 3, 4], @delivery.delivery_attempts.order(:id).pluck(:attempt_number)
  end

  private

  # Loads a delivery and reads what the delivery and attempt history pages show, with the query cache that a
  # request has.
  def history_queries(delivery)
    count = 0
    counter = ->(*, payload) { count += 1 unless payload[:name] == "SCHEMA" || payload[:cached] }
    ActiveSupport::Notifications.subscribed(counter, "sql.active_record") do
      ActiveRecord::Base.cache do
        loaded = Webhooks::Outgoing::Delivery.includes(:delivery_attempts).find(delivery.id)
        loaded.still_attempting?
        loaded.failed_or_not_attempted_or_elapsed?
        loaded.delivery_attempts.each do |attempt|
          attempt.label_string
          attempt.successful?
          attempt.failed?
        end
      end
    end
    count
  end
end

# Attempts made by separate processes or threads, each with its own database connection.
class Webhooks::Outgoing::DeliveryAttemptNumberingTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  self.use_transactional_tests = false

  setup do
    @team = Team.create!(name: "numbering-team")
    @endpoint = Webhooks::Outgoing::Endpoint.create!(url: "https://example.com/numbering", name: "numbering", team: @team)
    @event = Webhooks::Outgoing::Event.create!(team: @team, subject: @team, api_version: 1, payload: {})
    @delivery = Webhooks::Outgoing::Delivery.create!(endpoint: @endpoint, event: @event, endpoint_url: @endpoint.url)
  end

  teardown do
    Webhooks::Outgoing::DeliveryAttempt.where(delivery_id: @delivery.id).delete_all
    [@delivery, @event, @endpoint, @team].each(&:delete)
  end

  test "an attempt saved while another attempt's insert is uncommitted gets the next number" do
    stub_request(:post, @endpoint.url).to_return(status: 500)
    inserted = Queue.new
    commit = Queue.new

    first = in_thread do
      Webhooks::Outgoing::DeliveryAttempt.transaction do
        new_attempt.attempt
        inserted << true
        commit.pop(timeout: 10)
      end
    end
    assert inserted.pop(timeout: 10), "the first attempt should be inserted"
    second = in_thread { new_attempt.attempt }
    # Without a lock the second attempt finishes here, numbered from the committed rows only.
    second.join(0.5)
    commit << true
    [first, second].each { |thread| thread.join(10) or flunk("attempt thread did not finish") }

    assert_equal [1, 2], Webhooks::Outgoing::DeliveryAttempt.where(delivery_id: @delivery.id).order(:id).pluck(:attempt_number)
  end

  private

  def new_attempt
    Webhooks::Outgoing::Delivery.find(@delivery.id).delivery_attempts.new
  end

  def in_thread(&block)
    Thread.new { Webhooks::Outgoing::DeliveryAttempt.connection_pool.with_connection(&block) }
  end
end
