# Outgoing Webhook Delivery

Webhooks are delivered in background jobs. An attempt fails when the endpoint answers with a status outside the 2XX series, or doesn't answer in time.

## What Bullet Train Does
- **Retries.** A delivery gets up to 7 attempts over about 25 hours: the first right away, then after 15 seconds, 1 minute, 5 minutes, 15 minutes, 1 hour and 24 hours.
- **One delivery per endpoint.** An event is delivered to each subscribed endpoint once, even if it is dispatched twice or from two processes at the same time.
- **A dedicated queue.** Deliveries run on the `webhooks` queue, so a slow receiver doesn't hold up your other jobs.
- **Time and size limits.** Every attempt has timeouts, and only the start of a response is stored.
- **Delivery history.** Your users can see every delivery and attempt, with the response it got.
- **Manual redelivery.** Your users can send a webhook again when it wasn't delivered.
- **History retention.** Old history is pruned, once you schedule the cleanup.

## Queues
Your workers have to consume the `webhooks` queue. New Bullet Train applications list it in `config/sidekiq.yml`, right after `default`:

```yaml
:queues:
  - critical
  - default
  - webhooks
  - mailers
  - low
  - action_mailbox_routing
```

Payloads are built by a separate job that stays on `default`, so they're built soon after a record changes and not behind slow deliveries. To use other queues:

```ruby
config.outgoing_webhooks[:delivery_queue] = :default
config.outgoing_webhooks[:generate_queue] = :default
```

If a Sidekiq process that consumes `default` starts without `webhooks`, Bullet Train logs a warning and adds the queue for that process, so an older `config/sidekiq.yml` doesn't stall your webhooks. Set `config.outgoing_webhooks[:sidekiq_queue_fallback]` to `false` to turn that off. With other job backends, check that your workers consume the queue: nothing warns you when they don't.

## Time and Size Limits
Each attempt may take 15 seconds in total, with 5 seconds to connect and 10 seconds for each read and write. A timeout is a failed attempt and is retried, unless the endpoint had already answered with a 2XX status, in which case the webhook counts as delivered. Only the first 4 KB of a response body is read and stored.

The settings are `delivery_attempt_timeout`, `http_open_timeout`, `http_read_timeout`, `http_write_timeout` and `max_response_body_bytes`.

## Manual Redelivery
A delivery that hasn't been delivered has a **Redeliver** button on its page, for anyone who can update its endpoint.

- It sends the same event, with the same payload and event ID, and a fresh timestamp and signature.
- It goes to the endpoint's current URL, so it works after someone fixes the URL.
- It doesn't use up one of the delivery's automatic attempts.
- It's refused while the endpoint is deactivated.

A redelivery can reach a receiver that already processed the event, for example when the receiver handled it but answered too late. Receivers should remember the event ID, which is in the `<namespace>-Id` header and in the payload as `event_id`, and ignore events they've already handled.

## Delivery History Retention
Events, deliveries and attempts are kept forever until you schedule the cleanup. Run it once a day, either as a rake task from your platform's scheduler:

```bash
CONFIRM=1 bin/rails bullet_train:outgoing_webhooks:prune_delivery_history
```

or by enqueuing `Webhooks::Outgoing::DeliveryHistoryCleanupJob` from a recurring job scheduler, such as Solid Queue's or sidekiq-cron. Without `CONFIRM=1`, the task only reports what it would delete.

By default, the cleanup deletes delivered deliveries after 7 days and deliveries that were never delivered after 30 days. Change that with `delivery_retention_period` and `failed_delivery_retention_period`. Set either to `nil` to keep that history forever.
