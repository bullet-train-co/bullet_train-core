# Webhook Secrets

Each endpoint has a secret that signs its deliveries. Anyone who has it can forge webhooks to that endpoint, so Bullet Train Outgoing Webhooks treats it like a password.

## What Bullet Train Outgoing Webhooks Does
- **Shows a secret once.** The full secret appears right after an endpoint is created or its secret is rotated, in the UI and in the API response. After that, everyone sees only its last 4 characters. There is no way to reveal a secret again: someone who lost theirs rotates it.
- **Authorizes rotation.** Rotating a secret needs `manage` on the endpoint.
- **Rotates without downtime.** After a rotation, the previous secret stays valid for 24 hours, so a receiver can switch secrets without rejecting webhooks.
- **Encrypts secrets at rest,** on Rails 8.1 or later, when your application has Active Record encryption keys.
- **Reports changes.** Every change to a secret publishes a `webhook_secret_changed.outgoing_webhooks` notification, without the secret, that you can subscribe to for your audit log.

## Rotating a Secret
The endpoint's page has these actions, for people who can manage the endpoint:

- **Rotate Secret** creates a new secret and keeps the previous one valid for 24 hours.
- **Rotate Secret and Revoke Old One** stops signing with the old secret immediately. Use it after a leak.
- **Restore Previous Secret** undoes a rotation while the previous secret is still valid.
- **Stop Using Previous Secret** ends the overlap early.

API clients rotate with `POST /api/v1/webhooks/outgoing/endpoints/:id/rotate_secret`.

To change how long the previous secret stays valid:

```ruby
# config/application.rb
config.outgoing_webhooks[:webhook_secret_rotation_overlap] = 48.hours
```

During the overlap, endpoints on the [current signature](/docs/webhooks/outgoing/signatures#signature-methods) sign with both secrets. Endpoints on the legacy signature sign only with the new one.

## Secret Prefix
To let secret scanners such as GitHub's push protection recognize your webhook secrets, give new ones a prefix. Existing secrets keep working.

```ruby
# config/application.rb
config.outgoing_webhooks[:webhook_secret_prefix] = "whsec_"
```

## Encryption at Rest
Secrets are encrypted with [Active Record encryption](https://guides.rubyonrails.org/active_record_encryption.html), which protects them in database dumps, backups and read replicas.

- New Bullet Train applications get encryption keys from `bin/secrets`. For an existing application, run `bin/rails db:encryption:init` and add the keys to your credentials.
- With keys, on Rails 8.1 or later, new and rotated secrets are encrypted. The Upgrade Guide shows how to [encrypt the secrets you already have](/docs/webhooks/outgoing/upgrading#6-encrypt-the-webhook-secrets-you-already-have).
- Without keys, or on an earlier Rails, secrets are stored in plaintext, webhooks are signed as usual, and the application logs a warning at boot.
- To require encryption, set `config.outgoing_webhooks[:encrypt_webhook_secrets] = true` in `config/application.rb`. The application then refuses to boot when secrets can't be encrypted. Set it to `false` to turn encryption off without a warning.
- Before you turn encryption off, remove the keys or move to a Rails version before 8.1, run `bin/rails bullet_train:outgoing_webhooks:decrypt_webhook_secrets`. Otherwise deliveries fail until the secrets can be read again.
- After you add a new encryption key, run `bin/rails bullet_train:outgoing_webhooks:encrypt_webhook_secrets` again to re-encrypt every secret with it, before you remove the old key.
- If you lose the encryption keys, the secrets can't be recovered. Every endpoint's secret then has to be rotated.
