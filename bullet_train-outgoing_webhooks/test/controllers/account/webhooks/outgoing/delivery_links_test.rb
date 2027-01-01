require "test_helper"
require "setup/create_webhooks_test_helper"
require "action_view/testing/resolvers"

# Deliveries and their attempts can only be listed and shown. A role that may manage them still gets only links and
# buttons that have routes.
class Account::Webhooks::Outgoing::DeliveryLinksTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers
  include CreateWebhooksTestHelpers

  CONTROLLERS = [
    Account::Webhooks::Outgoing::EndpointsController,
    Account::Webhooks::Outgoing::DeliveriesController,
    Account::Webhooks::Outgoing::DeliveryAttemptsController
  ]

  # The dummy app has no theme. These stand-ins render the sections that hold the links and nothing else.
  THEME_STANDINS = ActionView::FixtureResolver.new(
    "layouts/account.html.erb" => "<%= yield %>",
    "account/shared/_page.html.erb" => "<%= partial.body %>",
    "account/shared/_box.html.erb" => "<%= partial.body %><%= partial.table %><%= partial.actions %>",
    "account/shared/forms/_errors.html.erb" => "<%= form.object.errors.full_messages.to_sentence %>",
    "shared/fields/_date_and_time_field.html.erb" => "<%= current_fields_form.text_field method, options.merge(data: other_options) %>",
    "shared/fields/_checkbox.html.erb" => "<%= current_fields_form.check_box method %>",
    "shared/attributes/_attribute.html.erb" => "",
    "shared/attributes/_attempt.html.erb" => "",
    "shared/attributes/_belongs_to.html.erb" => "",
    "shared/attributes/_block.html.erb" => "",
    "shared/attributes/_code.html.erb" => "",
    "shared/attributes/_date_and_time.html.erb" => "<%= tag.time data: {attribute: attribute} %>",
    "shared/attributes/_text.html.erb" => ""
  )

  # The theme's helpers. They go on ApplicationController's helper module, which every controller's view class
  # includes: a controller's first `helper` call gives it a helper module of its own, which a view class it already
  # built wouldn't include, and with eager loading (CI=true) the view classes are built at boot.
  ApplicationController.helper(Account::LocaleHelper, AttributesHelper, Account::ButtonsHelper, FieldsHelper)

  setup do
    @team = Team.create!(name: "Test team")
    @user = create_user(email: "manager@example.com")
    @team.memberships.create!(user: @user, role_ids: ["webhooks_manager"])
    @user.update!(current_team_id: @team.id)

    @delivery = create_delivery
    create_delivery_attempts(@delivery, 1)

    @view_paths = CONTROLLERS.to_h { |controller| [controller, controller.view_paths] }
    CONTROLLERS.each do |controller|
      controller.prepend_view_path(THEME_STANDINS)
      controller.define_method(:ensure_onboarding_is_complete) { true }
    end

    sign_in @user
  end

  teardown do
    @view_paths.to_h.each do |controller, view_paths|
      controller.view_paths = view_paths
      controller.remove_method(:ensure_onboarding_is_complete)
    end
  end

  test "rotation and revocation are separate steps and revocation keeps the new secret" do
    endpoint = @delivery.endpoint
    rotate = rotate_secret_account_webhooks_outgoing_endpoint_path(endpoint)
    revoke = revoke_previous_secret_account_webhooks_outgoing_endpoint_path(endpoint)

    get account_webhooks_outgoing_endpoint_path(endpoint)
    assert_select "form[action^='#{rotate}']", count: 1
    assert_select "form[action='#{revoke}']", count: 0

    post rotate
    follow_redirect!
    assert_select "form[action='#{revoke}'] button", text: "Revoke Previous Secret"
    new_secret = endpoint.reload.webhook_secret

    post revoke
    follow_redirect!
    assert_select "form[action='#{revoke}']", count: 0
    assert_nil endpoint.reload.previous_webhook_secret
    assert_equal new_secret, endpoint.webhook_secret
  end

  test "the endpoint shows the previous secret deadline and actions only during the overlap" do
    endpoint = @delivery.endpoint
    restore = rollback_secret_account_webhooks_outgoing_endpoint_path(endpoint)
    revoke = revoke_previous_secret_account_webhooks_outgoing_endpoint_path(endpoint)
    freeze_time do
      endpoint.rotate_webhook_secret!(overlap: 2.hours)

      get account_webhooks_outgoing_endpoint_path(endpoint)
      assert_select "time[data-attribute=previous_webhook_secret_expires_at]"
      assert_select "form[action='#{restore}'] button"
      assert_select "form[action='#{revoke}'] button"

      travel 2.hours
      get account_webhooks_outgoing_endpoint_path(endpoint)
      assert_select "time[data-attribute=previous_webhook_secret_expires_at]", count: 0
      assert_select "form[action='#{restore}']", count: 0
      assert_select "form[action='#{revoke}']", count: 0
      assert_select "time[data-attribute=webhook_secret_rotated_at]"
    end
  end

  test "the endpoint links to a separate redelivery form in the team's zone with successes excluded" do
    @team.update!(time_zone: "Eastern Time (US & Canada)")
    @user.update!(time_zone: "Tokyo")
    path = redeliver_range_account_webhooks_outgoing_endpoint_deliveries_path(@delivery.endpoint)
    get account_webhooks_outgoing_endpoint_path(@delivery.endpoint)
    assert_select "a[href='#{path}']"
    assert_select "form[action='#{path}']", count: 0

    get path
    assert_response :success
    form = response.parsed_body.at_css("form[action='#{path}']")
    assert_includes form["data-turbo-confirm"], @delivery.endpoint.url
    fields = form.css("input[required][data-default-time-zone='#{@team.time_zone}'][data-alternative-time-zone=UTC]")
    assert_equal %w[from to], fields.map { |field| field["name"] }
    assert_nil form.at_css("input[type=checkbox][name=include_delivered]")["checked"]

    post path, params: {from: "2026-01-01T09:00:00-05:00", to: "2026-01-01T14:00:00Z"}
    assert_response :unprocessable_entity
    assert_includes response.body, "End time must be after the start time"
    assert_select "form[action='#{path}']"
  end

  test "the endpoint, delivery, and delivery attempt pages only link to routed actions" do
    [
      "/account/webhooks/outgoing/endpoints/#{@delivery.endpoint.to_param}",
      "/account/webhooks/outgoing/deliveries/#{@delivery.to_param}",
      "/account/webhooks/outgoing/delivery_attempts/#{@delivery.delivery_attempts.first.to_param}"
    ].each do |path|
      get path
      assert_response :success, path

      page = Nokogiri::HTML5(response.body)
      targets = page.css("a[href]").map { |link| ["GET", link["href"]] } +
        page.css("form[action]").map { |form| [(form.at_css("input[name=_method]")&.[]("value") || form["method"]).upcase, form["action"]] }
      assert_not_empty targets, path

      targets.each do |verb, target|
        Rails.application.routes.recognize_path(target, method: verb)
      rescue ActionController::RoutingError
        flunk "#{path} offers #{verb} #{target}, which has no route"
      end
    end
  end
end
