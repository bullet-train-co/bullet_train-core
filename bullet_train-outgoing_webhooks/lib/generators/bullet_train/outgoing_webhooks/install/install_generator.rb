require "rails/generators"
require "rails/generators/active_record"

module BulletTrain
  module OutgoingWebhooks
    # Writes the outgoing webhook migrations an app doesn't have yet. Run it after installing or upgrading the gem:
    #
    #   bin/rails generate bullet_train:outgoing_webhooks:install                      # in a Bullet Train app
    #   bin/rails generate bullet_train:outgoing_webhooks:install --parent-class=User  # in a Rails app without it
    #
    # A Bullet Train app built its webhook tables with the starter kit's migrations, so it gets only the gem's later
    # migrations: each one in the gem's db/migrate that isn't one of the starter kit's. A Rails app without Bullet
    # Train also gets, while it has no webhook tables yet, a copy of the starter kit's migrations that build them,
    # owned by --parent-class, and an initializer and event_types.yml. Both kinds of app then have the same tables,
    # built by migrations with the same names, and every later migration applies to both alike.
    #
    # It recognizes the app's migrations by name, which Rails derives the class name from, whatever their timestamp
    # and with or without the `.engine_name` suffix of `railties:install:migrations`. So running it again writes
    # nothing, and neither does a copy the app got another way, such as from the starter kit.
    class InstallGenerator < Rails::Generators::Base
      include ActiveRecord::Generators::Migration

      # The starter kit's migrations that build the webhook tables, in its order and with its names, where the owner
      # is the team. In an app owned by another model, %{owner} is that model, as in add_user_to_webhooks_outgoing_events.
      # templates/migrations adapts each one to the owner and the app's database.
      STARTER_MIGRATIONS = %w[
        create_webhooks_outgoing_endpoints
        create_webhooks_outgoing_events
        create_webhooks_outgoing_deliveries
        add_%{owner}_to_webhooks_outgoing_events
        create_webhooks_outgoing_delivery_attempts
        add_error_message_to_webhooks_outgoing_delivery_attempt
        add_name_to_webhooks_outgoing_endpoints
        add_delivered_at_to_webhooks_outgoing_deliveries
        add_uuid_to_webhooks_outgoing_events
        add_payload_to_webhooks_outgoing_events
        add_attempt_number_to_webhooks_outgoing_delivery_attempts
        add_being_destroyed_to_%{owner}
        change_body_to_data_on_webhooks_outgoing_events
        add_event_type_ids_to_webhooks_outgoing_endpoints
        remove_event_type_from_webhooks_outgoing_events
        add_new_event_type_id_to_webhooks_outgoing_events
        add_api_version_to_webhooks_outgoing_endpoints
        add_api_version_to_webhooks_outgoing_events
        remove_default_from_webhooks_outgoing_endpoints
        remove_default_from_webhooks_outgoing_events
        add_deactivation_fields_to_endpoints
        add_webhook_secret_to_webhooks_outgoing_endpoints
        add_index_for_webhooks_outgoing_deliveries
        add_index_for_webhooks_outgoing_attempts
      ].freeze

      # Starter kit migrations in the gem's db/migrate that no app needs written: they created and later dropped the
      # old event type tables, moved data between them, or reference Bullet Train's Super Scaffolding example. Also
      # the gem's own migration for a column that the starter kit's add_deactivation_fields_to_endpoints adds.
      SUPERSEDED_MIGRATIONS = %w[
        create_webhooks_outgoing_endpoint_event_types
        create_webhooks_outgoing_event_types
        migrate_event_type_ids_on_webhooks_outgoing_endpoints
        migrate_event_types_on_webhooks_outgoing_events
        drop_webhooks_outgoing_endpoint_event_types
        drop_webhooks_outgoing_event_types
        add_creative_concept_to_endpoints
        add_failed_count_to_webhook_endpoints
      ].freeze

      # How Rails reads a migration's file name: its version, its name, and the optional scope of a copied migration.
      MIGRATION_FILENAME = /\A([0-9]+)_([_a-z0-9]*)\.?([_a-z0-9]*)?\.rb\z/

      source_root File.expand_path("templates", __dir__)

      desc "Writes the outgoing webhook migrations the app doesn't have yet. In a Rails app without Bullet Train, " \
        "the first run also writes the tables' migrations, an initializer and event_types.yml."

      class_option :parent_class, type: :string,
        desc: "Model that owns webhook endpoints and events in an app without Bullet Train, such as User or Account. " \
          "Default: the configured parent_class"

      def check_app
        configured = BulletTrain::OutgoingWebhooks.parent_class
        if parent_class != configured && installed?
          raise Rails::Generators::Error, "Outgoing webhooks are already installed for #{configured} " \
            "(BulletTrain::OutgoingWebhooks.parent_class). Run this generator without --parent-class to update that " \
            "install. To move them to #{parent_class}, roll back and delete the generated migrations and initializer first."
        end

        parent_model
      end

      # Only while the tables don't exist yet, so an app that squashed its migrations into schema.rb doesn't get them
      # again. Bullet Train apps have them from the starter kit.
      def create_starter_migrations
        return if bullet_train? || table_exists?(:webhooks_outgoing_endpoints)

        STARTER_MIGRATIONS.each do |pattern|
          name = format(pattern, owner: parent_association)
          next if app_migration?(name)
          migration_template "migrations/#{format(pattern, owner: "owner")}.rb.tt", File.join(db_migrate_path, "#{name}.rb")
          @first_install = true
        end
      end

      def copy_later_gem_migrations
        later_gem_migrations.each do |path|
          version, name = File.basename(path).match(MIGRATION_FILENAME).captures
          next if app_migration?(name)
          create_file File.join(db_migrate_path, "#{self.class.next_migration_number(File.join(destination_root, db_migrate_path))}_#{name}.rb"),
            "# This migration comes from bullet_train-outgoing_webhooks (originally #{version})\n#{File.read(path)}"
          @copied_migrations = true
        end
      end

      def create_initializer
        return if bullet_train?
        path = "config/initializers/outgoing_webhooks.rb"
        template "initializer.rb.tt", path unless File.exist?(File.join(destination_root, path))
      end

      def create_event_types
        return if bullet_train?
        path = "config/models/webhooks/outgoing/event_types.yml"
        template "event_types.yml.tt", path unless File.exist?(File.join(destination_root, path))
      end

      def show_next_steps
        if @first_install
          say <<~MESSAGE

            Next:
              1. Add `include Webhooks::Outgoing::OwnerSupport` to #{parent_class}.
              2. Add `include Webhooks::Outgoing::IssuingModel` to each model that issues webhooks
                 (it needs a `#{parent_association}` association), and list it in
                 config/models/webhooks/outgoing/event_types.yml.
              3. Define `outgoing_webhook_data(api_version)` on each of those models. It returns the
                 event's data, such as `as_json(only: %i[id name])`.
              4. Run bin/rails db:migrate.

            Deactivation emails go to Webhooks::Outgoing::Endpoint#notification_recipients, the owner's
            formatted_email_address, email or email_address. Override it to send them elsewhere.
          MESSAGE
        elsif @copied_migrations
          say "\nNext: run bin/rails db:migrate."
        else
          say "The app has every outgoing webhook migration."
        end
      end

      private

      def bullet_train?
        !!defined?(::BulletTrain::Engine)
      end

      def parent_class
        (options[:parent_class] || BulletTrain::OutgoingWebhooks.parent_class).camelize
      end

      # The owner model, which must be a top-level Active Record model whose table exists, so the migrations can
      # reference its table with the type of its primary key.
      def parent_model
        @parent_model ||= begin
          if parent_class.include?("::")
            raise Rails::Generators::Error, "Namespaced owners such as #{parent_class} aren't supported. Pass a top-level model."
          end
          model = parent_class.safe_constantize
          unless model.is_a?(Class) && model < ActiveRecord::Base && !model.abstract_class?
            raise Rails::Generators::Error, "#{parent_class} isn't an Active Record model in this app. Pass the model " \
              "that owns webhook endpoints and events, such as --parent-class=User."
          end
          unless table_exists?(model.table_name)
            raise Rails::Generators::Error, "The #{model.table_name} table doesn't exist yet. Run bin/rails db:migrate, " \
              "then run this generator again."
          end
          model
        end
      end

      def parent_association
        parent_class.underscore
      end

      def parent_table
        parent_model.table_name
      end

      # As in the starter kit, `foreign_key: true`, unless the owner's table isn't named after it.
      def parent_foreign_key
        (parent_table == parent_association.pluralize) ? "true" : "{to_table: :#{parent_table}}"
      end

      # The owner's primary key type. The owner's references use it, and so does `subject_id`, so models that
      # issue webhooks need the same key type as the owner.
      def parent_key_type
        type = parent_model.type_for_attribute(parent_model.primary_key).type
        (type == :integer) ? :bigint : type
      end

      def parent_key_type_option
        ", type: :#{parent_key_type}" unless parent_key_type == :bigint
      end

      # The starter kit's `t.integer :subject_id`, or the owner's key type when that isn't a number, such as `uuid`.
      def subject_key_type
        (parent_key_type == :bigint) ? :integer : parent_key_type
      end

      def adapter_name
        parent_model.connection_pool.with_connection(&:adapter_name)
      end

      def json_type
        (adapter_name == "PostgreSQL") ? :jsonb : :json
      end

      def concurrent_index_option
        ", algorithm: :concurrently" if adapter_name == "PostgreSQL"
      end

      # The starter kit migration's version, or the app's Rails version if that's older, so older Rails can run it.
      def migration_version_for(version)
        [version, ActiveRecord::Migration.current_version].min
      end

      # Written by this generator, or the tables exist anyway, as in an app that squashed its migrations.
      def installed?
        app_migration?("create_webhooks_outgoing_endpoints") || table_exists?(:webhooks_outgoing_endpoints)
      end

      def table_exists?(table)
        ActiveRecord::Base.connection_pool.with_connection { |connection| connection.table_exists?(table) }
      rescue ActiveRecord::ActiveRecordError => error
        raise Rails::Generators::Error, "Couldn't read the database (#{error.class}). Create and migrate it, then run this generator again."
      end

      # The gem's migrations that the starter kit doesn't have, in order.
      def later_gem_migrations
        known = STARTER_MIGRATIONS.map { |name| format(name, owner: "team") } + SUPERSEDED_MIGRATIONS
        Dir[Engine.root.join("db/migrate/*.rb")].sort.reject { |path| known.include?(File.basename(path)[MIGRATION_FILENAME, 2]) }
      end

      def app_migration?(name)
        app_migrations.include?(name)
      end

      # The names of the app's migrations, read from the files written so far, so a run also sees its own.
      def app_migrations
        Dir[File.join(destination_root, db_migrate_path, "*.rb")].filter_map { |path| File.basename(path)[MIGRATION_FILENAME, 2] }
      end
    end
  end
end
