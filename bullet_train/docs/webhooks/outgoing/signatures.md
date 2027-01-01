# Webhook Signatures

Every webhook is signed with its endpoint's secret, so the receiver can check that it came from your application and wasn't changed on the way. Receivers can verify either [Standard Webhooks](https://www.standardwebhooks.com/) or Bullet Train's own headers.

## Standard Webhooks
Pass the endpoint's secret, the raw request body and the `Webhook-Id`, `Webhook-Timestamp` and `Webhook-Signature` headers to a [Standard Webhooks library](https://github.com/standard-webhooks/standard-webhooks#reference-implementations). In Ruby you can also use `BulletTrain::OutgoingWebhooks::Signature.verify_request(request, secret, standard: true)`. It checks only these headers.

The ID is the event ID and the timestamp is the attempt time in Unix seconds. Each `v1,` signature is the Base64-encoded HMAC-SHA256 of `id.timestamp.body`. During secret rotation, the header contains two signatures separated by a space, current first.

The default secret works as-is with Standard Webhooks SDKs: the 64 hex characters are also valid Base64. The SDK strips an optional `whsec_` prefix and Base64-decodes the rest. If a custom prefix makes the secret invalid Base64, Bullet Train signs with the entire secret as raw bytes. For SDKs that expect Base64, encode the full secret first (`Base64.strict_encode64(secret)` in Ruby).

## Bullet Train Headers
The original three headers are still sent. Their names start with a namespace, shown here as `<namespace>`. A new Bullet Train application sets it in each file in `config/environments`, and that is where to change it:

```ruby
# config/environments/production.rb
config.outgoing_webhooks[:webhook_headers_namespace] = "X-Webhook-Your-Application"
```

If the namespace is already `Webhook` (case-insensitive), only the original headers are sent to avoid a name collision. Choose a different namespace before using Standard Webhooks.

| Header | Value |
| --- | --- |
| `<namespace>-Id` | The event's ID. Every attempt and redelivery of an event carries the same one. |
| `<namespace>-Timestamp` | When the attempt was signed, in Unix seconds. |
| `<namespace>-Signature` | The signature. |

## Signature Methods
The signature method affects only `<namespace>-Signature`. It doesn't change the Standard Webhooks headers. Only legacy endpoints show the read-only **Signature** field on their page. The API reports `signature_method` as `current` or `legacy` for every endpoint.

- **Current:** `v2=<hex>`, where `<hex>` is the HMAC-SHA256 of `"#{id}.#{timestamp}.#{body}"` with the endpoint's secret. During rotation, the header has one `v2=` value for each active secret, separated by commas. A receiver accepts the request when any of them matches.
- **Legacy:** the bare hex HMAC-SHA256 of `"#{timestamp}.#{body}"` using only the current secret.

New endpoints use the current method automatically. The legacy method remains supported, and upgrading is optional.

To move an endpoint to the current signature, use **Upgrade to Current Signature** on its page, or `POST /api/v1/webhooks/outgoing/endpoints/:id/upgrade_signature`. Update the receiver first, because an upgrade can't be undone.

## Verifying
In Ruby, `BulletTrain::OutgoingWebhooks::Signature.verify_request(request, secret)` accepts either Bullet Train signature method. Always verify the raw request body. Parsing and reserializing JSON can change the signed bytes.

By default, `verify_request` rejects timestamps more than 10 minutes old. It accepts timestamps up to 10 minutes in the future and logs a deprecation warning for any more than 60 seconds ahead. The next major version will reject those. To reject them now, in the application that verifies the webhooks:

```ruby
# config/application.rb
config.outgoing_webhooks[:event_verification_future_tolerance_seconds] = 60
```

### Replays and Duplicate Events
Pass `replay_store: Rails.cache` to `verify_request` to reject repeated event IDs for twice the timestamp tolerance (20 minutes by default). This also rejects legitimate retries while the ID is cached.

Retries and [manual redeliveries](/docs/webhooks/outgoing/delivery#manual-redelivery) can arrive days later with a fresh timestamp. To avoid processing an event twice, store the verified payload's `event_id` in your database alongside the work it triggered.
