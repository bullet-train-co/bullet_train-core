# BulletTrain::OutgoingWebhooks

Outgoing webhooks for Rails apps. Models issue `created`, `updated` and `deleted` events, and the gem signs them and
delivers them to the endpoints their owner registered, with retries, a delivery history, and deactivation of
endpoints that keep failing.

Bullet Train apps include it, with account pages and a REST API for endpoints; Bullet Train's guide is
`bullet_train/docs/webhooks/outgoing.md` in bullet_train-core. The rest of this README covers using it in a Rails
app without Bullet Train.

## Using it without Bullet Train

The gem also works in a plain Rails app without the rest of Bullet Train: no Devise, teams, CanCanCan or theme. Its
only Bullet Train dependency is `bullet_train-routes`, a small gem that needs nothing but Rails.
It needs PostgreSQL (event types are stored in `jsonb`), Active Job and Action Mailer (an `ApplicationMailer`).
Endpoints and events belong to one owner model, such as `User` or `Account`, which must be:

- a top-level Active Record model (not namespaced, such as `Accounts::Org`) whose table exists when you run the
  install generator
- keyed like the models that issue webhooks: the events' `subject_id` takes the owner's primary key type, such as
  `bigint` or `uuid`
- given an `updated_at` column if it can: the gem caches which API versions its endpoints listen for under a key that
  `updated_at` versions, and without the column it looks them up for every change instead

### Install

The owner model and its table must exist before you run the generator, so migrate first if you just created them
(for example with `bin/rails generate authentication`):

```bash
bundle add bullet_train-outgoing_webhooks
bin/rails db:migrate
bin/rails generate bullet_train:outgoing_webhooks:install --parent-class=User
bin/rails db:migrate
```

The generator stops without writing anything when `--parent-class` isn't a top-level Active Record model whose table
exists. It writes, numbered after your newest migration:

- The Bullet Train starter kit's own migrations for the webhook tables, with the same names and contents, such as
  `create_webhooks_outgoing_endpoints` and `add_deactivation_fields_to_endpoints`, so your app builds the same tables
  a Bullet Train app has. The owner replaces the team: `t.references :user` instead of `t.references :team`, and
  `add_user_to_webhooks_outgoing_events` and `add_being_destroyed_to_user` instead of their `team` versions. The
  references and the events' `subject_id` get the type of the owner's primary key when it's `uuid`. It leaves out the
  starter kit's migrations that created and later dropped tables, moved data or need Bullet Train's own models.
- Each of the gem's later migrations, which add one thing at a time, such as
  `add_webhook_secret_last4_to_webhooks_outgoing_endpoints`. Don't use `bin/rails railties:install:migrations` for this
  gem: it would copy migrations that need a `teams` table.
- `config/initializers/outgoing_webhooks.rb` and `config/models/webhooks/outgoing/event_types.yml`.

Then:

```ruby
class User < ApplicationRecord
  include Webhooks::Outgoing::OwnerSupport # webhooks_outgoing_endpoints, webhooks_outgoing_events
end

class Project < ApplicationRecord
  include Webhooks::Outgoing::IssuingModel # project.created, project.updated, project.deleted
  belongs_to :user

  # Required: the event's `data`, which receivers get. Without it the model's webhooks raise
  # NotImplementedError instead of sending every column. Bullet Train apps use their API views instead.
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

Run a job backend such as Solid Queue: events are generated and delivered in Active Job jobs on the `default` queue.

### Upgrading

When a new version of the gem adds migrations, run the generator again and migrate:

```bash
bin/rails generate bullet_train:outgoing_webhooks:install
bin/rails db:migrate
```

Without `--parent-class` it uses the configured owner, and it stops if you pass a different one. It writes only the
gem migrations your app doesn't have yet and leaves your existing migrations, initializer and `event_types.yml` alone.
It knows your migrations by name, which Rails derives their class from, whatever their timestamps and with or without
the `.bullet_train_outgoing_webhooks_engine` suffix of `railties:install:migrations`. So keep the copies: if you delete
them, for example to squash your migrations into `schema.rb`, it writes the gem's later migrations again. It never
writes the starter kit's migrations again once the tables exist.

Bullet Train apps run the same command after upgrading. There it writes only the gem's later migrations the app
doesn't have, and never the starter kit's, which the app already has.

### Configuration

`config/initializers/outgoing_webhooks.rb`:

```ruby
BulletTrain::OutgoingWebhooks.parent_class = "User"   # the owner model; it includes Webhooks::Outgoing::OwnerSupport
# bundled_account_ui and bundled_api are on with Bullet Train and off without it; see "UI options".

# Requests carry their signature in headers named after this, such as X-Webhook-Bullet-Train-Signature. Pick your
# own name before receivers depend on it:
# Rails.application.config.outgoing_webhooks[:webhook_headers_namespace] = "X-Webhook-My-App"

# Destination checks are always on: an endpoint's URL must use https in production and resolve only to public
# addresses, and it is checked again before every delivery. To deliver to a receiver on localhost in development,
# turn them off there (the setting is ignored in every other environment):
# Rails.application.config.outgoing_webhooks[:allow_unsafe_destinations] = true

# Endpoints that keep failing are deactivated, after an email to their owner (see "Deactivation emails"). To keep
# sending to them instead:
# Rails.application.config.outgoing_webhooks[:automatic_endpoint_deactivation_enabled] = false
```

### Deactivation emails

With automatic deactivation on, `Webhooks::Outgoing::EndpointMailer` emails `Endpoint#notification_recipients`. By
default that's the owner's `formatted_email_address` (a Bullet Train team's primary contact, the admin who signed up
first), else its `email`, else its `email_address` (as on a User from `bin/rails generate authentication`), else
nobody, which logs a warning. Override it on your endpoint model to send elsewhere; return `nil`, `""` or `[]` to send
nothing:

```ruby
# app/models/webhooks/outgoing/endpoint.rb (replaces the gem's model of the same name)
class Webhooks::Outgoing::Endpoint < ApplicationRecord
  include Webhooks::Outgoing::EndpointSupport
  include Webhooks::Outgoing::EndpointDeactivatable

  def notification_recipients
    [user.email_address, user.billing_contact_email].compact
  end

  # The email's "Open the endpoint" button. `routes` has your app's URL helpers; return nil for no button.
  def notification_url(routes)
    routes.webhook_endpoint_url(self)
  end
end
```

By default the button links to the endpoint's account page when the engine's account routes are drawn, and the email
has no button otherwise. Its text uses the `application.name` and `application.support_email` translations when your
app defines them, and otherwise your application's name and `ApplicationMailer`'s default `from`.

### UI options

The models, jobs, signing, delivery, retries, deactivation and mailer don't need any UI. The engine's controllers,
views and routes are optional defaults that you can use, override or replace.

**Headless** (the default without Bullet Train). `bundled_account_ui` and `bundled_api` default to on when the
`bullet_train` gem is loaded and to off otherwise. Off, the engine draws no routes, and Zeitwerk ignores
its controllers, so nothing needs `Account::ApplicationController`, CanCanCan or Bullet Train's partials and helpers.
Manage endpoints from a console, seeds, or your own code.

**Your own UI.** Draw your own routes and controllers on the models, scoped to the signed-in owner:

```ruby
class WebhookEndpointsController < ApplicationController
  def index
    @endpoints = Current.user.webhooks_outgoing_endpoints
  end

  def create
    @endpoint = Current.user.webhooks_outgoing_endpoints.create!(params.expect(endpoint: [:name, :url, event_type_ids: []]))
    redirect_to webhook_endpoints_path
  end

  def rotate_secret
    endpoint.rotate_webhook_secret!
    redirect_to webhook_endpoints_path
  end

  private

  def endpoint
    Current.user.webhooks_outgoing_endpoints.find(params[:id])
  end
end
```

The gem's own account pages are the worked example to build from. Their controllers
(`app/controllers/account/webhooks/outgoing`), views (`app/views/account/webhooks/outgoing`) and translations
(`config/locales/en/webhooks/outgoing`) cover every screen: endpoints with their secrets and signature method,
deliveries, attempts and redelivery. Read them, or point a coding agent at them (`bundle show
bullet_train-outgoing_webhooks` prints where they are), and re-create the screens you need with your own layout,
authentication and authorization.

The models' public methods cover what a management UI needs, so keep controllers thin wrappers around them:

| Model | Methods |
| --- | --- |
| `Webhooks::Outgoing::Endpoint` | `rotate_webhook_secret!`, `rollback_webhook_secret!`, `revoke_previous_webhook_secret!`, `webhook_secret_last4`, `signature_method`, `upgrade_signature!`, `deactivate!`, `reactivate!`, `active?`, `deactivated?`, `marked_for_deactivation?`, `event_types`, `valid_event_types`, `deliveries`, `events` |
| `Webhooks::Outgoing::Delivery` | `redeliverable?`, `redeliver(expected_attempt_count:)`, `deliver_async`, `deliver(force: true)`, `delivered?`, `still_attempting?`, `failed?`, `attempt_count`, `automatic_attempt_count`, `delivery_attempts`, the owner (`user` for `parent_class = "User"`) |
| `Webhooks::Outgoing::DeliveryAttempt` | `successful?`, `manual?`, `response_code`, `response_message`, `error_message`, `attempt_number`, the owner |
| `Webhooks::Outgoing::Event` | `event_type`, `payload`, `deliveries` |

Deliveries and attempts hold payloads and your customers' responses, and they reach their owner only through their
endpoint. Load them through the signed-in owner's endpoints, never with a bare `find`:

```ruby
delivery = Webhooks::Outgoing::Delivery.where(endpoint: Current.user.webhooks_outgoing_endpoints).find(params[:id])
attempt = Webhooks::Outgoing::DeliveryAttempt.where(delivery: delivery).find(params[:attempt_id])
```

Receivers verify requests with `BulletTrain::OutgoingWebhooks::Signature.verify_request(request, secret)`.

**Bundled UI.** The account pages and the REST API are built for Bullet Train apps, which have both settings on by
default and get the account pages under `/account/<owner>s/:id/webhooks/outgoing/endpoints` and the REST API under
`/api/v1`. They don't work in a standalone app as shipped: turning on `bundled_account_ui` there means re-creating
part of Bullet Train's account UI, so build your own UI on the models instead, with the bundled pages as the example
(above). An app that turns it on anyway must provide:

- `Account::ApplicationController` with the class method `account_load_and_authorize_resource(name, through:,
  through_association:, member_actions: [])`. Like CanCanCan's loader, it loads and authorizes `@endpoint`,
  `@endpoints`, `@delivery`, `@delivery_attempt` and their parent, and for `new` and `create` builds `@endpoint` from
  `endpoint_params`. The controller also needs `assign_select_options(strong_params, attribute)`, and `current_ability`
  for `Webhooks::Outgoing::Endpoint.accessible_by`, which `rotate_secret` uses to load its endpoint.
- The helpers `can?`, `first_button_primary`, `model_locales`, `with_field_settings`, `with_attribute_settings`, and a
  `t` that interpolates the loaded records' names (`%{endpoint_name}`). For an owner other than `Team`, that `t` also
  supplies `%{team_name}` and `%{teams_possessive}`, which the endpoint pages' translations use.
- The partials `account/shared/page`, `account/shared/box` (both take a block that fills named sections, as
  nice_partials does), `account/shared/forms/errors`, `account/shared/menu/item`, `shared/fields/{text_field,super_select}`
  and `shared/attributes/{text,code,attribute,belongs_to,attempt,date_and_time,block}`.
- The translations `webhooks/outgoing/endpoints.index.contexts.<owner>.{header,description}` (the gem ships them for
  `team`), `time.formats.date_and_time_field` and `global.buttons.{back,cancel}`, and `label_string` on every model,
  which the gem's models define.
- An account page for the owner, such as `account_user_path`, which the endpoint list's Back link uses. The engine
  draws only the routes nested under the owner.

`bundled_api = true` needs Bullet Train's `Api::V1::ApplicationController`.

A Bullet Train app can turn either setting off in an initializer. With `bundled_account_ui = false` the account menu
hides its webhooks item and deactivation emails have no link. With `bundled_api = false`, also remove the webhook
entries from `app/views/api/v1/open_api/index.yaml.erb` and the Zapier triggers that subscribe through the API, and
note that incoming webhooks from another Bullet Train app (`Webhooks::Incoming::BulletTrainWebhook`) stay unverified,
because there's no event API to check them against.

**Overriding the bundled UI.** Your app's files take precedence over the engine's:

- Views: copy one template or partial to the same path under your `app/views`, such as
  `app/views/account/webhooks/outgoing/endpoints/_form.html.erb`. Rails looks up each template and partial in your app
  first, so you can replace them one at a time.
- Controllers: define `Account::Webhooks::Outgoing::EndpointsController` in your app at the same path to replace it.
- Routes: set the setting to `false` to skip the engine's routes, and draw your own pointing at your controllers.

## License
The gem is available as open source under the terms of the [MIT License](https://opensource.org/licenses/MIT).
