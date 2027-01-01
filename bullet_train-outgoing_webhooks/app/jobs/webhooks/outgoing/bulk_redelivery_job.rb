class Webhooks::Outgoing::BulkRedeliveryJob < ApplicationJob
  queue_as { Rails.configuration.outgoing_webhooks[:delivery_queue] }
  discard_on ActiveJob::DeserializationError

  def perform(endpoint, from:, to:, include_delivered:, requested_by:, last_delivery_id:, last_attempt_id:)
    return if endpoint.deactivated?

    deliveries = endpoint.deliveries.canonical.where(id: ..last_delivery_id)
    # Account requests carry a user. Standalone Rails apps can enqueue directly without CanCan.
    if requested_by
      ability = Ability.new(requested_by)
      return unless ability.can?(:update, endpoint)
      deliveries = deliveries.accessible_by(ability)
    end

    events = Webhooks::Outgoing::Event.where(created_at: from...to)
    deliveries = deliveries.where(event_id: events.select(:id))
    deliveries = deliveries.where(delivered_at: nil) unless include_delivered

    # Skip attempts made since the request, including work from a previous run of this job. DeliveryJob checks
    # the count again under lock for attempts made after this batch was read.
    changed = Webhooks::Outgoing::DeliveryAttempt.where(id: (last_attempt_id + 1)..).where.not(delivery_id: nil)
    deliveries = deliveries.where.not(id: changed.select(:delivery_id))
    deliveries.with_attempt_count.preload(:endpoint).find_each(batch_size: 250) do |delivery|
      delivery.redeliver(expected_attempt_count: delivery.attempt_count)
    end
  end
end
