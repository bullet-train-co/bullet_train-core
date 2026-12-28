require "test_helper"

class Webhooks::Outgoing::EndpointMailerTest < ActionMailer::TestCase
  setup do
    @team = Team.create!(name: "Test Team")
    @user = User.create!(
      email: "test@example.com",
      password: "password"
    )
    @team.memberships.create!(user: @user, role_ids: [Role.admin.id])
    @endpoint = Webhooks::Outgoing::Endpoint.create!(
      name: "Test Endpoint",
      url: "https://example.com/webhook",
      team: @team,
      deactivation_limit_reached_at: Time.current
    )
  end

  test "deactivation_limit_reached email" do
    email = Webhooks::Outgoing::EndpointMailer.deactivation_limit_reached(@endpoint)

    assert_emails 1 do
      email.deliver_now
    end

    assert_equal [@user.email], email.to
    assert_equal email.subject, "Webhook Endpoint Failure Limit Reached - Test Endpoint"
  end

  test "deactivated email" do
    email = Webhooks::Outgoing::EndpointMailer.deactivated(@endpoint)

    assert_emails 1 do
      email.deliver_now
    end

    assert_equal [@user.email], email.to
    assert_equal email.subject, "Webhook Endpoint Deactivated - Test Endpoint"
  end

  ACTIONS = %i[deactivation_limit_reached deactivated]

  test "both emails go to the endpoint's notification_recipients, which an app can override" do
    def @endpoint.notification_recipients = ["billing@example.com", "ops@example.com"]

    ACTIONS.each do |action|
      email = Webhooks::Outgoing::EndpointMailer.public_send(action, @endpoint)
      assert_emails(1) { email.deliver_now }
      assert_equal ["billing@example.com", "ops@example.com"], email.to, action
    end
  end

  test "an owner that isn't a team gets its formatted address, else its email, else its email_address" do
    with_formatted_address = Struct.new(:formatted_email_address, :email).new("Ops <ops@example.com>", "ignored@example.com")
    with_email = Struct.new(:email).new("owner@example.com")
    # A User from Rails' authentication generator.
    with_email_address = Struct.new(:email_address).new("signed-up@example.com")

    ACTIONS.each do |action|
      def @endpoint.team = @owner
      @endpoint.instance_variable_set(:@owner, with_formatted_address)
      assert_equal ["ops@example.com"], Webhooks::Outgoing::EndpointMailer.public_send(action, @endpoint).to, action
      @endpoint.instance_variable_set(:@owner, with_email)
      assert_equal ["owner@example.com"], Webhooks::Outgoing::EndpointMailer.public_send(action, @endpoint).to, action
      @endpoint.instance_variable_set(:@owner, with_email_address)
      assert_equal ["signed-up@example.com"], Webhooks::Outgoing::EndpointMailer.public_send(action, @endpoint).to, action
    end
  end

  test "no recipient sends no email and raises nothing" do
    [nil, "", [], [nil, ""]].each do |recipients|
      @endpoint.define_singleton_method(:notification_recipients) { recipients }
      ACTIONS.each do |action|
        assert_emails(0) { Webhooks::Outgoing::EndpointMailer.public_send(action, @endpoint).deliver_now }
      end
    end

    @endpoint.define_singleton_method(:team) { nil }
    @endpoint.singleton_class.remove_method(:notification_recipients)
    assert_nil @endpoint.notification_recipients
  end

  test "with several admins, a team's emails go to the admin who signed up first" do
    founder = User.create!(email: "founder@example.com", password: "password", created_at: 3.years.ago)
    @team.memberships.create!(user: founder, user_email: founder.email, role_ids: [Role.admin.id])

    ACTIONS.each do |action|
      assert_equal ["founder@example.com"], Webhooks::Outgoing::EndpointMailer.public_send(action, @endpoint).to, action
    end
  end

  test "a team without admins gets no email instead of a failed job" do
    endpoint = Webhooks::Outgoing::Endpoint.create!(name: "Orphan", url: "https://example.com/webhook", team: Team.create!(name: "No Admins"))

    assert_nil endpoint.notification_recipients
    assert_emails(0) do
      endpoint.notify_deactivation_limit_reached
      endpoint.notify_deactivated
      perform_enqueued_jobs
    end
  end

  test "the button links to the endpoint's account page when the app has that route" do
    ACTIONS.each do |action|
      body = Webhooks::Outgoing::EndpointMailer.public_send(action, @endpoint).body.encoded
      assert_includes body, "http://localhost:3000/account/webhooks/outgoing/endpoints/#{@endpoint.to_param}", action
    end
  end

  test "the button links to the endpoint's notification_url, which an app can point at its own page or drop" do
    def @endpoint.notification_url(routes) = routes.account_webhooks_outgoing_endpoint_url(self, anchor: "reactivate")

    ACTIONS.each do |action|
      body = Webhooks::Outgoing::EndpointMailer.public_send(action, @endpoint).body.encoded
      assert_includes body, "href=\"http://localhost:3000/account/webhooks/outgoing/endpoints/#{@endpoint.to_param}#reactivate\"", action
    end

    def @endpoint.notification_url(routes) = nil

    ACTIONS.each do |action|
      body = Webhooks::Outgoing::EndpointMailer.public_send(action, @endpoint).body.encoded
      assert_not_includes body, "/account/webhooks/outgoing/endpoints/", action
    end
  end
end
