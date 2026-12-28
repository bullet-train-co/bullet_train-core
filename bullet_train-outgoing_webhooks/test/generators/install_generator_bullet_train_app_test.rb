require "test_helper"
require "minitest/mock"
require "setup/starter_kit"
require "generators/bullet_train/outgoing_webhooks/install/install_generator"

# A Bullet Train app built its webhook tables with the starter kit's migrations. The generator must recognize those by
# name and write only the gem's migrations the app doesn't have yet, such as the one that adds
# webhook_secret_last4, which creating an endpoint and rotating its secret need. This suite's dummy app loads Bullet
# Train, so the generator runs here as it does in a Bullet Train app.
class InstallGeneratorBulletTrainAppTest < ActiveSupport::TestCase
  LAST4 = "add_webhook_secret_last4_to_webhooks_outgoing_endpoints"

  def after_teardown
    super
    # The test transaction has rolled the starter kit's tables back to the dummy app's.
    reset_webhook_models
  end

  test "its list of the starter kit's migrations matches the starter kit's files" do
    generator = BulletTrain::OutgoingWebhooks::InstallGenerator
    known = generator::STARTER_MIGRATIONS.map { |name| format(name, owner: "team") } + generator::SUPERSEDED_MIGRATIONS
    assert_equal StarterKit.migrations.sort, (known - ["add_failed_count_to_webhook_endpoints"]).sort
  end

  test "in the starter kit it writes only the gem's newer migrations, after which endpoints can be created and rotated" do
    with_app do |root|
      written = generate(root)
      assert_equal StarterKit.later_gem_migrations, names(written)
      assert_includes names(written), LAST4
      assert_operator versions(written).min, :>, StarterKit.migration_files.map(&:to_i).max, "numbered after the app's migrations"
      assert_empty generate(root), "running it again writes nothing"
      refute File.exist?(File.join(root, "config/initializers/outgoing_webhooks.rb")), "Bullet Train configures webhooks itself"
      refute File.exist?(File.join(root, "config/models/webhooks/outgoing/event_types.yml"))

      with_starter_kit_tables do
        refute_includes Webhooks::Outgoing::Endpoint.column_names, "webhook_secret_last4", "the starter kit's tables lack the column"
        migrate(root, written)

        endpoint = Webhooks::Outgoing::Endpoint.create!(team: Team.create!(name: "starter kit"), name: "Receiver", url: "https://example.com/webhooks")
        created_secret = endpoint.webhook_secret
        assert_equal created_secret.last(4), endpoint.reload[:webhook_secret_last4]

        endpoint.rotate_webhook_secret!
        endpoint.reload
        refute_equal created_secret, endpoint.webhook_secret
        assert_equal endpoint.webhook_secret.last(4), endpoint[:webhook_secret_last4]
      end
    end
  end

  test "it knows migrations by name, whatever their timestamps, and with or without the install:migrations suffix" do
    # The starter kit's migrations copied at other times, some by `railties:install:migrations`.
    with_app(rename: ->(file, index) { "#{20990101000000 + index}_#{StarterKit.name_of(file)}#{".bullet_train_outgoing_webhooks_engine" if index.even?}.rb" }) do |root|
      written = generate(root)
      assert_equal StarterKit.later_gem_migrations, names(written)

      # The app later renumbers the generated copy, or gets it under the gem's version with a suffix.
      last4 = written.find { |path| File.basename(path).end_with?("_#{LAST4}.rb") }
      File.rename(last4, File.join(File.dirname(last4), "20261119235959_#{LAST4}.bullet_train_outgoing_webhooks_engine.rb"))
      assert_empty generate(root)
    end
  end

  test "it writes a missing migration again, even next to migrations with similar names" do
    with_app do |root|
      last4 = generate(root).find { |path| File.basename(path).end_with?("_#{LAST4}.rb") }
      File.delete(last4)
      # Names that contain the missing migration's name, which a match on part of the name would take for it.
      File.write(File.join(root, "db/migrate/20991231000000_revert_#{LAST4}.rb"), "class Revert#{LAST4.camelize} < ActiveRecord::Migration[7.0]\nend\n")
      File.write(File.join(root, "db/migrate/20991231000001_#{LAST4}_again.rb"), "class #{LAST4.camelize}Again < ActiveRecord::Migration[7.0]\nend\n")

      assert_equal [LAST4], names(generate(root))
    end
  end

  test "it never writes the starter kit's own migrations in a Bullet Train app, even ones the app no longer has" do
    with_app(except: ["add_index_for_webhooks_outgoing_deliveries", "create_webhooks_outgoing_endpoints"]) do |root|
      # Nor before the database has the tables, as in an app that squashed its migrations and hasn't loaded schema.rb.
      %w[webhooks_outgoing_delivery_attempts webhooks_outgoing_deliveries webhooks_outgoing_events webhooks_outgoing_endpoints].each do |table|
        ActiveRecord::Base.connection.drop_table(table, force: :cascade)
      end
      assert_equal StarterKit.later_gem_migrations, names(generate(root))
    end
  end

  private

  # An app whose db/migrate holds the starter kit's webhook migrations, optionally renamed or with some left out.
  def with_app(rename: ->(file, _index) { file }, except: [])
    Dir.mktmpdir("bullet-train-app") do |root|
      FileUtils.mkdir_p(File.join(root, "db/migrate"))
      StarterKit.migration_files.each_with_index do |file, index|
        next if except.include?(StarterKit.name_of(file))
        FileUtils.cp(File.join(StarterKit.migrate_dir, file), File.join(root, "db/migrate", rename.call(file, index)))
      end
      yield root
    end
  end

  # Runs the generator as `bin/rails generate` would, and returns the migrations it wrote.
  def generate(root)
    before = Dir[File.join(root, "db/migrate/*.rb")]
    capture_io { BulletTrain::OutgoingWebhooks::InstallGenerator.start(["--quiet"], destination_root: root) }
    (Dir[File.join(root, "db/migrate/*.rb")] - before).sort
  end

  def names(paths)
    paths.map { |path| StarterKit.name_of(path) }
  end

  def versions(paths)
    paths.map { |path| File.basename(path).to_i }
  end

  # Replaces the dummy app's webhook tables with the starter kit's, inside the test's transaction.
  def with_starter_kit_tables
    connection = ActiveRecord::Base.connection
    StarterKit.webhook_schema.each { |statement| connection.instance_eval(statement) }
    reset_webhook_models
    yield
  end

  # Runs the written migrations as `bin/rails db:migrate` does, recording each in schema_migrations. They run inside the
  # test's transaction, where PostgreSQL can't build or drop an index CONCURRENTLY, so those indexes are built without it.
  def migrate(root, written)
    ActiveRecord::Migration.verbose = false
    context = ActiveRecord::MigrationContext.new(File.join(root, "db/migrate"))
    ActiveRecord::Base.connection.stub(:index_algorithms, {concurrently: nil}) do
      versions(written).each { |version| context.run(:up, version) }
    end
    reset_webhook_models
  end

  # The webhook tables changed. Also drop the statements this connection prepared against the old tables: PostgreSQL
  # refuses to run them ("cached plan must not change result type"), and inside a later test's transaction Rails can't
  # prepare them again.
  def reset_webhook_models
    ActiveRecord::Base.connection.clear_cache!
    [Webhooks::Outgoing::Endpoint, Webhooks::Outgoing::Event, Webhooks::Outgoing::Delivery, Webhooks::Outgoing::DeliveryAttempt].each(&:reset_column_information)
  end
end
