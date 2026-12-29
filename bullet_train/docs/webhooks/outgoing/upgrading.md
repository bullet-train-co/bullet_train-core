# Upgrading Outgoing Webhooks

This guide takes an existing application to the release of `bullet_train-outgoing_webhooks` that adds destination checks, the `webhooks` queue, manual redelivery, secret rotation and encryption, and the current signature. The gem's [changelog](https://github.com/bullet-train-co/bullet_train-core/blob/main/bullet_train-outgoing_webhooks/CHANGELOG.md) lists everything that changed.

The receivers of your existing endpoints don't have to change anything. Their secrets stay the same, and their webhooks are signed exactly as before.

Settings written here as `config.outgoing_webhooks[...]` go in `config/application.rb`, or in a file in `config/environments` to set them for one environment only.

## Before You Deploy

### 1. Find the endpoints that will stop receiving deliveries
Endpoint URLs are now always checked, as described in [Destination Security](/docs/webhooks/outgoing/destination-security.md). An existing endpoint whose URL uses `http`, a port other than 80 or 443, a username or password, or an address that isn't public fails every delivery with `URI is not allowed`.

To list those endpoints, run this in a console of the upgraded application, for example on staging:

```ruby
Webhooks::Outgoing::Endpoint.find_each do |endpoint|
  reason = begin
    endpoint.check_destination(URI.parse(endpoint.url)).reason
  rescue URI::InvalidURIError
    :invalid
  end
  puts "#{endpoint.id}\t#{reason}\t#{endpoint.url}" if reason
end
```

For the receivers you need to keep, add their address range to `config.outgoing_webhooks[:allowed_cidrs]` or their port to `config.outgoing_webhooks[:allowed_ports]`. The other endpoints can still be renamed, deactivated and have their secret rotated, because a URL is only checked again when it changes.

### 2. Replace the settings that are gone
- Remove `BulletTrain::OutgoingWebhooks.advanced_hostname_security`. It is ignored, and assigning it logs a deprecation warning.
- If you set `BulletTrain::OutgoingWebhooks.http_verify_mode` to work around certificate errors, remove it. Certificates are now verified against the endpoint's hostname, and the setting is ignored outside development and test.
- If you override `allowed_uri?` or `_allowed_uri?`, move your rules to `config.outgoing_webhooks[:custom_block_callback]` and `config.outgoing_webhooks[:custom_allow_callback]`, or override `check_destination`. `_allowed_uri?` is gone, and `allowed_uri?` is no longer consulted before deliveries.
- If you deliver through a proxy from the environment (`http_proxy` or `https_proxy`), set `config.outgoing_webhooks[:proxy]`. The environment's proxy is no longer used.
- If you set `config.outgoing_webhooks[:allowed_ports]`, note that it is now the whole list of allowed ports. Add to it with `+=`, unless you mean to drop 80 or 443.
- If an entry in `config.outgoing_webhooks[:allowed_cidrs]` is broader than a `/16` (IPv4) or a `/48` (IPv6), split it into narrower ranges. The application doesn't boot with a broader one.
- If you relied on hostnames being looked up at their authoritative nameserver, set `config.outgoing_webhooks[:resolver] = :authoritative`. The system resolver is the default now.
- For a receiver on your own machine in development, set `config.outgoing_webhooks[:allow_unsafe_destinations] = true` in `config/environments/development.rb`.

### 3. Add the `webhooks` queue to your workers
Deliveries used to run on `default`, and now run on `webhooks`. Add that queue to every worker that should deliver webhooks: normally `config/sidekiq.yml`, and any `-q` flags in your `Procfile` or deploy configuration. See [Delivery](/docs/webhooks/outgoing/delivery.md) for where it goes in the list.

- A Sidekiq process that consumes `default` picks up `webhooks` by itself and logs a warning until you add it.
- A worker on another job backend that lists its queues stops delivering webhooks, without a warning, until you add it.
- Jobs that were already enqueued on `default` are still processed there.

## Deploying

### 4. Run the install generator and migrate
```bash
bin/rails generate bullet_train:outgoing_webhooks:install
bin/rails db:migrate
```

The generator writes the gem's migrations that your application doesn't have yet. It recognizes the ones you have by name, so running it twice writes nothing. Don't use `bin/rails bullet_train_outgoing_webhooks_engine:install:migrations`, which copies migrations you already have.

This release adds seven migrations:

- `add_duplicate_of_id_to_webhooks_outgoing_deliveries`
- `add_unique_index_to_webhooks_outgoing_deliveries`
- `add_retention_indexes_to_webhooks_outgoing`
- `add_webhook_secret_last4_to_webhooks_outgoing_endpoints`
- `add_secret_rotation_to_webhooks_outgoing_endpoints`
- `add_signature_version_to_webhooks_outgoing_endpoints`
- `add_manual_to_webhooks_outgoing_delivery_attempts`

Between the deploy and the migrations, deliveries to existing endpoints keep going out, but creating endpoints and rotating secrets fail.

The indexes are built concurrently, so writes aren't blocked. If an index migration is interrupted, for example by a statement timeout, run it again.

### 5. Mark duplicate deliveries, if the migration asks you to
If your database has more than one delivery for the same event and endpoint, `add_unique_index_to_webhooks_outgoing_deliveries` prints a warning and skips the index instead of failing. Bullet Train Outgoing Webhooks doesn't create such duplicates itself, so expect this only if your own code creates deliveries or calls `Event#deliver`. It is still recorded as run, so check its output. If you see the warning:

1. Review what the cleanup would do. This is a dry run that changes nothing:

   ```bash
   bin/rails bullet_train:outgoing_webhooks:deduplicate_deliveries
   ```

2. Apply it. Of each set of duplicates, one delivery is kept and the others are marked as its duplicates, so they never send again. No deliveries or attempts are deleted.

   ```bash
   CONFIRM=1 bin/rails bullet_train:outgoing_webhooks:deduplicate_deliveries
   ```

3. Add the index. This refuses to run while duplicates remain.

   ```bash
   bin/rails bullet_train:outgoing_webhooks:enforce_unique_deliveries
   ```

Whichever way the index was added, check that your committed `db/schema.rb` includes `index_webhooks_outgoing_deliveries_unique_endpoint_event`. A development database that had duplicates when the migration ran dumps a schema without it. Run `bin/rails db:schema:dump` after step 3 to add it.

### 6. Encrypt the webhook secrets you already have
This step is for applications on Rails 8.1 or later that have Active Record encryption keys. There, new and rotated secrets are encrypted from this deploy on, and the secrets you already have stay readable as plaintext until you encrypt them:

1. Back up the database.
2. Count the secrets that would be encrypted:

   ```bash
   DRY_RUN=1 bin/rails bullet_train:outgoing_webhooks:encrypt_webhook_secrets
   ```

3. Encrypt them. The task is safe to run again.

   ```bash
   bin/rails bullet_train:outgoing_webhooks:encrypt_webhook_secrets
   ```

4. Once it reports no plaintext secrets, stop accepting plaintext, and deploy:

   ```ruby
   # config/application.rb
   config.outgoing_webhooks[:support_unencrypted_webhook_secrets] = false
   ```

Secret values don't change, so receivers notice nothing.

- To keep secrets in plaintext, set `config.outgoing_webhooks[:encrypt_webhook_secrets] = false` before you deploy.
- Without encryption keys, or on a Rails version before 8.1, nothing changes: secrets stay in plaintext, and the application logs a warning at boot. If you add keys or move to Rails 8.1 later, that deploy turns encryption on. Follow these steps then.

See [Webhook Secrets](/docs/webhooks/outgoing/secrets.md) for more about encryption.

## After You Deploy

### 7. Tell your users
- **A secret can no longer be viewed.** Existing endpoints keep working, but their pages and the API show only the last 4 characters of a secret. Anyone who didn't store theirs rotates it.
- **Endpoints that keep failing are now deactivated.** This used to be opt-in. An endpoint is marked once 50 deliveries in a row have used every attempt, and deactivated when another one does at least 3 days later, so no endpoint is deactivated sooner than 3 days after the upgrade. The team's primary contact is emailed both times. Check that the wording of `Webhooks::Outgoing::EndpointMailer`'s views suits your customers. To keep sending to failing endpoints, set `config.outgoing_webhooks[:automatic_endpoint_deactivation_enabled] = false`.

### 8. Check your own code
- **API clients that read a secret.** The API returns `webhook_secret` only when an endpoint is created and when its secret is rotated. Index and show return `webhook_secret_last4`. `Endpoint#as_json` no longer includes the secret.
- **Rotating a secret is authorized.** It needs `manage` on the endpoint. Before, anyone who could load the endpoint could rotate its secret.
- **Event types that don't exist.** An endpoint can no longer be saved with them, and the API answers 422. Endpoints that already have them keep working, and are only refused when their event types change.
- **A translation key.** If you override `webhooks/outgoing/deliveries.show.section`, rename the key to `section_html`.
- **`Team#mark_for_destruction`.** It is Active Record's own method again. If you call it to set `being_destroyed`, call `flag_as_being_destroyed` instead.
- **A `BulletTrain::OutgoingWebhooks.parent_class` other than `Team`.** The API paths move from `/api/v1/teams/:team_id/…` to `/api/v1/<parents>/:<parent>_id/…`, and the gem no longer draws the parent's own account routes.

### 9. Optional next steps
- Schedule the cleanup of old delivery history. Nothing is pruned until you do. Its first run deletes everything older than the retention periods, so set those first if you want to keep more. See [Delivery](/docs/webhooks/outgoing/delivery.md).
- Move existing endpoints to the current signature, once their receivers can verify it. See [Signatures](/docs/webhooks/outgoing/signatures.md).
- In applications that verify these webhooks, set `config.outgoing_webhooks[:event_verification_future_tolerance_seconds] = 60`, which will be the default in the next major version.

## Rolling Back
If you have to go back to the previous version of the gem:

- Keep a worker on the `webhooks` queue. Jobs that are already on it, including retries scheduled up to 24 hours ahead, wait there until a worker consumes it.
- If any secrets were encrypted, run `bin/rails bullet_train:outgoing_webhooks:decrypt_webhook_secrets` first. The previous version signs with whatever is stored.
- Endpoints created since the upgrade go back to the legacy signature, which `Signature.verify_request` also accepts.
