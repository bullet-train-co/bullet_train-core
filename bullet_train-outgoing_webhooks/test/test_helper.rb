# Configure Rails Environment
ENV["RAILS_ENV"] = "test"

require "simplecov"
SimpleCov.start

require_relative "../test/dummy/config/environment"
ActiveRecord::Migrator.migrations_paths = [File.expand_path("../test/dummy/db/migrate", __dir__)]
require "rails/test_help"

require "setup/active_record"
require "setup/endpoints"
require "webmock/minitest"
require "minitest/mock"

# Tests never use live DNS: every hostname resolves to one public address unless a test overrides the resolver.
TEST_PUBLIC_IP = "93.184.215.14"
Rails.configuration.outgoing_webhooks[:resolver] = ->(_hostname) { [TEST_PUBLIC_IP] }
# Most tests build their own exact delivery history. The ping tests opt in and the standalone apps use the default.
Rails.configuration.outgoing_webhooks[:automatic_pings_enabled] = false

module OutgoingWebhooksConfigHelper
  # Temporarily merges settings into `config.outgoing_webhooks` for the duration of the block.
  def with_webhooks_config(overrides)
    config = Rails.configuration.outgoing_webhooks
    original = config.dup
    config.merge!(overrides)
    yield
  ensure
    config.replace(original)
  end

  # Runs the block as if the app ran in the named Rails environment.
  def with_env(name, &block)
    Rails.stub(:env, ActiveSupport::EnvironmentInquirer.new(name), &block)
  end
end
ActiveSupport::TestCase.include OutgoingWebhooksConfigHelper

# Load fixtures from the engine
if ActiveSupport::TestCase.respond_to?(:fixture_path=)
  ActiveSupport::TestCase.fixture_path = File.expand_path("fixtures", __dir__)
  ActionDispatch::IntegrationTest.fixture_path = ActiveSupport::TestCase.fixture_path
  ActiveSupport::TestCase.file_fixture_path = ActiveSupport::TestCase.fixture_path + "/files"
  ActiveSupport::TestCase.fixtures :all
end

require_relative "../../test_support/minitest_reporters"
