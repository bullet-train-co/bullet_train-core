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
    "shared/attributes/_attribute.html.erb" => "",
    "shared/attributes/_attempt.html.erb" => "",
    "shared/attributes/_belongs_to.html.erb" => "",
    "shared/attributes/_block.html.erb" => "",
    "shared/attributes/_code.html.erb" => "",
    "shared/attributes/_date_and_time.html.erb" => "",
    "shared/attributes/_text.html.erb" => ""
  )

  # The theme's helpers. They go on ApplicationController's helper module, which every controller's view class
  # includes: a controller's first `helper` call gives it a helper module of its own, which a view class it already
  # built wouldn't include, and with eager loading (CI=true) the view classes are built at boot.
  ApplicationController.helper(Account::LocaleHelper, AttributesHelper, Account::ButtonsHelper)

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
