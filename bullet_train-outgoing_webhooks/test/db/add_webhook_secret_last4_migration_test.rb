require "test_helper"
require Rails.root.join("../../db/migrate/20261119235959_add_webhook_secret_last4_to_webhooks_outgoing_endpoints")

class AddWebhookSecretLast4MigrationTest < ActiveSupport::TestCase
  setup do
    @team = Team.create!(name: "test-team")
  end

  test "backfills the last 4 characters of existing plaintext secrets" do
    endpoint = Webhooks::Outgoing::Endpoint.create!(url: "https://example.com/webhook", name: "test", team: @team)
    connection = ActiveRecord::Base.connection
    migration = AddWebhookSecretLast4ToWebhooksOutgoingEndpoints.new
    migration.verbose = false

    # Postgres DDL is transactional, so the test transaction undoes this.
    migration.down
    Webhooks::Outgoing::Endpoint.reset_column_information
    migration.up
    Webhooks::Outgoing::Endpoint.reset_column_information

    raw = connection.select_one("SELECT webhook_secret, webhook_secret_last4 FROM webhooks_outgoing_endpoints WHERE id = #{endpoint.id}")
    assert_equal raw["webhook_secret"].last(4), raw["webhook_secret_last4"]
  ensure
    Webhooks::Outgoing::Endpoint.reset_column_information
  end
end
