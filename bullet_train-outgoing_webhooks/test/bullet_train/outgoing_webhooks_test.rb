require "test_helper"
require "minitest/mock"
require "open3"

class BulletTrain::OutgoingWebhooksTest < ActiveSupport::TestCase
  test "it has a version number" do
    refute_nil BulletTrain::OutgoingWebhooks::VERSION
  end

  test "the account routes nest under the owner without drawing routes to the owner's own controller" do
    # Load the app's routes before changing the owner, or a lazy load would draw them for this owner.
    Rails.application.routes.routes.size
    parent_class = BulletTrain::OutgoingWebhooks.parent_class
    BulletTrain::OutgoingWebhooks.parent_class = "User"
    routes = ActionDispatch::Routing::RouteSet.new
    Rails.application.stub(:routes, -> { routes }) { load BulletTrain::OutgoingWebhooks::Engine.root.join("config/routes.rb") }
    controllers = routes.routes.map { |route| route.defaults[:controller] }.uniq

    assert_includes controllers, "account/webhooks/outgoing/endpoints"
    refute_includes controllers, "account/users"
  ensure
    BulletTrain::OutgoingWebhooks.parent_class = parent_class
  end

  def validate!(overrides = {})
    BulletTrain::OutgoingWebhooks.validate_configuration!(Rails.configuration.outgoing_webhooks.merge(overrides))
  end

  test "validate_configuration! accepts the default settings and every kind of resolver" do
    assert_nothing_raised { BulletTrain::OutgoingWebhooks.validate_configuration! }
    [:system, :authoritative, ->(_hostname) {}, proc { |_hostname| }, ->(*) {}, method(:puts)].each do |resolver|
      assert_nothing_raised { validate!(resolver: resolver) }
    end
  end

  test "validate_configuration! accepts only an ordered list of positive, finite retry delays" do
    [[], [20, 5.minutes]].each { |schedule| validate!(reattempt_schedule: schedule) }
    [false, 10, [0], [-1.second], [1, "2"], [Float::INFINITY]].each do |schedule|
      error = assert_raises(ArgumentError) { validate!(reattempt_schedule: schedule) }
      assert_includes error.message, "reattempt_schedule"
    end
  end

  test "validate_configuration! rejects a resolver it can't call with a hostname" do
    [:sytem, "system", ->(_hostname, _family) {}, -> {}, Object.new].each do |resolver|
      error = assert_raises(ArgumentError) { validate!(resolver: resolver) }
      assert_match(/\[:resolver\]/, error.message)
    end
  end

  test "validate_configuration! checks dns_timeout and proxy, and doesn't print the proxy password" do
    [0, -1, "3"].each do |timeout|
      assert_raises(ArgumentError) { validate!(dns_timeout: timeout) }
    end

    ["proxy.internal:3128", "socks5://proxy.internal:1080", "http://", "https://user:hunter2@proxy.internal:3128"].each do |proxy|
      error = assert_raises(ArgumentError) { validate!(proxy: proxy) }
      assert_match(/\[:proxy\]/, error.message)
      refute_includes error.message, "hunter2"
    end
    assert_nothing_raised { validate!(proxy: "http://user:hunter2@proxy.internal:3128") }
  end

  test "validate_configuration! rejects allowed_cidrs entries that are too broad or invalid, and invalid blocked_cidrs" do
    error = assert_raises(ArgumentError) { validate!(allowed_cidrs: %w[10.20.30.0/24 10.0.0.0/8]) }
    assert_match(/\[:allowed_cidrs\] entry "10\.0\.0\.0\/8" is too broad/, error.message)

    error = assert_raises(ArgumentError) { validate!(allowed_cidrs: %w[internal]) }
    assert_match(/\[:allowed_cidrs\] entry "internal" is not a valid IP address or range/, error.message)

    error = assert_raises(ArgumentError) { validate!(blocked_cidrs: %w[10.0.0.0/8 bogus]) }
    assert_match(/\[:blocked_cidrs\] entry "bogus" is not a valid IP address or range/, error.message)

    assert_nothing_raised { validate!(allowed_cidrs: %w[10.20.30.0/24 fd12:3456:789a::/48], blocked_cidrs: %w[93.184.215.0/24]) }
  end

  test "a setting that can't work stops the app from booting" do
    script = <<~RUBY
      require_relative "test/dummy/config/application"
      Rails.application.config.outgoing_webhooks[:resolver] = :sytem
      Rails.application.initialize!
    RUBY
    output, status = Open3.capture2e(RbConfig.ruby, "-e", script, chdir: File.expand_path("../..", __dir__))
    refute status.success?, output
    assert_match(/config\.outgoing_webhooks\[:resolver\]/, output)
  end

  test "http_verify_mode outside development and test is ignored with a warning" do
    deprecator = BulletTrain::OutgoingWebhooks.deprecator
    BulletTrain::OutgoingWebhooks.stub(:http_verify_mode, OpenSSL::SSL::VERIFY_NONE) do
      with_env("production") { assert_deprecated(/http_verify_mode is ignored/, deprecator) { validate! } }
      with_env("development") { assert_not_deprecated(deprecator) { validate! } }
    end
  end

  test "automatic endpoint deactivation is on unless the app turns it off" do
    assert_equal true, BulletTrain::OutgoingWebhooks::Engine.config.outgoing_webhooks[:automatic_endpoint_deactivation_enabled]

    endpoint = Webhooks::Outgoing::Endpoint.create!(team: Team.create!(name: "test-team"), name: "test", url: "https://example.com/webhook")
    endpoint.handle_exhausted_delivery_attempts
    assert_equal 1, endpoint.reload.consecutive_failed_deliveries, "a delivery that used every attempt counts toward deactivation"
  end

  test "assigning advanced_hostname_security warns that it is ignored" do
    assert_deprecated(/advanced_hostname_security is ignored/, BulletTrain::OutgoingWebhooks.deprecator) do
      BulletTrain::OutgoingWebhooks.advanced_hostname_security = true
    end
  end
end
