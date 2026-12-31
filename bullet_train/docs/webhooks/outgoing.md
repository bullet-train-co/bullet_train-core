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

## Delivery

Webhooks are [delivered asynchronously in a background job](/docs/webhooks/outgoing/delivery.md), and reattempted on a schedule when they fail. Users can manually reattempt failed deliveries. Delivery history is pruned on a schedule.

## Security

- **[Signatures](/docs/webhooks/outgoing/signatures.md)**
- **[Secrets](/docs/webhooks/outgoing/secrets.md)**
- **[Destinations](/docs/webhooks/outgoing/destination-security.md)**

## Endpoint Deactivation
Endpoints whose deliveries keep failing are [deactivated automatically](/docs/webhooks/outgoing/endpoint-deactivation.md), after their team is warned by email.
