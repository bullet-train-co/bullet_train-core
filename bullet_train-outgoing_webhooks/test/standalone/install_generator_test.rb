require "test_helper"
require "open3"
require "setup/starter_kit"
require "generators/bullet_train/outgoing_webhooks/install/install_generator"

# The install generator gives a Rails app that doesn't use Bullet Train the webhook tables of a Bullet Train app,
# built by copies of the starter kit's own migrations, then the gem's later migrations. This suite's dummy app has
# a Bullet Train app's tables, so its schema is what an install should end up with.
class InstallGeneratorTest < ActiveSupport::TestCase
  # Optional column for Bullet Train's Super Scaffolding test models, which standalone apps don't have.
  BULLET_TRAIN_ONLY_COLUMNS = ["scaffolding_absolutely_abstract_creative_concept_id"]
  # From the starter kit's add_index_for_webhooks_outgoing_* migrations, which the dummy app's schema predates.
  STARTER_KIT_INDEXES = {
    "webhooks_outgoing_deliveries" => [[["endpoint_id", "event_id"], false, nil]],
    "webhooks_outgoing_delivery_attempts" => [[["delivery_id"], false, nil]]
  }

  # The starter kit's migrations an install writes, in the starter kit's order, owned by `owner` instead of the team.
  def starter_migrations_for(owner)
    (StarterKit.migrations - StarterKit::NOT_FOR_NEW_APPS).map { |name| name.sub(/(?<=_)team(?=_|\z)/, owner) }
  end

  def without_versions(names)
    names.map { |name| StarterKit.name_of(name) }
  end

  def install(owner, *args)
    output, status = Open3.capture2e({"RAILS_ENV" => "test"}, RbConfig.ruby, File.expand_path("install_schema.rb", __dir__), owner.to_s, *args)
    assert status.success?, output
    JSON.parse(output[/^REPORT (.*)$/, 1])
  end

  def dummy_schema
    connection = ActiveRecord::Base.connection
    connection.tables.grep(/\Awebhooks_outgoing_/).sort.to_h do |table|
      columns = connection.columns(table).reject { |column| BULLET_TRAIN_ONLY_COLUMNS.include?(column.name) }
      indexes = connection.indexes(table).reject { |index| (index.columns & BULLET_TRAIN_ONLY_COLUMNS).any? }
      [table, {columns: columns.to_h { |column| [column.name, [column.sql_type, column.null, column.default]] }, indexes: indexes.map { |index| [index.columns, index.unique, index.where] }}]
    end
  end

  test "the default (Team) install writes the starter kit's migrations unchanged, then the gem's later ones, and gets the dummy app's tables" do
    report = install(nil)
    host, *generated = report["first_run"]

    assert_equal report["host_migration"], host
    assert_equal starter_migrations_for("team") + StarterKit.later_gem_migrations, without_versions(generated)
    assert_includes without_versions(generated), "add_webhook_secret_last4_to_webhooks_outgoing_endpoints"
    starter_files = StarterKit.migration_files.index_by { |file| StarterKit.name_of(file) }
    generated.first(starter_migrations_for("team").size).each do |file|
      original = starter_files.fetch(StarterKit.name_of(file))
      assert_equal File.read(File.join(StarterKit.migrate_dir, original)), report["contents"][file], "#{file} is the starter kit's #{original}"
    end

    expected = dummy_schema
    assert_equal expected.keys, report["columns"].keys
    expected.each do |table, schema|
      assert_equal schema[:columns], report["columns"][table].except("upgrade_check"), "#{table} column types, nulls and defaults"
      assert_equal (schema[:indexes] | STARTER_KIT_INDEXES.fetch(table, [])).sort_by(&:inspect), report["indexes"][table].sort_by(&:inspect), "#{table} indexes"
    end
    assert_includes report["foreign_keys"]["webhooks_outgoing_endpoints"], ["team_id", "teams"]
    assert_includes report["foreign_keys"]["webhooks_outgoing_events"], ["team_id", "teams"]
    assert report["owner_being_destroyed"]
  end

  test "a User install is owned by users, ordered after the app's migrations, idempotent, and copies new gem migrations" do
    report = install("User")

    %w[webhooks_outgoing_endpoints webhooks_outgoing_events].each do |table|
      assert_includes report["columns"][table].keys, "user_id"
      refute_includes report["columns"][table].keys, "team_id"
      assert_includes report["foreign_keys"][table], ["user_id", "users"]
    end
    assert_includes report["indexes"]["webhooks_outgoing_endpoints"], [["user_id", "deactivated_at"], false, nil]
    assert report["owner_being_destroyed"]

    host, *generated = report["first_run"]
    assert_equal report["host_migration"], host
    assert_equal starter_migrations_for("user") + StarterKit.later_gem_migrations, without_versions(generated)
    assert_match(/\Aclass AddUserToWebhooksOutgoingEvents < ActiveRecord::Migration\[5\.2\]\n/, report["contents"].values_at(*generated).grep(/AddUser/).first)
    versions = report["first_run"].map(&:to_i)
    assert_equal versions.sort, versions
    assert_equal versions.uniq, versions

    assert_equal report["first_run"], report["second_run"], "running the generator again changes nothing"
    squash_host, *squash_run = report["after_squash"]
    assert_equal report["host_migration"], squash_host
    assert_equal StarterKit.later_gem_migrations, without_versions(squash_run),
      "the tables exist, so the starter kit's migrations aren't written again; nothing records the later ones, so they are"

    added = report["after_upgrade"] - report["first_run"]
    assert_equal 1, added.size
    assert_match(/\A\d{14}_add_upgrade_check_to_webhooks_outgoing_events\.rb\z/, added.first)
    assert_operator added.first.to_i, :>, report["first_run"].last.to_i
    assert_includes report["columns"]["webhooks_outgoing_events"].keys, "upgrade_check"
    assert_equal false, report["pending"]
  end

  test "it refuses an owner that isn't a top-level model with a table, and another owner once installed" do
    report = install("User")

    assert_includes report["refusals"]["default_owner"], "Team isn't an Active Record model in this app"
    assert_includes report["refusals"]["default_owner"], "--parent-class=User"
    assert_includes report["refusals"]["namespaced"], "Namespaced owners such as Accounts::Org aren't supported"
    assert_includes report["refusals"]["no_table"], "The projects table doesn't exist yet. Run bin/rails db:migrate"
    assert_equal [report["host_migration"]], report["after_refusals"], "a refused run writes nothing"

    assert_includes report["changed_owner"], "Outgoing webhooks are already installed for User"
    assert_equal report["first_run"], report["after_changed_owner"]
  end

  test "an owner with UUID primary keys gets UUID references, and so do subjects" do
    report = install("Workspace", "uuid")

    %w[webhooks_outgoing_endpoints webhooks_outgoing_events].each do |table|
      assert_equal ["uuid", true, nil], report["columns"][table]["workspace_id"]
      assert_includes report["foreign_keys"][table], ["workspace_id", "workspaces"]
    end
    assert_equal ["uuid", true, nil], report["columns"]["webhooks_outgoing_events"]["subject_id"]
    assert_equal false, report["pending"]
  end
end
