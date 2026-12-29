# Using Outgoing Webhooks without Bullet Train

The `bullet_train-outgoing_webhooks` gem also runs in a Rails application that doesn't use the rest of Bullet Train. It brings no Devise, teams, CanCanCan or theme. Its only Bullet Train dependency is `bullet_train-routes`, a small gem that needs nothing but Rails.

## Requirements
- PostgreSQL, Active Job with a job backend such as Solid Queue, and Action Mailer with an `ApplicationMailer`.
- An owner model, such as `User` or `Account`, that endpoints and events belong to. It takes the place of Bullet Train's `Team`. It has to be a top-level Active Record model whose table already exists.

## Installing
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

Your job workers have to consume the [`webhooks` queue](/docs/webhooks/outgoing/delivery#queues).

The other pages show [settings](/docs/webhooks/outgoing#configuration) as `config.outgoing_webhooks[...]` lines. They go in `config/application.rb`, as in a Bullet Train application.

## Building Your Own UI or API
- **You get** the models, jobs, signing, delivery, retries, endpoint deactivation and its emails. The other pages of this guide apply to your application too.
- **You build** the screens, and any API, that your users manage their endpoints with. Bullet Train's account pages and REST API for endpoints depend on the rest of Bullet Train, so they're turned off in your application.

The gem's own account pages can serve as an example for your own UI. `bundle show bullet_train-outgoing_webhooks` prints where the gem is. Its controllers are in `app/controllers/account/webhooks/outgoing`, and its views in `app/views/account/webhooks/outgoing`. Keep your controllers thin: the models have a method for everything those pages do, such as `rotate_webhook_secret!` on an endpoint and `redeliver` on a delivery.

Deliveries and attempts hold payloads and your customers' responses. Always load them through the signed-in owner's endpoints, never with a bare `find`:

```ruby
Webhooks::Outgoing::Delivery.where(endpoint: Current.user.webhooks_outgoing_endpoints).find(params[:id])
```

## Upgrading
When a new version of the gem adds migrations, run the generator again, without `--parent-class`, and migrate. It writes only the migrations your application doesn't have yet. It recognizes the ones you have by their names, so keep the generated files: if you delete them, for example to squash your migrations into `schema.rb`, it writes the gem's later migrations again.

```bash
bin/rails generate bullet_train:outgoing_webhooks:install
bin/rails db:migrate
```
