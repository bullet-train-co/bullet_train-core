json.extract! endpoint,
  :id,
  BulletTrain::OutgoingWebhooks.parent_association.to_s.foreign_key.to_sym,
  :url,
  :name,
  :event_type_ids,
  :deactivation_limit_reached_at,
  :deactivated_at,
  :consecutive_failed_deliveries,
  # 🚅 super scaffolding will insert new fields above this line.
  :created_at,
  :updated_at

# "current" or "legacy". Read-only: new endpoints always use the current method; a legacy endpoint changes only
# through POST .../upgrade_signature.
json.signature_method endpoint.signature_method_label
json.signature_upgraded_at endpoint.signature_upgraded_at if endpoint.has_attribute?(:signature_upgraded_at)

# Identifies the secret without revealing it.
json.webhook_secret_last4 endpoint.webhook_secret_last4

# The secret itself is returned only once: in the response that creates the endpoint and in the one that rotates its
# secret, so clients that set endpoints up through the API can store it.
json.webhook_secret endpoint.webhook_secret if endpoint.previously_new_record? || @reveal_webhook_secret
