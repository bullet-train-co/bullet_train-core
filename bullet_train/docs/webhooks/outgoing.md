# Outgoing Webhooks

## Introduction

Webhooks allow users to register to be notified via an HTTP request when activity takes place in your application.

## Event Types

Bullet Train can deliver webhooks for any model. We call the model a webhook is being issued for the "subject". An "event type" is a subject plus an action. By default, every model includes `created`, `updated`, and `deleted` event types.

## Custom Event Types
You can make custom event types available for subscription by adding them to `config/models/webhooks/outgoing/event_types.yml`. For example:

```yaml
payment:
  - attempting
  - succeeded
  - failed
```

Once the event type is configured, you can make your code actually issue the webhook like so:

```ruby
payment.generate_webhook(:succeeded)
```

## Payloads

By default, a webhook's `data` is its subject's API serialization, so webhooks carry the same attributes as your REST API.

## Pings

An active endpoint receives a signed `ping` when it's registered, when its name, URL, API version or subscriptions change, and when it's reactivated. Only that endpoint receives the ping, regardless of subscriptions. The subject is the endpoint and `data` is `{}`. No settings or secrets are sent. Respond with a 2XX status. Pings appear in delivery history and follow the normal retry schedule.

Anyone who can update the endpoint can use **Send Ping** on its page or `POST /api/v1/webhooks/outgoing/endpoints/:id/ping`. The API returns `202` with the `event_id`, or `409` if the endpoint is deactivated. In a standalone application, call `endpoint.ping` to queue a ping and get the event back.

To turn off automatic pings without disabling manual ones, set `config.outgoing_webhooks[:automatic_pings_enabled] = false` in `config/application.rb`.

## Delivery

Bullet Train delivers webhooks in [background jobs](/docs/webhooks/outgoing/delivery#queues). By default, it [tries up to 10 times over about three days](/docs/webhooks/outgoing/delivery#retry-schedule), stopping at the first success. Users can [redeliver an event or a time range](/docs/webhooks/outgoing/delivery#manual-redelivery), including successful deliveries. Bullet Train keeps delivery history until you [schedule cleanup](/docs/webhooks/outgoing/delivery#delivery-history-retention).

## Security

- **[Signatures](/docs/webhooks/outgoing/signatures.md)**
- **[Secrets](/docs/webhooks/outgoing/secrets.md)**
- **[Destinations](/docs/webhooks/outgoing/destination-security.md)**

## Endpoint Deactivation
Endpoints whose deliveries keep failing are [deactivated automatically](/docs/webhooks/outgoing/endpoint-deactivation.md), after their team is warned by email.
