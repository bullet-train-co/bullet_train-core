require "test_helper"

class Webhooks::Outgoing::TeamSupportTest < ActiveSupport::TestCase
  # Active Record calls mark_for_destruction for a nested `_destroy`.
  test "marking a team for destruction is left to Active Record and does not flag the team as being destroyed" do
    team = Team.create!(name: "Test team")

    team.mark_for_destruction

    assert team.marked_for_destruction?
    assert_not team.reload.being_destroyed?
  end
end
