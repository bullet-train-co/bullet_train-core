require "test_helper"

class Webhooks::Outgoing::EndpointValidationTest < ActiveSupport::TestCase
  setup do
    @team = Team.create!(name: "test-team")
    @endpoint = Webhooks::Outgoing::Endpoint.create!(team: @team, name: "test", url: "https://example.com/webhook")
  end

  # Event generation builds `Api::V#{api_version}::ApplicationController`, so an unknown version breaks it for the team.
  test "the API version must be one the app supports" do
    assert @endpoint.update(api_version: 1)
    assert_not @endpoint.update(api_version: 999)
    assert_includes @endpoint.errors.attribute_names, :api_version
    assert_equal 1, @endpoint.reload.api_version
  end

  test "the creative concept must belong to the endpoint's team" do
    own_concept = @team.scaffolding_absolutely_abstract_creative_concepts.create!(name: "Ours")
    other_concept = Team.create!(name: "other-team").scaffolding_absolutely_abstract_creative_concepts.create!(name: "Theirs")

    assert_not @endpoint.update(scaffolding_absolutely_abstract_creative_concept_id: other_concept.id)
    assert_includes @endpoint.errors.attribute_names, :scaffolding_absolutely_abstract_creative_concept_id
    assert @endpoint.update(scaffolding_absolutely_abstract_creative_concept_id: own_concept.id)
    assert @endpoint.update(scaffolding_absolutely_abstract_creative_concept_id: nil)
  end

  # An unknown event type never matches an event, so the endpoint would silently receive nothing for it.
  test "event types must exist, and an empty list still listens for everything" do
    assert @endpoint.update(event_type_ids: ["membership.created", "membership.deleted"])
    assert_equal %w[membership.created membership.deleted], @endpoint.event_types.map(&:id)

    assert_not @endpoint.update(event_type_ids: ["membership.created", "membership.exploded"])
    assert_includes @endpoint.errors.attribute_names, :event_type_ids
    assert_match "membership.exploded", @endpoint.errors.full_messages.to_sentence
    assert_equal %w[membership.created membership.deleted], @endpoint.reload.event_type_ids

    # A multiple select submits a blank entry next to the chosen ones.
    assert @endpoint.update(event_type_ids: ["", "membership.created"])
    assert @endpoint.update(event_type_ids: [])
  end

  # Deactivation saves the endpoint, so it must keep working for rows stored before these checks existed.
  test "an endpoint saved with values these checks reject can still be deactivated" do
    other_concept = Team.create!(name: "other-team").scaffolding_absolutely_abstract_creative_concepts.create!(name: "Theirs")
    @endpoint.update_columns(api_version: 999, scaffolding_absolutely_abstract_creative_concept_id: other_concept.id, event_type_ids: ["no-such-thing.created"])

    @endpoint.reload.deactivate!

    assert @endpoint.reload.deactivated?
  end
end
