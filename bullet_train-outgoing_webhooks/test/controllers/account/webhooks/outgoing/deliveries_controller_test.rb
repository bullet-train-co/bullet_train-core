require "test_helper"
require "setup/create_webhooks_test_helper"

# The dummy app has no theme, so while these tests run, `show` renders only the gem's Redeliver button partial instead
# of the whole page. Other tests that load a delivery's page get the page.
module DeliveryRedeliverButtonShowProbe
  singleton_class.attr_accessor :active

  def show
    super
    return if performed? || !DeliveryRedeliverButtonShowProbe.active
    render inline: "<%= render 'account/webhooks/outgoing/deliveries/redeliver_button', delivery: @delivery %>"
  end
end
Account::Webhooks::Outgoing::DeliveriesController.prepend(DeliveryRedeliverButtonShowProbe)
# The theme's button helper, which the dummy app doesn't load. It goes on ApplicationController's helper module, which
# every controller's view class includes: with eager loading (CI=true) those classes are built before this file loads,
# and a helper module that `DeliveriesController.helper` created now would be missing from them.
ApplicationController.helper(Account::ButtonsHelper)

class Account::Webhooks::Outgoing::DeliveriesControllerTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers
  include ActiveJob::TestHelper
  include CreateWebhooksTestHelpers

  setup do
    @team = Team.create!(name: "Test team")
    @endpoint = create_endpoint(team: @team)
    @delivery = create_delivery(endpoint: @endpoint)
    create_delivery_attempts(@delivery, Webhooks::Outgoing::Delivery::ATTEMPT_SCHEDULE.size + 1)

    Account::Webhooks::Outgoing::DeliveriesController.define_method(:ensure_onboarding_is_complete) { true }
    DeliveryRedeliverButtonShowProbe.active = true
  end

  teardown do
    DeliveryRedeliverButtonShowProbe.active = false
  end

  def sign_in_member(role_ids:, team: @team)
    user = create_user(email: "#{SecureRandom.hex(4)}@example.com")
    team.memberships.create!(user: user, role_ids: role_ids)
    user.update!(current_team_id: team.id)
    sign_in user
  end

  def redeliver(attempt_count: @delivery.attempt_count, delivery: @delivery, format: nil)
    post redeliver_account_webhooks_outgoing_delivery_path(delivery, format: format), params: {attempt_count: attempt_count}
  end

  DELIVERY_READ = {
    "Webhooks::Outgoing::Event" => "read",
    "Webhooks::Outgoing::Delivery" => "read",
    "Webhooks::Outgoing::DeliveryAttempt" => "read"
  }.freeze

  # The Redeliver form on the delivery's page, or nil when the page doesn't offer it.
  def redeliver_form
    get account_webhooks_outgoing_delivery_path(@delivery)
    assert_response :success
    response.parsed_body.at_css("form[action='#{redeliver_account_webhooks_outgoing_delivery_path(@delivery)}']")
  end

  # Submits a form the way a browser does, including Rails' `_method` override.
  def submit(form)
    fields = form.css("input[name]").to_h { |input| [input["name"], input["value"]] }
    method = fields.delete("_method") || form["method"]
    process method.downcase.to_sym, form["action"], params: fields
  end

  # Every member has the default role, so this gives members exactly these permissions on the webhook models,
  # whatever the dummy app's roles.yml grants by default.
  def with_member_permissions(permissions)
    role = Role.default
    original = role.models
    role.models = original.reject { |model, _| model.start_with?("Webhooks::Outgoing::") }.merge(permissions)
    yield
  ensure
    role.models = original
  end

  test "people who can manage the endpoint can redeliver" do
    sign_in_member(role_ids: [Role.admin.id])

    assert_enqueued_with(job: Webhooks::Outgoing::DeliveryJob, args: [@delivery]) { redeliver }
    assert_equal 7, enqueued_jobs.last["expected_attempt_count"]
    assert_redirected_to account_webhooks_outgoing_delivery_path(@delivery)
    assert_match "queued", flash[:notice]
  end

  test "members who can only read deliveries can't redeliver" do
    with_member_permissions(DELIVERY_READ) do
      sign_in_member(role_ids: [])

      assert_no_enqueued_jobs(only: Webhooks::Outgoing::DeliveryJob) { redeliver }
      assert_redirected_to account_teams_url
    end
  end

  test "members who can only read the endpoint can't redeliver" do
    with_member_permissions(DELIVERY_READ.merge("Webhooks::Outgoing::Endpoint" => "read")) do
      sign_in_member(role_ids: [])

      assert_no_enqueued_jobs(only: Webhooks::Outgoing::DeliveryJob) { redeliver }
      assert_redirected_to account_teams_url
    end
  end

  test "members who can update the endpoint can redeliver without managing it" do
    with_member_permissions(DELIVERY_READ.merge("Webhooks::Outgoing::Endpoint" => %w[read update])) do
      sign_in_member(role_ids: [])

      assert_enqueued_jobs(1, only: Webhooks::Outgoing::DeliveryJob) { redeliver }
      assert_match "queued", flash[:notice]
    end
  end

  test "with the starter app's default role, every team member can redeliver" do
    with_member_permissions(DELIVERY_READ.merge("Webhooks::Outgoing::Endpoint" => "manage")) do
      sign_in_member(role_ids: [])

      assert_enqueued_jobs(1, only: Webhooks::Outgoing::DeliveryJob) { redeliver }
      assert_match "queued", flash[:notice]
    end
  end

  test "the Redeliver button on a delivery's page queues a redelivery of the attempts it shows" do
    with_member_permissions(DELIVERY_READ.merge("Webhooks::Outgoing::Endpoint" => "manage")) do
      sign_in_member(role_ids: [])
      # The endpoint's URL has changed since the event fired.
      @delivery.endpoint.update_column(:url, "https://current.example.com/webhook")
      form = redeliver_form
      assert form, "the page offers Redeliver"
      confirmation = form.at_css("button")["data-turbo-confirm"]
      assert_includes confirmation, "https://current.example.com/webhook", "the confirmation names the URL it sends to"
      assert_not_includes confirmation, @delivery.endpoint_url

      assert_enqueued_jobs(1, only: Webhooks::Outgoing::DeliveryJob) { submit(form) }
      assert_equal 7, enqueued_jobs.last["expected_attempt_count"]
      assert enqueued_jobs.last["manual"]
      assert_equal "https://current.example.com/webhook", @delivery.reload.endpoint_url
      assert_redirected_to account_webhooks_outgoing_delivery_path(@delivery)
    end
  end

  test "members who can't update the endpoint aren't offered Redeliver" do
    with_member_permissions(DELIVERY_READ.merge("Webhooks::Outgoing::Endpoint" => "read")) do
      sign_in_member(role_ids: [])

      assert_nil redeliver_form
    end
  end

  test "people on another team can't redeliver" do
    sign_in_member(role_ids: [Role.admin.id], team: Team.create!(name: "Other team"))

    assert_no_enqueued_jobs(only: Webhooks::Outgoing::DeliveryJob) { redeliver }
    assert_response :not_found
  end

  test "redelivery to a deactivated endpoint is refused with an explanation" do
    sign_in_member(role_ids: [Role.admin.id])
    @endpoint.deactivate!

    assert_no_enqueued_jobs(only: Webhooks::Outgoing::DeliveryJob) { redeliver }
    assert_redirected_to account_webhooks_outgoing_delivery_path(@delivery)
    assert_match "Reactivate the endpoint", flash[:alert]
  end

  test "a resubmitted form from before the last attempt is refused" do
    sign_in_member(role_ids: [Role.admin.id])

    assert_no_enqueued_jobs(only: Webhooks::Outgoing::DeliveryJob) { redeliver(attempt_count: 6) }
    assert_match "another attempt since", flash[:alert]
  end

  test "an attempt count that isn't a number is refused like a page that is out of date" do
    sign_in_member(role_ids: [Role.admin.id])
    never_attempted = create_delivery(endpoint: @endpoint, event: create_event(team: @team, subject: @team))

    assert_no_enqueued_jobs(only: Webhooks::Outgoing::DeliveryJob) { redeliver(delivery: never_attempted, attempt_count: "abc") }
    assert_match "another attempt since", flash[:alert]
  end

  test "a JSON request gets the result instead of a redirect" do
    sign_in_member(role_ids: [Role.admin.id])

    assert_enqueued_jobs(1, only: Webhooks::Outgoing::DeliveryJob) { redeliver(format: :json) }
    assert_response :accepted
    assert_equal({"result" => "queued"}, response.parsed_body)

    redeliver(attempt_count: 6, format: :json)
    assert_response :conflict
    assert_equal({"result" => "changed"}, response.parsed_body)
  end
end
