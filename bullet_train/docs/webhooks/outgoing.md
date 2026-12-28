# Outgoing Webhooks

## Introduction
Webhooks allow for users to be notified via HTTP request when activity takes place on potentially any piece of data in your application. Bullet Train applications include an entire user-facing UI that allows them not only to create webhook endpoints, but also see a history of their attempted deliveries and debug delivery issues.

## Default Event Types
Bullet Train can deliver webhooks for any model you've added under `Team`. We call the model a webhook is being issued for the "subject".

An "event type" is a subject plus an action. By default, every model includes `created`, `updated`, and `destroyed` event types. These are easy for us to implement automatically because of [Active Record Callbacks](https://guides.rubyonrails.org/active_record_callbacks.html).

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
An event's `data` comes from its subject's `outgoing_webhook_data(api_version)`. Bullet Train models answer it with their API serialization (`api_attributes`, from the model's API views), so a webhook carries the same attributes as the REST API. Define `outgoing_webhook_data(api_version)` on a model to send something else.

## Turning Off the Account Pages or the API
Bullet Train apps get the engine's account pages for managing endpoints and its REST API for them. To build your own instead, turn either off in an initializer, which skips the engine's routes and controllers for it:

```ruby
BulletTrain::OutgoingWebhooks.bundled_account_ui = false
BulletTrain::OutgoingWebhooks.bundled_api = false
```

With `bundled_account_ui = false`, the account menu hides its webhooks item, and deactivation emails have no button unless your `notification_url` returns one. With `bundled_api = false`, also remove the webhook entries from `app/views/api/v1/open_api/index.yaml.erb` and the Zapier triggers that subscribe through the API, and note that incoming webhooks from another Bullet Train app (`Webhooks::Incoming::BulletTrainWebhook`) stay unverified.

## Without Bullet Train
The `bullet_train-outgoing_webhooks` gem also runs in a Rails app without the rest of Bullet Train (it brings only `bullet_train-routes` with it), with a model such as `User` owning the endpoints in place of `Team`. That model includes `Webhooks::Outgoing::OwnerSupport`, the same module as `Webhooks::Outgoing::TeamSupport`. The gem's README covers installing and using it there.

## Delivery
Webhooks are delivered asynchronously in a background job by default. If the resulting HTTP request results in a status code other than those in the 2XX series, it will be considered a failed attempt and delivery will be reattempted a number of times.
A delivery that hasn't been delivered can also be sent again by hand, as described below.

## Manual Redelivery

A delivery can be sent again from its page with **Redeliver**. This works for deliveries that have used up every automatic attempt, for deliveries waiting on their next scheduled reattempt, and for deliveries that were skipped while their endpoint was deactivated.

- **Who can redeliver:** anyone who can update the delivery's endpoint. Read access to deliveries isn't enough, because a redelivery sends traffic to the receiver. The starter app's `default` role has `Webhooks::Outgoing::Endpoint: manage`, so every team member can redeliver (see below to limit it).
- **What is sent:** the same event, with the same payload and the same event UUID in the `<namespace>-Id` header. The attempt is signed again with a fresh `<namespace>-Timestamp`, so receivers' timestamp tolerance checks still pass.
- **Where it is sent:** to the endpoint's current URL, which the confirmation names. If the URL has changed since the event fired, for example to fix the receiver, the redelivery goes to the new one. The delivery then shows the new URL, for its earlier attempts too, because attempts don't store a URL, and any automatic attempts that remain also go there.
- **History:** earlier attempts are kept. The redelivery is recorded as the next numbered attempt and marked as manual.
- **Timing:** the attempt is queued as a `Webhooks::Outgoing::DeliveryJob` with no delay, and goes through the same URL and IP checks as any other attempt.
- **Deliveries waiting on a reattempt:** a redelivery doesn't use up any of the delivery's automatic attempts. If it fails, the reattempt that was already scheduled still runs at its time, and the schedule goes on as if the redelivery hadn't happened. A successful redelivery stops the schedule.
- **Exhausted deliveries:** a failed redelivery of a delivery that already used every automatic attempt doesn't restart the schedule and doesn't count again toward automatic endpoint deactivation. A successful one resets the endpoint's failure tracking, like any successful delivery.
- **Deactivated endpoints:** redeliveries are refused until the endpoint is reactivated. Deactivation means "stop sending to this URL", and a redelivery shouldn't silently override that.
- **Duplicates:** deliveries marked as a duplicate of another delivery can't be redelivered.

To let only admins redeliver, give the `default` role read access to endpoints and the `admin` role full access in `config/models/roles.yml`:

```yaml
default:
  models:
    Webhooks::Outgoing::Endpoint: read

admin:
  models:
    Webhooks::Outgoing::Endpoint: manage
```

### Attempts never send twice

Each attempt, whether scheduled or manual, is recorded before its request goes out. The delivery's row is locked only while the attempt is inserted, and no transaction or lock is held during the request. Every `DeliveryJob` carries the attempt count it was queued for. A scheduled job counts the automatic attempts and does nothing if the one it was queued for has been made since. A redelivery counts every attempt and does nothing if another has been recorded since, so a double-click or a resubmitted page sends at most one attempt.

A redelivery and a scheduled reattempt are never sent at the same time. Redelivering while an attempt is in flight is refused with a message saying so. A scheduled reattempt that comes due while a redelivery is in flight waits, and runs only if the redelivery failed.

An attempt that never gets a result, for example because its worker stopped during the request, is treated as abandoned after 10 minutes (`Webhooks::Outgoing::Delivery::ABANDONED_ATTEMPT_AFTER`). When the job backend retries that attempt's job, it sends the attempt again and the schedule continues. A job that finds its attempt still in flight on another worker checks again after that time.

### Upgrading

Run the migration `20261228000001_add_manual_to_webhooks_outgoing_delivery_attempts`, which adds the column that marks manual attempts. Deliveries keep working before it has run: until then a failed redelivery counts as one of the delivery's automatic attempts, and the schedule continues from it.

The attempt count travels in the job's data, not in its arguments, so workers on the previous release run jobs queued by this one as before, and rolling back is safe. No deploy order is needed. While old and new workers run side by side, jobs that old workers pick up don't check the count, so a redelivery made during the deploy can send alongside a scheduled reattempt. Reattempts that the previous release scheduled, up to 24 hours ahead, carry no count. They use the number of automatic attempts recorded before they were queued, so they run once, like the ones this release schedules.

### Receivers should deduplicate

A redelivery can reach a receiver that already processed the event, for example when the receiver handled it but timed out before responding. Receivers should store the event ID from the `<namespace>-Id` header (also `event_id` in the payload) and ignore events they've already processed.

## Delivery Deduplication

Each event gets at most one delivery per endpoint. `Webhooks::Outgoing::Event#deliver` locks the event row, creates only the deliveries that are missing, and enqueues a delivery job only for those it created, after they're committed. Running it again, or from several processes at once, creates and sends nothing extra, as long as its earlier deliveries are kept (see [Delivery History Retention](#delivery-history-retention)). If enqueuing a job fails, the deliveries that have no job yet are removed again before the error is raised, so running it again finishes the fan-out. A unique index on `webhooks_outgoing_deliveries (endpoint_id, event_id)` (partial: `WHERE duplicate_of_id IS NULL`) enforces this in the database. Retries are unaffected: each retry is a new `DeliveryAttempt` on the same delivery.

Older versions could create more than one delivery for the same endpoint and event. The migration and the cleanup task never delete them. Instead, they're marked with `duplicate_of_id`, which points at the delivery that is kept. Marked deliveries keep their rows and attempts until delivery history retention prunes them (see [Delivery History Retention](#delivery-history-retention)), and they never send again, even from a job that was already queued.

### Upgrading to delivery deduplication

1. Copy the two new migrations from the gem into your app, then run them:

   ```bash
   cp `bundle show bullet_train-outgoing_webhooks`/db/migrate/20261119000001_add_duplicate_of_id_to_webhooks_outgoing_deliveries.rb db/migrate/
   cp `bundle show bullet_train-outgoing_webhooks`/db/migrate/20261119000002_add_unique_index_to_webhooks_outgoing_deliveries.rb db/migrate/
   bin/rails db:migrate
   ```

   The first adds the `duplicate_of_id` column. The second adds the unique index, unless duplicates already exist. In that case it prints a `WARNING`, leaves the index out, and changes no rows, so the upgrade doesn't fail. It's still recorded as run, so check its output. On PostgreSQL the index is built `CONCURRENTLY`, so writes aren't blocked. A build that fails or is interrupted (a timeout, a cancelled deploy, or a duplicate created during the build) leaves no usable index: running the migration again, or step 4, rebuilds it. If the migration added the index, you're done.

   The app keeps sending webhooks if it runs the new gem version before these migrations. They just aren't protected by the index yet.

2. If the migration printed the warning, review what the cleanup would do. By default it's a dry run that changes nothing:

   ```bash
   bin/rails bullet_train:outgoing_webhooks:deduplicate_deliveries
   ```

   For each endpoint and event pair with several deliveries, it keeps the earliest delivered one. If none was delivered, it keeps one that can still be retried, then the one with the most attempts, then the oldest. It reports each delivery it would mark, with its delivery state and attempt count, and whether the unique index exists. The dry run doesn't lock any rows.

3. Apply it:

   ```bash
   CONFIRM=1 bin/rails bullet_train:outgoing_webhooks:deduplicate_deliveries
   ```

   This sets `duplicate_of_id` (and `updated_at`) on the other deliveries and logs one line per pair to the Rails log. It deletes no deliveries or attempts. Running it again is safe and finds nothing to do.

4. Add the unique index:

   ```bash
   bin/rails bullet_train:outgoing_webhooks:enforce_unique_deliveries
   ```

   This refuses to run, and changes nothing, while duplicates remain. It exits with an error in that case, so a deploy script can check it. Afterwards, run `bin/rails db:schema:dump` in development so `db/schema.rb` includes the index.

Whichever path you took, check that your committed `db/schema.rb` includes `index_webhooks_outgoing_deliveries_unique_endpoint_event`. A development database that had duplicates when the migration ran dumps a schema without it, and environments loaded from that schema won't get it.

Until step 4, `Event#deliver` still creates only one delivery per endpoint, because of the row lock. The index adds protection against deliveries created by any other code path.

## Security
Your outgoing webhook events come with a signature that your users can verify on the receiving end. More info in the [Security section of the Incoming Webhooks docs](./incoming.md#security)

## Signatures

Every delivery carries these headers (the namespace is `config.outgoing_webhooks[:webhook_headers_namespace]`):

| Header | Value |
| --- | --- |
| `<ns>-Id` | The event ID, the same as `event_id` in the body. Retries of an event keep it. |
| `<ns>-Timestamp` | Unix seconds when this attempt was signed. |
| `<ns>-Signature` | The signature, in the endpoint's signature method (below). |

Each endpoint has a signature method, shown on its page and as `signature_method` in the API:

- **Current** (every endpoint created from this version on): `v2=<hex>` values, comma separated, one per active secret. Each is the hex HMAC-SHA256, with the secret, of `"#{id}.#{timestamp}.#{body}"`. During a secret rotation there is one for the new and one for the previous secret; accept the request if any matches.
- **Legacy** (endpoints created before this version): a bare 64-character hex HMAC-SHA256 of `"#{timestamp}.#{body}"` with the current secret. Unchanged, byte for byte, and supported permanently.

The two can't be confused: a current value starts with `v2=`. Always verify the raw request body, never re-serialized JSON.

`BulletTrain::OutgoingWebhooks::Signature.verify_request(request, secret)` verifies either method. Pass `require_current_signature: true` to refuse legacy signatures. It also accepts a list of secrets and `tolerance:`/`future_tolerance:`, and works without the sender's Rails configuration when you pass `namespace:`. See the receiver guide in [Incoming Webhooks](./incoming.md#which-signature-to-verify).

### Existing endpoints and upgrading

Upgrading the gem and running `20261120000002_add_signature_version_to_webhooks_outgoing_endpoints` changes nothing for existing endpoints: they're all marked legacy and keep sending exactly what they sent before, for as long as you like. New endpoints always use the current signature; there is no option to create a legacy one.

To move an existing endpoint to the current signature:

1. Update the receiver to verify the current signature (for example `verify_request`, which accepts both, so you can deploy it before switching).
2. On the endpoint page, click **Upgrade to Current Signature** (or `POST /api/v1/webhooks/outgoing/endpoints/:id/upgrade_signature`). It needs the same permission as editing the endpoint. The confirmation says: "Update your receiver to verify the current signature first: from now on every webhook to this endpoint, including retries, uses only the current signature, and receivers that only check the legacy signature will reject them. This can't be undone."
3. Optionally, once the receiver sees only current signatures, have it pass `require_current_signature: true`.

**There is no downgrade.** The column is read-only to the app after create, and no UI, API action or parameter moves an endpoint back to legacy. Each upgrade records `signature_upgraded_at` and `signature_upgraded_by_id` and publishes `webhook_secret_changed.outgoing_webhooks` with `action: :signature_upgraded` (no secrets in the payload).

Every attempt signs with the method the endpoint has **when that attempt is sent**. Deliveries that are queued or retrying when you upgrade are sent with the current signature from then on.

### Replay protection

`verify`, `verify_current` and `verify_request` check the signed timestamp:

| Setting (or argument) | Default now | Next major version |
| --- | --- | --- |
| `event_verification_tolerance_seconds` (`tolerance:`): how old a timestamp may be | 600 | 600 |
| `event_verification_future_tolerance_seconds` (`future_tolerance:`): how far in the future (clock skew) | unset: same as the past tolerance, with a deprecation warning when a timestamp more than 60s ahead is accepted | 60 |

Set `event_verification_future_tolerance_seconds = 60` (or pass `future_tolerance: 60`) to get the next major version's behavior now. If you see the deprecation warning, check the sender's clock (NTP) or set the value you want explicitly; any explicit value silences it. Receivers that don't run this gem can apply the same rule: reject when `now - timestamp > 600` or `timestamp - now > 60`.

A captured request still verifies again inside the window, so receivers should deduplicate on the event ID: pass `replay_store: Rails.cache` to `verify_request` to accept each ID only once. The current signature covers the `-Id` header, so deduplicating on it is safe; the legacy signature does not cover it.

## Webhook Secrets

Each endpoint has a webhook secret that signs its deliveries. Anyone who has it can forge webhooks to that endpoint, so treat it like a password.

### Secrets are shown once

- The full secret is shown only once: on the endpoint page right after the endpoint is created or its secret rotated, and only to people who can `manage` the endpoint. The page that shows it is sent with `Cache-Control: no-store`; the session holds only the endpoint ID, never the secret.
- The API returns `webhook_secret` only in the response that creates the endpoint and in the response to `POST /api/v1/webhooks/outgoing/endpoints/:id/rotate_secret`.
- Everywhere else (later page views, the index, API index and show) shows only the last 4 characters, for example `…9f3a`. They come from the non-secret `webhook_secret_last4` column, which is set on create and rotation, so pages never need to read the secret.
- There is deliberately no "reveal" for existing secrets, even for admins. If you've lost a secret, rotate it and update your receiver.
- `webhook_secret` is never included in `as_json`/`to_json`.

### Who can rotate secrets

- Rotating needs `manage` on `Webhooks::Outgoing::Endpoint` (the `rotate_secret` action is authorized like any other member action).
- By default the starter app grants `Webhooks::Outgoing::Endpoint: manage` to the `default` role in `config/models/roles.yml`, so every team member can create, edit, activate and deactivate endpoints and rotate their secrets. Nothing in the gem assumes endpoints are admin-only; it only checks abilities.

### Restricting endpoint management to admins

Give the `default` role `read` and the `admin` role `manage`:

```yaml
# config/models/roles.yml
default:
  models:
    Webhooks::Outgoing::Endpoint: read   # was: manage
    # ...

admin:
  models:
    Webhooks::Outgoing::Endpoint: manage
    # ...
```

Members then still see endpoints and the masked `…abcd` last 4 characters, but can't create, edit, deactivate or delete endpoints, rotate secrets, or see a newly created or rotated secret. Permissions on `Webhooks::Outgoing::Delivery` and `DeliveryAttempt` are separate entries in the same file.

### Upgrading

Existing endpoints keep their secrets and keep signing the same way, so receivers don't need to change. After upgrading:

1. Run `bin/rails generate bullet_train:outgoing_webhooks:install`, then `bin/rails db:migrate`. Creating endpoints and rotating secrets fail until you do. The generator writes the gem's webhook migrations your app doesn't have yet, here `add_webhook_secret_last4_to_webhooks_outgoing_endpoints`, which adds and backfills `webhooks_outgoing_endpoints.webhook_secret_last4`. It knows the migrations your app has by name, whatever their timestamps, so it never writes the starter repository's webhook migrations again, and running it twice writes nothing. Don't use `bin/rails bullet_train_outgoing_webhooks_engine:install:migrations`, which would copy migrations your app already has.
2. Tell your users that existing secrets can no longer be viewed. Anyone who hasn't stored theirs should rotate it.

### Secret prefix

```ruby
# config/environments/*.rb
# Prefix for newly generated secrets, so secret scanners (GitHub push protection, gitleaks) can recognize them.
# Existing secrets keep working; the HMAC key is always the whole string, prefix included.
config.outgoing_webhooks[:webhook_secret_prefix] = "whsec_"
```

To encrypt secrets at rest, see [Active Record Encryption](../active-record-encryption.md).

### Rotating a secret

Rotating keeps the old secret as `previous_webhook_secret` for `config.outgoing_webhooks[:webhook_secret_rotation_overlap]` (default 24 hours). During that window, endpoints on the current signature carry a `v2=` value for both secrets (see "Signatures" above), so a receiver can switch secrets without rejecting webhooks. Retries queued before the rotation are signed the same way. Legacy endpoints sign only with the newest secret, as before.

- **Rotate Secret** starts an overlap. **Rotate Secret and Revoke Old One** (`overlap: 0`) stops signing with the old secret immediately; use it after a leak.
- **Restore Previous Secret** undoes the rotation while the overlap runs. The newer secret stays valid until the same expiry.
- **Stop Using Previous Secret** ends the overlap early.
- Rotation skips validations, so it works even if the endpoint's stored URL no longer passes the URL checks.
- Each change records `webhook_secret_rotated_at` and `webhook_secret_rotated_by_id`, logs a line without the secret, and publishes `webhook_secret_changed.outgoing_webhooks` (payload: `action`, `endpoint_id`, `actor_id`, `actor_type`, `overlap`) for your own audit log.

Upgrading: copy `db/migrate/20261120000001_add_secret_rotation_to_webhooks_outgoing_endpoints.rb` from the gem and run it. It only adds nullable columns; rolling back the code leaves them unused, and `rails db:rollback` removes them. Whenever webhook secrets are encrypted (the default when keys exist), `previous_webhook_secret` is encrypted too.

After any rotation or restore, the newly active secret is shown once, like a new endpoint's secret.

## Destination Security (SSRF Protection)
Your users choose the URLs your servers call, so Bullet Train checks an endpoint's URL when it is saved new or changed, and again right before every delivery attempt.

- **Schemes:** only `https` in production. `http` is also allowed in development and test. Configure with `config.outgoing_webhooks[:allowed_schemes]`.
- **Ports:** only those in `config.outgoing_webhooks[:allowed_ports]`, which is `[80, 443]` by default. In the test environment, loopback hosts (`localhost`, `127.0.0.0/8`, `::1`) may use any port, so system tests can deliver to the app's own test server; they are still rejected unless a test allows them (see "Delivering to the app's test server in system tests").
- **Credentials:** URLs with a username or password are rejected.
- **Hostnames:** names with an empty label, such as `hooks..example.com` or `hooks.example.com..`, are rejected. `blocked_hostnames` (default `localhost`) are always rejected. `allowed_hostnames` and `custom_allow_callback` skip the address check, and `custom_block_callback` can reject anything else. Both lists take strings and regular expressions.
- **Addresses:** the hostname is resolved with the system resolver (A and AAAA records), and **every** address must pass the address policy below.
- **Lookups:** the system resolver waits at most `config.outgoing_webhooks[:dns_timeout]` seconds (3 by default). A hostname that doesn't resolve (NXDOMAIN, timeouts) fails validation with "could not be resolved", and a delivery records a failed attempt with `URI could not be resolved`. That failed attempt is retried on the normal schedule.
- **Pinning:** the delivery connects to an address that passed the check, so DNS rebinding between the check and the request can't redirect it. IPv4 addresses are tried first, and the next checked address is tried when one refuses the connection or can't be reached. The hostname is resolved again for every attempt, so receivers that change addresses keep working. TLS still sends the hostname for SNI and verifies the certificate against it, and the `Host` header carries the hostname and any non-default port.
- **Proxies:** the environment's proxy settings (`http_proxy`, `https_proxy`) are never used. See "Outbound proxy" below.
- **Redirects:** never followed. A 3xx response is a failed attempt.

URLs blocked by these rules are reported to `config.outgoing_webhooks[:audit_callback]`, which logs them by default. URLs that don't parse or don't resolve aren't reported. You should also add your application's own public hostname to `blocked_hostnames`.

To change the rules, use the callbacks above or override `check_destination(uri)` in `Webhooks::Outgoing::Endpoint` and `Webhooks::Outgoing::DeliveryAttempt`. Both the URL validation and every delivery attempt call it. It returns a `Webhooks::Outgoing::UriFiltering::Destination` with the addresses to connect to, or the reason the URL is blocked.

### Address policy
Deliveries only go to public addresses. `BulletTrain::OutgoingWebhooks::IpClassification` decides which addresses are public:

```ruby
BulletTrain::OutgoingWebhooks::IpClassification.public_ip?("8.8.8.8")    # => true
BulletTrain::OutgoingWebhooks::IpClassification.public_ip?("10.0.0.1")   # => false
BulletTrain::OutgoingWebhooks::IpClassification.classify("::ffff:127.0.0.1").reason # => :embedded_ipv4
```

An address is public only if it is outside every block of the [IANA IPv4](https://www.iana.org/assignments/iana-ipv4-special-registry/) and [IPv6](https://www.iana.org/assignments/iana-ipv6-special-registry/) Special-Purpose Address Registries. A copy of the registry data, dated 2025-10-09, is vendored in `lib/bullet_train/outgoing_webhooks/ip_classification/` along with instructions for updating it. The policy blocks:

- loopback, unspecified (`0.0.0.0`, `::`), "this network", and limited broadcast
- private-use (RFC 1918), shared address space (CGNAT, `100.64.0.0/10`), link-local, unique-local (`fc00::/7`), and deprecated site-local (`fec0::/10`) addresses
- cloud metadata and credential services: `169.254.169.254`, `169.254.170.2`, `169.254.170.23`, `fd00:ec2::254`, `fd00:ec2::23`, `100.100.100.200`, and Azure's WireServer at `168.63.129.16`, which is in public address space but answers only inside Azure
- multicast, reserved (`240.0.0.0/4`), documentation, benchmarking, discard-only, and IETF protocol ranges, plus IPv6 outside global unicast (`2000::/3`)
- the anycast, AS112, AMT, ORCHIDv2, and DET blocks, even though the registries mark them globally reachable: no webhook receiver uses them, and an anycast address is answered by the nearest server, which can be inside your network
- IPv4-compatible IPv6 addresses (`::/96`), always
- IPv4-mapped (`::ffff:0:0/96`), NAT64 (`64:ff9b::/96`), 6to4, and Teredo addresses whose embedded IPv4 addresses are blocked. Teredo addresses embed two, and both count.
- anything that isn't a single valid IP address

#### Exceptions and extra blocks
Two settings change the policy, and `allowed_cidrs` wins over `blocked_cidrs`:

- `allowed_cidrs` (empty by default) allows the addresses of known internal receivers. Each entry must be a `/16` or narrower for IPv4 and a `/48` or narrower for IPv6. No entry can allow unspecified, broadcast, multicast, IPv4-compatible, or cloud metadata addresses, including when they are embedded in IPv6.
- `blocked_cidrs` blocks more addresses, such as public ranges your cloud provider uses for internal services. Its default lists the common private ranges, which the policy above already blocks.

An address is allowed when it is public or inside `allowed_cidrs`, and it isn't inside `blocked_cidrs` unless `allowed_cidrs` also covers it. In `config/environments/production.rb`:

```ruby
config.outgoing_webhooks[:allowed_cidrs] = %w[10.20.30.0/24]
```

That allows `10.20.30.5` with the default `blocked_cidrs`. The app doesn't boot when an `allowed_cidrs` entry is too broad or isn't an IP address or range, or when a `blocked_cidrs` entry isn't one.

### Resolvers
`config.outgoing_webhooks[:resolver]` controls how hostnames are resolved:

- `:system` (default): the system resolver, A and AAAA records, limited by `dns_timeout`.
- `:authoritative`: the previous behavior. Asks the domain's authoritative nameserver directly (found through `public_resolvers`, which nothing else uses) and caches the answer for its TTL. It doesn't follow CNAMEs, only resolves A records, and needs outbound DNS to the public resolvers.
- A callable such as `->(hostname) { ["93.184.215.14"] }` that returns every address for the hostname. This is useful in tests, so they never use live DNS.

The app doesn't boot if `resolver` is anything else, if `dns_timeout` isn't a positive number, or if `proxy` isn't an `http://` URL.

### Outbound proxy
If your servers reach the internet through a proxy, set it explicitly:

```ruby
config.outgoing_webhooks[:proxy] = "http://proxy.internal:3128"
```

The URL can include a username and password. For `https` endpoints the proxy is asked to `CONNECT` to the address that passed the check, so pinning still applies. A plain `http` delivery through a proxy is sent with the hostname, and the proxy resolves it itself, so only the proxy's own rules protect those deliveries.

### Delivering to a local receiver in development
In `config/environments/development.rb`, either allow the receiver narrowly:

```ruby
config.outgoing_webhooks[:allowed_hostnames] = ["localhost"]
config.outgoing_webhooks[:blocked_hostnames] = []
config.outgoing_webhooks[:allowed_ports] += [3000]
```

or turn off every destination check:

```ruby
config.outgoing_webhooks[:allow_unsafe_destinations] = true
```

`allow_unsafe_destinations` is ignored in every environment except development. So is `BulletTrain::OutgoingWebhooks.http_verify_mode`, which can turn off certificate verification for a local receiver with a self-signed certificate. Outside development and test it is ignored, and the app logs a deprecation warning at boot.

### Delivering to the app's test server in system tests
A system test can deliver to the app's own test server, such as Capybara's, by allowing its host for the test, as the starter app's `test/system/webhooks_system_test.rb` does:

```ruby
Rails.configuration.outgoing_webhooks[:allowed_hostnames] = [URI.parse(Capybara.app_host).host]
Rails.configuration.outgoing_webhooks[:blocked_hostnames] = []
```

That server listens on a random port, so in the test environment loopback hosts may use any port. In every other environment they need a port in `allowed_ports`.

### Upgrading
These checks used to run only with `BulletTrain::OutgoingWebhooks.advanced_hostname_security = true`. That setting is now ignored, assigning it logs a deprecation warning, and the checks always run. After upgrading:

- Existing endpoints that use `http`, a non-standard port, credentials in the URL, or an internal address fail delivery with `URI is not allowed`. They can still be renamed, deactivated, reactivated, and have their secret rotated, because the URL is only checked again when it changes.
- To find those endpoints, run this in a console of the upgraded app, for example on staging, before you deploy to production:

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

- Deliveries now go only to public addresses (see "Address policy"). If you deliver to an internal receiver, add its range to `allowed_cidrs`.
- An `allowed_cidrs` entry broader than a `/16` (IPv4) or `/48` (IPv6) now stops the app from booting. Split it into narrower ranges that cover only your receivers.
- `allowed_ports` is now the whole list of allowed ports. Add to it (`+= [8443]`) instead of replacing it, unless you want to drop 80 or 443.
- If you relied on the authoritative-nameserver lookup, set `config.outgoing_webhooks[:resolver] = :authoritative`.
- If you deliver through an outbound proxy, set `config.outgoing_webhooks[:proxy]`. The environment's proxy is no longer used.
- If you set `http_verify_mode = OpenSSL::SSL::VERIFY_NONE` to work around certificate errors in advanced mode, remove it. Certificates are now verified against the hostname, and the setting is ignored outside development and test.
- If you overrode `allowed_uri?` or `_allowed_uri?` to add your own rules: `_allowed_uri?` is gone, and `allowed_uri?` is no longer consulted before deliveries. Move the rules to `custom_block_callback` or `custom_allow_callback`, or override `check_destination`.

## Endpoint Deactivation

Note: This feature is enabled by default. Before it was opt-in; see "Upgrading to automatic deactivation" below.

To prevent resource waste and improve system reliability, Bullet Train can automatically deactivate webhook endpoints that consistently fail to receive deliveries. This feature helps handle situations where an endpoint URL goes down hard and stays down for an extended period.

This automatic deactivation system ensures that resources aren't wasted on persistently failing endpoints while still providing a reasonable grace period for temporary outages and recovery scenarios.

### Configuration

To keep sending to endpoints however long they fail, open `config/environments/development.rb` and `config/environments/production.rb` and set `automatic_endpoint_deactivation_enabled` to `false`:

```ruby
config.outgoing_webhooks[:automatic_endpoint_deactivation_enabled] = false
```

Optionally change when an endpoint is marked and how long its grace period lasts:

```ruby
  config.outgoing_webhooks[:automatic_endpoint_deactivation_settings] = {
    max_limit: 50,
    deactivation_in: 3.days
  }
```

### Notification emails

When an endpoint is marked for deactivation, and again when it's deactivated, `Webhooks::Outgoing::EndpointMailer` emails the endpoint's `notification_recipients`: by default the team's primary contact, the admin who signed up first. To send elsewhere, add `app/models/webhooks/outgoing/endpoint.rb` to your app, which replaces the gem's model:

```ruby
class Webhooks::Outgoing::Endpoint < ApplicationRecord
  include Webhooks::Outgoing::EndpointSupport
  include Webhooks::Outgoing::EndpointDeactivatable

  # One address or several; nil, "" or [] sends no email.
  def notification_recipients
    team.admin_users.map(&:email)
  end
end
```

The email's button links to the endpoint's page. Override `notification_url(routes)` on the same model to link elsewhere, building the URL with the app's URL helpers in `routes`, or to return `nil` and leave the button out.

### How it works:

1. **Normal Operation**: Webhooks are delivered normally to healthy endpoints
2. **Endpoint Failure**: When an endpoint becomes unavailable, webhook deliveries begin failing
3. **Delivery Attempts**: New webhook deliveries (WD1, WD2, WD3, etc.) are attempted but fail and trigger reattempts
4. **Exhaustion Tracking**: After ~25 hours, WD1 exhausts its reattempts and increments the endpoint's failed deliveries counter to 1
5. **Counter Increment**: As other delivery attempts become exhausted, the failed counter continues to increment
6. **Deactivation Mark**: Once the counter reaches the maximum threshold (`max_limit` config), the endpoint transitions to the "marked for deactivation" state
7. **Grace Period**: Additional deliveries may still be attempted for 3 days after the endpoint is marked for deactivation. The period can be configured with `deactivation_in` config.
8. **Final Deactivation**: After the `deactivation_in` grace period (3 days by default), the next delivery attempt to become exhausted will trigger the endpoint to be deactivated.
9. **Next Deliveries**: All future deliveries will be ignored and no attempt will be created. However, `deliveries` will still be created for debugging purposes and to ensure that the webhook was triggered.

### Recovery:

If any delivery is successfully delivered before the endpoint is deactivated (indicating the endpoint URL has recovered), the system will:
- Reset the endpoint's failed deliveries counter to 0
- Unmark the endpoint for deactivation
- Resume normal webhook delivery operations

### Activating and deactivating by hand

A deactivated endpoint gets no deliveries until someone activates it again, which also starts its failure tracking over. People who can manage the endpoint use **Activate** and **Deactivate** on its page. API clients with the same permission use:

- `POST /api/v1/webhooks/outgoing/endpoints/:id/activate`
- `POST /api/v1/webhooks/outgoing/endpoints/:id/deactivate`

Both return the endpoint, and both succeed without a change when the endpoint is already in that state. Setting `deactivated_at` through `PATCH /api/v1/webhooks/outgoing/endpoints/:id` still works.

### Upgrading to automatic deactivation

Automatic deactivation used to be off unless an app turned it on. It is now on, so after upgrading:

- Endpoints whose deliveries keep failing start counting toward deactivation. An endpoint is marked once 50 deliveries in a row have used every attempt, and deactivated when another one does at least 3 days later. No endpoint is deactivated sooner than 3 days after the upgrade.
- The endpoint's `notification_recipients`, by default the team's primary contact, get an email when it is marked and another when it is deactivated. Check that the wording in `Webhooks::Outgoing::EndpointMailer`'s views suits your customers.
- Deliveries to a deactivated endpoint are recorded but never sent, until someone activates the endpoint again.
- To keep the previous behavior, set `config.outgoing_webhooks[:automatic_endpoint_deactivation_enabled] = false`. Apps that already set it to `true` see no change.

## Queues, Timeouts and Response Limits

### Queues
`Webhooks::Outgoing::DeliveryJob`, which makes the HTTP requests, runs on the `webhooks` queue. `Webhooks::Outgoing::GenerateJob`, which builds each payload from the record when it runs, stays on `default`, so payloads are built soon after the change and not behind slow deliveries. Your worker has to consume both queues. New applications list them in `config/sidekiq.yml` in strict order, with `webhooks` right after `default`:

```yaml
:queues:
  - critical
  - default
  - webhooks
  - mailers
  - low
  - action_mailbox_routing
```

In strict order a thread always takes a job from the first queue that has one, so jobs on `critical` and `default` go before webhook deliveries, and a new app job waits at most for a thread that is already in a webhook request (see `delivery_attempt_timeout` below). The cost is that webhooks wait during a long `default` backlog, and the queues after `webhooks` wait during a webhook backlog. Weighted queues (`- [webhooks, 3]`) let no queue starve, but they take webhook jobs ahead of waiting app jobs on a share of fetches, and a webhook attempt against a slow endpoint can hold its thread far longer than a typical app job.

To use different queues, set them in `config/application.rb` or an initializer:

```ruby
config.outgoing_webhooks[:delivery_queue] = :default
config.outgoing_webhooks[:generate_queue] = :default
```

### Upgrading an existing application
Before this change, webhook deliveries ran on `default`. After upgrading, add `webhooks` to the queues of every Sidekiq process that should deliver webhooks (normally `config/sidekiq.yml`, and any `-q` flags in your `Procfile` or deploy config).

When a Sidekiq process starts without consuming `webhooks`, Bullet Train logs a warning. If a capsule of that process consumes `default`, where deliveries ran before, `webhooks` is added to that capsule right after `default` (with the same weight when its queues are weighted). The processes that delivered webhooks before keep delivering them, with about the same priority. A process that doesn't consume `default`, such as `sidekiq -q critical`, is left as it is. Fix the config to silence the warning. If only a dedicated process should consume `webhooks`, disable the fallback in the others:

```ruby
config.outgoing_webhooks[:sidekiq_queue_fallback] = false
```

The check runs when a Sidekiq server or embedded Sidekiq starts, after all of its configuration, and only when Active Job uses the Sidekiq adapter. On Sidekiq versions whose capsules have no weights (6.x and early 7.0 releases) it only logs a warning. With other job backends, make sure your workers consume the queue yourself: a worker that lists its queues and leaves out `webhooks` stops delivering webhooks without any warning.

Jobs already enqueued on `default` before the upgrade are still processed there. If you roll back to a version without the `webhooks` queue, jobs already on it, including retries scheduled up to 24 hours ahead, wait there until a worker consumes `webhooks` again.

### Isolation
A named queue controls ordering, not capacity. Every queue in a Sidekiq process shares that process's threads (5 by default). If slow endpoints keep all 5 threads busy, other queues wait as well. The timeouts below bound how long that can last. For hard isolation, give webhooks dedicated threads in one of two ways:

- **A capsule** in the same process. Add `config.capsule("webhooks") { |c| c.concurrency = 2; c.queues = %w[webhooks] }` to `config/initializers/sidekiq.rb`, and remove `webhooks` from `config/sidekiq.yml` if the main threads shouldn't take webhook jobs. This is cheap, but it shares the process's CPU, memory and GVL, and the database pool (`RAILS_MAX_THREADS`) must cover the threads of all capsules.
- **A separate worker process**, such as `webhooks: bundle exec sidekiq -q webhooks -c 5`. It is fully isolated and scales on its own, but it costs another dyno or container. Remove `webhooks` from the main process's queues and set `sidekiq_queue_fallback` to `false` there.

### Timeouts
Each delivery attempt uses short timeouts. A timeout is recorded as a failed attempt, with response code `0` (or the status, if it had arrived) and an error such as `Timed out: no data received for 10 seconds`, and retried on the normal schedule.

| Setting | Default | Applies to |
| --- | --- | --- |
| `http_open_timeout` | 5 seconds | TCP connect, and separately the TLS handshake (Net::HTTP bounds the handshake with the open timeout) |
| `http_read_timeout` | 10 seconds | each read from the socket |
| `http_write_timeout` | 10 seconds | each write of the request |
| `delivery_attempt_timeout` | 15 seconds | the whole attempt: checking the destination (which resolves its hostname), connect, TLS, sending, and reading the response |

The read timeout restarts on every packet, so a server that trickles a byte every few seconds would never trip it. `delivery_attempt_timeout` is the hard upper bound on how long one attempt can hold a worker thread. A setting that is missing or `nil` uses its default.

When an endpoint answers with a 2xx status but the rest of its response doesn't arrive within these limits, the attempt still counts as delivered, because the endpoint has accepted the event and a retry would deliver it twice. The attempt keeps the status and the body read so far, and its error says why the response is incomplete.

```ruby
config.outgoing_webhooks[:http_read_timeout] = 5
config.outgoing_webhooks[:delivery_attempt_timeout] = 10
```

### Response body limit
Only the first `max_response_body_bytes` (4 KB by default) of an endpoint's response body are stored in the delivery attempt's `response_body`. Bullet Train streams the response and stops reading once the body passes that limit, or once the status line and headers pass 64 KB, and closes the connection, so a large response is never held in memory. A truncated body ends with `[truncated: response body exceeded 4096 bytes]`. Bytes that aren't valid UTF-8 and NUL bytes are removed from the stored body, status message and error.

## Delivery History Retention

Events, deliveries and delivery attempts (including stored response bodies) are deleted once they're older than a retention period. `Webhooks::Outgoing::DeliveryHistoryCleanupJob` does this, and you need to schedule it (see below). Until you schedule it, nothing is deleted.

| History | Deleted when | Setting | Default |
| --- | --- | --- | --- |
| Delivered deliveries, with their attempts | created and last updated more than the period ago | `delivery_retention_period` | `7.days` |
| Deliveries that were never delivered, with their attempts: out of attempts, never attempted (for example to a deactivated endpoint), or whose retries stopped | created and last updated more than the period ago | `failed_delivery_retention_period` | `30.days` |
| Deliveries marked as duplicates (`duplicate_of_id`), with their attempts | created and last updated (marking a duplicate updates it) more than the period ago | `failed_delivery_retention_period` | `30.days` |
| Events | no deliveries remain, and the event was created more than the shorter of the two periods ago | | |

Why these defaults: a delivered webhook needs no action, and a week covers the whole retry schedule (about 25 hours) and leaves time to debug a recent integration. A delivery that was never delivered is what someone has to investigate or redeliver after an outage, so it's kept for 30 days, long after anything would send it automatically. Marked duplicates are the record of a one-off cleanup, so they're kept as long. All of them are still bounded.

What is never deleted:

- A delivery that was created or updated within its period, for example by a manual redelivery.
- A delivery that marked duplicates point at, until those duplicates are deleted, so `duplicate_of_id` always points at an existing delivery.
- An event that still has any delivery.
- A row that another transaction has locked. The cleanup skips it and deletes it on a later run. A delivery attempt doesn't lock its delivery, so if someone sends a delivery again by hand at the moment the cleanup deletes it, the record of that attempt can be lost.

A delivery's attempts are always deleted with it, never on their own, so the history you keep is complete and its attempt numbers don't change. Endpoints are never deleted.

Once an event's delivery to an endpoint is deleted, `Event#deliver` no longer knows that the endpoint received it. Calling it again for an event that's still kept, because another of its deliveries remains, sends to that endpoint again. Nothing in the gem calls it twice.

### Configuration

The settings live in `config.outgoing_webhooks`, like the other outgoing webhooks options. Set them in `config/environments/production.rb` (or any environment file or initializer):

```ruby
# Keep delivered history for 14 days and everything else for 90 days.
config.outgoing_webhooks[:delivery_retention_period] = 14.days
config.outgoing_webhooks[:failed_delivery_retention_period] = 90.days

# Rows deleted per transaction. Lower it if each delete takes too long on your database.
config.outgoing_webhooks[:retention_batch_size] = 1000
```

Each period is a duration such as `14.days`, or `nil` to keep that kind of history forever. `failed_delivery_retention_period` must be longer than the retry schedule (about 25 hours), so a delivery with a retry still scheduled is never deleted. A plain number such as `14` would mean 14 seconds, so the cleanup raises an `ArgumentError`, before it deletes anything, when a setting isn't valid. The job reads these settings every time it runs.

### Scheduling the cleanup

Run the cleanup once a day. Either use your platform's scheduler to run the rake task. Like `deduplicate_deliveries`, the task only reports what it would do unless you set `CONFIRM=1`:

```bash
CONFIRM=1 bin/rails bullet_train:outgoing_webhooks:prune_delivery_history
```

- Heroku: add a daily job with this command to the Heroku Scheduler add-on, which the Bullet Train `app.json` includes.
- Render: uncomment the `prune-outgoing-webhook-history` cron job in the Bullet Train `render.yaml`, or add a [cron job](https://render.com/docs/cronjobs) with schedule `0 4 * * *` and this command.
- A server with cron: `0 4 * * * cd /path/to/app && RAILS_ENV=production CONFIRM=1 bin/rails bullet_train:outgoing_webhooks:prune_delivery_history`

Or, if your app already runs a recurring job scheduler, enqueue the job daily. The job always deletes. With Solid Queue, in `config/recurring.yml`:

```yaml
production:
  prune_outgoing_webhook_history:
    class: Webhooks::Outgoing::DeliveryHistoryCleanupJob
    schedule: every day at 4am
```

With [sidekiq-cron](https://github.com/sidekiq-cron/sidekiq-cron):

```ruby
Sidekiq::Cron::Job.create(name: "Prune outgoing webhook history", cron: "0 4 * * *", class: "Webhooks::Outgoing::DeliveryHistoryCleanupJob")
```

The job runs on the outgoing webhooks queue (`config.outgoing_webhooks[:queue]` when set, otherwise `default`).

To see what the next run would delete without deleting anything, run the task without `CONFIRM=1`:

```bash
bin/rails bullet_train:outgoing_webhooks:prune_delivery_history
```

It counts what a run would delete at that moment, including deliveries that become deletable once their duplicates are deleted, and events whose last deliveries would be deleted. It doesn't lock any rows.

Each run logs one line to the Rails log with the number of deliveries, attempts and events it deleted, and the rake task prints it too.

### How it scales

Rows are deleted by primary key, `retention_batch_size` at a time, each batch in its own short transaction. Each batch continues after the last row the previous batch locked, so a run reads each old row it keeps once, not once per batch. Records are never loaded into memory, and no callbacks run. Candidates are locked with `FOR UPDATE SKIP LOCKED`, so the cleanup never waits on a locked row, and two runs at once (an overlapping schedule, or a retried job) share the work instead of deleting anything twice. Running it again deletes only what has aged out since. The first run on a large existing table can take a while. It's safe to stop and run again.

### Upgrading to delivery history retention

Copy the migration that adds the indexes the cleanup uses, and run it. It needs the two delivery deduplication migrations (see [Upgrading to delivery deduplication](#upgrading-to-delivery-deduplication) above):

```bash
cp `bundle show bullet_train-outgoing_webhooks`/db/migrate/20261119000003_add_retention_indexes_to_webhooks_outgoing.rb db/migrate/
bin/rails db:migrate
```

It adds indexes on `webhooks_outgoing_deliveries.created_at`, `webhooks_outgoing_deliveries.event_id`, `webhooks_outgoing_deliveries.duplicate_of_id` (partial, only marked duplicates), `webhooks_outgoing_events.created_at` and `webhooks_outgoing_delivery_attempts.delivery_id` (Bullet Train apps already have this one, so it's skipped). On PostgreSQL they're built `CONCURRENTLY`, so writes aren't blocked. If the migration stops part-way, for example on a statement timeout, run it again: it skips the indexes that are already built and rebuilds an interrupted one.

Then schedule the cleanup. Its first run deletes everything older than the retention periods, so if you want to keep more history, set the periods first, and run the task without `CONFIRM=1` to see how much it will delete.

## Future Plans
 - Allow users to filter webhooks to be generated by a given parent model. For example, they should be able to subscribe to `post.created`, but only for `Post` objects created within a certain `Project`.
 - Integrate [Hammerstone Refine](https://hammerstone.dev) to allow even greater configurability for filtering webhooks.
