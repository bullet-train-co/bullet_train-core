# Webhook Signatures

Every webhook is signed with its endpoint's secret, so the receiver can check that it came from your application and wasn't changed on the way.

## Headers
Each request carries three headers. Their names start with a namespace, shown here as `<namespace>`. A new Bullet Train application sets it in each file in `config/environments`, and that is where to change it:

```ruby
# config/environments/production.rb
config.outgoing_webhooks[:webhook_headers_namespace] = "X-Webhook-Your-Application"
```

| Header | Value |
| --- | --- |
| `<namespace>-Id` | The event's ID. Every attempt and redelivery of an event carries the same one. |
| `<namespace>-Timestamp` | When the attempt was signed, in Unix seconds. |
| `<namespace>-Signature` | The signature. |

## Signature Methods
Each endpoint signs with one of two methods. Its page shows which, and so does `signature_method` in the API.

- **Current:** `v2=<hex>`, where `<hex>` is the HMAC-SHA256 of `"#{id}.#{timestamp}.#{body}"` with the endpoint's secret. While a rotated secret's predecessor is still valid, the header has one `v2=` value for each secret, separated by commas. A receiver accepts the request when any of them matches.
- **Legacy:** the bare hex HMAC-SHA256 of `"#{timestamp}.#{body}"`.

New endpoints use the current signature. Endpoints created before it existed keep sending the legacy signature, unchanged, for as long as you like. It isn't deprecated.

To move an endpoint to the current signature, use **Upgrade to Current Signature** on its page, or `POST /api/v1/webhooks/outgoing/endpoints/:id/upgrade_signature`. Update the receiver first, because an upgrade can't be undone.

## Verifying
In Ruby, `BulletTrain::OutgoingWebhooks::Signature.verify_request(request, secret)` verifies either method. Receivers in other languages can port [`signature.rb`](https://github.com/bullet-train-co/bullet_train-core/blob/main/bullet_train-outgoing_webhooks/lib/bullet_train/outgoing_webhooks/signature.rb).

A receiver should also:

- Verify the raw request body, not JSON it has parsed and serialized again.
- Reject old timestamps. `verify_request` rejects those more than 10 minutes old.
- Ignore event IDs it has already handled. `verify_request` does this when you pass `replay_store: Rails.cache`.

`verify_request` still accepts timestamps up to 10 minutes in the future, and logs a deprecation warning for any that is more than 60 seconds ahead. The next major version will reject those. To reject them now, in the application that verifies the webhooks:

```ruby
# config/application.rb
config.outgoing_webhooks[:event_verification_future_tolerance_seconds] = 60
```
