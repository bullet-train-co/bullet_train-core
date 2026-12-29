# Runs the install generator in an empty app owned by ARGV[0] (or the default owner when it's blank), after the owner's
# table is migrated, as `bin/rails generate` does in a booted app. ARGV[1] "uuid" gives the owner UUID primary keys.
# It migrates a fresh database with what the generator wrote, runs it again unchanged, with another owner, after a
# squash and after a simulated gem upgrade, and prints a JSON report of the resulting schema, the migration files and
# their contents, and the generator's errors for install_generator_test.rb.
require "bundler/setup"
require "rails"
require "active_record/railtie"
require "bullet_train/outgoing_webhooks"
require "json"
require "tmpdir"

owner, key_type = ARGV[0].to_s, ARGV[1]
owner_class = owner.empty? ? "Team" : owner
owner_table = owner_class.underscore.pluralize
ROOT = Dir.mktmpdir("install-outgoing-webhooks")
at_exit { FileUtils.remove_entry(ROOT) }
migrate_dir = File.join(ROOT, "db/migrate")
host_migration = "#{(Time.now.utc - 60).strftime("%Y%m%d%H%M%S")}_create_#{owner_table}.rb"
{
  "db/migrate/#{host_migration}" => <<~RUBY,
    class Create#{owner_table.camelize} < ActiveRecord::Migration[#{ActiveRecord::Migration.current_version}]
      def change
        create_table(:#{owner_table}#{", id: :uuid" if key_type == "uuid"}) { |t| t.string :email }
      end
    end
  RUBY
  "app/models/application_record.rb" => "class ApplicationRecord < ActiveRecord::Base\n  primary_abstract_class\nend\n",
  "app/models/#{owner_table.singularize}.rb" => "class #{owner_class} < ApplicationRecord\nend\n",
  # A model without a table, which the generator refuses as an owner.
  "app/models/project.rb" => "class Project < ApplicationRecord\nend\n"
}.each do |path, body|
  FileUtils.mkdir_p(File.dirname(File.join(ROOT, path)))
  File.write(File.join(ROOT, path), body)
end

ENV["DATABASE_URL"] = "postgresql:///bullet_train-outgoing_webhooks_install_test"

class InstallApp < Rails::Application
  config.root = ROOT
  config.eager_load = false
  config.logger = Logger.new(nil)
  config.secret_key_base = "install"
end

ActiveRecord::Tasks::DatabaseTasks.create(ActiveRecord::Base.configurations.configs_for(env_name: Rails.env).first)
Rails.application.initialize!
require "generators/bullet_train/outgoing_webhooks/install/install_generator"
connection = ActiveRecord::Base.connection
connection.tables.each { |table| connection.drop_table(table, force: :cascade) }
ActiveRecord::Migration.verbose = false

migrations = -> { Dir.children(migrate_dir).sort }
migrate = -> { ActiveRecord::MigrationContext.new(migrate_dir).migrate }
# Runs the generator and returns the errors it printed.
generate = ->(*args) do
  stderr, $stderr = $stderr, StringIO.new
  BulletTrain::OutgoingWebhooks::InstallGenerator.start([*args, "--quiet"], destination_root: ROOT)
  $stderr.string
ensure
  $stderr = stderr
end
owner_args = owner.empty? ? [] : ["--parent-class=#{owner}"]

migrate.call
# Owners the generator refuses. This app has no Team model, so the default owner is one of them.
refusals = owner.empty? ? {} : {
  default_owner: generate.call,
  namespaced: generate.call("--parent-class=Accounts::Org"),
  no_table: generate.call("--parent-class=Project")
}
after_refusals = migrations.call

generate.call(*owner_args)
first_run = migrations.call
contents = first_run.to_h { |name| [name, File.read(File.join(migrate_dir, name))] }
# `bin/rails db:migrate` and later runs of `bin/rails generate` boot the app with the initializer the first run wrote.
load File.join(ROOT, "config/initializers/outgoing_webhooks.rb")
migrate.call
generate.call(*owner_args)
second_run = migrations.call
changed_owner = generate.call("--parent-class=#{(owner_class == "User") ? "Team" : "User"}")
after_changed_owner = migrations.call

# An app that squashes its migrations into schema.rb deletes the generated files and keeps the tables. The generator
# then writes none of the starter kit's migrations, but copies the gem's later ones again (see "Upgrading" in
# docs/webhooks/outgoing/standalone.md). Its files are removed before the originals go back, so the app has each migration once.
generated = first_run - [host_migration]
squashed = Dir.mktmpdir("squashed-migrations")
generated.each { |name| FileUtils.mv(File.join(migrate_dir, name), squashed) }
generate.call(*owner_args)
after_squash = migrations.call
(after_squash - [host_migration]).each { |name| FileUtils.rm(File.join(migrate_dir, name)) }
generated.each { |name| FileUtils.mv(File.join(squashed, name), migrate_dir) }
FileUtils.remove_entry(squashed)

# A gem upgrade that ships a migration for the webhook tables: running the generator again copies just that one.
gem_dir = Dir.mktmpdir("gem-migrations")
at_exit { FileUtils.remove_entry(gem_dir) }
upgrade = File.join(gem_dir, "29990101000000_add_upgrade_check_to_webhooks_outgoing_events.rb")
File.write(upgrade, <<~RUBY)
  class AddUpgradeCheckToWebhooksOutgoingEvents < ActiveRecord::Migration[7.0]
    def change
      add_column :webhooks_outgoing_events, :upgrade_check, :string
    end
  end
RUBY
BulletTrain::OutgoingWebhooks::InstallGenerator.prepend(Module.new { define_method(:later_gem_migrations) { super() + [upgrade] } })
generate.call(*owner_args)
after_upgrade = migrations.call
migrate.call

tables = connection.tables.grep(/\Awebhooks_outgoing_/).sort
report = {
  host_migration: host_migration,
  refusals: refusals,
  after_refusals: after_refusals,
  first_run: first_run,
  contents: contents,
  second_run: second_run,
  changed_owner: changed_owner,
  after_changed_owner: after_changed_owner,
  after_squash: after_squash,
  after_upgrade: after_upgrade,
  pending: ActiveRecord::MigrationContext.new(migrate_dir).needs_migration?,
  owner_being_destroyed: connection.column_exists?(owner_table, :being_destroyed, :boolean),
  columns: tables.to_h { |table| [table, connection.columns(table).to_h { |column| [column.name, [column.sql_type, column.null, column.default]] }] },
  indexes: tables.to_h { |table| [table, connection.indexes(table).map { |index| [index.columns, index.unique, index.where] }] },
  foreign_keys: tables.to_h { |table| [table, connection.foreign_keys(table).map { |key| [key.column, key.to_table] }] }
}
puts "REPORT #{report.to_json}"
