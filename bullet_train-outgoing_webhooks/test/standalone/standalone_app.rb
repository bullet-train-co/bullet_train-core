# A Rails app that requires only this gem, not the other Bullet Train gems in the bundle, set up in two steps as a
# developer would. `install ROOT` writes the app and runs the install generator in it, as `bin/rails generate` does.
# `run ROOT` boots the app with what the generator wrote, eager loads, delivers a model's created/updated/deleted
# webhooks, and prints a JSON report for standalone_test.rb.
require "bundler/setup"
require "rails"
require "active_record/railtie"
require "active_job/railtie"
require "action_controller/railtie"
require "action_mailer/railtie"
require "bullet_train/outgoing_webhooks"
require "json"

STEP, ROOT, ADAPTER = ARGV
app_files = {
  "app/models/application_record.rb" => "class ApplicationRecord < ActiveRecord::Base\n  primary_abstract_class\nend\n",
  "app/models/user.rb" => "class User < ApplicationRecord\n  include Webhooks::Outgoing::OwnerSupport\n  has_many :projects, dependent: :destroy\nend\n",
  "app/models/project.rb" => "class Project < ApplicationRecord\n  include Webhooks::Outgoing::IssuingModel\n  belongs_to :user\n\n  def outgoing_webhook_data(api_version) = as_json(only: %i[id name])\nend\n",
  "app/jobs/application_job.rb" => "class ApplicationJob < ActiveJob::Base\nend\n",
  "app/mailers/application_mailer.rb" => "class ApplicationMailer < ActionMailer::Base\n  default from: \"webhooks@example.com\"\nend\n",
  # The app's own endpoint management, built on the gem's models (see the gem's README).
  "config/routes.rb" => <<~RUBY,
    Rails.application.routes.draw do
      resources :endpoints, only: %i[index create destroy] do
        member do
          post :rotate_secret
          post :deactivate
        end
      end
      resources :deliveries, only: :show
    end
  RUBY
  "app/controllers/endpoints_controller.rb" => <<~RUBY,
    class EndpointsController < ActionController::API
      # Stands in for the app's authentication.
      before_action { @user = User.find(request.headers["X-User-Id"]) }

      def index
        render json: @user.webhooks_outgoing_endpoints.map { |endpoint| endpoint.slice(:id, :name, :url) }
      end

      def create
        endpoint = @user.webhooks_outgoing_endpoints.create!(params.permit(:name, :url, event_type_ids: []))
        render json: {id: endpoint.id, webhook_secret: endpoint.webhook_secret}, status: :created
      end

      def rotate_secret
        endpoint.rotate_webhook_secret!
        head :no_content
      end

      def deactivate
        endpoint.deactivate!
        head :no_content
      end

      def destroy
        endpoint.destroy!
        head :no_content
      end

      private

      def endpoint
        @user.webhooks_outgoing_endpoints.find(params[:id])
      end
    end
  RUBY
  # Loads deliveries through the owner's endpoints, as the gem's README shows.
  "app/controllers/deliveries_controller.rb" => <<~RUBY
    class DeliveriesController < ActionController::API
      def show
        user = User.find(request.headers["X-User-Id"])
        delivery = Webhooks::Outgoing::Delivery.where(endpoint: user.webhooks_outgoing_endpoints).find(params[:id])
        render json: {event_type: delivery.event.event_type_id}
      end
    end
  RUBY
}
if STEP == "install"
  app_files.each do |path, body|
    FileUtils.mkdir_p(File.dirname(File.join(ROOT, path)))
    File.write(File.join(ROOT, path), body)
  end
end

ENV["DATABASE_URL"] = case ADAPTER
when "sqlite3"
  "sqlite3:#{ROOT}/standalone.sqlite3"
when "mysql2"
  socket = URI.encode_www_form_component(ENV.fetch("WEBHOOKS_MYSQL_SOCKET"))
  "mysql2://root@localhost/bullet_train_outgoing_webhooks_standalone_test?socket=#{socket}"
else
  "postgresql:///bullet_train-outgoing_webhooks_standalone_test"
end

class StandaloneApp < Rails::Application
  config.root = ROOT
  config.load_defaults Rails::VERSION::STRING.to_f
  # `bin/rails generate` runs in development, which doesn't eager load.
  config.eager_load = STEP == "run"
  config.logger = Logger.new(nil)
  config.secret_key_base = "standalone"
  # Owners cache which API versions their endpoints listen for.
  config.cache_store = :memory_store
  config.active_job.queue_adapter = :inline
  config.action_mailer.delivery_method = :test
  # Destination checks that resolve hostnames (see `resolver` in the engine config) get a public address
  # for the stubbed host instead of using DNS. Versions without that setting ignore it.
  config.outgoing_webhooks[:resolver] = ->(_hostname) { ["93.184.215.14"] }
end

if STEP == "install"
  ActiveRecord::Tasks::DatabaseTasks.create(ActiveRecord::Base.configurations.configs_for(env_name: Rails.env).first)
  Rails.application.initialize!
  connection = ActiveRecord::Base.connection
  # Drop the referencing tables before their owner. MySQL doesn't cascade a DROP TABLE to foreign keys.
  %w[webhooks_outgoing_delivery_attempts webhooks_outgoing_deliveries webhooks_outgoing_events webhooks_outgoing_endpoints
    projects users schema_migrations ar_internal_metadata].each do |table|
    connection.drop_table(table, if_exists: true)
  end
  connection.create_table(:users) { |t| t.string :email_address }
  connection.create_table(:projects) do |t|
    t.references :user
    t.string :name
    t.timestamps
  end
  require "generators/bullet_train/outgoing_webhooks/install/install_generator"
  BulletTrain::OutgoingWebhooks::InstallGenerator.start(["--parent-class=User", "--quiet"], destination_root: ROOT)
  File.write(File.join(ROOT, "config/models/webhooks/outgoing/event_types.yml"), "project:\n  - crud\n")
  exit
end

Rails.application.initialize!
# Loaded only now, so the deliveries below prove the gem loads Net::HTTP itself.
net_http_loaded_by_app = !!defined?(Net::HTTP)
require "webmock"
WebMock.enable!

ActiveRecord::Migration.verbose = false
ActiveRecord::MigrationContext.new(File.join(ROOT, "db/migrate")).migrate
[User, Project, Webhooks::Outgoing::Endpoint, Webhooks::Outgoing::Event].each(&:reset_column_information)

received = []
WebMock.stub_request(:post, %r{https://hooks\.example\.com/}).to_return do |request|
  received << request
  {status: 200, body: "ok"}
end

alice = User.create!(email_address: "alice@example.com")
bob = User.create!(email_address: "bob@example.com")
alice_endpoint = alice.webhooks_outgoing_endpoints.create!(name: "Alice", url: "https://hooks.example.com/alice", event_type_ids: ["project.created", "project.updated", "project.deleted"])
bob_endpoint = bob.webhooks_outgoing_endpoints.create!(name: "Bob", url: "https://hooks.example.com/bob", event_type_ids: [])

project = alice.projects.create!(name: "Apollo")
project.update!(name: "Artemis")
project.destroy!
alice.projects.create!(name: "Left behind") # its deleted event is skipped when Alice is destroyed below
bob.projects.create!(name: "Bob's project")
# Deliveries and their attempts reach the owner through the endpoint, as they do for a Bullet Train team.
alice_delivery = alice_endpoint.deliveries.first
delivery_owners = [alice_delivery.user, alice_delivery.delivery_attempts.first.user].map { |owner| owner&.email_address }
# Deactivation emails go to a User owner's email, without the account-page button (no account routes here),
# and a user without an email gets none.
deactivated_email = Webhooks::Outgoing::EndpointMailer.deactivated(alice_endpoint)
deactivated_email.deliver_now
nobody = User.create!(email_address: nil)
nobody_endpoint = nobody.webhooks_outgoing_endpoints.create!(name: "Nobody", url: "https://hooks.example.com/nobody")
nobody_endpoint.notify_deactivation_limit_reached # deliver_later, performed inline

# Carol manages her endpoint through the app's own controller.
carol = User.create!(email_address: "carol@example.com")
app = ActionDispatch::Integration::Session.new(Rails.application)
app.host = "example.com"
as_carol = {"X-User-Id" => carol.id.to_s}
app.post "/endpoints", params: {name: "Carol", url: "https://hooks.example.com/carol", event_type_ids: ["project.created"]}, headers: as_carol
created = JSON.parse(app.response.body)
carol_secret = created["webhook_secret"]
carol.projects.create!(name: "Carol's first").update!(name: "Not subscribed to updates")
# The install's webhook_secret_last4 migration lets endpoints store the last 4 characters on create and on rotation.
custom_ui = {created_status: app.response.status, last4_on_create: Webhooks::Outgoing::Endpoint.find(created["id"])[:webhook_secret_last4] == carol_secret.last(4)}
app.get "/endpoints", headers: {"X-User-Id" => bob.id.to_s}
custom_ui[:bob_sees] = JSON.parse(app.response.body).map { |endpoint| endpoint["name"] }
app.delete "/endpoints/#{created["id"]}", headers: {"X-User-Id" => bob.id.to_s}
custom_ui[:bob_delete_status] = app.response.status
app.post "/endpoints/#{created["id"]}/rotate_secret", headers: as_carol
rotated = Webhooks::Outgoing::Endpoint.find(created["id"])
custom_ui[:secret_rotated] = rotated.webhook_secret != carol_secret
custom_ui[:last4_on_rotate] = rotated[:webhook_secret_last4] == rotated.webhook_secret.last(4)
app.post "/endpoints/#{created["id"]}/deactivate", headers: as_carol
carol.projects.create!(name: "Carol's second") # not delivered: the endpoint is deactivated
app.get "/endpoints", headers: as_carol
custom_ui[:carol_sees] = JSON.parse(app.response.body).map { |endpoint| endpoint["name"] }
carol_delivery = Webhooks::Outgoing::Delivery.find_by!(endpoint_id: created["id"])
app.get "/deliveries/#{carol_delivery.id}", headers: as_carol
custom_ui[:carol_delivery_status] = app.response.status
app.get "/deliveries/#{carol_delivery.id}", headers: {"X-User-Id" => bob.id.to_s}
custom_ui[:bob_carol_delivery_status] = app.response.status

# These users have no updated_at, which versions an owner's cache key, so the endpoint Dave adds after his first
# project must still get his next one.
dave = User.create!(email_address: "dave@example.com")
dave.projects.create!(name: "Before any endpoint")
dave_endpoint = dave.webhooks_outgoing_endpoints.create!(name: "Dave", url: "https://hooks.example.com/dave", event_type_ids: ["project.created"])
dave.projects.create!(name: "Dave's first delivery")

alice.reload.destroy!

# The database must allow marked duplicates but refuse a second live delivery of the same event.
delivery = bob_endpoint.deliveries.first
delivery.event.deliver
bob_endpoint.deliveries.create!(event: delivery.event, duplicate_of: delivery)
duplicate_refused = begin
  bob_endpoint.deliveries.create!(event: delivery.event)
  false
rescue ActiveRecord::RecordNotUnique
  true
end
# The cleanup task can rebuild the same index after a legacy installation marks its duplicates.
dedup = BulletTrain::OutgoingWebhooks::DeliveryDeduplication
ActiveRecord::Base.connection.remove_index dedup::TABLE, name: dedup::UNIQUE_INDEX_NAME
dedup.enforce_unique_index(io: StringIO.new)
retention = BulletTrain::OutgoingWebhooks::DeliveryHistoryRetention
cleanup_at = 31.days.from_now
preview = retention.preview(now: cleanup_at)
pruned = retention.prune(now: cleanup_at)

# Verifies a delivery the way a receiving Rails app would: Signature.verify_request on the request it got, which
# handles whichever signature method the endpoint uses.
signature_valid = ->(request, secret) do
  env = request.headers.to_h.transform_keys { |name| "HTTP_#{name.upcase.tr("-", "_")}" }
  BulletTrain::OutgoingWebhooks::Signature.verify_request(ActionDispatch::Request.new(env.merge("RAW_POST_DATA" => request.body)), secret)
end
report = {
  # Bundler loads each path gem's version.rb to read its gemspec; nothing else from those gems may load, except
  # bullet_train-routes, which this gem depends on for the `model` DSL its config/routes.rb uses.
  other_bullet_train_files: $LOADED_FEATURES.grep(%r{/bullet_train(-(?!outgoing_webhooks|routes/)[a-z_-]+)?/(app|lib)/}).grep_v(%r{/version\.rb\z}),
  net_http_loaded_by_app: net_http_loaded_by_app,
  account_namespace_defined: !!defined?(::Account),
  # Bullet Train's Super Scaffolding example model isn't in this app.
  endpoint_associations: Webhooks::Outgoing::Endpoint.reflect_on_all_associations.map(&:name).sort,
  endpoint_creative_concepts: Webhooks::Outgoing::Endpoint.method_defined?(:creative_concepts),
  webhook_routes: Rails.application.routes.routes.map { |route| route.path.spec.to_s }.grep(/webhooks/),
  deactivation_emails: ActionMailer::Base.deliveries.map { |mail| {to: mail.to, subject: mail.subject, has_link: mail.body.encoded.include?("/account/")} },
  custom_ui: custom_ui,
  delivery_owners: delivery_owners,
  unique_index: dedup.unique_index_exists?,
  duplicate_refused: duplicate_refused,
  preview: preview,
  pruned: pruned,
  remaining: [Webhooks::Outgoing::DeliveryAttempt.count, Webhooks::Outgoing::Delivery.count, Webhooks::Outgoing::Event.count],
  deliveries: received.map do |request|
    payload = JSON.parse(request.body)
    secret = {"/alice" => alice_endpoint.webhook_secret, "/bob" => bob_endpoint.webhook_secret, "/carol" => carol_secret,
              "/dave" => dave_endpoint.webhook_secret, "/nobody" => nobody_endpoint.webhook_secret}.fetch(request.uri.path)
    {
      path: request.uri.path,
      event_type: payload["event_type"],
      name: payload.dig("data", "name"),
      data_keys: payload["data"].keys.sort,
      signature_valid: signature_valid.call(request, secret),
      signature_valid_with_other_secret: signature_valid.call(request, "wrong")
    }
  end
}
puts "REPORT #{report.to_json}"
