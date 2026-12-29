# Outgoing Webhooks

## Introduction
Webhooks allow for users to be notified via HTTP request when activity takes place on potentially any piece of data in your application. Bullet Train applications include an entire user-facing UI that allows them not only to create webhook endpoints, but also see a history of their attempted deliveries and debug delivery issues.

## Default Event Types
Bullet Train can deliver webhooks for any model you've added under `Team`. We call the model a webhook is being issued for the "subject".

An "event type" is a subject plus an action. By default, every model includes `created`, `updated`, and `deleted` event types. These are easy for us to implement automatically because of [Active Record Callbacks](https://guides.rubyonrails.org/active_record_callbacks.html).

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
A webhook's `data` is its subject's API serialization, so webhooks carry the same attributes as your REST API. To send something else, define `outgoing_webhook_data(api_version)` on the model.

## Delivery
Webhooks are delivered asynchronously in a background job by default. If the resulting HTTP request results in a status code other than those in the 2XX series, it will be considered a failed attempt and delivery will be reattempted a number of times.

In addition:

- Deliveries run on [their own `webhooks` queue](/docs/webhooks/outgoing/delivery#queues), with [a time limit on every attempt](/docs/webhooks/outgoing/delivery#time-and-size-limits).
- Your users can [redeliver a webhook](/docs/webhooks/outgoing/delivery#manual-redelivery) that wasn't delivered.
- [Old delivery history is pruned](/docs/webhooks/outgoing/delivery#delivery-history-retention), once you schedule the cleanup.

See [Delivery](/docs/webhooks/outgoing/delivery.md).

## Security
- **Signatures.** Every request is signed, so receivers can verify that it came from your application. See [Signatures](/docs/webhooks/outgoing/signatures.md).
- **Secrets.** An endpoint's secret is shown once, can be [rotated](/docs/webhooks/outgoing/secrets#rotating-a-secret) without interrupting deliveries, and can be [encrypted at rest](/docs/webhooks/outgoing/secrets#encryption-at-rest). See [Webhook Secrets](/docs/webhooks/outgoing/secrets.md).
- **Destinations.** Your users choose the URLs your servers call, so webhooks are only delivered to public addresses. See [Destination Security](/docs/webhooks/outgoing/destination-security.md).

## Endpoint Deactivation
Endpoints whose deliveries keep failing are deactivated, after their team is warned by email. See [Endpoint Deactivation](/docs/webhooks/outgoing/endpoint-deactivation.md).

## Permissions
What your users can do with webhooks follows their roles. The starter application gives every team member `manage` on `Webhooks::Outgoing::Endpoint`, so anyone on a team can create endpoints, see a new secret, [rotate secrets](/docs/webhooks/outgoing/secrets#rotating-a-secret) and [redeliver webhooks](/docs/webhooks/outgoing/delivery#manual-redelivery). To leave that to admins, change `config/models/roles.yml`:

```yaml
default:
  models:
    Webhooks::Outgoing::Endpoint: read

admin:
  models:
    Webhooks::Outgoing::Endpoint: manage
```

## Configuration
Bullet Train Outgoing Webhooks keeps its settings in `config.outgoing_webhooks`. Set them in `config/application.rb`, or in a file in `config/environments` to set them for one environment only:

```ruby
# config/application.rb, inside the Application class
config.outgoing_webhooks[:delivery_retention_period] = 14.days
config.outgoing_webhooks[:allowed_ports] += [8443]
```

The pages above show each setting this way, as the line you add. The full list, with defaults, is in the gem's [`engine.rb`](https://github.com/bullet-train-co/bullet_train-core/blob/main/bullet_train-outgoing_webhooks/lib/bullet_train/outgoing_webhooks/engine.rb).

## Building Your Own UI or API
To replace the account pages or the REST API for endpoints with your own, turn the bundled ones off in an initializer:

```ruby
# config/initializers/outgoing_webhooks.rb
BulletTrain::OutgoingWebhooks.bundled_account_ui = false
BulletTrain::OutgoingWebhooks.bundled_api = false
```

With the API off, also remove the webhook entries from `app/views/api/v1/open_api/index.yaml.erb` and any Zapier triggers that subscribe through the API.

## Without Bullet Train
The `bullet_train-outgoing_webhooks` gem also runs in a Rails application that doesn't use the rest of Bullet Train. See [Using Outgoing Webhooks Without Bullet Train](/docs/webhooks/outgoing/standalone.md).

## Upgrading
Changes are listed in the gem's [changelog](https://github.com/bullet-train-co/bullet_train-core/blob/main/bullet_train-outgoing_webhooks/CHANGELOG.md). When a release needs more than `bundle update`, the steps are in the [Upgrade Guide](/docs/webhooks/outgoing/upgrading.md).

## Future Plans
 - Allow users to filter webhooks to be generated by a given parent model. For example, they should be able to subscribe to `post.created`, but only for `Post` objects created within a certain `Project`.
 - Integrate [Hammerstone Refine](https://hammerstone.dev) to allow even greater configurability for filtering webhooks.
