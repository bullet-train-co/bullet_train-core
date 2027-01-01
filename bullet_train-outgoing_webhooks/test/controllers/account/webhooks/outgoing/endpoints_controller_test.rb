require "test_helper"
require "minitest/mock"

class Account::Webhooks::Outgoing::EndpointsControllerTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers

  setup do
    @team = Team.create! name: "Test team"
    @user = User.create!(
      email: "test@example.com",
      password: "password"
    )
    @team.memberships.create!(user: @user, role_ids: [Role.admin.id])
    @user.update!(current_team_id: @team.id)

    @endpoint = Webhooks::Outgoing::Endpoint.create!(
      team_id: @team.id,
      name: "Test Endpoint",
      url: "http://example.com/webhook"
    )

    # this is too hard to mock, so we just stub it out
    Account::Webhooks::Outgoing::EndpointsController.define_method(:ensure_onboarding_is_complete) { true }

    sign_in @user
  end

  test "ping queues a test event for an active endpoint that the user can update" do
    post ping_account_webhooks_outgoing_endpoint_path(@endpoint)
    assert_redirected_to account_webhooks_outgoing_endpoint_path(@endpoint)
    assert_match "Ping queued", flash[:notice]
    assert_equal "ping", @endpoint.events.sole.event_type_id

    @endpoint.deactivate!
    assert_no_difference -> { Webhooks::Outgoing::Event.count } do
      post ping_account_webhooks_outgoing_endpoint_path(@endpoint)
      assert_match "Reactivate", flash[:alert]

      other = Team.create!(name: "Other").webhooks_outgoing_endpoints.create!(name: "Private", url: "https://example.com/private")
      post ping_account_webhooks_outgoing_endpoint_path(other)
      assert_redirected_to account_teams_url
    end
  end

  test "activate action with POST request" do
    @endpoint.update(deactivated_at: Time.current, deactivation_limit_reached_at: Time.current, consecutive_failed_deliveries: 5)
    assert_not @endpoint.active?
    assert_not_nil @endpoint.deactivation_limit_reached_at
    assert_equal 5, @endpoint.consecutive_failed_deliveries

    post "/account/webhooks/outgoing/endpoints/#{@endpoint.id}/activate"

    assert_redirected_to "/account/teams/#{@team.to_param}/webhooks/outgoing/endpoints"
    assert @endpoint.reload.active?
    assert_nil @endpoint.deactivation_limit_reached_at
    assert_equal 0, @endpoint.consecutive_failed_deliveries
  end

  test "deactivate action with DELETE request" do
    time = Time.parse("2025-01-01 12:00:00 UTC")
    @endpoint.update(deactivated_at: nil, deactivation_limit_reached_at: time)
    assert @endpoint.active?
    assert_not_nil @endpoint.deactivation_limit_reached_at

    delete "/account/webhooks/outgoing/endpoints/#{@endpoint.id}/deactivate"

    assert_redirected_to "/account/teams/#{@team.to_param}/webhooks/outgoing/endpoints"
    assert_not @endpoint.reload.active?
    assert_not_nil @endpoint.deactivated_at
    assert_equal @endpoint.deactivation_limit_reached_at, time
  end

  # The form offers the API versions when there is more than one.
  test "create keeps the API version chosen in the form" do
    I18n.backend.store_translations(:en, "webhooks/outgoing/endpoints": {fields: {api_version: {options: {2 => "V2"}}}})

    post "/account/teams/#{@team.id}/webhooks/outgoing/endpoints", params: {webhooks_outgoing_endpoint: {name: "On V1", url: "https://example.com/v1", api_version: "1"}}

    assert_equal 1, @team.webhooks_outgoing_endpoints.find_by!(name: "On V1").api_version
  ensure
    I18n.reload!
  end

  test "deactivate, activate and rotate_secret work when the stored URL is no longer allowed" do
    @endpoint.update_column(:url, "http://127.0.0.1:6379/")
    old_secret = @endpoint.webhook_secret

    delete "/account/webhooks/outgoing/endpoints/#{@endpoint.id}/deactivate"
    assert_redirected_to "/account/teams/#{@team.id}/webhooks/outgoing/endpoints"
    assert @endpoint.reload.deactivated?

    post "/account/webhooks/outgoing/endpoints/#{@endpoint.id}/activate"
    assert_redirected_to "/account/teams/#{@team.id}/webhooks/outgoing/endpoints"
    assert @endpoint.reload.active?

    post "/account/webhooks/outgoing/endpoints/#{@endpoint.id}/rotate_secret"
    assert_redirected_to "/account/webhooks/outgoing/endpoints/#{@endpoint.id}"
    assert_not_equal old_secret, @endpoint.reload.webhook_secret
  end
end
