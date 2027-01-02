require "test_helper"
require "open3"

# Proves the gem works in a Rails app without the other Bullet Train gems. The app runs in a separate process
# because this suite's dummy app loads all of them.
class StandaloneTest < ActiveSupport::TestCase
  adapters = %w[postgresql sqlite3]
  adapters << "mysql2" if ENV["WEBHOOKS_MYSQL_SOCKET"].present?

  adapters.each do |adapter|
    test "a standalone #{adapter} app installs, manages endpoints, delivers signed lifecycle webhooks and prunes history" do
      assert_standalone_app(adapter)
    end
  end

  def assert_standalone_app(adapter)
    root = Dir.mktmpdir("standalone-outgoing-webhooks")
    output = %w[install run].map do |step|
      output, status = Open3.capture2e({"RAILS_ENV" => "test"}, RbConfig.ruby, File.expand_path("standalone_app.rb", __dir__), step, root, adapter)
      assert status.success?, output
      output
    end.last
    report = JSON.parse(output[/^REPORT (.*)$/, 1])

    assert_empty report["other_bullet_train_files"]
    assert report["net_http_loaded_by_app"]
    assert_equal false, report["account_namespace_defined"]
    assert_empty report["webhook_routes"]
    assert_equal %w[deliveries events user], report["endpoint_associations"]
    assert_equal false, report["endpoint_creative_concepts"]

    pings, project_events = report["deliveries"].partition { |delivery| delivery["event_type"] == "ping" }
    assert_equal %w[/alice /bob /nobody /carol /dave], pings.map { |ping| ping["path"] }
    assert pings.all? { |ping| ping["data_keys"].empty? }
    assert_equal [
      ["/alice", "project.created", "Apollo"],
      ["/alice", "project.updated", "Artemis"],
      ["/alice", "project.deleted", "Artemis"],
      ["/alice", "project.created", "Left behind"],
      ["/bob", "project.created", "Bob's project"],
      ["/carol", "project.created", "Carol's first"],
      ["/dave", "project.created", "Dave's first delivery"]
    ], project_events.map { |delivery| delivery.values_at("path", "event_type", "name") }
    # Each payload carries only what the model's `outgoing_webhook_data` chose, not every column.
    assert_equal [%w[id name]], project_events.map { |delivery| delivery["data_keys"] }.uniq
    assert report["deliveries"].all? { |delivery| delivery["signature_valid"] }
    assert report["deliveries"].none? { |delivery| delivery["signature_valid_with_other_secret"] }

    # The app's own controller manages endpoints with the gem's models, and each user sees only their own.
    assert_equal({"created_status" => 201, "last4_on_create" => true, "bob_sees" => ["Bob"], "bob_delete_status" => 404, "secret_rotated" => true,
      "last4_on_rotate" => true, "carol_sees" => ["Carol"], "carol_delivery_status" => 200, "bob_carol_delivery_status" => 404}, report["custom_ui"])
    assert_equal ["alice@example.com", "alice@example.com"], report["delivery_owners"], "a delivery and its attempt belong to the endpoint's owner"

    assert_equal [{"to" => ["alice@example.com"], "subject" => "Webhook Endpoint Deactivated - Alice", "has_link" => false}], report["deactivation_emails"]
    assert report["unique_index"]
    assert report["duplicate_refused"]
    assert_equal report["preview"], report["pruned"]
    assert_operator report["pruned"]["delivery_attempts"], :>, 0
    assert_equal [0, 0, 0], report["remaining"]
  ensure
    FileUtils.remove_entry(root) if root
  end
end
