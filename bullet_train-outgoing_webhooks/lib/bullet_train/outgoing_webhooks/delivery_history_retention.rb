module BulletTrain
  module OutgoingWebhooks
    # Deletes outgoing webhook history older than the configured retention periods. Used by
    # `Webhooks::Outgoing::DeliveryHistoryCleanupJob` and `bin/rails bullet_train:outgoing_webhooks:prune_delivery_history`.
    # See docs/webhooks/outgoing/delivery.md.
    #
    # A delivery is deleted together with its attempts (and stored response bodies) once it was created and last
    # updated before its period:
    # - delivered: `delivery_retention_period`;
    # - never delivered, whatever its attempt count (out of attempts, never attempted, or a retry chain that was
    #   lost): `failed_delivery_retention_period`, which must outlast the retry schedule;
    # - marked as a duplicate (`duplicate_of_id`, never sent): `failed_delivery_retention_period`.
    # A delivery that duplicates point at is kept until those duplicates are deleted. An event is deleted once none
    # of its deliveries remain and it's older than the shorter period.
    #
    # Rows are deleted by primary key in short transactions of `retention_batch_size` rows, without loading
    # records. Candidates are locked with `FOR UPDATE SKIP LOCKED`, so concurrent runs share the work instead of
    # waiting on each other, and running it again only deletes what has aged out since.
    module DeliveryHistoryRetention
      class << self
        def prune(now: Time.current)
          settings = validated_settings
          totals = {deliveries: 0, delivery_attempts: 0, events: 0}

          prunable_delivery_scopes(now, settings).each do |scope|
            each_locked_batch(scope, settings[:batch_size]) do |ids|
              # Re-check under the lock, and delete the attempts first, so an attempt never outlives its delivery.
              ids = scope.where(id: ids).pluck(:id)
              totals[:delivery_attempts] += Webhooks::Outgoing::DeliveryAttempt.where(delivery_id: ids).delete_all
              totals[:deliveries] += deliveries.where(id: ids).delete_all
            end
          end

          if (cutoff = event_cutoff(now, settings))
            events = prunable_events(cutoff)
            each_locked_batch(events, settings[:batch_size]) { |ids| totals[:events] += events.where(id: ids).delete_all }
          end

          Rails.logger.info("[outgoing_webhooks] pruned delivery history: #{totals.map { |key, count| "#{key}=#{count}" }.join(" ")}")
          totals
        end

        # How many rows `prune` would delete right now, without deleting or locking anything. It counts the
        # deliveries that only become prunable once their duplicates are deleted, and the events whose last
        # deliveries would be deleted, so it matches a run during which nothing else changes these rows.
        def preview(now: Time.current)
          settings = validated_settings
          prunable = prunable_delivery_scopes(now, settings, after_duplicates: true).reduce(:or) || deliveries.none
          cutoff = event_cutoff(now, settings)
          {
            deliveries: prunable.count,
            delivery_attempts: Webhooks::Outgoing::DeliveryAttempt.where(delivery_id: prunable.select(:id)).count,
            events: cutoff ? prunable_events(cutoff, remaining: prunable.invert_where).count : 0
          }
        end

        private

        def validated_settings
          config = Rails.configuration.outgoing_webhooks
          batch_size = Integer(config[:retention_batch_size])
          raise ArgumentError, "config.outgoing_webhooks[:retention_batch_size] must be positive" unless batch_size.positive?

          failed = period(config, :failed_delivery_retention_period)
          retry_schedule = Webhooks::Outgoing::Delivery.reattempt_schedule.sum(&:to_f).seconds
          if failed && failed <= retry_schedule
            raise ArgumentError, "config.outgoing_webhooks[:failed_delivery_retention_period] must be longer than the retry " \
              "schedule (#{retry_schedule.inspect}), so no scheduled retry is deleted (got #{failed.inspect})"
          end

          {batch_size: batch_size, delivered: period(config, :delivery_retention_period), failed: failed}
        end

        # A plain number would be read as seconds and delete almost all history, so only durations are accepted.
        def period(config, key)
          value = config[key]
          return if value.nil?
          return value if value.is_a?(ActiveSupport::Duration) && value.positive?

          raise ArgumentError, "config.outgoing_webhooks[:#{key}] must be nil or a duration such as 7.days (got #{value.inspect})"
        end

        # Marked duplicates come first, so the deliveries they point at become prunable in the same run. With
        # `after_duplicates`, those deliveries already count as prunable (for the preview).
        def prunable_delivery_scopes(now, settings, after_duplicates: false)
          delivered_cutoff = now - settings[:delivered] if settings[:delivered]
          failed_cutoff = now - settings[:failed] if settings[:failed]
          targets = canonical_without_duplicates(prunable_before: (failed_cutoff if after_duplicates))

          scopes = []
          # Duplicates are the record of a one-off cleanup, so they're kept as long as failed history.
          scopes << aged(deliveries.where.not(duplicate_of_id: nil), failed_cutoff) if failed_cutoff
          scopes << aged(targets.where.not(delivered_at: nil), delivered_cutoff) if delivered_cutoff
          # Out of attempts, never attempted (for example to a deactivated endpoint), or a retry chain that was lost.
          # Retry-After can extend the schedule beyond the configured retention period.
          if failed_cutoff
            failed = aged(targets.where(delivered_at: nil), failed_cutoff)
            if deliveries.column_names.include?("retry_schedule_ends_at")
              failed = failed.where("retry_schedule_ends_at IS NULL OR retry_schedule_ends_at < ?", failed_cutoff)
            end
            scopes << failed
          end
          scopes
        end

        # Created before the cutoff and not touched since: a manual redelivery touches the delivery, which keeps it
        # for another full period. `created_at` lets the index narrow the candidates.
        def aged(scope, cutoff)
          scope.where(created_at: ...cutoff, updated_at: ...cutoff)
        end

        # Events without deliveries (none were created, or all were pruned) are kept for the shorter period.
        def event_cutoff(now, settings)
          period = [settings[:delivered], settings[:failed]].compact.min
          now - period if period
        end

        def prunable_events(cutoff, remaining: deliveries.all)
          events = Webhooks::Outgoing::Event
          # `OFFSET 0` keeps this a lookup per event on the event_id index: PostgreSQL doesn't turn an EXISTS with an
          # OFFSET into a join. As a join, each batch can read every remaining delivery, which makes a first run on
          # a large table slow down with every batch.
          remaining_for_event = remaining.where("#{deliveries.quoted_table_name}.event_id = #{events.quoted_table_name}.id").offset(0)
          events.where(created_at: ...cutoff).where(remaining_for_event.arel.exists.not)
        end

        # Canonical deliveries that no marked duplicate points at. With `prunable_before`, ignores the duplicates
        # created and last updated before it, which the same run deletes first.
        def canonical_without_duplicates(prunable_before: nil)
          table = deliveries.quoted_table_name
          blocking = "duplicates.duplicate_of_id = #{table}.id"
          blocking += " AND NOT (duplicates.created_at < :cutoff AND duplicates.updated_at < :cutoff)" if prunable_before
          deliveries.where(duplicate_of_id: nil).where("NOT EXISTS (SELECT 1 FROM #{table} duplicates WHERE #{blocking})", cutoff: prunable_before)
        end

        def deliveries
          Webhooks::Outgoing::Delivery
        end

        # Locks up to `batch_size` matching rows after the last id seen, skipping rows another transaction holds,
        # and yields their ids inside the same transaction. Continuing after the last id means a batch never reads
        # again the old rows that earlier batches kept. Stops at a short batch: rows skipped because they were
        # locked belong to the run that locked them, or to the next run.
        def each_locked_batch(scope, batch_size)
          last_id = 0
          loop do
            ids = scope.klass.transaction do
              scope.where(id: (last_id + 1)..).order(:id).limit(batch_size).lock("FOR UPDATE SKIP LOCKED").pluck(:id).tap do |locked|
                yield locked if locked.any?
              end
            end
            break if ids.size < batch_size
            last_id = ids.last
          end
        end
      end
    end
  end
end
