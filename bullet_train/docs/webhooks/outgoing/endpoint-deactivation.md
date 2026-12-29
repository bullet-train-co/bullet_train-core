# Endpoint Deactivation

To prevent resource waste and improve system reliability, Bullet Train automatically deactivates webhook endpoints that consistently fail to receive deliveries. This helps handle situations where an endpoint URL goes down hard and stays down for an extended period, while still providing a reasonable grace period for temporary outages and recovery scenarios.

## Configuration
Automatic deactivation is on by default. To keep sending to endpoints however long they fail, turn it off in `config/environments/production.rb`:

```ruby
config.outgoing_webhooks[:automatic_endpoint_deactivation_enabled] = false
```

Optionally change when an endpoint is marked for deactivation and how long its grace period lasts:

```ruby
config.outgoing_webhooks[:automatic_endpoint_deactivation_settings] = {
  max_limit: 50,
  deactivation_in: 3.days
}
```

## How It Works

1. **Normal Operation**: Webhooks are delivered normally to healthy endpoints
2. **Endpoint Failure**: When an endpoint becomes unavailable, webhook deliveries begin failing
3. **Delivery Attempts**: New webhook deliveries (WD1, WD2, WD3, etc.) are attempted but fail and trigger reattempts
4. **Exhaustion Tracking**: After ~25 hours, WD1 exhausts its reattempts and increments the endpoint's failed deliveries counter to 1
5. **Counter Increment**: As other delivery attempts become exhausted, the failed counter continues to increment
6. **Deactivation Mark**: Once the counter reaches the maximum threshold (`max_limit` config), the endpoint transitions to the "marked for deactivation" state
7. **Grace Period**: Additional deliveries may still be attempted for 3 days after the endpoint is marked for deactivation. The period can be configured with `deactivation_in` config.
8. **Final Deactivation**: After the `deactivation_in` grace period (3 days by default), the next delivery attempt to become exhausted will trigger the endpoint to be deactivated.
9. **Next Deliveries**: All future deliveries will be ignored and no attempt will be created. However, `deliveries` will still be created for debugging purposes and to ensure that the webhook was triggered.

## Recovery

If any delivery is successfully delivered before the endpoint is deactivated (indicating the endpoint URL has recovered), the system will:
- Reset the endpoint's failed deliveries counter to 0
- Unmark the endpoint for deactivation
- Resume normal webhook delivery operations

## Notification Emails
Bullet Train emails the team's primary contact, the admin who signed up first, when an endpoint is marked for deactivation and again when it is deactivated. To send the emails to someone else, override `notification_recipients` on `Webhooks::Outgoing::Endpoint`. To change where the email's button links, override `notification_url`.

## Activating and Deactivating by Hand
A deactivated endpoint gets no deliveries until someone activates it again, which also starts its failure tracking over. People who can manage the endpoint use **Activate** and **Deactivate** on its page. API clients use `POST /api/v1/webhooks/outgoing/endpoints/:id/activate` and `POST /api/v1/webhooks/outgoing/endpoints/:id/deactivate`.
