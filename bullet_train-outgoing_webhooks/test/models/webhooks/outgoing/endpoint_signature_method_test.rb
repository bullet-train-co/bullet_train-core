require "test_helper"
require "setup/create_webhooks_test_helper"

class Webhooks::Outgoing::EndpointSignatureMethodModelTest < ActiveSupport::TestCase
  include CreateWebhooksTestHelpers

  setup do
    @team = Team.create!(name: "Test team")
  end

  def legacy_endpoint
    endpoint = create_endpoint(team: @team)
    Webhooks::Outgoing::Endpoint.where(id: endpoint.id).update_all(signature_version: "legacy")
    endpoint.reload
  end

  test "new endpoints always use the current method, whatever is assigned" do
    assert_equal "v2", Webhooks::Outgoing::Endpoint.create!(team: @team, name: "a", url: "https://example.com/a", signature_version: "legacy").signature_version
    assert_equal "v2", @team.webhooks_outgoing_endpoints.create!(name: "b", url: "https://example.com/b").signature_version
    assert_equal "v2", Webhooks::Outgoing::Endpoint.new(team: @team, name: "c", url: "https://example.com/c").tap { it.signature_version = "legacy" }.tap(&:save!).signature_version
  end

  test "rows inserted without the model also get the current method (the column default)" do
    Webhooks::Outgoing::Endpoint.insert_all([{team_id: @team.id, name: "raw", url: "https://example.com/raw", webhook_secret: SecureRandom.hex(32), api_version: 1, created_at: Time.current, updated_at: Time.current}])

    assert_equal "v2", Webhooks::Outgoing::Endpoint.find_by(name: "raw").signature_version
  end

  test "downgrades are rejected: mass assignment, attribute writes, save and update_column" do
    endpoint = create_endpoint(team: @team)

    assert_raises(ActiveRecord::ReadonlyAttributeError) { endpoint.update(signature_version: "legacy") }
    assert_raises(ActiveRecord::ReadonlyAttributeError) { endpoint.signature_version = "legacy" }
    assert_raises(ActiveRecord::ActiveRecordError) { endpoint.update_column(:signature_version, "legacy") }
    assert_equal "v2", Webhooks::Outgoing::Endpoint.where(id: endpoint.id).pick(:signature_version)
    assert_not endpoint.respond_to?(:downgrade_signature!)
  end

  test "upgrade_signature! is one-way and records who and when" do
    endpoint = legacy_endpoint
    user = create_user(email: "upgrader@example.com")

    assert endpoint.legacy_signature?
    assert endpoint.upgrade_signature!(upgraded_by: user)
    assert_equal "v2", endpoint.signature_version
    assert_equal user.id, endpoint.signature_upgraded_by_id
    assert_not_nil endpoint.signature_upgraded_at
    assert_not endpoint.upgrade_signature!, "already current"
    assert_equal "current", endpoint.signature_method_label
  end

  test "the migration keeps every existing endpoint on legacy and defaults new rows to the current method" do
    require Rails.root.join("../../db/migrate/20261120000002_add_signature_version_to_webhooks_outgoing_endpoints")
    existing = create_endpoint(team: @team)
    migration = AddSignatureVersionToWebhooksOutgoingEndpoints.new
    migration.verbose = false

    # Postgres DDL is transactional, so the test transaction undoes this.
    migration.down
    Webhooks::Outgoing::Endpoint.reset_column_information
    assert_equal BulletTrain::OutgoingWebhooks::Signature::LEGACY, Webhooks::Outgoing::Endpoint.find(existing.id).signature_method,
      "before the migration runs, endpoints keep signing the legacy way"
    migration.up
    Webhooks::Outgoing::Endpoint.reset_column_information

    assert_equal "legacy", Webhooks::Outgoing::Endpoint.where(id: existing.id).pick(:signature_version)
    assert_equal "v2", Webhooks::Outgoing::Endpoint.columns_hash["signature_version"].default
  ensure
    Webhooks::Outgoing::Endpoint.reset_column_information
  end
end
