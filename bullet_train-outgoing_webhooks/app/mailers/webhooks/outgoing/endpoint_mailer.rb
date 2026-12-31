class Webhooks::Outgoing::EndpointMailer < ApplicationMailer
  def deactivation_limit_reached(endpoint)
    notify(endpoint)
  end

  def deactivated(endpoint)
    notify(endpoint)
  end

  private

  def notify(endpoint)
    @endpoint = endpoint
    to = Array(endpoint.notification_recipients).compact_blank
    if to.empty?
      Rails.logger.warn { "Webhooks::Outgoing::EndpointMailer##{action_name}: endpoint #{endpoint.id} has no notification recipients, skipping" }
      return
    end

    set_values(endpoint)
    @endpoint_url = endpoint.notification_url(self)

    mail(
      to: to,
      subject: I18n.t("webhooks.outgoing.endpoint_mailer.#{action_name}.subject", endpoint_name: endpoint.name)
    )
  end

  def set_values(endpoint)
    default_from = self.class.default[:from]
    @values ||= {
      endpoint_name: endpoint.name,
      endpoint_events: endpoint.event_type_ids.join(", "),
      app_name: I18n.t("application.name", default: (Rails.application.class.module_parent_name || Rails.application.class.name).titleize),
      support_email: I18n.t("application.support_email", default: (default_from if default_from.is_a?(String)))
    }
  end
end
