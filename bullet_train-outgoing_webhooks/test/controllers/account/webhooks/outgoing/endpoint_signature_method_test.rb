require "test_helper"
require "setup/create_webhooks_test_helper"

# Every new endpoint uses the current signature method; legacy endpoints (created before it) keep theirs until someone
# upgrades them, one way. Nothing can create a legacy endpoint or move one back.
class Account::Webhooks::Outgoing::EndpointSignatureMethodTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers
  include CreateWebhooksTestHelpers

  Signature = BulletTrain::OutgoingWebhooks::Signature

  setup do
    @team = Team.create!(name: "Test team")
    @endpoint = create_endpoint(team: @team)
    Webhooks::Outgoing::Endpoint.where(id: @endpoint.id).update_all(signature_version: "legacy")
    @endpoint.reload
    Account::Webhooks::Outgoing::EndpointsController.define_method(:ensure_onboarding_is_complete) { true }
  end

  def sign_in_member(role_ids:)
    @user = create_user(email: "#{SecureRandom.hex(4)}@example.com")
    @team.memberships.create!(user: @user, user_email: @user.email, role_ids: role_ids)
    @user.update!(current_team_id: @team.id)
    sign_in @user
  end

  def with_admin_only_endpoints
    default_role = Role.default
    original = default_role.models
    default_role.models = original.merge("Webhooks::Outgoing::Endpoint" => "read")
    yield
  ensure
    default_role.models = original
  end

  def stored_version(endpoint = @endpoint)
    Webhooks::Outgoing::Endpoint.where(id: endpoint.id).pick(:signature_version)
  end

  test "endpoints created through the form use the current method, even with a crafted signature_version" do
    sign_in_member(role_ids: [])

    post "/account/teams/#{@team.to_param}/webhooks/outgoing/endpoints",
      params: {webhooks_outgoing_endpoint: {name: "new", url: "https://example.com/new", signature_version: "legacy"}}

    assert_equal "v2", stored_version(Webhooks::Outgoing::Endpoint.order(:id).last)
  end

  test "the edit form can't change an endpoint's signature method" do
    sign_in_member(role_ids: [])
    current = create_endpoint(team: @team, name: "current")

    patch "/account/webhooks/outgoing/endpoints/#{current.to_param}", params: {webhooks_outgoing_endpoint: {name: "renamed", signature_version: "legacy"}}
    patch "/account/webhooks/outgoing/endpoints/#{@endpoint.to_param}", params: {webhooks_outgoing_endpoint: {name: "renamed", signature_version: "v2"}}

    assert_equal "renamed", current.reload.name
    assert_equal "v2", stored_version(current)
    assert_equal "legacy", stored_version
  end

  test "with the stock roles, a member can upgrade a legacy endpoint, which is recorded and notified" do
    sign_in_member(role_ids: [])
    events = []
    subscriber = ActiveSupport::Notifications.subscribe("webhook_secret_changed.outgoing_webhooks") { |*, payload| events << payload }

    freeze_time do
      post "/account/webhooks/outgoing/endpoints/#{@endpoint.to_param}/upgrade_signature"

      assert_redirected_to "/account/webhooks/outgoing/endpoints/#{@endpoint.to_param}"
      @endpoint.reload
      assert_equal "v2", @endpoint.signature_version
      assert_equal Time.current, @endpoint.signature_upgraded_at
      assert_equal @user.id, @endpoint.signature_upgraded_by_id
    end
    assert_equal [:signature_upgraded], events.map { it[:action] }
    assert_not events.first.values.map(&:to_s).any? { it.include?(@endpoint.webhook_secret) }

    post "/account/webhooks/outgoing/endpoints/#{@endpoint.to_param}/upgrade_signature"
    assert_match "already", flash[:alert]
    assert_equal 1, events.size
  ensure
    ActiveSupport::Notifications.unsubscribe(subscriber)
  end

  test "when roles.yml restricts endpoints to admins, only admins can upgrade" do
    with_admin_only_endpoints do
      sign_in_member(role_ids: [])
      post "/account/webhooks/outgoing/endpoints/#{@endpoint.to_param}/upgrade_signature"
      assert_equal "legacy", stored_version

      sign_out :user
      sign_in_member(role_ids: [Role.admin.id])
      post "/account/webhooks/outgoing/endpoints/#{@endpoint.to_param}/upgrade_signature"
      assert_equal "v2", stored_version
    end
  end

  test "people outside the team can't upgrade an endpoint" do
    other_team = Team.create!(name: "Other team")
    user = create_user(email: "#{SecureRandom.hex(4)}@example.com")
    other_team.memberships.create!(user: user, role_ids: [Role.admin.id])
    user.update!(current_team_id: other_team.id)
    sign_in user

    post "/account/webhooks/outgoing/endpoints/#{@endpoint.to_param}/upgrade_signature"

    assert_equal "legacy", stored_version
  end

  test "there is no route back to legacy" do
    routes = Rails.application.routes.routes.map { it.path.spec.to_s }
    assert routes.any? { it.include?("upgrade_signature") }
    assert_not routes.any? { it.match?(/downgrade|legacy_signature/) }
  end

  test "the endpoint page shows the signature method read-only, without version jargon" do
    current = create_endpoint(team: @team, name: "current")
    render_for = ->(endpoint) { ApplicationController.render(partial: "account/webhooks/outgoing/endpoints/signature_method", locals: {endpoint: endpoint}) }

    legacy_html = render_for.call(@endpoint)
    current_html = render_for.call(current)

    assert_includes legacy_html, "Legacy"
    assert_includes current_html, "Current"
    [legacy_html, current_html].each do |html|
      assert_no_match(/v1|v2/i, html)
      assert_not_includes html, "<select", "the method is not selectable"
    end
  end
end
