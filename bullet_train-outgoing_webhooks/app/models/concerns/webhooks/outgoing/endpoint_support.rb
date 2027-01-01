module Webhooks::Outgoing::EndpointSupport
  extend ActiveSupport::Concern
  include Webhooks::Outgoing::UriFiltering

  included do
    belongs_to BulletTrain::OutgoingWebhooks.parent_association

    # Bullet Train's Super Scaffolding example model, which apps without it don't have.
    if "Scaffolding::AbsolutelyAbstract::CreativeConcept".safe_constantize
      belongs_to :scaffolding_absolutely_abstract_creative_concept, optional: true, class_name: "Scaffolding::AbsolutelyAbstract::CreativeConcept"

      def creative_concepts
        team.scaffolding_absolutely_abstract_creative_concepts
      end
    end

    # Deleted in bulk, attempts first: deliveries and attempts have no destroy callbacks that matter.
    has_many :deliveries, class_name: "Webhooks::Outgoing::Delivery", dependent: :delete_all, foreign_key: :endpoint_id
    before_destroy :delete_delivery_attempts, prepend: true
    has_many :events, -> { distinct }, through: :deliveries

    scope :listening_for_event_type_id, ->(event_type_id) {
      case connection.adapter_name
      when "SQLite"
        where("json_array_length(event_type_ids) = 0 OR EXISTS (SELECT 1 FROM json_each(event_type_ids) WHERE value = ?)", event_type_id.to_s)
      when "Mysql2", "Trilogy"
        where("JSON_LENGTH(event_type_ids) = 0 OR JSON_CONTAINS(event_type_ids, ?)", event_type_id.to_s.to_json)
      else
        where("event_type_ids @> ? OR event_type_ids = '[]'::jsonb", event_type_id.to_s.to_json)
      end
    }

    validates :name, presence: true

    before_validation { url&.strip! }
    before_validation :generate_webhook_secret, on: :create
    before_save :set_webhook_secret_last4, if: :will_save_change_to_webhook_secret?

    # New endpoints always use the current signature method, whatever was assigned. After that the column is read-only:
    # the only change is the one-way `upgrade_signature!` from legacy, and nothing moves an endpoint back to legacy.
    before_validation :use_current_signature, on: :create
    attr_readonly :signature_version

    validates :url, presence: true
    # Only a new or changed URL is checked here, so endpoints saved before a policy change can still be
    # deactivated, reactivated, renamed and rotated. Every delivery attempt checks the URL again anyway.
    validates :url, allowed_uri: true, allow_blank: true, if: :will_save_change_to_url?
    validates :webhook_secret, presence: true
    # Checked only when they change, so deactivation can still save rows stored before these checks.
    validates :api_version, inclusion: {in: ->(endpoint) { endpoint.valid_api_versions }}, if: :api_version_changed?
    # Endpoint tables without the creative concept column skip this check.
    validate :creative_concept_belongs_to_team, if: -> { will_save_change_to_attribute?(:scaffolding_absolutely_abstract_creative_concept_id) }
    # An event type that doesn't exist would never match an event.
    validate :event_types_exist, if: -> { will_save_change_to_attribute?(:event_type_ids) }

    # On by default whenever Active Record encryption keys exist; see SecretEncryption.enabled?.
    if BulletTrain::OutgoingWebhooks::SecretEncryption.enabled?
      encrypts_webhook_secrets
    else
      guard_webhook_secrets_against_ciphertext
    end

    after_initialize do
      self.event_type_ids ||= []
      # The API versions are listed with the endpoint form's translations; a locale without them gets version 1.
      self.api_version ||= I18n.t("webhooks/outgoing/endpoints.fields.api_version.options", default: {}).keys.last || 1
    end

    after_save :touch_parent
    # The parent caches which API versions have listening endpoints under its cache key.
    after_destroy :touch_parent, unless: :destroyed_by_association

    # Ping only after registration, changes to the endpoint settings or reactivation. Recording a failure,
    # for example, must never trigger another delivery.
    after_commit on: %i[create update] do
      settings = %w[name url api_version event_type_ids scaffolding_absolutely_abstract_creative_concept_id deactivated_at]
      if Rails.configuration.outgoing_webhooks.fetch(:automatic_pings_enabled, true) && saved_changes.keys.intersect?(settings)
        ping
      end
    end
  end

  def valid_event_types
    Webhooks::Outgoing::EventType.where.not(id: Webhooks::Outgoing::EventType::PING)
  end

  # Pings use the normal delivery history, signature and retries. Never serialize the endpoint's settings or secrets.
  def ping
    return unless persisted? && active?

    owner = send(BulletTrain::OutgoingWebhooks.parent_association)
    event = owner.webhooks_outgoing_events.create!(event_type_id: Webhooks::Outgoing::EventType::PING,
      subject: self, data: {}, api_version: api_version)
    event.deliver
    event
  end

  # The versions the endpoint form offers, or version 1 when the current locale doesn't list them.
  def valid_api_versions
    versions = I18n.t("webhooks/outgoing/endpoints.fields.api_version.options", default: {}).keys.map { |version| version.to_s.to_i }
    versions.presence || [1]
  end

  def creative_concept_belongs_to_team
    return if scaffolding_absolutely_abstract_creative_concept_id.nil?
    return if creative_concepts.exists?(id: scaffolding_absolutely_abstract_creative_concept_id)

    errors.add(:scaffolding_absolutely_abstract_creative_concept_id, :invalid)
  end

  # An empty list listens for every event type.
  def event_types_exist
    unknown = Array(event_type_ids).map(&:to_s).reject(&:blank?) - valid_event_types.map { |event_type| event_type.id.to_s }
    errors.add(:event_type_ids, :unknown_event_types, event_types: unknown.to_sentence) if unknown.any?
  end

  def event_types
    Webhooks::Outgoing::EventType.where(id: event_type_ids)
  end

  # Two primary key lookups bound the snapshot. Leave the range scan and the individual jobs to the worker,
  # even when this endpoint has years of history.
  def redeliver_events(from:, to:, include_delivered: false, requested_by: nil)
    raise ArgumentError, "The start must precede the end" unless from && to && from < to
    return unless active?

    Webhooks::Outgoing::BulkRedeliveryJob.perform_later(self, from: from, to: to,
      include_delivered: include_delivered, requested_by: requested_by,
      last_delivery_id: Webhooks::Outgoing::Delivery.maximum(:id).to_i,
      last_attempt_id: Webhooks::Outgoing::DeliveryAttempt.maximum(:id).to_i) ||
      raise(ActiveJob::EnqueueError, "Redelivery for endpoint #{id} wasn't enqueued")
  end

  def delete_delivery_attempts
    Webhooks::Outgoing::DeliveryAttempt.where(delivery_id: deliveries.select(:id)).delete_all
  end

  def touch_parent
    send(BulletTrain::OutgoingWebhooks.parent_association).touch
  end

  class_methods do
    # Columns that hold signing secrets. Encrypted together when `encrypt_webhook_secrets` is on.
    def webhook_secret_attributes
      %i[webhook_secret previous_webhook_secret]
    end

    # Non-deterministic: nothing looks endpoints up by secret, and deterministic encryption would reveal which
    # endpoints share a secret. Raises before Rails 8.1, where `support_unencrypted_data` here wouldn't keep existing
    # plaintext secrets readable (see SecretEncryption::MINIMUM_RAILS_VERSION).
    def encrypts_webhook_secrets
      BulletTrain::OutgoingWebhooks::SecretEncryption.ensure_supported_rails!
      encrypts(*webhook_secret_attributes,
        support_unencrypted_data: Rails.configuration.outgoing_webhooks.fetch(:support_unencrypted_webhook_secrets, true))
      guard_webhook_secrets_against_ciphertext
    end

    # Never sign with ciphertext. With `support_unencrypted_data`, Rails returns a value it can't decrypt (wrong or
    # missing key) as the raw ciphertext; and if encryption is off (keys removed, or the setting turned off before
    # running the decrypt task) the column is read as-is. Receivers would then reject every webhook silently, so fail
    # loudly instead. Defined whether or not encryption is on, so it also covers the second case.
    def guard_webhook_secrets_against_ciphertext
      webhook_secret_attributes.each do |attribute|
        define_method(attribute) do
          value = super()
          if value.present? && BulletTrain::OutgoingWebhooks::SecretEncryption.encrypted?(value)
            raise ActiveRecord::Encryption::Errors::Decryption,
              "#{self.class.name}##{attribute} could not be decrypted with the configured keys"
          end
          value
        end
      end
    end

    # A new random secret: 32 bytes (256 bits) from `SecureRandom`, hex encoded, after the optional
    # `webhook_secret_prefix` (for example "whsec_") that lets secret scanners recognize leaked secrets.
    def new_webhook_secret
      "#{Rails.configuration.outgoing_webhooks[:webhook_secret_prefix]}#{SecureRandom.hex(32)}"
    end
  end

  LAST4_LENGTH = 4

  def generate_webhook_secret
    self.webhook_secret ||= self.class.new_webhook_secret
  end

  # Replaces the secret with a new one. For `overlap` (default `webhook_secret_rotation_overlap`), the old secret is
  # kept as `previous_webhook_secret` and deliveries are signed with both, so receivers can switch over without
  # rejecting webhooks. Pass `overlap: 0` to revoke the old secret immediately, e.g. after a leak. Rotating again
  # during an overlap drops the oldest secret right away.
  #
  # Skips validations so a secret can always be rotated, even if the endpoint's stored URL no longer passes
  # the URL checks.
  def rotate_webhook_secret!(overlap: Rails.configuration.outgoing_webhooks[:webhook_secret_rotation_overlap], rotated_by: nil)
    overlap = overlap.to_i
    with_lock do
      previous = webhook_secret
      self.webhook_secret = self.class.new_webhook_secret
      self.previous_webhook_secret = overlap.positive? ? previous : nil
      self.previous_webhook_secret_expires_at = overlap.positive? ? Time.current + overlap : nil
      self.webhook_secret_rotated_at = Time.current
      self.webhook_secret_rotated_by_id = rotated_by&.id
      save!(validate: false)
    end
    instrument_webhook_secret_change(:rotated, rotated_by, overlap: overlap)
    true
  end

  # Undoes the last rotation while its overlap is still running: the previous secret becomes current again and the
  # newer one is kept as previous until the same expiry, so receivers already using it keep working.
  def rollback_webhook_secret!(rotated_by: nil)
    with_lock do
      return false unless previous_webhook_secret_active?
      self.webhook_secret, self.previous_webhook_secret = previous_webhook_secret, webhook_secret
      self.webhook_secret_rotated_at = Time.current
      self.webhook_secret_rotated_by_id = rotated_by&.id
      save!(validate: false)
    end
    instrument_webhook_secret_change(:rolled_back, rotated_by)
    true
  end

  # Ends the overlap now: deliveries stop being signed with the previous secret.
  def revoke_previous_webhook_secret!(rotated_by: nil)
    with_lock do
      return false if previous_webhook_secret.nil?
      self.previous_webhook_secret = nil
      self.previous_webhook_secret_expires_at = nil
      save!(validate: false)
    end
    instrument_webhook_secret_change(:previous_revoked, rotated_by)
    true
  end

  # The column check keeps deliveries signing with the current secret between upgrading the gem and running the
  # migration that adds secret rotation.
  def previous_webhook_secret_active?
    has_attribute?(:previous_webhook_secret) && previous_webhook_secret.present? && previous_webhook_secret_expires_at&.future?
  end

  # Secrets deliveries are signed with right now: the current one first, then the previous one during an overlap.
  def active_signing_secrets
    [webhook_secret, (previous_webhook_secret if previous_webhook_secret_active?)].compact
  end

  # A secret is shown in full only once: on the page (or in the API response) right after the endpoint is created or
  # its secret rotated, and only to people who can manage the endpoint. Everywhere else it's `masked_webhook_secret`.
  # There is deliberately no way to view an existing secret again; rotate it instead.
  def webhook_secret_visibility(can_manage:, just_revealed: false)
    (can_manage && just_revealed) ? :full : :masked
  end

  # The last characters of the secret, stored in their own non-secret column so pages and the API can identify a
  # secret without reading it. Rows written before the column existed fall back to the secret itself.
  def webhook_secret_last4
    self[:webhook_secret_last4].presence || webhook_secret&.last(LAST4_LENGTH)
  end

  # Audit trail for secret changes. Subscribe to `webhook_secret_changed.outgoing_webhooks` to record them elsewhere.
  # The payload never contains a secret.
  def instrument_webhook_secret_change(action, actor, **details)
    payload = {action: action, endpoint_id: id, actor_id: actor&.id, actor_type: actor&.class&.name}.merge(details)
    ActiveSupport::Notifications.instrument("webhook_secret_changed.outgoing_webhooks", payload)
    Rails.logger.info("[outgoing_webhooks] webhook secret #{action} " + payload.except(:action).map { |k, v| "#{k}=#{v}" }.join(" "))
  end

  def masked_webhook_secret
    last4 = webhook_secret_last4
    "…#{last4}" if last4.present?
  end

  # Keep secrets out of `as_json`/`to_json` (and anything else built on `serializable_hash`). The API returns the
  # secret explicitly, once, from its jbuilder view.
  def serializable_hash(options = nil)
    options = options ? options.dup : {}
    options[:except] = Array(options[:except]).map(&:to_s) + %w[webhook_secret previous_webhook_secret]
    super
  end

  # The signature method used for this endpoint's deliveries. Endpoints keep the legacy method if the column hasn't
  # been migrated yet, so upgrading the gem before running its migrations never changes what receivers get.
  def signature_method
    signature_version_stored? ? signature_version : BulletTrain::OutgoingWebhooks::Signature::LEGACY
  end

  def legacy_signature?
    signature_method == BulletTrain::OutgoingWebhooks::Signature::LEGACY
  end

  # "current" or "legacy", for pages and the API.
  def signature_method_label
    legacy_signature? ? "legacy" : "current"
  end

  # One-way: moves a legacy endpoint to the current signature method and records when and by whom. Its receiver must
  # verify the current method first. There is no way back. Attempts still to be sent (queued or retrying) sign with
  # the method the endpoint has when each attempt is sent. Returns false if the endpoint already uses it.
  def upgrade_signature!(upgraded_by: nil)
    return false unless signature_version_stored?

    upgraded = with_lock do
      next false unless legacy_signature?
      attributes = {signature_version: BulletTrain::OutgoingWebhooks::Signature::CURRENT, signature_upgraded_at: Time.current,
                    signature_upgraded_by_id: upgraded_by&.id}
      # `signature_version` is read-only for `save`/`update_column`, so write it directly.
      self.class.where(id: id).update_all(attributes)
      true
    end
    return false unless upgraded

    reload
    instrument_webhook_secret_change(:signature_upgraded, upgraded_by)
    true
  end

  private

  def signature_version_stored?
    has_attribute?(:signature_version)
  end

  def use_current_signature
    self.signature_version = BulletTrain::OutgoingWebhooks::Signature::CURRENT if signature_version_stored?
  end

  def set_webhook_secret_last4
    self.webhook_secret_last4 = webhook_secret&.last(LAST4_LENGTH)
  end
end
