class AddEventTypeIdsToWebhooksOutgoingEndpoints < ActiveRecord::Migration[6.1]
  def change
    type = (connection.adapter_name == "PostgreSQL") ? :jsonb : :json
    default = %w[Mysql2 Trilogy].include?(connection.adapter_name) ? -> { "(JSON_ARRAY())" } : []
    add_column :webhooks_outgoing_endpoints, :event_type_ids, type, default: default
  end
end
