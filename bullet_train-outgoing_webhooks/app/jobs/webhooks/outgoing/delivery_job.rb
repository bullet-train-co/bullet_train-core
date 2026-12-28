class Webhooks::Outgoing::DeliveryJob < ApplicationJob
  queue_as { Rails.configuration.outgoing_webhooks[:delivery_queue] }

  # Raised when the attempt this job would make is in flight on another worker, or its worker stopped too recently to
  # tell. The retry does nothing if that attempt has a result by then, and sends it again if it was abandoned.
  class AttemptInProgress < StandardError; end

  retry_on AttemptInProgress, wait: Webhooks::Outgoing::Delivery::ABANDONED_ATTEMPT_AFTER, attempts: 3

  # The delivery's attempt count when this job was queued. A scheduled job counts the automatic attempts and does
  # nothing if the one it was queued for has been made since. A manual redelivery counts every attempt and does nothing
  # if another has been recorded since. It travels in the job's data rather than as an argument, so a worker still
  # running an older version of this class ignores it and delivers as before, instead of raising `ArgumentError`.
  attr_accessor :expected_attempt_count

  # True for a manual redelivery (see `Delivery#redeliver`). Its attempt doesn't use up an automatic attempt.
  attr_accessor :manual

  # Queues the job through `set`, like `perform_later`, and raises if it wasn't enqueued, so a caller never goes on as if
  # a reattempt were scheduled.
  def self.perform_later_for(delivery, manual: false, expected_attempt_count: manual ? delivery.attempt_count : delivery.automatic_attempt_count, **options)
    configured = set(**options, expected_attempt_count: expected_attempt_count, manual: manual)
    configured.perform_later(delivery) || raise(ActiveJob::EnqueueError, "#{name} for delivery #{delivery.id} wasn't enqueued")
  end

  # Takes `expected_attempt_count` and `manual` next to the usual options, as in
  # `set(wait: 1.minute, expected_attempt_count: 2)`.
  def enqueue(options = {})
    self.expected_attempt_count = options[:expected_attempt_count] if options.key?(:expected_attempt_count)
    self.manual = options[:manual] if options.key?(:manual)
    super(options.except(:expected_attempt_count, :manual))
  end

  def serialize
    super.merge("expected_attempt_count" => expected_attempt_count, "manual" => manual ? true : false)
  end

  def deserialize(job_data)
    super
    self.expected_attempt_count = job_data["expected_attempt_count"]
    self.manual = job_data["manual"]
  end

  def perform(delivery)
    self.expected_attempt_count ||= attempt_count_when_queued(delivery)
    raise AttemptInProgress if delivery.deliver(expected_attempt_count: expected_attempt_count, manual: manual ? true : false) == :in_progress
  end

  private

  # Jobs queued by a release from before the count existed carry none. Every automatic attempt such a job follows was
  # recorded before the job was queued. Rails 7.0 stores `enqueued_at` to the second, hence the margin.
  def attempt_count_when_queued(delivery)
    return unless enqueued_at
    queued_at = enqueued_at.is_a?(String) ? Time.iso8601(enqueued_at) : enqueued_at
    delivery.delivery_attempts.automatic.where(created_at: ..(queued_at + 1.second)).count
  end
end
