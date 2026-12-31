# The Bullet Train starter kit as of bullet-train-co/bullet_train fa92c0e: its outgoing webhook migrations, with their
# original names, timestamps and contents, and its db/schema.rb, copied into test/fixtures/files/starter_kit.
module StarterKit
  ROOT = File.expand_path("../fixtures/files/starter_kit", __dir__)

  # Its webhook migrations that a new app doesn't need: they made and later dropped the old event type tables, moved
  # their data, or reference Bullet Train's Super Scaffolding example.
  NOT_FOR_NEW_APPS = %w[
    create_webhooks_outgoing_endpoint_event_types
    create_webhooks_outgoing_event_types
    migrate_event_type_ids_on_webhooks_outgoing_endpoints
    migrate_event_types_on_webhooks_outgoing_events
    drop_webhooks_outgoing_endpoint_event_types
    drop_webhooks_outgoing_event_types
    add_creative_concept_to_endpoints
  ]

  def self.migrate_dir
    File.join(ROOT, "db/migrate")
  end

  def self.migration_files
    Dir.children(migrate_dir).sort
  end

  def self.migrations
    migration_files.map { |file| name_of(file) }
  end

  def self.name_of(file)
    File.basename(file).delete_suffix(".rb").sub(/\A\d+_/, "").sub(/\..*\z/, "")
  end

  # The gem's migrations that the starter kit doesn't have, in order: an install and an upgraded Bullet Train app both
  # get these. The gem's add_failed_count_to_webhook_endpoints isn't one, because the starter kit's
  # add_deactivation_fields_to_endpoints already adds its column.
  def self.later_gem_migrations
    gem_migrations = Dir.children(BulletTrain::OutgoingWebhooks::Engine.root.join("db/migrate")).sort.map { |file| name_of(file) }
    gem_migrations - migrations - ["add_failed_count_to_webhook_endpoints"]
  end

  # The starter kit's webhook tables and their foreign keys, as the statements in its db/schema.rb.
  def self.webhook_schema
    schema = File.read(File.join(ROOT, "db/schema.rb"))
    schema.scan(/^  create_table "webhooks_outgoing_\w+".*?^  end$/m) + schema.scan(/^  add_foreign_key "webhooks_outgoing_\w+".*$/)
  end
end
