require "test_helper"

class Webhooks::Outgoing::EndpointsMenuItemTest < ActionView::TestCase
  # Bullet Train's account menu renders this partial in every app, including one that turned the bundled UI off.
  test "the account menu item renders nothing when the bundled account UI is off, since its routes aren't drawn" do
    BulletTrain::OutgoingWebhooks.bundled_account_ui = false
    assert_empty render(partial: "account/webhooks/outgoing/endpoints/menu_item").strip
  ensure
    BulletTrain::OutgoingWebhooks.bundled_account_ui = true
  end
end
