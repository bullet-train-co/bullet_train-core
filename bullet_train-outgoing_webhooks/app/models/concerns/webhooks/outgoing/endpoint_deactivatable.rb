module Webhooks::Outgoing::EndpointDeactivatable
  extend ActiveSupport::Concern

  # The engine's defaults, for apps whose settings hash leaves one of them out.
  AUTOMATIC_DEACTIVATION_DEFAULTS = {max_limit: 50, deactivation_in: 3.days}.freeze

  included do
    # Reactivating starts failure tracking over, also when the API sets `deactivated_at` to nil.
    before_save :reset_failure_tracking, if: -> { will_save_change_to_deactivated_at?(to: nil) }
  end

  def active?
    deactivated_at.nil?
  end

  def deactivated?
    deactivated_at.present?
  end

  def marked_for_deactivation?
    deactivation_limit_reached_at.present? && deactivated_at.nil?
  end

  def reset_failed_deliveries_tracking!
    update_columns(deactivation_limit_reached_at: nil, consecutive_failed_deliveries: 0)
  end

  # Deactivating a deactivated endpoint, or reactivating an active one, succeeds without a change.
  def deactivate!
    return true if deactivated?

    update!(deactivated_at: Time.current)
  end

  def mark_for_deactivation!
    return if marked_for_deactivation?
    return if deactivated?

    update!(deactivation_limit_reached_at: Time.current)
  end

  def reactivate!
    return true unless deactivated?

    update!(deactivated_at: nil, deactivation_limit_reached_at: nil, consecutive_failed_deliveries: 0)
  end

  def handle_exhausted_delivery_attempts
    return unless BulletTrain::OutgoingWebhooks::Engine.config.outgoing_webhooks[:automatic_endpoint_deactivation_enabled]

    # Deliveries to one endpoint can fail at the same time in several workers. The lock reloads the endpoint and makes
    # them take turns, so each failure is counted and each email is sent once.
    with_lock do
      next if deactivated?

      increment!(:consecutive_failed_deliveries)

      # If the endpoint is marked for deactivation, we check if the cooling-off period (deactivation_in setting) has passed.
      # If so, we mark it as deactivated.
      if should_be_deactivated?
        deactivate!
        notify_deactivated
      elsif should_be_marked_for_deactivation?
        mark_for_deactivation!
        notify_deactivation_limit_reached
      end
    end
  end

  def should_be_deactivated?
    return false unless marked_for_deactivation?
    return false if deactivated?

    deactivation_limit_reached_at <= automatic_deactivation_setting(:deactivation_in).ago
  end

  def should_be_marked_for_deactivation?
    return false if deactivated?
    return false if marked_for_deactivation?

    max_limit = automatic_deactivation_setting(:max_limit)
    consecutive_failed_deliveries >= max_limit
  end

  # Who gets this endpoint's deactivation emails: the owner's `formatted_email_address` (a Bullet Train team's
  # primary contact), else its `email`, else its `email_address` (a User from Rails' authentication generator), else
  # nobody. Override it on Webhooks::Outgoing::Endpoint to send elsewhere, such as a billing contact or several
  # addresses. Returning nil, "" or [] sends no email.
  def notification_recipients
    owner = send(BulletTrain::OutgoingWebhooks.parent_association)
    owner.try(:formatted_email_address) || owner.try(:email) || owner.try(:email_address)
  end

  # The page that deactivation emails link to: the endpoint's account page when the engine's account routes are drawn,
  # else no link. `routes` has the app's URL helpers with the mailer's host, so an app with its own UI can override
  # this, such as with `routes.webhook_endpoint_url(self)`. Returning nil leaves the link out.
  def notification_url(routes)
    routes.account_webhooks_outgoing_endpoint_url(self) if routes.respond_to?(:account_webhooks_outgoing_endpoint_url)
  end

  def notify_deactivation_limit_reached
    Webhooks::Outgoing::EndpointMailer.deactivation_limit_reached(self).deliver_later
  end

  def notify_deactivated
    Webhooks::Outgoing::EndpointMailer.deactivated(self).deliver_later
  end

  def automatic_deactivation_setting(key)
    settings = BulletTrain::OutgoingWebhooks::Engine.config.outgoing_webhooks[:automatic_endpoint_deactivation_settings] || {}
    settings.fetch(key) { AUTOMATIC_DEACTIVATION_DEFAULTS.fetch(key) }
  end

  def reset_failure_tracking
    self.deactivation_limit_reached_at = nil
    self.consecutive_failed_deliveries = 0
  end
end
