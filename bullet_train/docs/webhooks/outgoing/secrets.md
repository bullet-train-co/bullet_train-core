# Webhook Secrets

Each endpoint has a secret that signs its deliveries. Anyone who has it can forge webhooks to that endpoint, so Bullet Train Outgoing Webhooks treats it like a password.

## What Bullet Train Outgoing Webhooks Does
- **Shows a secret once.** The endpoint page shows the full secret once after you create the endpoint, rotate its secret or restore the previous one. The API returns it only on creation and rotation. Otherwise, you see only the last four characters.
- **Authorizes rotation.** Rotating a secret requires `rotate_secret` on the endpoint. `manage` includes this permission.
- **Gives receivers time to switch.** The previous secret stays valid for 24 hours by default.
- **Encrypts secrets at rest,** on Rails 8.1 or later, when your application has Active Record encryption keys.
- **Reports changes.** Every change to a secret publishes a `webhook_secret_changed.outgoing_webhooks` notification, without the secret, that you can subscribe to for your audit log.

## Rotating a Secret
On the endpoint page:

1. Click **Rotate Secret** and copy the new secret to your receiver.
2. Once the receiver uses the new secret, you can click **Revoke Previous Secret** to end the overlap early. If the old secret leaked, revoke it immediately.

To undo the rotation, click **Restore Previous Secret**. This swaps the two secrets without extending the overlap. You can't restore an expired or revoked secret. When you open the page after the overlap ends, the expiration time and both actions are gone.

API clients rotate with `POST /api/v1/webhooks/outgoing/endpoints/:id/rotate_secret`.

To change how long the previous secret stays valid:

```ruby
# config/application.rb
config.outgoing_webhooks[:webhook_secret_rotation_overlap] = 48.hours
```

During the overlap, the [Standard Webhooks header](/docs/webhooks/outgoing/signatures#standard-webhooks) carries signatures from both secrets, even on legacy endpoints. [Bullet Train's current header](/docs/webhooks/outgoing/signatures#signature-methods) also includes both signatures. The legacy header uses only the current secret, so receivers that rely on it must switch immediately.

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
