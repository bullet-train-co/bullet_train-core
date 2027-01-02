class AddRetryScheduleEndsAtToWebhooksOutgoingDeliveries < ActiveRecord::Migration[7.0]
  def change
    add_column :webhooks_outgoing_deliveries, :retry_schedule_ends_at, :datetime
  end
end
