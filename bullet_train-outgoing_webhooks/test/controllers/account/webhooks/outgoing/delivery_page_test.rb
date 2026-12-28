require "test_helper"
require "setup/create_webhooks_test_helper"
require "action_view/testing/resolvers"

class Account::Webhooks::Outgoing::DeliveryPageTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers
  include CreateWebhooksTestHelpers

  # The dummy app has no theme. These stand-ins render the page title and nothing else.
  THEME_STANDINS = ActionView::FixtureResolver.new(
    "layouts/account.html.erb" => "<%= yield %>",
    "account/shared/_page.html.erb" => "<h1><%= partial.title %></h1>",
    "account/shared/_box.html.erb" => "",
    "shared/attributes/_attribute.html.erb" => "",
    "shared/attributes/_attempt.html.erb" => "",
    "shared/attributes/_code.html.erb" => "",
    "shared/attributes/_date_and_time.html.erb" => "",
    "shared/attributes/_text.html.erb" => ""
  )

  setup do
    @team = Team.create!(name: "Test team")
    @user = create_user(email: "admin@example.com")
    @team.memberships.create!(user: @user, role_ids: [Role.admin.id])
    @user.update!(current_team_id: @team.id)

    @view_paths = Account::Webhooks::Outgoing::DeliveriesController.view_paths
    Account::Webhooks::Outgoing::DeliveriesController.prepend_view_path(THEME_STANDINS)
    # Account::LocaleHelper is what interpolates the endpoint name into the page title in an app. The theme's helpers go
    # on ApplicationController's helper module, which every controller's view class includes: with eager loading
    # (CI=true) those classes are built at boot, and a module that `DeliveriesController.helper` created now would be
    # missing from them.
    ApplicationController.helper(Account::LocaleHelper, AttributesHelper, Account::ButtonsHelper)
    Account::Webhooks::Outgoing::DeliveriesController.define_method(:ensure_onboarding_is_complete) { true }

    sign_in @user
  end

  teardown do
    Account::Webhooks::Outgoing::DeliveriesController.view_paths = @view_paths
  end

  test "the page title shows the endpoint name as text" do
    name = %(<img src=x onerror="alert(1)">)
    delivery = create_delivery(endpoint: create_endpoint(name: name))

    get "/account/webhooks/outgoing/deliveries/#{delivery.to_param}"

    assert_response :success
    title = Nokogiri::HTML5(response.body).at_css("h1")
    assert_empty title.css("img")
    assert_includes title.text, name
    # The markup that comes from the translation itself still renders.
    assert_equal delivery.event.short_uuid, title.at_css("code")&.text
  end
end
