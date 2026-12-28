require "test_helper"

class Webhooks::Incoming::BulletTrainWebhookTest < ActiveSupport::TestCase
  # This suite's app doesn't load bullet_train-outgoing_webhooks, like an app that turned its API off with
  # `BulletTrain::OutgoingWebhooks.bundled_api = false`, so there's no event to check the webhook against.
  test "a webhook stays unverified when the app has no outgoing webhooks API" do
    # Outside tests, where verify_authenticity checks the event. Only `test?` changes, so config read now isn't affected.
    Rails.env.define_singleton_method(:test?) { false }
    assert_equal false, Webhooks::Incoming::BulletTrainWebhook.new(data: {"event_id" => "abc"}).verify_authenticity
  ensure
    Rails.env.singleton_class.remove_method(:test?)
  end
end
