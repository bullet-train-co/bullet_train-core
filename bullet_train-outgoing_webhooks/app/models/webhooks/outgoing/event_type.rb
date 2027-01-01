# Bullet Train apps define ApplicationHash; standalone apps use ActiveHash directly.
class Webhooks::Outgoing::EventType < (defined?(::ApplicationHash) ? ::ApplicationHash : ActiveHash::Base)
  PING = "ping"

  self.data = (YAML.load_file("#{Rails.root}/config/models/webhooks/outgoing/event_types.yml") || {}).map do |topic, events|
    events.map { |event| (event == "crud") ? ["created", "updated", "deleted"] : event }.flatten.map { |event| {id: "#{topic}.#{event}"} }
  end.flatten + [{id: PING}]

  def label_string
    name
  end

  def name
    id
  end
end
