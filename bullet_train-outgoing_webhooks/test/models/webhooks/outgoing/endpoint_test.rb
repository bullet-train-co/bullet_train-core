require "test_helper"

class Webhooks::Outgoing::EndpointTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  setup do
    @team = Team.create!(name: "test-team")
  end

  test "a ping goes only to its own endpoint, even with subscriptions and a second endpoint listening for everything" do
    listener = @team.webhooks_outgoing_endpoints.create!(name: "All events", url: "https://example.com/all")
    url = "https://example.com/test"
    stub_request(:post, url).to_return(status: 204)
    endpoint = nil
    with_webhooks_config(automatic_pings_enabled: true) do
      perform_enqueued_jobs do
        endpoint = @team.webhooks_outgoing_endpoints.create!(name: "Filtered", url: url, event_type_ids: ["membership.created"])
      end
    end

    delivery = endpoint.deliveries.sole
    assert delivery.delivered?
    event = delivery.event
    assert_equal "ping", event.event_type.id
    assert_equal endpoint.api_version, event.api_version
    assert_equal({"event_id" => event.uuid, "event_type" => "ping", "subject_type" => "Webhooks::Outgoing::Endpoint",
                  "subject_id" => endpoint.id, "data" => {}}, event.payload)
    assert_requested :post, url, body: event.payload.to_json, times: 1
    assert_not_includes endpoint.valid_event_types.map(&:id), "ping"
    assert_no_enqueued_jobs(only: Webhooks::Outgoing::DeliveryJob) { event.deliver }
    assert_empty listener.deliveries
  end

  test "committed setting changes and reactivation ping, but bookkeeping, no-ops and inactive endpoints don't" do
    endpoint = @team.webhooks_outgoing_endpoints.create!(name: "Test", url: "https://example.com/old")
    with_webhooks_config(automatic_pings_enabled: true) do
      endpoint.update!(url: "https://example.com/new", name: "New")
      assert_equal "https://example.com/new", endpoint.deliveries.sole.endpoint_url
      endpoint.update!(event_type_ids: ["membership.created"])
      assert_equal 2, endpoint.events.count

      assert_no_difference -> { Webhooks::Outgoing::Event.count } do
        endpoint.update!(name: "New")
        endpoint.mark_for_deactivation!
        endpoint.deactivate!
        endpoint.update!(name: "While inactive")
        assert_nil endpoint.ping
      end
      endpoint.reactivate!
      assert_equal 3, endpoint.events.where(event_type_id: "ping").count
    end
  end

  test "#event_types accepts and returns existent EventTypes" do
    valid_event_type = Webhooks::Outgoing::EventType.all.first
    endpoint = Webhooks::Outgoing::Endpoint.create!(
      url: "https://example.com/webhook",
      name: "test",
      team: @team,
      event_type_ids: [valid_event_type.id]
    )
    assert endpoint.persisted?
    assert_equal [valid_event_type.id], endpoint.event_types.map(&:id)
  end

  test "new endpoints get the newest API version, and version 1 in a locale without the gem's translations" do
    assert_equal 1, Webhooks::Outgoing::Endpoint.new.api_version

    available_locales = I18n.available_locales
    I18n.available_locales = available_locales + [:es]
    I18n.with_locale(:es) do
      endpoint = Webhooks::Outgoing::Endpoint.create!(url: "https://example.com/webhook", name: "test", team: @team)
      assert_equal 1, endpoint.api_version
    end
  ensure
    I18n.available_locales = available_locales
  end

  test "#create rejects event types that don't exist" do
    endpoint = Webhooks::Outgoing::Endpoint.new(
      url: "https://example.com/webhook",
      name: "test",
      team: @team,
      event_type_ids: ["membership.created", "no-such-thing.created"]
    )
    assert_not endpoint.save
    assert_equal ["Event Types include event types that don't exist: no-such-thing.created"], endpoint.errors.full_messages
  end

  test "#create generates webhook_secret" do
    endpoint = Webhooks::Outgoing::Endpoint.create!(
      url: "https://example.com/webhook",
      name: "test-auto-secret",
      team: @team
    )

    assert_not_nil endpoint.webhook_secret
    assert_equal 64, endpoint.webhook_secret.length
  end

  test "#rotate_webhook_secret! changes the webhook secret" do
    endpoint = Webhooks::Outgoing::Endpoint.create!(url: "https://example.com/webhook", name: "test", team: @team)

    old_secret = endpoint.webhook_secret
    endpoint.rotate_webhook_secret!

    assert_not_equal old_secret, endpoint.webhook_secret
    assert_equal 64, endpoint.webhook_secret.length
  end

  test "secrets are not included in as_json or to_json" do
    endpoint = Webhooks::Outgoing::Endpoint.create!(url: "https://example.com/webhook", name: "test", team: @team)

    assert_not endpoint.as_json.key?("webhook_secret")
    assert_not_includes endpoint.to_json, endpoint.webhook_secret
    assert_not endpoint.as_json(except: [:name]).key?("webhook_secret")
  end

  test "new secrets use the configured prefix and existing secrets are kept" do
    endpoint = Webhooks::Outgoing::Endpoint.create!(url: "https://example.com/webhook", name: "test", team: @team)
    old_secret = endpoint.webhook_secret
    Rails.configuration.outgoing_webhooks[:webhook_secret_prefix] = "whsec_"

    assert_equal old_secret, endpoint.reload.webhook_secret
    endpoint.rotate_webhook_secret!
    assert_match(/\Awhsec_\h{64}\z/, endpoint.webhook_secret)
  ensure
    Rails.configuration.outgoing_webhooks[:webhook_secret_prefix] = nil
  end

  test "#webhook_secret_visibility shows the full secret only to managers, right after create or rotate" do
    endpoint = Webhooks::Outgoing::Endpoint.new

    assert_equal :masked, endpoint.webhook_secret_visibility(can_manage: false)
    assert_equal :masked, endpoint.webhook_secret_visibility(can_manage: false, just_revealed: true)
    assert_equal :masked, endpoint.webhook_secret_visibility(can_manage: true)
    assert_equal :full, endpoint.webhook_secret_visibility(can_manage: true, just_revealed: true)
  end

  test "the last 4 characters are stored on create and rotation, and older rows fall back to the secret" do
    endpoint = Webhooks::Outgoing::Endpoint.create!(url: "https://example.com/webhook", name: "test", team: @team)
    stored = -> { Webhooks::Outgoing::Endpoint.where(id: endpoint.id).pick(:webhook_secret_last4) }

    assert_equal endpoint.webhook_secret.last(4), stored.call
    endpoint.rotate_webhook_secret!
    assert_equal endpoint.webhook_secret.last(4), stored.call
    assert_equal "…#{endpoint.webhook_secret.last(4)}", endpoint.masked_webhook_secret

    endpoint.update_column(:webhook_secret_last4, nil)
    assert_equal endpoint.webhook_secret.last(4), endpoint.reload.webhook_secret_last4
  end

  test "endpoint URLs are validated when saved" do
    ["foo", "ftp://example.com/webhook", "http://user:pw@example.com/webhook", "https://example.com:6379/webhook",
      "https://127.0.0.1/webhook", "http://[::1]/", "https://localhost/webhook", "http://exa mple.com", "https://"].each do |url|
      endpoint = Webhooks::Outgoing::Endpoint.new(url: url, name: "test", team: @team)
      refute endpoint.valid?, "#{url} should be invalid"
      assert endpoint.errors[:url].any?, "#{url} should have a url error"
    end

    with_webhooks_config(resolver: ->(_) { ["10.0.0.1"] }) do
      endpoint = Webhooks::Outgoing::Endpoint.new(url: "https://internal.example.com/webhook", name: "test", team: @team)
      refute endpoint.valid?
    end

    with_webhooks_config(resolver: ->(_) { raise Resolv::ResolvError, "no address" }) do
      endpoint = Webhooks::Outgoing::Endpoint.new(url: "https://nxdomain.example.com/webhook", name: "test", team: @team)
      refute endpoint.valid?
    end

    assert Webhooks::Outgoing::Endpoint.new(url: "https://example.com/webhook", name: "test", team: @team).valid?
  end

  test "an endpoint whose stored URL is no longer allowed can still be rotated, deactivated, reactivated and renamed" do
    # URLs saved before an upgrade can fail today's checks: an internal address, or a host that stopped resolving.
    ["http://127.0.0.1:6379/", "https://gone.example.com/webhook"].each do |stored_url|
      endpoint = Webhooks::Outgoing::Endpoint.create!(url: "https://example.com/webhook", name: "test", team: @team)
      endpoint.update_column(:url, stored_url)
      endpoint.reload

      lookups = 0
      with_webhooks_config(resolver: ->(_) {
        lookups += 1
        raise Resolv::ResolvError, "no address"
      }) do
        endpoint.rotate_webhook_secret!
        endpoint.mark_for_deactivation!
        endpoint.deactivate!
        endpoint.reactivate!
        endpoint.update!(name: "renamed")
      end

      assert_equal 0, lookups, "saves that don't change the URL don't resolve it"
      endpoint.reload
      assert_equal "renamed", endpoint.name
      assert endpoint.active?
      assert_equal stored_url, endpoint.url
    end
  end

  test "changing an endpoint's URL is checked like creating one" do
    endpoint = Webhooks::Outgoing::Endpoint.create!(url: "https://example.com/webhook", name: "test", team: @team)

    refute endpoint.update(url: "https://127.0.0.1/webhook")
    assert endpoint.errors[:url].any?

    with_webhooks_config(resolver: ->(_) { ["10.0.0.1"] }) do
      refute endpoint.update(url: "https://internal.example.com/webhook")
    end

    assert_equal "https://example.com/webhook", endpoint.reload.url
  end

  test "a blank URL gets one error" do
    endpoint = Webhooks::Outgoing::Endpoint.new(url: "", name: "test", team: @team)
    refute endpoint.valid?
    assert_equal ["can't be blank"], endpoint.errors[:url]
  end

  test "URL errors say whether a URL is invalid, can't be resolved, or isn't allowed" do
    resolver = ->(hostname) { (hostname == "nxdomain.example.com") ? raise(Resolv::ResolvError, "no address") : [TEST_PUBLIC_IP] }
    with_webhooks_config(resolver: resolver) do
      {
        "http://exa mple.com" => [:invalid_uri, "is not a valid uri"],
        "foo" => [:invalid_uri, "is not a valid uri"],
        "https://nxdomain.example.com/webhook" => [:unresolvable_uri, "could not be resolved"],
        "https://127.0.0.1/webhook" => [:not_allowed_uri, "is not an allowed uri"]
      }.each do |url, (error, message)|
        endpoint = Webhooks::Outgoing::Endpoint.new(url: url, name: "test", team: @team)
        refute endpoint.valid?, url
        assert_equal [{error: error}], endpoint.errors.details[:url], url
        assert_equal [message], endpoint.errors[:url], url
      end
    end
  end

  test "the allow_unsafe_destinations opt-out skips the URL check on save in development only" do
    with_webhooks_config(allow_unsafe_destinations: true) do
      with_env("development") do
        assert Webhooks::Outgoing::Endpoint.new(url: "http://127.0.0.1:3000/webhook", name: "test", team: @team).valid?
      end
      %w[test production].each do |env|
        with_env(env) do
          refute Webhooks::Outgoing::Endpoint.new(url: "http://127.0.0.1:3000/webhook", name: "test", team: @team).valid?, env
        end
      end
    end
  end
end
