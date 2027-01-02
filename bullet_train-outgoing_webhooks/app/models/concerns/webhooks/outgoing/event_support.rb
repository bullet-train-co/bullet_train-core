module Webhooks::Outgoing::EventSupport
  extend ActiveSupport::Concern

  included do
    # Bullet Train's Records::Base extends this on every model; standalone apps don't have it,
    # and `belongs_to :event_type` needs it because EventType is an ActiveHash.
    extend ActiveHash::Associations::ActiveRecordExtensions

    # Same behavior as `HasUuid` from bullet_train-has_uuid, which standalone apps don't have.
    after_initialize { self.uuid ||= SecureRandom.hex }

    belongs_to BulletTrain::OutgoingWebhooks.parent_association
    belongs_to :event_type, class_name: "Webhooks::Outgoing::EventType"
    belongs_to :subject, polymorphic: true
    has_many :deliveries, dependent: :destroy

    before_create do
      self.payload = generate_payload
    end
  end

  def generate_payload
    {
      event_id: uuid,
      event_type: event_type_id,
      subject_id: subject_id,
      subject_type: subject_type,
      data: data
    }
  end

  def event_type_name
    payload.dig("event_type")
  end

  def endpoints
    endpoints = send(BulletTrain::OutgoingWebhooks.parent_association).webhooks_outgoing_endpoints
    # A ping goes only to the endpoint it tests, regardless of what it or any other endpoint subscribes to.
    return endpoints.where(id: subject_id) if event_type_id == Webhooks::Outgoing::EventType::PING

    endpoints = endpoints.where(api_version: api_version).listening_for_event_type_id(event_type_id)

    case subject_type
    when "Scaffolding::AbsolutelyAbstract::CreativeConcept"
      endpoints.where(scaffolding_absolutely_abstract_creative_concept_id: [subject.id, nil])
    when "Scaffolding::CompletelyConcrete::TangibleThing"
      endpoints.where(scaffolding_absolutely_abstract_creative_concept_id: [subject.absolutely_abstract_creative_concept_id, nil])
    else
      endpoints
    end
  end

  # Creates at most one delivery per endpoint for this event and enqueues the new ones.
  # Calling it again, or from several processes at once, enqueues nothing extra.
  def deliver
    # Resolve the endpoints before locking: `with_lock` reloads the event, which drops the subject held in
    # memory, and the subject of a `deleted` event no longer exists in the database.
    endpoints = self.endpoints.to_a
    created_deliveries = []

    # Locking the event row serializes concurrent calls for this event, so the lookup below is
    # reliable even on databases that don't have the unique index yet (legacy duplicates, see
    # `rake bullet_train:outgoing_webhooks:enforce_unique_deliveries`). Once the index exists,
    # `create_or_find_by!` also resolves races with deliveries created outside this method.
    with_lock do
      endpoints.each do |endpoint|
        deliveries = endpoint.deliveries.canonical
        next if deliveries.exists?(event_id: id)

        delivery = deliveries.create_or_find_by!(event: self) do |new_delivery|
          new_delivery.endpoint_url = endpoint.url
        end
        created_deliveries << delivery if delivery.previously_new_record?
      end
    end

    # Enqueue after commit so the job can always load the delivery. If an enqueue fails, remove the deliveries
    # that have no job yet (none has an attempt), so calling this again creates and enqueues them.
    created_deliveries.each_with_index do |delivery, index|
      delivery.deliver_async
    rescue
      Webhooks::Outgoing::Delivery.where(id: created_deliveries[index..].map(&:id)).delete_all
      raise
    end
  end

  def label_string
    short_uuid
  end

  def short_uuid
    uuid.first(7)
  rescue
    "nil"
  end
end
