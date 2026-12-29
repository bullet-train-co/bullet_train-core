# Bullet Train Outgoing Webhooks

Outgoing webhooks for Rails applications. Your models issue events, and the gem signs them and delivers them to the endpoints your users registered.

The gem is part of [Bullet Train](https://bullettrain.co), and also runs in a Rails application without it.

## What It Does
- Issues [`created`, `updated` and `deleted` events](../bullet_train/docs/webhooks/outgoing.md#default-event-types) for your models, plus any [custom events](../bullet_train/docs/webhooks/outgoing.md#custom-event-types) you define.
- [Delivers in background jobs](../bullet_train/docs/webhooks/outgoing/delivery.md) on a [dedicated queue](../bullet_train/docs/webhooks/outgoing/delivery.md#queues), with automatic retries and [manual redelivery](../bullet_train/docs/webhooks/outgoing/delivery.md#manual-redelivery).
- [Signs every request](../bullet_train/docs/webhooks/outgoing/signatures.md), and lets your users [rotate their secret](../bullet_train/docs/webhooks/outgoing/secrets.md#rotating-a-secret) without interrupting deliveries.
- [Delivers only to public addresses](../bullet_train/docs/webhooks/outgoing/destination-security.md), which protects your network from server-side request forgery.
- [Deactivates endpoints that keep failing](../bullet_train/docs/webhooks/outgoing/endpoint-deactivation.md), after emailing their owner.
- Keeps a delivery history that your users can browse, and [prunes it](../bullet_train/docs/webhooks/outgoing/delivery.md#delivery-history-retention) once you schedule the cleanup.
- In a Bullet Train application, includes [account pages and a REST API](../bullet_train/docs/webhooks/outgoing.md#introduction) for managing endpoints.

## Documentation
- [Outgoing Webhooks](../bullet_train/docs/webhooks/outgoing.md) is the overview, and links to a page for each topic above.
- [Using Outgoing Webhooks without Bullet Train](../bullet_train/docs/webhooks/outgoing/standalone.md) covers installing the gem in a plain Rails application.
- [Upgrade Guide](../bullet_train/docs/webhooks/outgoing/upgrading.md)
- [Changelog](CHANGELOG.md)

## License
The gem is available as open source under the terms of the [MIT License](https://opensource.org/licenses/MIT).
