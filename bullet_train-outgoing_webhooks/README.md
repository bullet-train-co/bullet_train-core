# Bullet Train Outgoing Webhooks

Outgoing webhooks for Rails applications. Your models issue events, and the gem signs them and delivers them to the endpoints your users registered.

The gem is part of [Bullet Train](https://bullettrain.co), and also runs in a Rails application without it.

## What It Does
- Issues `created`, `updated` and `deleted` events for your models, plus any custom events you define.
- Delivers in background jobs on a dedicated queue, with automatic retries and manual redelivery.
- Signs every request, and lets your users rotate their secret without interrupting deliveries.
- Delivers only to public addresses, which protects your network from server-side request forgery.
- Deactivates endpoints that keep failing, after emailing their owner.
- Keeps a delivery history that your users can browse, and prunes it once you schedule the cleanup.
- In a Bullet Train application, includes account pages and a REST API for managing endpoints.

## Documentation
- [Outgoing Webhooks](../bullet_train/docs/webhooks/outgoing.md) is the overview, and links to a page for each topic above.
- [Using Outgoing Webhooks Without Bullet Train](../bullet_train/docs/webhooks/outgoing/standalone.md) covers installing the gem in a plain Rails application.
- [Upgrade Guide](../bullet_train/docs/webhooks/outgoing/upgrading.md)
- [Changelog](CHANGELOG.md)

## License
The gem is available as open source under the terms of the [MIT License](https://opensource.org/licenses/MIT).
