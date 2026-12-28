namespace :bullet_train do
  namespace :outgoing_webhooks do
    desc "Encrypt webhook secrets at rest (also re-encrypts with the newest key). Needs Rails 8.1. DRY_RUN=1 only reports counts."
    task encrypt_webhook_secrets: :environment do
      BulletTrain::OutgoingWebhooks::SecretEncryption.encrypt_all(dry_run: ENV["DRY_RUN"].present?)
    end

    desc "Rollback: write webhook secrets back as plaintext. Run before turning encrypt_webhook_secrets off or downgrading Rails below 8.1. DRY_RUN=1 only reports counts."
    task decrypt_webhook_secrets: :environment do
      BulletTrain::OutgoingWebhooks::SecretEncryption.decrypt_all(dry_run: ENV["DRY_RUN"].present?)
    end

    desc "Report duplicate outgoing webhook deliveries (dry run). Set CONFIRM=1 to mark them as duplicates. Never deletes rows."
    task deduplicate_deliveries: :environment do
      BulletTrain::OutgoingWebhooks::DeliveryDeduplication.deduplicate(confirm: ENV["CONFIRM"] == "1")
    end

    desc "Add the unique (endpoint_id, event_id) index on outgoing webhook deliveries. Fails if duplicates remain."
    task enforce_unique_deliveries: :environment do
      abort unless BulletTrain::OutgoingWebhooks::DeliveryDeduplication.enforce_unique_index
    end

    desc "Delete outgoing webhook delivery history older than the configured retention periods. Dry run unless CONFIRM=1."
    task prune_delivery_history: :environment do
      retention = BulletTrain::OutgoingWebhooks::DeliveryHistoryRetention
      if ENV["CONFIRM"] == "1"
        puts "Deleted: #{retention.prune}"
      else
        puts "Dry run: would delete #{retention.preview}. Nothing was deleted; re-run with CONFIRM=1 to delete."
      end
    end
  end
end
