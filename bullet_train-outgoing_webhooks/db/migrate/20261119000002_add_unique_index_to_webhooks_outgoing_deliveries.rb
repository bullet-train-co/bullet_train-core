# Step 2 of the delivery deduplication upgrade. See docs/webhooks/outgoing/upgrading.md.
#
# Adds a unique index so each endpoint gets at most one (non-duplicate) delivery per event.
# If the table already has duplicate deliveries, this migration does NOT fail and does NOT delete
# anything: it reports the duplicates and skips the index. Then:
#
#   bin/rails bullet_train:outgoing_webhooks:deduplicate_deliveries            # dry run, reports only
#   CONFIRM=1 bin/rails bullet_train:outgoing_webhooks:deduplicate_deliveries  # marks duplicates
#   bin/rails bullet_train:outgoing_webhooks:enforce_unique_deliveries         # adds this index
#
# It's safe to run again: an index that a failed or interrupted build left invalid is rebuilt.
class AddUniqueIndexToWebhooksOutgoingDeliveries < ActiveRecord::Migration[7.0]
  disable_ddl_transaction!

  TABLE = :webhooks_outgoing_deliveries
  INDEX_NAME = "index_webhooks_outgoing_deliveries_unique_endpoint_event"
  NEXT_STEPS = "Review them with `bin/rails bullet_train:outgoing_webhooks:deduplicate_deliveries`, apply with CONFIRM=1, " \
    "then run `bin/rails bullet_train:outgoing_webhooks:enforce_unique_deliveries`."

  def up
    return if valid_index?(INDEX_NAME)
    # A failed or interrupted concurrent build leaves an invalid index, which enforces nothing.
    down if connection.adapter_name == "PostgreSQL"

    if (pairs = duplicate_pairs) > 0
      say "WARNING: #{pairs} endpoint/event pairs have more than one delivery, so the unique index " \
        "#{INDEX_NAME} was NOT added and no rows were changed. #{NEXT_STEPS}"
      return
    end

    if connection.supports_partial_index?
      add_index TABLE, [:endpoint_id, :event_id], unique: true, where: "duplicate_of_id IS NULL", name: INDEX_NAME,
        algorithm: (:concurrently if connection.adapter_name == "PostgreSQL")
    else
      add_index TABLE, [:endpoint_id, :canonical_event_id], unique: true, name: INDEX_NAME
    end
  rescue ActiveRecord::RecordNotUnique
    down if connection.adapter_name == "PostgreSQL"
    say "WARNING: a delivery for the same endpoint and event was created while the unique index #{INDEX_NAME} " \
      "was being built, so the index was NOT added and no rows were changed. #{NEXT_STEPS}"
  end

  def down
    remove_index TABLE, name: INDEX_NAME, algorithm: (:concurrently if connection.adapter_name == "PostgreSQL"), if_exists: true
  end

  private

  # IndexDefinition#valid? needs Rails 7.1, so this asks PostgreSQL. nil when the index doesn't exist.
  def valid_index?(name)
    return connection.index_name_exists?(TABLE, name) unless connection.adapter_name == "PostgreSQL"
    connection.select_value("SELECT indisvalid FROM pg_index WHERE indexrelid = to_regclass(#{connection.quote(name)})")
  end

  def duplicate_pairs
    select_value(<<~SQL).to_i
      SELECT COUNT(*) FROM (
        SELECT 1 FROM webhooks_outgoing_deliveries
        WHERE duplicate_of_id IS NULL AND endpoint_id IS NOT NULL AND event_id IS NOT NULL
        GROUP BY endpoint_id, event_id
        HAVING COUNT(*) > 1
      ) duplicate_pairs
    SQL
  end
end
