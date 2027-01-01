require "test_helper"

class Api::V1::Webhooks::Outgoing::EndpointsControllerTest < ActionDispatch::IntegrationTest
  setup do
    @controller = Api::V1::Webhooks::Outgoing::EndpointsController

    5.times do |n|
      Team.create! name: "Generic name #{n}"
    end

    5.times do |n|
      Webhooks::Outgoing::Endpoint.create! team_id: Team.first.id, name: "Generic name #{n}", url: "http://example.com/webhook-#{n}"
    end

    @team = Team.first
    @endpoint = @team.webhooks_outgoing_endpoints.first
  end

  test "it returns list of endpoints" do
    get api_v1_team_webhooks_outgoing_endpoints_path(team_id: 1), as: :json

    assert_response :success
    assert_equal 5, response.parsed_body.count
    assert_equal "Generic name 4", response.parsed_body.last["name"]
  end

  test "it returns a single endpoint" do
    get api_v1_webhooks_outgoing_endpoint_path(@endpoint.id), as: :json

    assert_response :success
    assert_equal "Generic name 0", response.parsed_body["name"]
  end

  test "ping returns the queued event ID and refuses deactivated endpoints" do
    post ping_api_v1_webhooks_outgoing_endpoint_path(@endpoint), as: :json
    assert_response :accepted
    assert_equal({"event_id" => @endpoint.events.sole.uuid}, response.parsed_body)
    assert_equal [@endpoint.id], Webhooks::Outgoing::Delivery.pluck(:endpoint_id)

    @endpoint.deactivate!
    assert_no_difference -> { Webhooks::Outgoing::Event.count } do
      post ping_api_v1_webhooks_outgoing_endpoint_path(@endpoint), as: :json
      assert_response :conflict
    end
  end

  test "creates endpoints" do
    assert_difference -> { Webhooks::Outgoing::Endpoint.count } do
      post api_v1_team_webhooks_outgoing_endpoints_path(team_id: 1), params: {webhooks_outgoing_endpoint: {name: "Ahoy!", url: "http://example.com/webhook"}}, as: :json
    end

    assert_response :success
    assert_equal Webhooks::Outgoing::Endpoint.last.id, response.parsed_body["id"]
    assert_equal "Ahoy!", Webhooks::Outgoing::Endpoint.last.name
    assert_equal "Ahoy!", response.parsed_body["name"]
    assert_equal "http://example.com/webhook", response.parsed_body["url"]
  end

  test "webhook_secret is shown in the API on create" do
    assert_difference -> { Webhooks::Outgoing::Endpoint.count } do
      post api_v1_team_webhooks_outgoing_endpoints_path(team_id: 1),
        params: {webhooks_outgoing_endpoint: {name: "Ahoy!", url: "http://example.com/webhook"}}
    end

    assert_response :success
    assert_equal "Ahoy!", response.parsed_body["name"]
    assert response.parsed_body["webhook_secret"].present?
  end

  test "webhook_secret is not shown in the API on update" do
    endpoint = Webhooks::Outgoing::Endpoint.last
    patch api_v1_webhooks_outgoing_endpoint_path(endpoint.id),
      params: {webhooks_outgoing_endpoint: {name: "EDITED", url: "http://example.com/updated-webhook"}}
    assert_equal "EDITED", response.parsed_body["name"]
    assert response.parsed_body["webhook_secret"].nil?
  end

  test "webhook_secret is not shown in the API on show or index, only its last 4 characters" do
    endpoint = Webhooks::Outgoing::Endpoint.last
    get api_v1_webhooks_outgoing_endpoint_path(endpoint.id)
    assert response.parsed_body["webhook_secret"].nil?
    assert_equal endpoint.webhook_secret.last(4), response.parsed_body["webhook_secret_last4"]

    get api_v1_team_webhooks_outgoing_endpoints_path(team_id: @team.id)
    assert_not_includes response.body, endpoint.webhook_secret
  end

  test "rotating through the API returns the new secret once" do
    old_secret = @endpoint.webhook_secret
    post rotate_secret_api_v1_webhooks_outgoing_endpoint_path(@endpoint.id), as: :json

    assert_response :success
    new_secret = @endpoint.reload.webhook_secret
    assert_not_equal old_secret, new_secret
    assert_equal new_secret, response.parsed_body["webhook_secret"]
    assert_equal new_secret.last(4), response.parsed_body["webhook_secret_last4"]

    get api_v1_webhooks_outgoing_endpoint_path(@endpoint.id)
    assert_not_includes response.body, new_secret
  end

  test "creating an endpoint with an event type that doesn't exist is refused" do
    assert_no_difference -> { Webhooks::Outgoing::Endpoint.count } do
      post api_v1_team_webhooks_outgoing_endpoints_path(team_id: 1),
        params: {webhooks_outgoing_endpoint: {name: "Ahoy!", url: "http://example.com/webhook", event_type_ids: ["no-such-thing.created"]}}, as: :json
    end

    assert_response :unprocessable_entity
    assert_match "no-such-thing.created", response.parsed_body["event_type_ids"].to_sentence
  end

  test "deactivating and activating through the API works like the buttons on the endpoint's page" do
    post deactivate_api_v1_webhooks_outgoing_endpoint_path(@endpoint.id), as: :json

    assert_response :success
    assert @endpoint.reload.deactivated?
    assert_equal @endpoint.deactivated_at.as_json, response.parsed_body["deactivated_at"]

    # Failure tracking from before the deactivation starts over, so the endpoint gets a full grace period again.
    @endpoint.update_columns(consecutive_failed_deliveries: 50, deactivation_limit_reached_at: 4.days.ago)
    post activate_api_v1_webhooks_outgoing_endpoint_path(@endpoint.id), as: :json

    assert_response :success
    @endpoint.reload
    assert @endpoint.active?
    assert_equal [0, nil], [@endpoint.consecutive_failed_deliveries, @endpoint.deactivation_limit_reached_at]
    assert_nil response.parsed_body["deactivated_at"]

    # Doing either twice succeeds without a change.
    post activate_api_v1_webhooks_outgoing_endpoint_path(@endpoint.id), as: :json
    assert_response :success
    assert @endpoint.reload.active?
  end

  test "updates an endpoint" do
    patch api_v1_webhooks_outgoing_endpoint_path(@endpoint.id), params: {webhooks_outgoing_endpoint: {name: "Ahoy!", url: "http://example.com/updated-webhook"}}, as: :json

    assert_response :success
    assert_equal "Ahoy!", Webhooks::Outgoing::Endpoint.find(@endpoint.id).name
    assert_equal "Ahoy!", response.parsed_body["name"]
    assert_equal "http://example.com/updated-webhook", response.parsed_body["url"]
  end

  test "updates allow to update the deactivation fields" do
    assert_not @endpoint.deactivation_limit_reached_at
    assert_not @endpoint.deactivated_at
    assert_equal 0, @endpoint.consecutive_failed_deliveries
    deactivated_at = Time.current.beginning_of_hour

    patch api_v1_webhooks_outgoing_endpoint_path(@endpoint.id), params: {
      webhooks_outgoing_endpoint: {
        deactivated_at: deactivated_at,
        # restricted, added here just to check it was not updated
        deactivation_limit_reached_at: Time.current,
        consecutive_failed_deliveries: 5
      }
    }, as: :json

    assert_response :success
    @endpoint.reload
    # updated
    assert_equal @endpoint.deactivated_at, deactivated_at
    assert_equal response.parsed_body["deactivated_at"], deactivated_at.as_json
    # not updated
    assert_not @endpoint.deactivation_limit_reached_at
    assert_not response.parsed_body["deactivation_limit_reached_at"]
    assert_equal 0, @endpoint.consecutive_failed_deliveries
    assert_equal 0, response.parsed_body["consecutive_failed_deliveries"]
  end

  test "destroys an endpoint" do
    assert_difference -> { Webhooks::Outgoing::Endpoint.count }, -1 do
      delete api_v1_webhooks_outgoing_endpoint_path(@endpoint.id), as: :json
    end

    assert_response :success
  end

  test "API create ignores a crafted signature_version and returns the current method" do
    post api_v1_team_webhooks_outgoing_endpoints_path(team_id: @team.id),
      params: {webhooks_outgoing_endpoint: {name: "Ahoy!", url: "http://example.com/webhook", signature_version: "legacy", signature_method: "legacy"}}, as: :json

    assert_response :success
    assert_equal "current", response.parsed_body["signature_method"]
    assert_equal "v2", Webhooks::Outgoing::Endpoint.find(response.parsed_body["id"]).signature_version
    assert_not_includes response.body.downcase, "v1"
  end

  test "API update can't change the signature method, and upgrade is one-way" do
    Webhooks::Outgoing::Endpoint.where(id: @endpoint.id).update_all(signature_version: "legacy")

    patch api_v1_webhooks_outgoing_endpoint_path(@endpoint.id), params: {webhooks_outgoing_endpoint: {name: "x", signature_version: "v2"}}, as: :json
    assert_equal "legacy", response.parsed_body["signature_method"]

    post upgrade_signature_api_v1_webhooks_outgoing_endpoint_path(@endpoint.id), as: :json
    assert_response :success
    assert_equal "current", response.parsed_body["signature_method"]
    assert response.parsed_body["signature_upgraded_at"].present?
    assert_nil response.parsed_body["webhook_secret"]

    patch api_v1_webhooks_outgoing_endpoint_path(@endpoint.id), params: {webhooks_outgoing_endpoint: {signature_version: "legacy"}}, as: :json
    assert_equal "v2", @endpoint.reload.signature_version
  end
end
