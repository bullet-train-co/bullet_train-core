# Changelog

Changes to `bullet_train-outgoing_webhooks`. Earlier releases are in the [GitHub releases](https://github.com/bullet-train-co/bullet_train-core/releases) of bullet_train-core.

## Unreleased

Run the [install generator and migrate](../bullet_train/docs/webhooks/outgoing/upgrading.md#4-run-the-install-generator-and-migrate) to keep delayed retries in delivery history until their schedule ends.

- Requests now carry [Standard Webhooks signatures](../bullet_train/docs/webhooks/outgoing/signatures.md#standard-webhooks) alongside the existing headers. Receivers can use the same secret.
- Active endpoints receive a signed [`ping`](../bullet_train/docs/webhooks/outgoing.md#pings) on registration, configuration changes and reactivation. Users can also send a ping from the endpoint page or API. Set `config.outgoing_webhooks[:automatic_pings_enabled] = false` to send only manual pings.
- The default [retry schedule](../bullet_train/docs/webhooks/outgoing/delivery.md#retry-schedule) now allows 10 attempts over about three days, up from 7 in about 25 hours. Apps can override it with `config.outgoing_webhooks[:reattempt_schedule]`. A failed response's `Retry-After` header can extend the wait up to 24 hours without adding attempts.
- Users can [redeliver a successful event or a time range](../bullet_train/docs/webhooks/outgoing/delivery.md#manual-redelivery). The range form starts in the team's time zone. A background job finds matching deliveries and excludes successes unless the user selects them.
- The endpoint page offers **Rotate Secret** and **Revoke Previous Secret** as separate steps.
- Outgoing webhooks now support SQLite with JSON functions and MySQL 8.0.13 or later alongside PostgreSQL.

## 1.47.0

Upgrading an existing application takes several steps. Follow the [Upgrade Guide](../bullet_train/docs/webhooks/outgoing/upgrading.md).

Settings written as `config.outgoing_webhooks[...]` go in `config/application.rb` or a file in `config/environments`. Settings written as `BulletTrain::OutgoingWebhooks.…` go in an initializer.

### Destination security (breaking)
- Endpoint URLs are always checked: when an endpoint is saved with a new or changed URL, and again before every delivery attempt. `BulletTrain::OutgoingWebhooks.advanced_hostname_security` is ignored and logs a deprecation warning when assigned.
- Deliveries go only to public addresses. `config.outgoing_webhooks[:allowed_cidrs]` makes exceptions and wins over `config.outgoing_webhooks[:blocked_cidrs]`. Cloud metadata addresses can never be allowed.
- Only `https` is allowed in production, and only the ports in `config.outgoing_webhooks[:allowed_ports]` (80 and 443 by default). URLs with credentials are validation errors.
- The connection is pinned to a checked address, and redirects are never followed.
- Environment proxies aren't used. Set `config.outgoing_webhooks[:proxy]` to deliver through one.
- `BulletTrain::OutgoingWebhooks.http_verify_mode` is ignored outside development and test.
- Hostnames are resolved with the system resolver. The authoritative-nameserver lookup is opt-in with `config.outgoing_webhooks[:resolver] = :authoritative`.
- `_allowed_uri?` is removed, and `allowed_uri?` is no longer consulted before deliveries. Override `check_destination`, or set `config.outgoing_webhooks[:custom_allow_callback]` and `config.outgoing_webhooks[:custom_block_callback]`.
- The application refuses to boot on an invalid `resolver`, `dns_timeout`, `proxy`, `allowed_cidrs` or `blocked_cidrs` key of `config.outgoing_webhooks`, or an `allowed_cidrs` entry broader than a `/16` (IPv4) or a `/48` (IPv6).
- New `config.outgoing_webhooks[:allow_unsafe_destinations]` turns the checks off, in development only.

### Queue, timeouts and response limits
- **Breaking:** `DeliveryJob` runs on a new `webhooks` queue, which your workers have to consume. `GenerateJob` stays on `default`. New `delivery_queue`, `generate_queue` and `sidekiq_queue_fallback` keys of `config.outgoing_webhooks`.
- Each attempt has open, read and write timeouts (5, 10 and 10 seconds) and an overall limit of 15 seconds. A 2XX response that doesn't finish in time still counts as delivered.
- Only the first 4 KB of a response body is read and stored.

### Delivery history, deduplication and retention
- A unique index keeps an event to one delivery per endpoint, also when `Event#deliver` is called for the same event from two processes at once.
- New `Webhooks::Outgoing::DeliveryHistoryCleanupJob` and `prune_delivery_history` rake task delete old delivery history. Nothing is pruned until an application schedules one of them.
- Earlier attempts keep their stored attempt numbers. Before, every attempt showed the current number.
- The endpoint page's delivery list is paginated, newest first.
- `Delivery#max_attempts` now returns 7: the first attempt plus one retry per delay in the schedule.
- **Breaking:** the translation key `webhooks/outgoing/deliveries.show.section` is now `section_html`.

### Manual redelivery
- New Redeliver button on deliveries that haven't been delivered, for anyone who can update the endpoint. It sends the same event to the endpoint's current URL, and doesn't use up one of the delivery's automatic attempts.

### Webhook secrets
- **Breaking:** a secret is shown once, after create or rotate, in the UI and the API. Afterwards everyone sees only its last 4 characters. `Endpoint#as_json` no longer includes it.
- **Breaking:** rotating a secret is authorized. It needs `manage` (or `rotate_secret`) on the endpoint.
- Secrets are encrypted at rest on Rails 8.1 or later when Active Record encryption keys exist. Otherwise they stay in plaintext, and the application logs a warning at boot.
- Rotating keeps the previous secret valid for 24 hours, with actions to revoke it early or restore it.
- New opt-in `config.outgoing_webhooks[:webhook_secret_prefix]`, such as `"whsec_"`.
- Secret changes publish a `webhook_secret_changed.outgoing_webhooks` notification.

### Signatures
- New endpoints sign with the current method, in the same `-Signature` header: `v2=<hex>` over the event ID, timestamp and body.
- Existing endpoints keep the legacy signature, byte for byte, until someone upgrades them from their page or with `POST /api/v1/webhooks/outgoing/endpoints/:id/upgrade_signature`. There is no downgrade, and the legacy method isn't deprecated.
- `Signature.verify_request` verifies both methods, and can reject replayed event IDs.
- Deprecated: accepting timestamps more than 60 seconds in the future. They still verify, with a deprecation warning, and will be rejected in the next major version.

### Endpoints
- **Breaking:** automatic endpoint deactivation is on by default. An endpoint's owner is emailed when it is marked for deactivation, and again when it is deactivated.
- **Breaking:** an endpoint can't be saved with event types that don't exist, an API version the application doesn't offer, or a creative concept from another team. These are checked only when the value changes, so existing endpoints keep working.
- New API actions `activate`, `deactivate` and `rotate_secret` on an endpoint.
- Deactivation emails go to `Endpoint#notification_recipients` and link to `Endpoint#notification_url`, which can both be overridden.
- Fixed: markup in an endpoint's name ran as script in the delivery page title.
- Fixed: concurrent failures could send the deactivation emails twice, and reactivating through the API kept the old failure count.
- Fixed: deleting an endpoint deleted its history one row at a time and left the team's listener cache stale.
- Fixed: delivery and attempt pages linked to actions with no routes, and the endpoint form ignored the API version select.

### Standalone use and the install generator
- The gem runs in a Rails application without the rest of Bullet Train, with endpoints and events owned by any model, such as `User`.
- New `bin/rails generate bullet_train:outgoing_webhooks:install` writes the webhook migrations an application doesn't have yet. In an application without Bullet Train, it also writes the tables' migrations, an initializer and `event_types.yml`.
- The bundled account pages and API can be turned off with `BulletTrain::OutgoingWebhooks.bundled_account_ui` and `BulletTrain::OutgoingWebhooks.bundled_api`.
- New model hook `outgoing_webhook_data(api_version)` decides what a webhook sends. It uses `api_attributes` when present, so Bullet Train models are unchanged.
- **Breaking:** `Team#mark_for_destruction` is Active Record's own method again. Call `flag_as_being_destroyed` to set `being_destroyed`.
- **Breaking:** for a `BulletTrain::OutgoingWebhooks.parent_class` other than `Team`, the API paths move from `/api/v1/teams/:team_id/…` to `/api/v1/<parents>/:<parent>_id/…`, and the gem no longer draws the parent's own account routes.
- `Team#primary_contact` returns the admin who signed up first. Before, a team with several admins got an arbitrary one.
- `active_hash` is a declared dependency.
