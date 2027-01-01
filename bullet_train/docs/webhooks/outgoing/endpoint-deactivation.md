# Endpoint Deactivation

Bullet Train warns the team before it stops sending webhooks to an endpoint that keeps failing.

## Configuration
Automatic deactivation is on by default. To keep sending to endpoints however long they fail, turn it off:

```ruby
# config/application.rb
config.outgoing_webhooks[:automatic_endpoint_deactivation_enabled] = false
```

Optionally change when an endpoint is marked for deactivation and how long its grace period lasts:

```ruby
# config/application.rb
config.outgoing_webhooks[:automatic_endpoint_deactivation_settings] = {
  max_limit: 50,
  deactivation_in: 3.days
}
```

## How It Works

1. A delivery counts as one failure only after its last automatic attempt fails. The [default retry schedule](/docs/webhooks/outgoing/delivery#retry-schedule) allows 10 attempts over about three days. `Retry-After` can extend that time.
2. After 50 consecutive failed deliveries (`max_limit`), Bullet Train marks the endpoint for deactivation and emails the team. The endpoint keeps receiving delivery attempts.
3. The grace period (`deactivation_in`, three days by default) starts when Bullet Train marks the endpoint. Once it ends, the next delivery to exhaust its attempts triggers deactivation.
4. While the endpoint is inactive, Bullet Train records new deliveries in the history without attempting to send them.

## Recovery

Any successful delivery, including a [ping](/docs/webhooks/outgoing#pings), resets the failure count and cancels pending deactivation.

## Notification Emails
The team's primary contact, the admin who signed up first, is emailed when an endpoint is marked for deactivation and again when it is deactivated. To send the emails to someone else, override `notification_recipients` on `Webhooks::Outgoing::Endpoint`. To change where the email's button links, override `notification_url`.

## Activating and Deactivating by Hand
On the endpoints list, click **Activate** or **Deactivate** next to the endpoint. Reactivating an endpoint resets its failure count and sends a ping unless automatic pings are disabled.

API clients use `POST /api/v1/webhooks/outgoing/endpoints/:id/activate` and `POST /api/v1/webhooks/outgoing/endpoints/:id/deactivate`.
