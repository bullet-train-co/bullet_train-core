### Changes

#### Unreleased: outgoing webhooks (`bullet_train-outgoing_webhooks`)
Outgoing webhooks get secure-by-default destination checks, a dedicated queue with timeouts, deduplicated and prunable delivery history, manual redelivery, protected, encrypted and rotatable secrets, a stronger signature for new endpoints, automatic deactivation of failing endpoints, and an install generator that also sets the gem up outside Bullet Train. Start with "Upgrading"; the sections after it describe each change.

##### Upgrading
1. **Before deploying, find the endpoints that will stop receiving deliveries.** Endpoint URLs must now use `https` in production, resolve only to public addresses and use an allowed port. Run the console snippet under "Destination Security" in `bullet_train/docs/webhooks/outgoing.md`, and add `allowed_cidrs` or `allowed_ports` entries for receivers you need to keep.
2. **Replace the settings that are gone.** Drop `advanced_hostname_security`. Move any `_allowed_uri?` or `allowed_uri?` override to `check_destination` or the `custom_allow_callback` and `custom_block_callback` settings. If you deliver through an environment proxy, set `config.outgoing_webhooks[:proxy]`. For a receiver on localhost in development, set `config.outgoing_webhooks[:allow_unsafe_destinations] = true`.
3. **Add the `webhooks` queue to your workers.** A Sidekiq process that consumes `default` picks it up by itself and logs a warning until you add it. Other job backends that list their queues must add it, or deliveries stop without a warning.
4. **Run `bin/rails generate bullet_train:outgoing_webhooks:install`, then `bin/rails db:migrate`.** The generator writes the migrations your app doesn't have yet. Deliveries to existing endpoints keep going out between the deploy and the migrations, but creating endpoints and rotating secrets fail until they have run. The new migrations are:
   - `20261119000001_add_duplicate_of_id_to_webhooks_outgoing_deliveries`
   - `20261119000002_add_unique_index_to_webhooks_outgoing_deliveries`
   - `20261119000003_add_retention_indexes_to_webhooks_outgoing`
   - `20261119235959_add_webhook_secret_last4_to_webhooks_outgoing_endpoints`
   - `20261120000001_add_secret_rotation_to_webhooks_outgoing_endpoints`
   - `20261120000002_add_signature_version_to_webhooks_outgoing_endpoints`
   - `20261228000001_add_manual_to_webhooks_outgoing_delivery_attempts`
5. **If the unique-index migration prints a duplicates warning,** it skipped the index. Run `bin/rails bullet_train:outgoing_webhooks:deduplicate_deliveries` (a dry run; add `CONFIRM=1` to apply it), then `bin/rails bullet_train:outgoing_webhooks:enforce_unique_deliveries`. No rows are deleted.
6. **Encrypt existing webhook secrets,** if your app is on Rails 8.1 and has Active Record encryption keys: run `DRY_RUN=1 bin/rails bullet_train:outgoing_webhooks:encrypt_webhook_secrets`, then again without `DRY_RUN`, then set `config.outgoing_webhooks[:support_unencrypted_webhook_secrets] = false`. Other apps only get a warning at boot.
7. **Tell your users** that an existing secret can no longer be viewed (anyone who lost theirs rotates it), and that endpoints whose deliveries keep failing are now deactivated automatically, with an email to the team's primary contact before and after. To keep sending to failing endpoints, set `config.outgoing_webhooks[:automatic_endpoint_deactivation_enabled] = false`.
8. **Check your own code for what changed underneath it:**
   - Endpoints can no longer be saved with event types that don't exist, and API clients that send them get a 422.
   - If you override the translation `webhooks/outgoing/deliveries.show.section`, rename the key to `section_html`.
   - If you call `team.mark_for_destruction` to set `being_destroyed`, call `flag_as_being_destroyed` instead.
   - If your `parent_class` isn't `Team`, the API paths move from `/api/v1/teams/:team_id/…` to `/api/v1/<parents>/:<parent>_id/…`, and the gem no longer draws the parent's own account routes.
9. **Optional:** schedule `Webhooks::Outgoing::DeliveryHistoryCleanupJob` to prune old delivery history (nothing is pruned until you do), and set `config.outgoing_webhooks[:event_verification_future_tolerance_seconds] = 60` in apps that verify these webhooks.

Receivers of existing endpoints need no change: their secrets and signatures stay exactly as they are. Endpoints created from now on sign with the current method (`v2=`), which `BulletTrain::OutgoingWebhooks::Signature.verify_request` verifies along with the legacy one.

##### Destination security (breaking)
- Endpoint URLs are now always checked for SSRF, when an endpoint is saved with a new or changed URL and before every delivery. `BulletTrain::OutgoingWebhooks.advanced_hostname_security` is ignored, and assigning it logs a deprecation warning.
- Only `https` is allowed in production (`http` only in development and test), and only the ports in `config.outgoing_webhooks[:allowed_ports]` (80 and 443 by default; in the test environment, loopback hosts may use any port, for system tests' test servers). URLs with credentials, hostnames with empty labels, and URLs that don't parse are validation errors.
- Hostnames are resolved with the system resolver (A and AAAA), which waits at most `dns_timeout` seconds. Every address must pass `allowed_cidrs`/`blocked_cidrs`, and the connection is pinned to a checked address, trying the next one if it can't be reached, with TLS verification on the hostname. DNS failures fail validation with "could not be resolved" and are recorded as failed attempts without calling `audit_callback`. Redirects are never followed.
- Environment proxies aren't used. Set `config.outgoing_webhooks[:proxy]` to deliver through one.
- `BulletTrain::OutgoingWebhooks.http_verify_mode` is ignored outside development and test.
- The authoritative-nameserver lookup is opt-in: `config.outgoing_webhooks[:resolver] = :authoritative`.
- An invalid `resolver`, `dns_timeout`, or `proxy` setting stops the app from booting.
- `_allowed_uri?` is removed, and `allowed_uri?` is no longer consulted before deliveries. Override `check_destination`, or use `custom_allow_callback` and `custom_block_callback`.
- Deliveries go only to public addresses: every address must be outside every block of the IANA special-purpose registries (`BulletTrain::OutgoingWebhooks::IpClassification`), or inside an `allowed_cidrs` exception. `allowed_cidrs` still wins over `blocked_cidrs`. Cloud metadata addresses, including Azure's WireServer `168.63.129.16`, can't be allowed.
- An `allowed_cidrs` entry broader than a `/16` (IPv4) or `/48` (IPv6), or an invalid `allowed_cidrs` or `blocked_cidrs` entry, stops the app from booting.
- The `Host` header now includes a non-default port.
- Development-only opt-out: `config.outgoing_webhooks[:allow_unsafe_destinations] = true`.
- See "Destination Security" in `bullet_train/docs/webhooks/outgoing.md` for upgrade notes, including a console snippet that lists the endpoints that will stop receiving deliveries.

##### Queues, timeouts and response limits
- `Webhooks::Outgoing::DeliveryJob` runs on a new `webhooks` queue (`config.outgoing_webhooks[:delivery_queue]`). `GenerateJob` stays on `default` (`:generate_queue`). Add `webhooks` to every Sidekiq process that should deliver webhooks. Until then, a Sidekiq process that consumes `default` adds `webhooks` right after it and logs a warning (`sidekiq_queue_fallback: false` turns this off). Workers on other job backends that list their queues have to add `webhooks` themselves, or deliveries stop without a warning.
- Rolling back to an earlier version leaves jobs already on `webhooks`, including retries scheduled up to 24 hours ahead, unprocessed until a worker consumes that queue.
- Each delivery attempt has open, read and write timeouts (5, 10 and 10 seconds) and an overall `delivery_attempt_timeout` of 15 seconds that includes checking the destination. A 2xx response that doesn't finish within them still counts as delivered.
- Only the first 4 KB of a response body (`max_response_body_bytes`) are read and stored, and the status line and headers may add at most 64 KB. Stored response text has invalid UTF-8 and NUL bytes removed, and timeouts are stored as `Timed out: ...` messages without exception class names.

##### Delivery history, deduplication and retention
- Earlier attempts keep their stored attempt numbers. Before, every attempt of a delivery showed the current number. The endpoint page's delivery list is paginated (20 per page), newest first.
- `Delivery#max_attempts` now returns 7: the first attempt plus one retry per delay in `ATTEMPT_SCHEDULE`. Deliveries still get 7 automatic attempts.
- Each event and endpoint gets at most one delivery, also when `Event#deliver` runs twice or concurrently. Needs two migrations: `20261119000001_add_duplicate_of_id_to_webhooks_outgoing_deliveries` and `20261119000002_add_unique_index_to_webhooks_outgoing_deliveries`. If duplicates already exist, the second one warns and skips the index; `bin/rails bullet_train:outgoing_webhooks:deduplicate_deliveries` marks them (a dry run unless `CONFIRM=1`; nothing is deleted) and `enforce_unique_deliveries` then adds the index.
- New `Webhooks::Outgoing::DeliveryHistoryCleanupJob` and `bin/rails bullet_train:outgoing_webhooks:prune_delivery_history` (a dry run unless `CONFIRM=1`) delete delivered deliveries after `delivery_retention_period` (7 days) and never-delivered or duplicate ones after `failed_delivery_retention_period` (30 days), with their attempts and then their events. `nil` keeps that history forever. Nothing is deleted until you schedule the job or the task. Needs a migration: `20261119000003_add_retention_indexes_to_webhooks_outgoing`.
- See "Delivery Deduplication" and "Delivery History Retention" in `bullet_train/docs/webhooks/outgoing.md`.

##### Manual redelivery
- Deliveries that haven't been delivered have a Redeliver button, for anyone who can update the endpoint. It sends the same event again, to the endpoint's current URL, and records a manual attempt.
- Needs a migration: `20261228000001_add_manual_to_webhooks_outgoing_delivery_attempts`. A manual attempt doesn't use up one of the delivery's automatic attempts, and a reattempt that is already scheduled still runs if the redelivery fails. Until the migration has run, a failed redelivery counts as an automatic attempt.
- `Delivery#still_attempting?` and `#next_reattempt_delay` now go by `#automatic_attempt_count`. `#attempt_count` still counts every attempt.
- See "Manual Redelivery" in `bullet_train/docs/webhooks/outgoing.md`.

##### Endpoints
- **Automatic endpoint deactivation is now on by default.** An endpoint is marked once 50 deliveries in a row have used every attempt, and deactivated when another one does at least 3 days later. Its owner is emailed both times, and a deactivated endpoint gets no deliveries until it is activated again. To keep the previous behavior, set `config.outgoing_webhooks[:automatic_endpoint_deactivation_enabled] = false`. See "Upgrading to automatic deactivation" in `bullet_train/docs/webhooks/outgoing.md`.
- New API actions `POST /api/v1/webhooks/outgoing/endpoints/:id/activate` and `.../deactivate`, authorized like the buttons on the endpoint's page. Setting `deactivated_at` through the API still works, and clearing it now starts failure tracking over, as activating does.
- **Endpoints can no longer be saved with event types that don't exist.** The API answers 422 for them. Endpoints stored with unknown event types keep working and can still be deactivated, renamed and rotated; they're only refused when their event types change. List them with `known = Webhooks::Outgoing::EventType.all.map(&:id); Webhooks::Outgoing::Endpoint.find_each.select { |endpoint| (endpoint.event_type_ids - known).any? }`.
- An endpoint's API version must be one the app offers, and its creative concept must belong to its team.
- If your app overrides the translation `webhooks/outgoing/deliveries.show.section`, rename the key to `section_html`.
- `Team#mark_for_destruction` is Active Record's own method again. If your app calls it to set `being_destroyed`, call `flag_as_being_destroyed` instead.

##### Webhook secret permissions
- `rotate_secret` is now authorized: it needs `manage` (or `rotate_secret`) on the endpoint. Before, anyone who could load the endpoint could rotate its secret.
- **Secrets are shown only once.** The full secret appears on the endpoint page right after the endpoint is created or its secret rotated (to people who can manage it), and in the API responses to create and `POST /api/v1/webhooks/outgoing/endpoints/:id/rotate_secret`. Afterwards everyone sees only its last 4 characters (`…abcd`). There is no way to view an existing secret again: existing endpoints keep working unchanged, and if you've lost a secret, rotate it.
- New column `webhooks_outgoing_endpoints.webhook_secret_last4` (non-secret, set on create and rotation; the migration backfills it). Run `bin/rails generate bullet_train:outgoing_webhooks:install`, then `bin/rails db:migrate`: creating endpoints and rotating secrets fail until you do. The generator writes only the webhook migrations your app doesn't have yet, which it recognizes by name whatever their timestamps.
- The API returns `webhook_secret_last4` on index and show.
- `Endpoint#as_json`/`to_json` no longer include `webhook_secret`.
- New opt-in setting `config.outgoing_webhooks[:webhook_secret_prefix]` (e.g. `"whsec_"`) for newly generated secrets.
- Role defaults are unchanged: the starter app still gives every team member `manage` on endpoints. To restrict endpoint management (and so creating, rotating and seeing new secrets) to admins, edit `config/models/roles.yml`; see "Restricting endpoint management to admins" in `bullet_train/docs/webhooks/outgoing.md`.

##### Encryption of webhook secrets at rest
- **On by default on Rails 8.1 when Active Record encryption keys exist.** `config.outgoing_webhooks[:encrypt_webhook_secrets]` defaults to `:auto`: secrets are encrypted (non-deterministic) whenever keys are configured; without keys they stay plaintext, webhooks keep signing, and the app logs a warning at boot. `true` raises at boot without keys; `false` turns encryption off.
- **Needs Rails 8.1.** Before 8.1, Rails can't keep existing plaintext secrets readable without the global `support_unencrypted_data`. So on older Rails, `:auto` stays off (plaintext as before, with a warning at boot), `true` raises `UnsupportedRailsError` at boot, and the encrypt and decrypt tasks refuse to run. The gems' Rails requirement is unchanged. With `:auto` and keys, the deploy that moves an app to Rails 8.1 turns encryption on; run the backfill after it.
- Secret values don't change, so receivers keep verifying. Existing plaintext rows stay readable while `support_unencrypted_webhook_secrets` is true (the default). After upgrading, run `DRY_RUN=1 rails bullet_train:outgoing_webhooks:encrypt_webhook_secrets`, then without `DRY_RUN`, then set `support_unencrypted_webhook_secrets` to false. Rollback: `decrypt_webhook_secrets`, before turning encryption off.
- A ciphertext that can't be decrypted now raises instead of being used as the signing secret, even with encryption off.
- New apps get keys from `bin/secrets`. See `bullet_train/docs/active-record-encryption.md`.

##### Overlapping webhook secret rotation
- Needs a migration: `20261120000001_add_secret_rotation_to_webhooks_outgoing_endpoints` (nullable columns only).
- Rotating a secret keeps the old one for `webhook_secret_rotation_overlap` (24h). The UI adds rotate-and-revoke, restore and stop-using-previous actions, all authorized like `rotate_secret`.
- `rotate_webhook_secret!` now skips validations and takes `overlap:` and `rotated_by:`. Changes publish `webhook_secret_changed.outgoing_webhooks`.

##### Current webhook signature, per endpoint, and replay protection
- Needs a migration: `20261120000002_add_signature_version_to_webhooks_outgoing_endpoints`. It marks **every existing endpoint as legacy**, so their `-Signature` header stays byte-for-byte the same, indefinitely. Nothing switches automatically.
- **Every endpoint created from now on uses the current signature**, in the same `-Signature` header: `v2=<hex>` per active secret over `"#{id}.#{timestamp}.#{body}"`. It signs the event ID and, during a rotation overlap, carries one value per active secret. There is no way to create a legacy endpoint (UI, API, params, mass assignment, column default).
- Legacy endpoints can be moved, one way, with "Upgrade to Current Signature" (UI) or `POST /api/v1/webhooks/outgoing/endpoints/:id/upgrade_signature`, authorized like editing the endpoint. It records `signature_upgraded_at`/`_by_id` and publishes `webhook_secret_changed.outgoing_webhooks` (`action: :signature_upgraded`). There is no downgrade.
- The API returns read-only `signature_method` (`"current"` or `"legacy"`) and `signature_upgraded_at`.
- The legacy signature is supported permanently, for sending and verifying, with no deprecation.
- The body is serialized once and those exact bytes are signed.
- `Signature.verify` (legacy) accepts a list of secrets and `tolerance:`/`future_tolerance:`; new `verify_current`; `verify_request` verifies either method (the current one when the value starts with `v2=`) and takes `replay_store:` and `require_current_signature:`.
- **Future timestamps.** Verification accepts timestamps up to 600s old (`event_verification_tolerance_seconds`, unchanged) and, for now, up to 600s in the future as before. Accepting one more than 60s in the future logs a deprecation warning (`BulletTrain::OutgoingWebhooks` deprecator, registered in `Rails.application.deprecators`). Opt in to the new limit now with `config.outgoing_webhooks[:event_verification_future_tolerance_seconds] = 60` (or `future_tolerance: 60`); any explicit value silences the warning. `replay_store:` is unchanged and independent.
- **TODO(next major):** reject timestamps more than 60s in the future by default: set `BulletTrain::OutgoingWebhooks::Signature::STRICT_FUTURE_TOLERANCE_BY_DEFAULT = true`, drop the compatibility branch in `Signature.fresh?`, and move this note to the breaking changes.

##### Standalone use and the install generator
- `bullet_train-outgoing_webhooks` now runs in a plain Rails app without the rest of Bullet Train (it brings only `bullet_train-routes`), with endpoints and events owned by any model, such as `User`. See the gem's README.
- New `bin/rails generate bullet_train:outgoing_webhooks:install`. In a Bullet Train app it writes only the webhook migrations the app doesn't have yet, which it recognizes by name whatever their timestamps. In a plain Rails app, `--parent-class=User` writes the whole webhook schema for that owner, an initializer and `event_types.yml`. Running it again writes nothing.
- The bundled account pages and API can be turned off with `BulletTrain::OutgoingWebhooks.bundled_account_ui` and `bundled_api`. Both default to on in a Bullet Train app and off elsewhere. The account pages need Bullet Train; standalone apps build their own UI on the models, with the bundled pages as the example.
- New model hook `outgoing_webhook_data(api_version)` decides what a webhook sends. It uses `api_attributes` when present, so Bullet Train models are unchanged.
- Deactivation emails go to `Endpoint#notification_recipients` and link to `Endpoint#notification_url`; both can be overridden. `Team#primary_contact` now returns the admin who signed up first (a team with several admins used to get an arbitrary one), and `formatted_email_address` returns nil for a team without admins instead of raising.
- The gem no longer draws the parent's own account routes; `bullet_train` draws them for teams, so a Bullet Train app's routes are unchanged. For an app whose `parent_class` isn't `Team`, the API paths move from `/api/v1/teams/:team_id/…` to `/api/v1/<parents>/:<parent>_id/…`.
- `active_hash` is now a declared dependency.

Prior to Version 1.3.1 we weren't really tracking changes.

Sorry about that! 😬 We're gonna start doing better.

Now the best way to track changes is with the GitHub Releases.

https://github.com/bullet-train-co/bullet_train-core/releases

Whenever a new version is relased that page will be automatically updated
and you can drill down on any release to see a full diff of everything
that changed since the last release.
