# Active Record Encryption

Bullet Train can encrypt some secrets at rest with [Active Record encryption](https://guides.rubyonrails.org/active_record_encryption.html). Encryption protects database dumps, backups and read replicas. It does not protect against someone who controls a running app server, because that server holds the keys.

## What is protected

| Column | How | Turned on by |
| --- | --- | --- |
| `webhooks_outgoing_endpoints.webhook_secret` | Encrypted (non-deterministic) | Automatically on Rails 8.1 and later, when encryption keys exist (`config.outgoing_webhooks[:encrypt_webhook_secrets]`, default `:auto`). Without keys, or before Rails 8.1: plaintext plus a boot warning |
| `webhooks_outgoing_endpoints.webhook_secret_last4` | Not secret: the last 4 characters, shown in the UI and API | — |
| `users.otp_secret` | Encrypted by devise-two-factor | Automatically, when encryption keys exist (`two_factor_authentication_enabled?`) |
| `oauth_access_tokens.token`, `refresh_token`, `previous_refresh_token` | Hashed (SHA-256), not encrypted; needs no keys | Opt-in via `BULLET_TRAIN_API_SECRET_STORAGE=hashed`. See [docs/api/token-storage.md](./api/token-storage.md) |
| `oauth_access_grants.token` | Hashed (SHA-256), not encrypted; needs no keys | Opt-in via `BULLET_TRAIN_API_SECRET_STORAGE=hashed`. See [docs/api/token-storage.md](./api/token-storage.md) |
| `oauth_applications.secret` | Hashed (SHA-256), not encrypted; needs no keys | Opt-in via `BULLET_TRAIN_API_SECRET_STORAGE=hashed`. See [docs/api/token-storage.md](./api/token-storage.md) |
| `oauth_stripe_accounts.data` | `credentials` (OAuth access and refresh tokens): encrypted (non-deterministic) in a new `encrypted_credentials` column | `config.integrations_stripe[:encrypt_oauth_credentials] = true` (off by default). See [stripe-connect-credential-encryption.md](./stripe-connect-credential-encryption.md) |

## Setting up keys

**New apps:** run `bin/secrets`. It generates per-environment credentials and runs `bin/rails db:encryption:init` for each environment, so webhook secrets are encrypted from the first endpoint on. `bin/setup` warns when the keys are missing.

**Existing apps:**

```sh
bin/rails db:encryption:init           # prints primary_key, deterministic_key, key_derivation_salt
EDITOR=vim bin/rails credentials:edit --environment production
```

```yaml
active_record_encryption:
  primary_key: <generated>
  deterministic_key: <generated>
  key_derivation_salt: <generated>
```

Keep the credentials key (`config/credentials/production.key` or `RAILS_MASTER_KEY`) out of the repository and out of database backups. **If you lose the encryption keys, encrypted values can't be recovered.** For webhook secrets that means rotating every endpoint's secret and giving receivers the new one.

Don't set the global `config.active_record.encryption.support_unencrypted_data = true`. It lets every encrypted attribute, including `otp_secret`, silently accept plaintext. The webhook secret migration uses a setting that applies to webhook secrets only.

## Encrypting webhook secrets

Encrypting webhook secrets needs **Rails 8.1 or later**. There, webhook secrets are encrypted by default whenever Active Record encryption keys are configured:

| `config.outgoing_webhooks[:encrypt_webhook_secrets]` | Rails 8.1+, keys configured | Rails 8.1+, no keys | Before Rails 8.1 |
| --- | --- | --- | --- |
| `:auto` (default) | Encrypted | Plaintext, webhooks still sign; one warning at boot (log, and stderr outside tests) | Plaintext, webhooks still sign; one warning at boot |
| `true` | Encrypted | Raises `MissingKeysError` at boot | Raises `UnsupportedRailsError` at boot |
| `false` | Plaintext, no warning | Plaintext, no warning | Plaintext, no warning |

The setting is read when the model class loads, so set it in `config/application.rb` or `config/environments/*.rb`, not in an initializer that runs later. Secret values never change, so receivers keep verifying.

### Why Rails 8.1

Rows written before encryption was turned on stay readable through `support_unencrypted_data` on the webhook secret columns only. Before Rails 8.1, that option only works while the global `support_unencrypted_data` is on too, which this guide says not to turn on, and Rails 7.0 doesn't have it. Encrypting there would make every existing secret raise when it's read, saved or signed with. So before Rails 8.1, webhook secrets stay plaintext, as they were before this release:

- `:auto` stays off and logs why, once, when the endpoint model loads.
- `true` refuses to boot (server, console, rake tasks and asset builds) with `UnsupportedRailsError`.
- The encrypt and decrypt tasks refuse to run with the same error and change nothing.

The rest of the outgoing webhooks gem still supports older Rails.

### Upgrading an app that already has keys

On Rails 8.1 or later, upgrading turns encryption on at the next deploy. New and rotated secrets are encrypted right away; existing rows stay plaintext and readable (`support_unencrypted_webhook_secrets` defaults to `true`) until you backfill them:

1. Back up the database.
2. Deploy the upgrade.
3. Encrypt the existing rows (also fills in `webhook_secret_last4` where it's missing):
   ```sh
   DRY_RUN=1 bin/rails bullet_train:outgoing_webhooks:encrypt_webhook_secrets   # counts only
   bin/rails bullet_train:outgoing_webhooks:encrypt_webhook_secrets
   ```
   It works in batches of 500, reports counts (never secret values), and is safe to run again.
4. Once it reports `0 plaintext`, stop accepting plaintext and deploy:
   ```ruby
   config.outgoing_webhooks[:support_unencrypted_webhook_secrets] = false
   ```

To keep plaintext instead, set `config.outgoing_webhooks[:encrypt_webhook_secrets] = false` before deploying.

### Upgrading Rails to 8.1 later

With `:auto` and keys, the deploy that moves an app to Rails 8.1 is the one that turns encryption on. Follow the steps above, with that deploy as step 2. To upgrade Rails now and encrypt later, set `encrypt_webhook_secrets` to `false` until you're ready.

### Upgrading an app without keys

Nothing changes: secrets stay plaintext and webhooks sign as before, but the app logs a warning at boot. Add keys (above), deploy on Rails 8.1 or later, and run the backfill to encrypt.

Signatures don't change: the secret is decrypted before signing, so receivers notice nothing.

If a stored secret is ciphertext that can't be decrypted (a key was removed too early, the keys are gone, or encryption was turned off or Rails downgraded below 8.1 before running the decrypt task), reading it raises `ActiveRecord::Encryption::Errors::Decryption` instead of signing with the ciphertext. The delivery attempt fails and is retried; fix the keys and it recovers.

### Rolling back

Run this **before** turning encryption off, removing the keys or downgrading Rails below 8.1, while the keys are still configured and the app is still on Rails 8.1:

```sh
DRY_RUN=1 bin/rails bullet_train:outgoing_webhooks:decrypt_webhook_secrets
bin/rails bullet_train:outgoing_webhooks:decrypt_webhook_secrets
```

Then set `config.outgoing_webhooks[:encrypt_webhook_secrets] = false` and deploy. If you skip the decrypt step, reading an encrypted secret raises and deliveries fail (and retry) instead of being signed with ciphertext; run the decrypt task with the keys restored to recover.

## Rotating encryption keys

**Rails encrypts with the last key in `primary_key` and decrypts with any of them.** Listing the new key first keeps encrypting with the old key, and removing the old key later makes those rows unreadable.

1. Generate a new key with `bin/rails db:encryption:init` (use its `primary_key`).
2. Add it **after** the current key and deploy:
   ```yaml
   active_record_encryption:
     primary_key:
       - <old key>
       - <new key>
   ```
3. Re-encrypt every row with the new key:
   ```sh
   bin/rails bullet_train:outgoing_webhooks:encrypt_webhook_secrets
   ```
4. Check in a console, with only `[<new key>]` configured, that a sample of endpoints still reads.
5. Remove the old key and deploy.
6. Keep the old key somewhere safe until every backup taken before step 3 has expired. Restoring those backups needs it.
