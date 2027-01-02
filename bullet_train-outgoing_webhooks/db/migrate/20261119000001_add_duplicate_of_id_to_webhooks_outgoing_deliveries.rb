# Step 1 of the delivery deduplication upgrade. See docs/webhooks/outgoing/upgrading.md.
# Legacy duplicate deliveries are marked by pointing `duplicate_of_id` at the delivery that is kept,
# so no history is deleted.
class AddDuplicateOfIdToWebhooksOutgoingDeliveries < ActiveRecord::Migration[7.0]
  def change
    add_column :webhooks_outgoing_deliveries, :duplicate_of_id, :bigint
    # MySQL has no partial indexes. NULLs don't conflict in a unique index, so marked duplicates can coexist.
    unless connection.supports_partial_index?
      add_column :webhooks_outgoing_deliveries, :canonical_event_id, :virtual, type: :bigint,
        as: "CASE WHEN duplicate_of_id IS NULL THEN event_id END"
    end
  end
end
