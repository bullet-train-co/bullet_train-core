require "test_helper"
require "setup/create_webhooks_test_helper"

# Drives delivery jobs the way the scheduler and a manual redelivery queue them.
module DeliveryJobTestHelpers
  # The first attempt and one after each delay in the schedule.
  AUTOMATIC_ATTEMPTS = Webhooks::Outgoing::Delivery::ATTEMPT_SCHEDULE.size + 1

  class QueueDown < StandardError; end

  class DatabaseDown < StandardError; end

  # The delivery job for an expected attempt count: the automatic attempts for a scheduled job, every attempt for a
  # manual redelivery.
  def delivery_job(expected_attempt_count, delivery = Webhooks::Outgoing::Delivery.find(@delivery.id), manual: false)
    Webhooks::Outgoing::DeliveryJob.new(delivery).tap do |job|
      job.expected_attempt_count = expected_attempt_count
      job.manual = manual
    end
  end

  def run_job(expected_attempt_count, delivery = Webhooks::Outgoing::Delivery.find(@delivery.id), manual: false)
    delivery_job(expected_attempt_count, delivery, manual: manual).perform_now
  end

  # The attempt count an enqueued delivery job carries.
  def expected_attempt_count_of(job)
    job["expected_attempt_count"]
  end

  def request_redelivery(expected_attempt_count)
    @delivery.reload.redeliver(expected_attempt_count: expected_attempt_count)
  end

  def delivery_jobs
    enqueued_jobs.select { |job| job["job_class"] == "Webhooks::Outgoing::DeliveryJob" }
  end

  def stored_attempts
    @delivery.delivery_attempts.order(:id).pluck(:id, :attempt_number, :response_code)
  end

  # An attempt that was claimed and has no result yet: in flight, or abandoned when its worker stopped.
  def claimed_attempt(age: nil, manual: false)
    attempt = @delivery.delivery_attempts.new(manual: manual)
    attempt.save!(validate: false)
    attempt.update_columns(created_at: age.ago, updated_at: age.ago) if age
    attempt
  end

  def with_queue_down
    adapter = Webhooks::Outgoing::DeliveryJob.queue_adapter
    adapter.define_singleton_method(:enqueue_at) { |*| raise QueueDown }
    yield
  ensure
    adapter.singleton_class.remove_method(:enqueue_at)
  end
end

class Webhooks::Outgoing::DeliveryRedeliveryTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper
  include CreateWebhooksTestHelpers
  include DeliveryJobTestHelpers

  URL = "https://example.com/webhook"
  ID_HEADER = "X-Webhook-Bullet-Train-Id"

  setup do
    @team = Team.create!(name: "test-team")
    @endpoint = create_endpoint(team: @team, url: URL)
    @event = create_event(team: @team, subject: @team)
    @delivery = create_delivery(endpoint: @endpoint, event: @event, endpoint_url: URL)
  end

  # Records failed attempts the way the scheduler would and returns the reattempt job it scheduled last.
  def fail_attempts(count)
    stub_request(:post, URL).to_return(status: 500)
    count.times { run_job(@delivery.automatic_attempt_count) }
    WebMock.reset!
    jobs = delivery_jobs
    clear_enqueued_jobs
    jobs.last
  end

  test "a failed redelivery of a delivery that waits on a scheduled reattempt sends now and leaves the schedule as it was" do
    scheduled = fail_attempts(2)
    assert_equal 2, expected_attempt_count_of(scheduled), "the scheduled job carries the automatic attempt count it was scheduled for"
    assert scheduled["scheduled_at"].present?
    history = stored_attempts

    assert_equal :queued, request_redelivery(2)
    manual = delivery_jobs.sole
    assert_nil manual["scheduled_at"], "a manual redelivery doesn't wait for the schedule"
    assert manual["manual"]
    clear_enqueued_jobs

    stub_request(:post, URL).to_return(status: 500)
    ActiveJob::Base.execute(manual)
    assert_requested :post, URL, times: 1

    # The failed redelivery is recorded as manual, schedules nothing and uses up no automatic attempt.
    assert_empty delivery_jobs
    assert_equal history + [[@delivery.delivery_attempts.maximum(:id), 3, 500]], stored_attempts
    assert @delivery.delivery_attempts.order(:id).last.manual?
    @delivery.reload
    assert_equal [3, 2], [@delivery.attempt_count, @delivery.automatic_attempt_count]
    assert_equal Webhooks::Outgoing::Delivery::ATTEMPT_SCHEDULE[2], @delivery.next_reattempt_delay

    # The reattempt that was already scheduled still runs, as the third automatic attempt, and the schedule goes on.
    ActiveJob::Base.execute(scheduled)
    assert_requested :post, URL, times: 2
    assert_equal [[3, true], [4, false]], @delivery.delivery_attempts.order(:id).last(2).map { |attempt| [attempt.attempt_number, attempt.manual?] }
    rescheduled = delivery_jobs.sole
    assert_equal 3, expected_attempt_count_of(rescheduled)
    assert_not rescheduled["manual"]
    assert_in_delta Webhooks::Outgoing::Delivery::ATTEMPT_SCHEDULE[3].from_now.to_f, Time.zone.parse(rescheduled["scheduled_at"]).to_f, 5
  end

  test "failed redeliveries don't use up automatic attempts, and the schedule ends after the last automatic one" do
    automatic = AUTOMATIC_ATTEMPTS - 1
    scheduled = fail_attempts(automatic)
    stub_request(:post, URL).to_return(status: 500)

    with_automatic_deactivation do
      2.times do
        assert_equal :queued, request_redelivery(@delivery.reload.attempt_count)
        perform_enqueued_jobs(only: Webhooks::Outgoing::DeliveryJob)
      end
      @delivery.reload
      assert @delivery.still_attempting?
      assert_equal [automatic + 2, automatic], [@delivery.attempt_count, @delivery.automatic_attempt_count]
      assert_equal 0, @endpoint.reload.consecutive_failed_deliveries, "a failed redelivery doesn't count toward deactivation"

      # The last automatic attempt, scheduled before the redeliveries.
      ActiveJob::Base.execute(scheduled)
    end

    @delivery.reload
    assert @delivery.failed?
    assert_equal [AUTOMATIC_ATTEMPTS + 2, AUTOMATIC_ATTEMPTS], [@delivery.attempt_count, @delivery.automatic_attempt_count]
    assert_equal 1, @endpoint.reload.consecutive_failed_deliveries
    assert_empty delivery_jobs
  end

  test "a scheduled reattempt that fires while a redelivery is in flight waits, and runs once the redelivery has failed" do
    scheduled = fail_attempts(2)
    redelivery = claimed_attempt(manual: true)
    stub_request(:post, URL).to_return(status: 500)

    ActiveJob::Base.execute(scheduled)
    assert_not_requested :post, URL
    check = delivery_jobs.sole
    assert_equal 2, expected_attempt_count_of(check)
    assert_operator Time.zone.parse(check["scheduled_at"]), :>=, Webhooks::Outgoing::Delivery::ABANDONED_ATTEMPT_AFTER.from_now - 1
    clear_enqueued_jobs

    redelivery.update!(response_code: 500)
    ActiveJob::Base.execute(check)
    assert_requested :post, URL, times: 1
    assert_equal [4, 3], [@delivery.reload.attempt_count, @delivery.automatic_attempt_count]
  end

  test "a redelivery goes to the endpoint's current URL, and the delivery shows that URL from then on" do
    fail_attempts(AUTOMATIC_ATTEMPTS)
    current_url = "https://fixed.example.com/webhook"
    @endpoint.update!(url: current_url)
    stub_request(:post, current_url).to_return(status: 200)

    assert_equal :queued, request_redelivery(AUTOMATIC_ATTEMPTS)
    assert_equal current_url, @delivery.reload.endpoint_url
    perform_enqueued_jobs(only: Webhooks::Outgoing::DeliveryJob)

    assert_requested :post, current_url, times: 1
    assert_not_requested :post, URL
    assert @delivery.reload.delivered?
  end

  test "until the manual column exists, a redelivery counts like an automatic attempt and the schedule continues from it" do
    scheduled = fail_attempts(2)
    stub_request(:post, URL).to_return(status: 500)

    Webhooks::Outgoing::DeliveryAttempt.stub(:manual_tracked?, false) do
      assert_equal :queued, request_redelivery(2)
      manual = delivery_jobs.sole
      clear_enqueued_jobs
      ActiveJob::Base.execute(manual)
      assert_requested :post, URL, times: 1
      assert_not @delivery.delivery_attempts.order(:id).last.manual?
      assert_equal 3, expected_attempt_count_of(delivery_jobs.sole), "the schedule continues from the redelivery"

      # The reattempt that was scheduled before the redelivery does nothing, as before the column existed.
      ActiveJob::Base.execute(scheduled)
      assert_requested :post, URL, times: 1
    end
  end

  test "a successful redelivery stops the schedule and the already-scheduled job no-ops" do
    scheduled = fail_attempts(2)

    request_redelivery(2)
    clear_enqueued_jobs
    stub_request(:post, URL).to_return(status: 200)
    run_job(2, manual: true)

    assert @delivery.reload.delivered?
    assert_empty delivery_jobs

    run_job(expected_attempt_count_of(scheduled))
    assert_requested :post, URL, times: 1
    assert_equal [1, 2, 3], @delivery.delivery_attempts.order(:id).pluck(:attempt_number)
  end

  test "redelivering an exhausted delivery keeps the event and history and records the next attempt" do
    fail_attempts(AUTOMATIC_ATTEMPTS)
    assert @delivery.reload.failed?
    history = stored_attempts
    @endpoint.update!(consecutive_failed_deliveries: 3)

    travel 2.days
    stub_request(:post, URL).to_return(status: 200)
    assert_equal :queued, request_redelivery(history.size)
    perform_enqueued_jobs(only: Webhooks::Outgoing::DeliveryJob)

    assert_requested(:post, URL, times: 1) do |request|
      timestamp = request.headers["X-Webhook-Bullet-Train-Timestamp"]
      assert_equal @event.uuid, request.headers[ID_HEADER]
      assert_equal Time.current.to_i, timestamp.to_i, "the retry is signed with a fresh timestamp"
      # Verified as a receiving Rails app would verify it, which works for either signature method.
      received = ActionDispatch::Request.new(request.headers.to_h.transform_keys { |name| "HTTP_#{name.upcase.tr("-", "_")}" }.merge("RAW_POST_DATA" => request.body))
      assert BulletTrain::OutgoingWebhooks::Signature.verify_request(received, @endpoint.webhook_secret)
      assert_equal @event.payload, JSON.parse(request.body)
    end

    @delivery.reload
    assert_equal @event, @delivery.event
    assert @delivery.delivered?
    assert_equal history, stored_attempts.first(history.size), "earlier attempts are kept unchanged"
    assert_equal [history.size + 1, 200], stored_attempts.last.last(2)
    assert_equal 0, @endpoint.reload.consecutive_failed_deliveries
  end

  test "a failed redelivery of an exhausted delivery doesn't restart the schedule or count as another exhausted delivery" do
    fail_attempts(AUTOMATIC_ATTEMPTS)
    @endpoint.update!(consecutive_failed_deliveries: 3)
    stub_request(:post, URL).to_return(status: 500)

    with_automatic_deactivation do
      request_redelivery(AUTOMATIC_ATTEMPTS)
      perform_enqueued_jobs(only: Webhooks::Outgoing::DeliveryJob)
    end

    assert_requested :post, URL, times: 1
    assert_equal AUTOMATIC_ATTEMPTS + 1, @delivery.reload.attempt_count
    assert_empty delivery_jobs
    assert_equal 3, @endpoint.reload.consecutive_failed_deliveries
  end

  test "a double-click or a stale page sends at most once" do
    fail_attempts(AUTOMATIC_ATTEMPTS)
    stub_request(:post, URL).to_return(status: 500)

    2.times { assert_equal :queued, request_redelivery(AUTOMATIC_ATTEMPTS) }
    perform_enqueued_jobs(only: Webhooks::Outgoing::DeliveryJob)
    assert_requested :post, URL, times: 1

    assert_equal :changed, request_redelivery(AUTOMATIC_ATTEMPTS)
    assert_empty delivery_jobs
  end

  test "a delivered event can be replayed once per request without losing its success or restarting automatic attempts" do
    stub_request(:post, URL).to_return({status: 200}, {status: 503}, {status: 204})
    run_job(0)
    delivered_at = @delivery.reload.delivered_at
    assert delivered_at
    assert @delivery.redeliverable?

    travel 1.hour
    2.times { assert_equal :queued, request_redelivery(1) }
    perform_enqueued_jobs(only: Webhooks::Outgoing::DeliveryJob)
    assert_equal :changed, request_redelivery(1)
    assert_equal delivered_at, @delivery.delivered_at
    assert_equal 1, @delivery.automatic_attempt_count
    assert_empty delivery_jobs
    run_job(1)
    assert_requested :post, URL, times: 2

    assert_equal :queued, request_redelivery(2)
    perform_enqueued_jobs(only: Webhooks::Outgoing::DeliveryJob)
    assert_requested(:post, URL, times: 3) { |request| request.headers[ID_HEADER] == @event.uuid && JSON.parse(request.body) == @event.payload }
    assert_equal [[200, false], [503, true], [204, true]], @delivery.delivery_attempts.order(:id).pluck(:response_code, :manual)
  end

  test "marked duplicates can't be redelivered" do
    @delivery = Webhooks::Outgoing::Delivery.create!(endpoint: @endpoint, event: @event, endpoint_url: URL, duplicate_of: @delivery)
    refute @delivery.redeliverable?
    assert_equal :duplicate, request_redelivery(0)

    assert_empty delivery_jobs
  end

  test "deactivated endpoints block redelivery until they're reactivated" do
    fail_attempts(AUTOMATIC_ATTEMPTS)
    @endpoint.deactivate!

    refute @delivery.reload.redeliverable?
    assert_equal :endpoint_deactivated, request_redelivery(AUTOMATIC_ATTEMPTS)
    assert_empty delivery_jobs

    @endpoint.reactivate!
    assert @delivery.reload.redeliverable?
    assert_equal :queued, request_redelivery(AUTOMATIC_ATTEMPTS)

    # Deactivated again before the queued job runs: nothing is sent.
    @endpoint.deactivate!
    perform_enqueued_jobs(only: Webhooks::Outgoing::DeliveryJob)
    assert_not_requested :post, URL
    assert_equal AUTOMATIC_ATTEMPTS, @delivery.reload.attempt_count
  end

  test "a queued redelivery marks the delivery as recently active, which keeps it from retention" do
    fail_attempts(AUTOMATIC_ATTEMPTS)
    travel 1.day

    assert_equal :queued, request_redelivery(AUTOMATIC_ATTEMPTS)
    assert_in_delta Time.current.to_f, @delivery.reload.updated_at.to_f, 1
  end

  test "a redelivery while an attempt is in flight reports it and queues nothing" do
    fail_attempts(2)
    claimed_attempt

    assert_equal :in_progress, request_redelivery(3)
    assert_empty delivery_jobs
  end

  test "an attempt whose worker stopped long ago doesn't block a redelivery" do
    fail_attempts(2)
    claimed_attempt(age: 1.hour)

    assert_equal :queued, request_redelivery(3)
  end

  test "force: true sends to a deactivated endpoint" do
    @endpoint.deactivate!
    stub_request(:post, URL).to_return(status: 200)

    Webhooks::Outgoing::Delivery.find(@delivery.id).deliver(force: true)

    assert_requested :post, URL, times: 1
    assert @delivery.reload.delivered?
  end

  # Upgrades and job retries

  test "the attempt count travels in the job's data, so workers that haven't upgraded run the job as before" do
    scheduled = fail_attempts(1)

    # The previous release's `perform(delivery)` takes exactly one argument.
    assert_equal [@delivery], ActiveJob::Arguments.deserialize(scheduled["arguments"])
    assert_equal 1, scheduled["expected_attempt_count"]
  end

  test "a reattempt queued before the upgrade, without a count, still runs after a failed redelivery, and only once" do
    fail_attempts(2)
    # What the previous release schedules after a second failed attempt: the delivery and no count.
    Webhooks::Outgoing::DeliveryJob.set(wait: 1.minute).perform_later(@delivery)
    legacy = delivery_jobs.sole
    clear_enqueued_jobs

    travel 30.seconds
    stub_request(:post, URL).to_return(status: 500)
    assert_equal :queued, request_redelivery(2)
    manual = delivery_jobs.sole
    clear_enqueued_jobs
    ActiveJob::Base.execute(manual)
    assert_requested :post, URL, times: 1

    # The redelivery used up no automatic attempt, so the reattempt the previous release scheduled is still due.
    travel 30.seconds
    ActiveJob::Base.execute(legacy)
    assert_requested :post, URL, times: 2
    assert_equal [4, 3], [@delivery.reload.attempt_count, @delivery.automatic_attempt_count]

    # The job backend runs it again, e.g. as a retry: the attempt it was queued for has been made.
    ActiveJob::Base.execute(legacy)
    assert_requested :post, URL, times: 2
  end

  test "a reattempt queued before the upgrade still sends when nothing happened since" do
    fail_attempts(2)
    Webhooks::Outgoing::DeliveryJob.set(wait: 1.minute).perform_later(@delivery)
    legacy = delivery_jobs.sole
    clear_enqueued_jobs

    travel 1.minute
    stub_request(:post, URL).to_return(status: 200)
    ActiveJob::Base.execute(legacy)

    assert_requested :post, URL, times: 1
    assert @delivery.reload.delivered?
  end

  test "a job without a count sends nothing for a delivered or exhausted delivery" do
    fail_attempts(AUTOMATIC_ATTEMPTS)
    stub_request(:post, URL).to_return(status: 500)

    Webhooks::Outgoing::DeliveryJob.perform_now(Webhooks::Outgoing::Delivery.find(@delivery.id))
    assert_not_requested :post, URL
    assert_equal AUTOMATIC_ATTEMPTS, @delivery.reload.attempt_count

    @delivery.update!(delivered_at: Time.current)
    Webhooks::Outgoing::DeliveryJob.perform_now(Webhooks::Outgoing::Delivery.find(@delivery.id))
    assert_not_requested :post, URL
  end

  test "a delivered delivery isn't sent again, even by a job whose count is current" do
    fail_attempts(2)
    @delivery.update!(delivered_at: Time.current) # e.g. marked as delivered by hand
    stub_request(:post, URL).to_return(status: 200)

    run_job(2)

    assert_not_requested :post, URL
  end

  test "delivering without a count sends nothing while an attempt is in flight" do
    fail_attempts(2)
    claimed_attempt
    stub_request(:post, URL).to_return(status: 500)

    assert_equal :in_progress, Webhooks::Outgoing::Delivery.find(@delivery.id).deliver
    assert_not_requested :post, URL
  end

  test "a job retried after its worker stopped mid-attempt sends that attempt again once it's abandoned" do
    fail_attempts(2)
    abandoned = claimed_attempt(age: 1.hour)
    stub_request(:post, URL).to_return(status: 500)

    run_job(2)

    assert_requested :post, URL, times: 1
    assert_equal [[1, 500], [2, 500], [3, 500]], @delivery.delivery_attempts.order(:id).pluck(:attempt_number, :response_code)
    assert_equal abandoned.id, @delivery.delivery_attempts.maximum(:id), "the abandoned attempt gets the result"
    assert_equal 3, expected_attempt_count_of(delivery_jobs.sole), "the schedule continues after it"
  end

  test "a job that takes over an abandoned attempt marks it in flight, so another run of that job sends nothing meanwhile" do
    fail_attempts(2)
    claimed_attempt(age: 1.hour)
    requests = 0
    stub_request(:post, URL).to_return do
      requests += 1
      # The job backend runs the same job again, e.g. as a retry, while this one is sending.
      run_job(2) if requests == 1
      {status: 500}
    end

    run_job(2)

    assert_equal 1, requests
  end

  test "a job whose attempt is still in flight elsewhere sends nothing and checks again once it would be abandoned" do
    fail_attempts(2)
    claimed_attempt
    stub_request(:post, URL).to_return(status: 500)

    run_job(2)

    assert_not_requested :post, URL
    check = delivery_jobs.sole
    assert_equal 2, expected_attempt_count_of(check)
    assert_operator Time.zone.parse(check["scheduled_at"]), :>=, Webhooks::Outgoing::Delivery::ABANDONED_ATTEMPT_AFTER.from_now - 1
  end

  test "when scheduling the next reattempt fails, the attempt keeps no result and the retried job sends it again once abandoned" do
    fail_attempts(2)
    stub_request(:post, URL).to_return(status: 500)

    assert_raises(QueueDown) { with_queue_down { run_job(2) } }
    assert_requested :post, URL, times: 1
    assert_equal 3, @delivery.reload.attempt_count, "the attempt that was sent is recorded"

    # The job backend retries the job right away. The attempt might still be in flight, so nothing is sent.
    run_job(2)
    assert_requested :post, URL, times: 1
    clear_enqueued_jobs

    travel 1.hour
    run_job(2)
    assert_requested :post, URL, times: 2
    assert_equal [3, 500], stored_attempts.last.last(2)
    assert_equal 3, expected_attempt_count_of(delivery_jobs.sole)
  end

  test "a failure while marking the delivery delivered keeps the attempt, so the retried job doesn't send again" do
    fail_attempts(2)
    stub_request(:post, URL).to_return(status: 200)
    delivery = Webhooks::Outgoing::Delivery.find(@delivery.id)
    delivery.define_singleton_method(:mark_as_delivered!) { raise DatabaseDown }

    assert_raises(DatabaseDown) { run_job(2, delivery) }
    assert_equal [3, 200], stored_attempts.last.last(2)

    run_job(2)
    assert_requested :post, URL, times: 1
    assert @delivery.reload.delivered?
  end

  test "an error before the request is sent is recorded as the attempt's result" do
    fail_attempts(2)
    @delivery.update_column(:endpoint_url, "http://exa mple.com/webhook")

    run_job(2)

    attempt = @delivery.delivery_attempts.order(:id).last
    assert_equal [3, 0], [attempt.attempt_number, attempt.response_code]
    assert_equal "URI is not allowed: http://exa mple.com/webhook", attempt.error_message
    assert_equal 3, expected_attempt_count_of(delivery_jobs.sole), "the schedule continues"
  end

  def with_automatic_deactivation
    config = BulletTrain::OutgoingWebhooks::Engine.config.outgoing_webhooks
    was = config[:automatic_endpoint_deactivation_enabled]
    config[:automatic_endpoint_deactivation_enabled] = true
    yield
  ensure
    config[:automatic_endpoint_deactivation_enabled] = was
  end
end

# These need real transactions and separate connections, so they don't run inside a test transaction.
class Webhooks::Outgoing::DeliveryRedeliveryConcurrencyTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper
  include CreateWebhooksTestHelpers
  include DeliveryJobTestHelpers

  self.use_transactional_tests = false

  URL = "https://example.com/webhook"

  setup do
    @team = Team.create!(name: "concurrency-team")
    @endpoint = create_endpoint(team: @team, url: URL)
    @delivery = create_delivery(endpoint: @endpoint, event: create_event(team: @team, subject: @team), endpoint_url: URL)
    create_delivery_attempts(@delivery, 2)
  end

  teardown do
    Webhooks::Outgoing::DeliveryAttempt.where(delivery_id: @delivery.id).delete_all
    Webhooks::Outgoing::Delivery.where(id: @delivery.id).delete_all
    Webhooks::Outgoing::Event.where(team_id: @team.id).delete_all
    Webhooks::Outgoing::Endpoint.where(id: @endpoint.id).delete_all
    Team.where(id: @team.id).delete_all
  end

  # Tries to lock the delivery's row from another connection, without waiting.
  def delivery_row_lock
    Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        Webhooks::Outgoing::Delivery.transaction do
          Webhooks::Outgoing::Delivery.lock("FOR UPDATE NOWAIT").find(@delivery.id)
          :acquired
        end
      rescue ActiveRecord::LockWaitTimeout
        :held
      end
    end.value
  end

  test "no transaction or row lock is held while the request is in flight" do
    seen = {}
    stub_request(:post, URL).to_return do
      seen[:transaction_open] = ActiveRecord::Base.connection.transaction_open?
      seen[:row_lock] = delivery_row_lock
      {status: 500}
    end

    run_job(2)

    assert_equal({transaction_open: false, row_lock: :acquired}, seen)
    assert_equal [3, 500], stored_attempts.last.last(2)
  end

  test "a manual redelivery and the scheduled job firing at the same moment make exactly one request" do
    requests = Queue.new
    stub_request(:post, URL).to_return do
      requests << 1
      sleep 0.3 # keep the first attempt in flight while the other job tries to start
      {status: 500}
    end

    # Both jobs were queued for attempt count 2: the scheduled reattempt and the manual redelivery. Whichever claims
    # its attempt first sends. The other one waits (the reattempt) or does nothing (the redelivery).
    start = Queue.new
    threads = [false, true].map do |manual|
      Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          delivery = Webhooks::Outgoing::Delivery.find(@delivery.id)
          start.pop
          run_job(2, delivery, manual: manual)
        end
      end
    end
    2.times { start << true }
    threads.each { |thread| assert thread.join(10), "a delivery job didn't finish" }

    assert_equal 1, requests.size
    assert_equal [1, 2, 3], @delivery.delivery_attempts.order(:id).pluck(:attempt_number)
  end

  test "a redelivery inside a caller's transaction, during an attempt, reports it and leaves the transaction usable" do
    claimed_attempt
    # A row lock on the delivery, as an attempt that is claiming it holds for a moment.
    locked = Queue.new
    release = Queue.new
    holder = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        Webhooks::Outgoing::Delivery.find(@delivery.id).with_lock do
          locked << true
          release.pop
        end
      end
    end
    locked.pop

    ActiveRecord::Base.transaction do
      # Fail instead of hanging if the redelivery waits for the lock.
      ActiveRecord::Base.connection.execute("SET LOCAL lock_timeout = '2s'")
      assert_equal :in_progress, request_redelivery(3)
      assert Team.exists?(@team.id), "the caller's transaction is still usable"
    end
  ensure
    release << true
    holder&.join
  end
end
