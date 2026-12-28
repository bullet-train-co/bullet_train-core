# Deletes outgoing webhook history older than `config.outgoing_webhooks[:delivery_retention_period]` and
# `[:failed_delivery_retention_period]`. Schedule it daily; see "Delivery History Retention" in docs/webhooks/outgoing.md.
# Safe to retry and to run concurrently.
class Webhooks::Outgoing::DeliveryHistoryCleanupJob < ApplicationJob
  # Uses the outgoing webhooks queue when one is configured.
  queue_as { Rails.configuration.outgoing_webhooks.fetch(:queue, :default) }

  def perform
    BulletTrain::OutgoingWebhooks::DeliveryHistoryRetention.prune
  end
end
