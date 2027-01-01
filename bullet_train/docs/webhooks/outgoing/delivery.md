# Outgoing Webhook Delivery

Webhooks are delivered in background jobs. An attempt fails when the endpoint answers with a status outside the 2XX series, or doesn't answer in time.

## What Bullet Train Outgoing Webhooks Does
- **Retries.** By default, Bullet Train makes up to 10 attempts over about three days, stopping at the first success.
- **A dedicated queue.** Deliveries run on the `webhooks` queue, so a slow receiver doesn't hold up your other jobs.
- **Time and size limits.** Every attempt has timeouts, and only the start of a response is stored.
- **Delivery history.** Your users can see every delivery and attempt, with the response it got.
- **Manual redelivery.** Your users can send a webhook again, even after a successful delivery.
- **History retention.** Old history is pruned, once you schedule the cleanup.

## Retry Schedule
The first attempt runs immediately. The default follows the [Standard Webhooks example](https://github.com/standard-webhooks/standard-webhooks/blob/main/spec/standard-webhooks.md#deliverability-and-reliability): Bullet Train waits 5 seconds after the first failure, then 5 minutes, 30 minutes, 2 hours, 5 hours, 10 hours, 14 hours, 20 hours and 24 hours after successive failures.

To set your own schedule, specify one delay per retry. For example, to try up to four times:

```ruby
# config/application.rb
config.outgoing_webhooks[:reattempt_schedule] = [30.seconds, 5.minutes, 2.hours]
```

Use positive durations or numbers of seconds. Set `[]` to turn off automatic retries, or `nil` for the default schedule. Workers use the current schedule when they run. If you prune history, keep `failed_delivery_retention_period` longer than the sum of the delays.

On a failed request, a receiver can ask for more time with `Retry-After: 600` (seconds) or an HTTP date. Bullet Train waits for the longer of the scheduled delay and the receiver's request, limiting the receiver's request to 24 hours. Invalid or past values are ignored. This never adds attempts or delays a manual redelivery. History cleanup keeps a failed delivery through the extended schedule and for the failed retention period afterwards.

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
# config/application.rb
config.outgoing_webhooks[:delivery_queue] = :default
config.outgoing_webhooks[:generate_queue] = :default
```

If a Sidekiq process that consumes `default` starts without `webhooks`, Bullet Train Outgoing Webhooks logs a warning and adds the queue for that process, so an older `config/sidekiq.yml` doesn't stall your webhooks. Set `config.outgoing_webhooks[:sidekiq_queue_fallback]` to `false` to turn that off. With other job backends, check that your workers consume the queue: nothing warns you when they don't.

## Time and Size Limits
Each attempt may take 15 seconds in total, with 5 seconds to connect and 10 seconds for each read and write. A timeout is a failed attempt and is retried, unless the endpoint had already answered with a 2XX status, in which case the webhook counts as delivered. Only the first 4 KB of a response body is read and stored.

To change the limits, set them in `config/application.rb`. The timeouts are in seconds, and these are the defaults:

```ruby
# config/application.rb
config.outgoing_webhooks[:delivery_attempt_timeout] = 15
config.outgoing_webhooks[:http_open_timeout] = 5
config.outgoing_webhooks[:http_read_timeout] = 10
config.outgoing_webhooks[:http_write_timeout] = 10
config.outgoing_webhooks[:max_response_body_bytes] = 4.kilobytes
```

## Manual Redelivery
Anyone who can read a delivery and update its endpoint can use **Redeliver** on the delivery page, even after the endpoint accepted the event. For a delivery marked as a duplicate, use the original delivery instead.

- It sends the same event, with the same payload and event ID, and a fresh timestamp and signature.
- It goes to the endpoint's current URL, so it works after someone fixes the URL.
- It doesn't use up one of the delivery's automatic attempts.
- A failed redelivery leaves any previous success intact. Automatic retries never resend a successful delivery.
- It's refused while the endpoint is deactivated.

A redelivery can reach a receiver that already processed the event, for example when the receiver handled it but answered too late. Receivers should remember the event ID, which is in the `<namespace>-Id` header and in the payload as `event_id`, and ignore events they've already handled.

### Redeliver a Time Range
Under **Deliveries** on an active endpoint's page, click **Redeliver by Time Range**. The form opens on its own page in the team's time zone. Click the zone below either date to switch to **UTC** or choose **Other** for another zone.

An event's creation time must be at or after the start and before the end, so consecutive ranges don't overlap. By default only events without a successful delivery to that endpoint are selected. Check **Include events already delivered successfully** to replay those too.

Click **Queue Redelivery** to start a background job. The job checks your permissions, finds matching deliveries in batches and queues each redelivery. It skips duplicates, deliveries with an attempt in progress or a new attempt since the request, and deactivated endpoints. Only deliveries still in the endpoint's history can be replayed.

For example, to replay the missed events from one hour in a standalone app:

```ruby
endpoint.redeliver_events(from: Time.utc(2026, 1, 1, 9), to: Time.utc(2026, 1, 1, 10))
```

Pass `include_delivered: true` to include successes. The method returns the queued `BulkRedeliveryJob`, or `nil` for a deactivated endpoint.

## Delivery History Retention
Events, deliveries and attempts are kept forever until you schedule the cleanup. Run it once a day, either as a rake task from your platform's scheduler:

```bash
CONFIRM=1 bin/rails bullet_train:outgoing_webhooks:prune_delivery_history
```

or by enqueuing `Webhooks::Outgoing::DeliveryHistoryCleanupJob` from a recurring job scheduler, such as Solid Queue's or sidekiq-cron. Without `CONFIRM=1`, the task only reports what it would delete.

By default, the cleanup deletes delivered deliveries after 7 days and deliveries that were never delivered after 30 days. To change that, set a duration for each, or `nil` to keep that history forever:

```ruby
# config/application.rb
config.outgoing_webhooks[:delivery_retention_period] = 14.days
config.outgoing_webhooks[:failed_delivery_retention_period] = 90.days
```
