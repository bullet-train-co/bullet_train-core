require "test_helper"
require "setup/create_webhooks_test_helper"

# The dummy app has no theme, so `show` renders only the gem's secret partial (with a stand-in for the theme's
# attribute partial in test/dummy/app/views/shared/attributes) instead of the whole page. Only while these tests run,
# so other tests that render the endpoint page get the whole page.
module EndpointSecretAccessShowProbe
  singleton_class.attr_accessor :enabled

  def show
    super
    return if performed? || !EndpointSecretAccessShowProbe.enabled
    render inline: "<%= render 'account/webhooks/outgoing/endpoints/webhook_secret', endpoint: @endpoint, visibility: @webhook_secret_visibility, help: true %>"
  end
end
Account::Webhooks::Outgoing::EndpointsController.prepend(EndpointSecretAccessShowProbe)

class Account::Webhooks::Outgoing::EndpointSecretAccessTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers
  include CreateWebhooksTestHelpers

  setup do
    @team = Team.create!(name: "Test team")
    @endpoint = create_endpoint(team: @team)
    Account::Webhooks::Outgoing::EndpointsController.define_method(:ensure_onboarding_is_complete) { true }
    EndpointSecretAccessShowProbe.enabled = true
  end

  teardown do
    EndpointSecretAccessShowProbe.enabled = false
  end

  def sign_in_member(role_ids:)
    user = create_user(email: "#{SecureRandom.hex(4)}@example.com")
    @team.memberships.create!(user: user, user_email: user.email, role_ids: role_ids)
    user.update!(current_team_id: @team.id)
    sign_in user
  end

  def show_endpoint(endpoint = @endpoint)
    get "/account/webhooks/outgoing/endpoints/#{endpoint.to_param}"
    assert_response :success
    response.body
  end

  # Simulates an app that restricts endpoints to admins in config/models/roles.yml (default: read, admin: manage).
  def with_admin_only_endpoints
    default_role = Role.default
    original = default_role.models
    default_role.models = original.merge("Webhooks::Outgoing::Endpoint" => "read")
    yield
  ensure
    default_role.models = original
  end

  def capture_log
    io = StringIO.new
    logger = ActiveSupport::Logger.new(io)
    previous = [Rails.logger, ActiveRecord::Base.logger, ActionController::Base.logger]
    Rails.logger = ActiveRecord::Base.logger = ActionController::Base.logger = logger
    yield
    io.string
  rescue Minitest::Assertion
    puts io.string.lines.grep(/Error|error:|app\/views|\.rb:\d/).first(10)
    raise
  ensure
    Rails.logger, ActiveRecord::Base.logger, ActionController::Base.logger = previous
  end

  test "with the stock roles, every team member can rotate a secret and sees the new one once" do
    sign_in_member(role_ids: [])
    secret = @endpoint.webhook_secret

    post "/account/webhooks/outgoing/endpoints/#{@endpoint.to_param}/rotate_secret"

    assert_redirected_to "/account/webhooks/outgoing/endpoints/#{@endpoint.to_param}"
    assert_not_equal secret, @endpoint.reload.webhook_secret
    assert_includes show_endpoint, @endpoint.webhook_secret
    assert_not_includes show_endpoint, @endpoint.webhook_secret
  end

  test "when roles.yml restricts endpoints to admins, other members can't rotate a secret" do
    with_admin_only_endpoints do
      sign_in_member(role_ids: [])
      secret = @endpoint.webhook_secret

      post "/account/webhooks/outgoing/endpoints/#{@endpoint.to_param}/rotate_secret"

      assert_response :redirect
      assert_match "not authorized", flash[:alert]
      assert_equal secret, @endpoint.reload.webhook_secret
    end
  end

  test "when roles.yml restricts endpoints to admins, admins can still rotate" do
    with_admin_only_endpoints do
      sign_in_member(role_ids: [Role.admin.id])
      secret = @endpoint.webhook_secret

      post "/account/webhooks/outgoing/endpoints/#{@endpoint.to_param}/rotate_secret"

      assert_not_equal secret, @endpoint.reload.webhook_secret
    end
  end

  test "people outside the team can't rotate an endpoint's secret" do
    other_team = Team.create!(name: "Other team")
    user = create_user(email: "#{SecureRandom.hex(4)}@example.com")
    other_team.memberships.create!(user: user, role_ids: [Role.admin.id])
    user.update!(current_team_id: other_team.id)
    sign_in user
    secret = @endpoint.webhook_secret

    post "/account/webhooks/outgoing/endpoints/#{@endpoint.to_param}/rotate_secret"

    assert_equal secret, @endpoint.reload.webhook_secret
  end

  test "people who can manage an endpoint can rotate its secret" do
    sign_in_member(role_ids: [Role.admin.id])
    secret = @endpoint.webhook_secret

    post "/account/webhooks/outgoing/endpoints/#{@endpoint.to_param}/rotate_secret"

    assert_redirected_to "/account/webhooks/outgoing/endpoints/#{@endpoint.to_param}"
    assert_not_equal secret, @endpoint.reload.webhook_secret
  end

  test "an existing secret is masked to its last 4 characters, even for managers" do
    sign_in_member(role_ids: [Role.admin.id])

    body = show_endpoint

    assert_not_includes body, @endpoint.webhook_secret
    assert_includes body, "…#{@endpoint.webhook_secret.last(4)}"
    assert_includes body, "rotate the secret"
  end

  test "when roles.yml restricts endpoints to admins, other members never see the secret, even right after a rotation" do
    with_admin_only_endpoints do
      sign_in_member(role_ids: [])
      @endpoint.rotate_webhook_secret!

      body = show_endpoint

      assert_not_includes body, @endpoint.reload.webhook_secret
      assert_includes body, "…#{@endpoint.webhook_secret_last4}"
    end
  end

  test "the secret is shown once after create and once after rotation, then masked, and never logged" do
    sign_in_member(role_ids: [Role.admin.id])
    created = nil

    log = capture_log do
      post "/account/teams/#{@team.to_param}/webhooks/outgoing/endpoints",
        params: {webhooks_outgoing_endpoint: {name: "new", url: "https://example.com/new"}}
      created = Webhooks::Outgoing::Endpoint.order(:id).last
      assert_redirected_to "/account/webhooks/outgoing/endpoints/#{created.to_param}"

      first = show_endpoint(created)
      assert_includes first, created.webhook_secret
      assert_includes first, "Copy this secret now"
      assert_equal "no-store", response.headers["Cache-Control"]
      assert_not_includes session.to_hash.to_s, created.webhook_secret

      second = show_endpoint(created)
      assert_not_includes second, created.webhook_secret
      assert_includes second, "…#{created.webhook_secret.last(4)}"

      post "/account/webhooks/outgoing/endpoints/#{created.to_param}/rotate_secret"
      assert_includes show_endpoint(created), created.reload.webhook_secret
      assert_not_includes show_endpoint(created), created.webhook_secret
    end

    assert_not_includes log, created.webhook_secret
  end

  test "a reveal for one endpoint doesn't reveal another" do
    sign_in_member(role_ids: [Role.admin.id])
    other = create_endpoint(team: @team, name: "other")

    post "/account/webhooks/outgoing/endpoints/#{@endpoint.to_param}/rotate_secret"

    assert_not_includes show_endpoint(other), other.webhook_secret
  end

  test "rotating with revoke_previous drops the old secret, and only managers can roll back or revoke" do
    sign_in_member(role_ids: [Role.admin.id])
    post "/account/webhooks/outgoing/endpoints/#{@endpoint.to_param}/rotate_secret", params: {revoke_previous: 1}
    assert_nil @endpoint.reload.previous_webhook_secret

    post "/account/webhooks/outgoing/endpoints/#{@endpoint.to_param}/rotate_secret"
    assert @endpoint.reload.previous_webhook_secret_active?
    rotated_by = @endpoint.webhook_secret_rotated_by_id
    assert_not_nil rotated_by

    sign_out :user
    with_admin_only_endpoints do
      sign_in_member(role_ids: [])
      current = @endpoint.webhook_secret
      post "/account/webhooks/outgoing/endpoints/#{@endpoint.to_param}/rollback_secret"
      post "/account/webhooks/outgoing/endpoints/#{@endpoint.to_param}/revoke_previous_secret"
      assert_equal current, @endpoint.reload.webhook_secret
      assert @endpoint.previous_webhook_secret_active?
    end
  end

  test "managers can roll back a rotation" do
    sign_in_member(role_ids: [Role.admin.id])
    original = @endpoint.webhook_secret
    post "/account/webhooks/outgoing/endpoints/#{@endpoint.to_param}/rotate_secret"

    post "/account/webhooks/outgoing/endpoints/#{@endpoint.to_param}/rollback_secret"

    assert_redirected_to "/account/webhooks/outgoing/endpoints/#{@endpoint.to_param}"
    assert_equal original, @endpoint.reload.webhook_secret
    assert_equal original.last(4), @endpoint.webhook_secret_last4
    body = show_endpoint
    assert_includes body, original, "the restored secret is shown once"
    assert_not_includes show_endpoint, original
  end
end
