require "test_helper"
require "sidekiq"
require "sidekiq/fetch"

class Webhooks::Outgoing::QueueTest < ActiveJob::TestCase
  setup do
    @team = Team.create!(name: "test-team")
    endpoint = Webhooks::Outgoing::Endpoint.create!(url: "https://example.com/webhook", name: "test", team: @team)
    event = Webhooks::Outgoing::Event.create!(team: @team, subject: @team, api_version: 1, payload: {})
    @delivery = Webhooks::Outgoing::Delivery.create!(endpoint: endpoint, event: event, endpoint_url: endpoint.url)
    @log = StringIO.new
  end

  test "deliveries are enqueued on the webhooks queue, and event generation stays on default" do
    assert_enqueued_with(job: Webhooks::Outgoing::GenerateJob, queue: "default") do
      Webhooks::Outgoing::GenerateJob.perform_later(@team, "created", [1])
    end
    assert_enqueued_with(job: Webhooks::Outgoing::DeliveryJob, queue: "webhooks") do
      Webhooks::Outgoing::DeliveryJob.perform_later(@delivery)
    end
  end

  test "the queues can be changed with config.outgoing_webhooks" do
    with_webhooks_config(delivery_queue: :low, generate_queue: :critical) do
      assert_enqueued_with(job: Webhooks::Outgoing::GenerateJob, queue: "critical") do
        Webhooks::Outgoing::GenerateJob.perform_later(@team, "created", [1])
      end
      assert_enqueued_with(job: Webhooks::Outgoing::DeliveryJob, queue: "low") do
        Webhooks::Outgoing::DeliveryJob.set(wait: 1.minute).perform_later(@delivery)
      end
    end
  end

  test "a Sidekiq process that already consumes the queue is left alone" do
    config = sidekiq_config(%w[critical default])
    config.capsule("webhooks") { |capsule| capsule.queues = %w[webhooks] }

    check_queues(config)

    assert_equal %w[critical default], fetch_order(config.default_capsule)
    assert_empty @log.string
  end

  test "a strict sidekiq.yml without the queue gets it right after default, with a warning" do
    config = sidekiq_config(%w[critical default mailers low action_mailbox_routing])

    check_queues(config)

    assert_equal %w[critical default webhooks mailers low action_mailbox_routing], fetch_order(config.default_capsule)
    assert_match(/enqueued on webhooks, but this Sidekiq process doesn't consume that queue.*added right after default/, @log.string)
  end

  test "a weighted sidekiq.yml without the queue gives it the weight of default" do
    config = sidekiq_config([["critical", 6], ["default", 3], ["low", 1]])

    check_queues(config)

    assert_equal [["critical", 6], ["default", 3], ["webhooks", 3], ["low", 1]], config.default_capsule.weights.to_a
    assert_equal :weighted, config.default_capsule.mode
  end

  test "a process that doesn't consume default, such as sidekiq -q critical, is left alone with a warning" do
    config = sidekiq_config(%w[critical])

    check_queues(config)

    assert_equal %w[critical], fetch_order(config.default_capsule)
    assert_match(/enqueued on webhooks, but this Sidekiq process doesn't consume that queue.*doesn't consume default either/, @log.string)
  end

  test "with the fallback disabled, a missing queue only logs a warning" do
    config = sidekiq_config(%w[critical default])

    with_webhooks_config(sidekiq_queue_fallback: false) { check_queues(config) }

    assert_equal %w[critical default], fetch_order(config.default_capsule)
    assert_match(/doesn't consume that queue/, @log.string)
    refute_match(/added/, @log.string)
  end

  test "the check runs at Sidekiq startup, after an embedded configuration has set its queues" do
    config = sidekiq_config(%w[default])
    # What the engine's `Sidekiq.configure_server` block does. `configure_embed` runs those blocks before the app's own.
    BulletTrain::OutgoingWebhooks::Engine.check_sidekiq_queues_at_startup(config)
    config.queues = %w[critical default low]
    assert_empty @log.string

    config[:lifecycle_events][:startup].each(&:call)

    assert_equal %w[critical default webhooks low], fetch_order(config.default_capsule)
  end

  test "a Sidekiq without capsule weights, such as 6.x or 7.0.0, gets a warning instead of a failed boot" do
    # Sidekiq 6.x yields the Sidekiq module, which has no capsules. Sidekiq 7.0.0's capsules have no weights or mode.
    sidekiq_6 = Struct.new(:logger).new(Logger.new(@log))
    sidekiq_7_0 = Struct.new(:logger, :capsules).new(Logger.new(@log), {"default" => Struct.new(:name, :queues).new("default", %w[default])})

    [sidekiq_6, sidekiq_7_0].each do |config|
      BulletTrain::OutgoingWebhooks::Engine.ensure_sidekiq_consumes(%w[default webhooks], config)
    end

    assert_equal 2, @log.string.scan("could not check this Sidekiq process's queues").size
  end

  private

  def sidekiq_config(queues)
    Sidekiq::Config.new.tap do |config|
      config.logger = Logger.new(@log)
      config.queues = queues
    end
  end

  def check_queues(config)
    queue_names = [Webhooks::Outgoing::GenerateJob, Webhooks::Outgoing::DeliveryJob].map { |job| job.new.queue_name }
    BulletTrain::OutgoingWebhooks::Engine.ensure_sidekiq_consumes(queue_names, config)
  end

  # The order a strict capsule's fetcher checks its queues in.
  def fetch_order(capsule)
    Sidekiq::BasicFetch.new(capsule).queues_cmd.map { |queue| queue.delete_prefix("queue:") }
  end
end
