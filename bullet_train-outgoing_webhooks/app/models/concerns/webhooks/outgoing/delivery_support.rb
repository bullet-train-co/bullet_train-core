module Webhooks::Outgoing::DeliverySupport
  extend ActiveSupport::Concern

  included do
    belongs_to :endpoint, class_name: "Webhooks::Outgoing::Endpoint"
    belongs_to :event, class_name: "Webhooks::Outgoing::Event"

    # The endpoint's owner, such as `delivery.team` or `delivery.user`.
    has_one BulletTrain::OutgoingWebhooks.parent_association, through: :endpoint
    has_many :delivery_attempts, class_name: "Webhooks::Outgoing::DeliveryAttempt", dependent: :destroy, foreign_key: :delivery_id, inverse_of: :delivery

    # Selects each delivery's attempt count with it, so a list of deliveries can show their status without
    # loading attempt rows, which hold response bodies.
    scope :with_attempt_count, -> {
      attempts = Webhooks::Outgoing::DeliveryAttempt.quoted_table_name
      of_delivery = "FROM #{attempts} WHERE #{attempts}.delivery_id = #{quoted_table_name}.id"
      counts = ["(SELECT COUNT(*) #{of_delivery}) AS preloaded_attempt_count"]
      if Webhooks::Outgoing::DeliveryAttempt.manual_tracked?
        counts << "(SELECT COUNT(*) #{of_delivery} AND NOT #{attempts}.manual) AS preloaded_automatic_attempt_count"
      end
      select("#{quoted_table_name}.*", *counts)
    }

    # Legacy duplicates (more than one delivery for the same endpoint and event) are kept for history
    # and point at the delivery that survived `rake bullet_train:outgoing_webhooks:deduplicate_deliveries`.
    belongs_to :duplicate_of, class_name: "Webhooks::Outgoing::Delivery", optional: true

    # The column check keeps deliveries working between upgrading the gem and running its migrations.
    scope :canonical, -> { column_names.include?("duplicate_of_id") ? where(duplicate_of_id: nil) : all }
  end

  ATTEMPT_SCHEDULE = {
    1 => 15.seconds,
    2 => 1.minute,
    3 => 5.minutes,
    4 => 15.minutes,
    5 => 1.hour,
    6 => 24.hours,
  }

  # An attempt that still has no result this long after it was claimed is treated as abandoned, e.g. because its
  # worker stopped during the request, and a retry of its job sends it again. It must be longer than an attempt takes.
  ABANDONED_ATTEMPT_AFTER = 10.minutes

  def label_string
    event.short_uuid
  end

  def next_reattempt_delay
    ATTEMPT_SCHEDULE[automatic_attempt_count]
  end

  def deliver_async
    if still_attempting?
      # The job carries the automatic attempt count it was scheduled for, so it does nothing if that attempt has
      # been made by the time it runs. Manual redeliveries in between don't change that count.
      Webhooks::Outgoing::DeliveryJob.perform_later_for(self, wait: next_reattempt_delay)
    else
      # All delivery attempts have now failed, should we deactivate the endpoint?
      endpoint.handle_exhausted_delivery_attempts
    end
  end

  # This method is used to create an attempt and deliver a webhook.
  # If the endpoint is disabled, the attempt will not be created and the webhook will not be delivered.
  # You can bypass this condition by passing `force: true`
  #
  # The attempt is claimed under a short row lock and committed before the request is sent, so no transaction or lock
  # is held during the request, and a failure after the request leaves the attempt recorded. `expected_attempt_count`
  # is the attempt count the caller saw (see `DeliveryJob`): the automatic attempts, or every attempt when `manual`.
  # Returns `:in_progress` when that attempt, or a redelivery, is in flight.
  def deliver(force: false, expected_attempt_count: nil, manual: false)
    claimed, continue_schedule = with_lock { claim_attempt(force: force, expected_attempt_count: expected_attempt_count, manual: manual) }
    return claimed if claimed.nil? || claimed == :in_progress

    requested = false
    reattempt_scheduled = false
    begin
      # TODO If we ever do away with the `async: true` default for webhook generation, then I believe this needs to
      # change otherwise we'd be attempting the first delivery of webhooks inline.
      delivered = claimed.attempt do |attempt|
        requested = true
        # This runs before a result is saved. If scheduling the reattempt fails, the attempt keeps no result, so a
        # retry of this job sends it again instead of the schedule ending here.
        if continue_schedule && !attempt.successful? && still_attempting?
          deliver_async
          reattempt_scheduled = true
        end
      end
    rescue => error
      raise if requested
      # Nothing was sent (e.g. the URL doesn't parse). Record that, so the attempt doesn't stay without a result.
      claimed.update!(response_code: 0, error_message: "#{error.class}: #{error.message}")
      delivered = false
    end

    if delivered
      mark_as_delivered!
    elsif continue_schedule && !reattempt_scheduled
      # The last automatic attempt failed, or this one failed before it was sent.
      deliver_async
    end
  end

  # Whether a person can ask for this delivery to be sent again right now, either after it failed for good or while
  # it waits for a scheduled reattempt.
  def redeliverable?
    return false if delivered?
    return false if duplicate?
    endpoint.active?
  end

  # Queues an immediate delivery attempt to the endpoint's current URL and returns :queued, or a symbol saying why it
  # didn't. `expected_attempt_count` is the attempt count the person saw, so a double-click or a retry from a stale
  # page can't send twice: only one redelivery for a given attempt count sends. The attempt is recorded as manual, so
  # it doesn't use up an automatic attempt, and a reattempt that is already scheduled still runs if it fails.
  def redeliver(expected_attempt_count:)
    return :delivered if delivered?
    return :duplicate if duplicate?
    return :endpoint_deactivated if endpoint.deactivated?
    return :in_progress if delivery_attempts.order(:id).last&.in_flight?
    return :changed if attempt_count != expected_attempt_count

    # The endpoint's URL may have changed since the event fired, e.g. to fix the receiver. Attempts don't store a URL,
    # so the delivery's whole history then shows under the current one. Setting `updated_at` also marks the delivery
    # as recently active, e.g. for retention.
    update_columns(endpoint_url: endpoint.url, updated_at: Time.current)
    Webhooks::Outgoing::DeliveryJob.perform_later_for(self, expected_attempt_count: expected_attempt_count, manual: true)
    :queued
  end

  def attempt_count
    has_attribute?(:preloaded_attempt_count) ? self[:preloaded_attempt_count] : attempt_counts.first
  end

  # The attempts that use up ATTEMPT_SCHEDULE: every attempt except manual redeliveries.
  def automatic_attempt_count
    return self[:preloaded_automatic_attempt_count] if has_attribute?(:preloaded_automatic_attempt_count)
    return attempt_count unless Webhooks::Outgoing::DeliveryAttempt.manual_tracked?
    attempt_counts.last
  end

  def delivered?
    delivered_at.present?
  end

  def duplicate?
    has_attribute?(:duplicate_of_id) && duplicate_of_id.present?
  end

  def still_attempting?
    return false if delivered?
    automatic_attempt_count < max_attempts
  end

  def failed?
    !delivered? && !still_attempting?
  end

  def not_attempted?
    attempt_count.zero?
  end

  def attempts_schedule_period_elapsed?
    max_attempts_period = ATTEMPT_SCHEDULE.values.sum
    created_at < max_attempts_period.ago
  end

  # This method is used to display delivery statuses in the UI.
  # For deactivated endpoints, we don't make any delivery attempts, however, the delivery itself is still created,
  # so we show it as "failed" in the UI.
  # We also show deliveries as failed when the maximum attempt period has elapsed.
  def failed_or_not_attempted_or_elapsed?
    failed? || not_attempted? || attempts_schedule_period_elapsed?
  end

  def name
    event.short_uuid
  end

  # The first attempt, then one retry after each delay in ATTEMPT_SCHEDULE. Manual redeliveries come on top.
  def max_attempts
    ATTEMPT_SCHEDULE.size + 1
  end

  def mark_as_delivered!
    ActiveRecord::Base.transaction do
      touch(:delivered_at)
      endpoint.reset_failed_deliveries_tracking!
    end
  end

  private

  # Runs under the delivery's row lock. Returns the attempt to send and whether the schedule continues if it fails,
  # `:in_progress`, or nil when there's nothing to send.
  def claim_attempt(force:, expected_attempt_count:, manual:)
    return if duplicate?
    return if delivered?
    return if endpoint.deactivated? && !force

    latest = delivery_attempts.order(:id).last
    if latest&.successful?
      # Its success was saved, but marking the delivery delivered failed.
      mark_as_delivered!
      return
    end

    # Until the `manual` column exists, a redelivery is recorded and counted like an automatic attempt.
    manual &&= Webhooks::Outgoing::DeliveryAttempt.manual_tracked?
    # A redelivery follows the attempts the person saw. A scheduled attempt follows the automatic attempts before it,
    # so redeliveries made in between don't use up the schedule. `previous` is the attempt an earlier run of the
    # same job would have claimed.
    count, previous = if manual
      [attempt_count, (latest if latest&.manual?)]
    else
      [automatic_attempt_count, delivery_attempts.automatic.order(:id).last]
    end

    if expected_attempt_count.nil?
      # Called without a count, e.g. directly: only while automatic attempts remain, and for the attempt that is due.
      return unless still_attempting?
      expected_attempt_count = previous&.still_attempting? ? count - 1 : count
    end

    attempt = if count == expected_attempt_count
      # A redelivery is being sent right now. If it succeeds, this attempt isn't needed, so check again later.
      return :in_progress if !manual && latest&.manual? && latest.in_flight?
      new_attempt!(manual: manual)
    elsif count == expected_attempt_count + 1 && previous&.still_attempting?
      # The attempt this count leads to has no result: it's in flight, or its worker stopped or failed after sending.
      return :in_progress if previous.in_flight?
      previous.tap(&:touch)
    end
    return unless attempt

    # The automatic attempts are the first one and one after each delay in ATTEMPT_SCHEDULE. If one of them fails,
    # the schedule continues, or ends and counts toward deactivation. A redelivery does neither.
    [attempt, !manual && expected_attempt_count <= ATTEMPT_SCHEDULE.size]
  end

  # Every attempt and the automatic ones, counted by one statement, so a request that reads both runs it once.
  def attempt_counts
    attempts = Webhooks::Outgoing::DeliveryAttempt
    return [delivery_attempts.count] * 2 unless attempts.manual_tracked?
    delivery_attempts.pick(Arel.sql("COUNT(*)"), Arel.sql("COUNT(CASE WHEN #{attempts.quoted_table_name}.manual THEN NULL ELSE 1 END)"))
  end

  def new_attempt!(manual: false)
    # `response_code` is validated as present, so the claim skips validation until its result is saved.
    delivery_attempts.new(manual ? {manual: true} : {}).tap { |attempt| attempt.save!(validate: false) }
  end
end
