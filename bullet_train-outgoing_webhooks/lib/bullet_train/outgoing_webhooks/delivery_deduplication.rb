module BulletTrain
  module OutgoingWebhooks
    # Finds and marks legacy duplicate deliveries (more than one delivery for the same endpoint and event),
    # and adds the unique index that prevents new ones. Used by the
    # `bullet_train:outgoing_webhooks:deduplicate_deliveries` and `enforce_unique_deliveries` rake tasks.
    #
    # The cleanup never deletes anything: duplicates keep their rows and attempts, and `duplicate_of_id` points
    # at the delivery that is kept.
    module DeliveryDeduplication
      TABLE = "webhooks_outgoing_deliveries"
      UNIQUE_INDEX_NAME = "index_webhooks_outgoing_deliveries_unique_endpoint_event"

      module_function

      # {[endpoint_id, event_id] => number of non-duplicate deliveries}, only for pairs with more than one.
      def duplicate_groups
        Webhooks::Outgoing::Delivery.canonical
          .where.not(endpoint_id: nil).where.not(event_id: nil)
          .group(:endpoint_id, :event_id).having("COUNT(*) > 1")
          .order(:endpoint_id, :event_id).count
      end

      # Reports each duplicate group and the delivery it would keep. With `confirm: true`, also marks the
      # others as duplicates of it. Keeps the earliest delivered delivery. If none was delivered, keeps one
      # that can still be retried, then the one with the most attempts, then the oldest.
      def deduplicate(confirm: false, io: $stdout)
        groups = duplicate_groups
        io.puts "#{confirm ? "Applying" : "Dry run"}: #{groups.size} endpoint/event pairs have more than one delivery."

        marked = 0
        groups.each_key do |endpoint_id, event_id|
          Webhooks::Outgoing::Delivery.transaction do
            deliveries = Webhooks::Outgoing::Delivery.canonical.where(endpoint_id: endpoint_id, event_id: event_id).order(:id)
            # Only the confirmed run changes rows, so only it locks them.
            deliveries = (confirm ? deliveries.lock : deliveries).to_a
            next if deliveries.size < 2

            kept, *duplicates = deliveries.sort_by do |delivery|
              [delivery.delivered? ? 0 : 1, delivery.delivered_at.to_f, delivery.still_attempting? ? 0 : 1, -delivery.attempt_count, delivery.id]
            end
            line = "endpoint=#{endpoint_id} event=#{event_id}: keep delivery #{kept.id} (#{describe(kept)}); " \
              "mark as duplicate_of #{kept.id}: #{duplicates.sort_by(&:id).map { |delivery| "#{delivery.id} (#{describe(delivery)})" }.join(", ")}"
            io.puts line

            if confirm
              Webhooks::Outgoing::Delivery.where(id: duplicates.map(&:id)).update_all(duplicate_of_id: kept.id, updated_at: Time.current)
              Rails.logger.info("[outgoing_webhooks] deduplicate_deliveries #{line}")
            end
            marked += duplicates.size
          end
        end

        io.puts(if confirm
          "Marked #{marked} deliveries as duplicates. No rows or attempts were deleted."
        else
          "Would mark #{marked} deliveries as duplicates. Nothing was changed; re-run with CONFIRM=1 to apply."
        end)
        io.puts(if unique_index_exists?
          "The unique index #{UNIQUE_INDEX_NAME} exists."
        else
          "The unique index #{UNIQUE_INDEX_NAME} is missing. Once no duplicates remain, add it with " \
            "`bin/rails bullet_train:outgoing_webhooks:enforce_unique_deliveries`."
        end)
        {groups: groups.size, duplicates: marked}
      end

      # Adds the unique index once no duplicates remain, rebuilding it if a failed build left it invalid.
      # Returns false, leaving no index, if duplicates remain or one is created while the index is built.
      def enforce_unique_index(io: $stdout)
        if unique_index_exists?
          io.puts "The unique index #{UNIQUE_INDEX_NAME} already exists."
          return true
        end

        if (groups = duplicate_groups).any?
          io.puts "Not adding #{UNIQUE_INDEX_NAME}: #{groups.size} endpoint/event pairs still have more than one delivery. " \
            "Run `bin/rails bullet_train:outgoing_webhooks:deduplicate_deliveries` first."
          return false
        end

        connection = Webhooks::Outgoing::Delivery.connection
        algorithm = (:concurrently if connection.adapter_name == "PostgreSQL" && !connection.transaction_open?)
        connection.remove_index TABLE, name: UNIQUE_INDEX_NAME, algorithm: algorithm if unique_index
        begin
          if connection.supports_partial_index?
            connection.add_index TABLE, [:endpoint_id, :event_id], unique: true, where: "duplicate_of_id IS NULL",
              name: UNIQUE_INDEX_NAME, algorithm: algorithm
          else
            connection.add_index TABLE, [:endpoint_id, :canonical_event_id], unique: true, name: UNIQUE_INDEX_NAME
          end
        rescue ActiveRecord::RecordNotUnique
          # The failed concurrent build leaves an invalid index behind, which enforces nothing.
          connection.remove_index TABLE, name: UNIQUE_INDEX_NAME, algorithm: algorithm, if_exists: true
          io.puts "Not adding #{UNIQUE_INDEX_NAME}: a delivery for the same endpoint and event was created while the unique index " \
            "was being built. Run `bin/rails bullet_train:outgoing_webhooks:deduplicate_deliveries` first."
          return false
        end
        io.puts "Added the unique index #{UNIQUE_INDEX_NAME}. Run `bin/rails db:schema:dump` in development to record it."
        true
      end

      def unique_index
        Webhooks::Outgoing::Delivery.connection.indexes(TABLE).find { |index| index.name == UNIQUE_INDEX_NAME }
      end

      # An index left by a failed or interrupted concurrent build exists but is invalid, and enforces nothing.
      # IndexDefinition#valid? needs Rails 7.1, so this asks PostgreSQL.
      def unique_index_exists?
        connection = Webhooks::Outgoing::Delivery.connection
        return connection.index_name_exists?(TABLE, UNIQUE_INDEX_NAME) unless connection.adapter_name == "PostgreSQL"
        !!connection.select_value("SELECT indisvalid FROM pg_index WHERE indexrelid = to_regclass(#{connection.quote(UNIQUE_INDEX_NAME)})")
      end

      def describe(delivery)
        attempts = delivery.delivery_attempts.count
        state = delivery.delivered? ? "delivered at #{delivery.delivered_at.iso8601}" : "not delivered"
        "#{state}, #{attempts} #{"attempt".pluralize(attempts)}"
      end
    end
  end
end
