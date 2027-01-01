# Bullet Train Outgoing Webhooks

Outgoing webhooks for Rails applications. Your models automatically issue events and they’re delivered to the endpoints your users register. This gem is part of [Bullet Train](https://bullettrain.co), but is designed for use in any Rails application.

## Functionality

- Issues [`created`, `updated` and `deleted` events](../bullet_train/docs/webhooks/outgoing.md#event-types) for your models, plus any [custom events](../bullet_train/docs/webhooks/outgoing.md#custom-event-types) you define.
- [Pings an endpoint](../bullet_train/docs/webhooks/outgoing.md#pings) on registration, when its settings change and on request.
- [Delivers in background jobs](../bullet_train/docs/webhooks/outgoing/delivery.md) on a [dedicated queue](../bullet_train/docs/webhooks/outgoing/delivery.md#queues), with automatic retries and [manual redelivery](../bullet_train/docs/webhooks/outgoing/delivery.md#manual-redelivery).
- [Signs every request](../bullet_train/docs/webhooks/outgoing/signatures.md), and lets your users [rotate their secret](../bullet_train/docs/webhooks/outgoing/secrets.md#rotating-a-secret) without interrupting deliveries.
- [Delivers only to public addresses](../bullet_train/docs/webhooks/outgoing/destination-security.md), which protects your network from server-side request forgery.
- [Deactivates endpoints that keep failing](../bullet_train/docs/webhooks/outgoing/endpoint-deactivation.md), after emailing their owner.
- Keeps a delivery history that your users can browse, and [prunes it](../bullet_train/docs/webhooks/outgoing/delivery.md#delivery-history-retention) once you schedule the cleanup.
- For Bullet Train applications, includes [account pages and a REST API](../bullet_train/docs/webhooks/outgoing.md#introduction) for managing endpoints.

## Documentation
[Outgoing Webhooks](../bullet_train/docs/webhooks/outgoing.md) is the overview, and links to a page for each topic above.

## Using Outgoing Webhooks without Bullet Train
The gem also runs in a Rails application that doesn't use the rest of Bullet Train. It brings no Devise, teams, CanCanCan or theme. Its only Bullet Train dependency is `bullet_train-routes`, a small gem that needs nothing but Rails.

For an example, [this pull request adds per-user webhooks to Campfire](https://github.com/andrewculver/once-campfire/pull/1), one of the Rails [Reference Apps](https://rubyonrails.org/docs/reference-apps). Campfire has no teams and runs on SQLite and Resque.

### Requirements
- PostgreSQL, SQLite with JSON functions, or MySQL 8.0.13 or later. Run the install generator against the database adapter your application uses. It picks the JSON column type and index options for that adapter.
- Active Job with a job backend such as Solid Queue, and Action Mailer with an `ApplicationMailer`.
- An owner model, such as `User` or `Account`, that endpoints and events belong to. It takes the place of Bullet Train's `Team`. It has to be a top-level Active Record model whose table already exists.

### Installing
```bash
bundle add bullet_train-outgoing_webhooks
bin/rails generate bullet_train:outgoing_webhooks:install --parent-class=User
bin/rails db:migrate
```

The generator writes the migrations for the webhook tables, `config/initializers/outgoing_webhooks.rb` and `config/models/webhooks/outgoing/event_types.yml`. Don't use `bin/rails railties:install:migrations` for this gem: it copies migrations that need a `teams` table.

Then include the gem's concerns in your models, and list the models that issue webhooks in `event_types.yml`:

```ruby
class User < ApplicationRecord
  include Webhooks::Outgoing::OwnerSupport
end

class Project < ApplicationRecord
  include Webhooks::Outgoing::IssuingModel
  belongs_to :user

  # What a webhook for this model sends. Required.
  def outgoing_webhook_data(api_version)
    as_json(only: %i[id name])
  end
end
```

```yaml
# config/models/webhooks/outgoing/event_types.yml
project:
  - crud
```

Your job workers have to consume the [`webhooks` queue](../bullet_train/docs/webhooks/outgoing/delivery.md#queues).

The documentation shows settings as `config.outgoing_webhooks[...]` lines. They go in `config/application.rb`, as in a Bullet Train application.

### Building Your Own UI or API
- **You get** the models, jobs, signing, delivery, retries, endpoint deactivation and its emails. The [documentation](#documentation) applies to your application too.
- **You build** the screens, and any API, that your users manage their endpoints with. Bullet Train's account pages and REST API for endpoints depend on the rest of Bullet Train, so they're turned off in your application.

The gem's own account pages can serve as an example for your own UI. `bundle show bullet_train-outgoing_webhooks` prints where the gem is. Its controllers are in `app/controllers/account/webhooks/outgoing`, and its views in `app/views/account/webhooks/outgoing`. Keep your controllers thin: the models have a method for everything those pages do, such as `rotate_webhook_secret!` on an endpoint and `redeliver` on a delivery.

Deliveries and attempts hold payloads and your customers' responses. Always load them through the signed-in owner's endpoints, never with a bare `find`:

```ruby
Webhooks::Outgoing::Delivery.where(endpoint: Current.user.webhooks_outgoing_endpoints).find(params[:id])
```

## Upgrading
Changes are listed in the [changelog](CHANGELOG.md). When a release needs more than `bundle update`, the steps are in the [Upgrade Guide](../bullet_train/docs/webhooks/outgoing/upgrading.md).

In an application without Bullet Train, run the install generator again when a new version of the gem adds migrations, without `--parent-class`, and migrate. It writes only the migrations your application doesn't have yet. It recognizes the ones you have by their names, so keep the generated files: if you delete them, for example to squash your migrations into `schema.rb`, it writes the gem's later migrations again.

```bash
bin/rails generate bullet_train:outgoing_webhooks:install
bin/rails db:migrate
```

## Testing the standalone install
`bin/rails test test/standalone/standalone_test.rb` runs the generated app on PostgreSQL and SQLite. To also run it on a disposable MySQL server, install the optional `mysql` bundle group with `BUNDLE_WITH=mysql bundle install` and set `BUNDLE_WITH=mysql` and `WEBHOOKS_MYSQL_SOCKET` when running the tests. The MySQL test connects as `root` over that socket and recreates the tables in `bullet_train_outgoing_webhooks_standalone_test`.

## License
The gem is available as open source under the terms of the [MIT License](https://opensource.org/licenses/MIT).
