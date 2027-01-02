class AddPayloadToWebhooksOutgoingEvents < ActiveRecord::Migration[5.2]
  def change
    add_column :webhooks_outgoing_events, :payload, (connection.adapter_name == "PostgreSQL") ? :jsonb : :json
  end
end
