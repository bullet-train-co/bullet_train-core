# Incoming Webhooks

Bullet Train makes it trivial to scaffold new endpoints where external systems can send you webhooks and they can be processed asyncronously in a background job. For more information, run:

```
rails generate super_scaffold:incoming_webhooks
```

## Security

When receiving webhook events you need to ensure that they come from a trusted source. If the platform signs their webhook events, you can usually verify the event authenticity via their verification method. Bullet Train has webhook event signatures built in now. 

### Managing the shared secret

In order to verify signatures both sides need to have a shared secret. In the app that will be sending webhooks you'll set up an endpoint (via the UI or API) that points to the URL of the app that will be receiving them. After the endpoint is created you'll get a `webhook_secret` value. You should copy that value and set it as an `ENV` variable in the app that will be receiving the webhooks.

For purposes of this example we'll assume that the shared secret is accessible to the receiving app as `ENV["BULLET_TRAIN_WEBHOOK_SECRET"]`.

### Bullet Train apps receiving webhooks from another Bullet Train app

`BulletTrain::OutgoingWebhooks::Signature.verify_request` checks the sender's [Bullet Train headers](/docs/webhooks/outgoing/signatures#bullet-train-headers) by default. It accepts both current and legacy signatures. If the sender uses a different header namespace, pass it as `namespace:`.

To check only [Standard Webhooks headers](/docs/webhooks/outgoing/signatures#standard-webhooks), pass `standard: true` instead.

In the receiving app, generate the endpoint:

```
rails generate super_scaffold:incoming_webhooks OtherBulletTrainApp
```

Then open `app/controllers/webhooks/incoming/other_bullet_train_app_webhooks_controller.rb` and add a `before_action :verify_authenticity` call that looks like this:

```ruby
before_action :verify_authenticity, only: [:create]

def verify_authenticity
  unless BulletTrain::OutgoingWebhooks::Signature.verify_request(request, ENV["BULLET_TRAIN_WEBHOOK_SECRET"])
    # Respond with an error code and message that you usually have for non-existent endpoints.
    render json: {error: "Not found"}, status: :not_found
  end
end
```

### Other apps receiving webhooks from a Bullet Train app

Use a [Standard Webhooks library](https://github.com/standard-webhooks/standard-webhooks#reference-implementations) for your language. Give it the endpoint's secret, the request body exactly as received and the `Webhook-Id`, `Webhook-Timestamp` and `Webhook-Signature` headers. Verify the signature before processing the event.

### Other Rails apps receiving webhooks from a Bullet Train app

Add `gem "standardwebhooks"` to your `Gemfile` and run `bundle install`. Route the webhook's `POST` request to a controller that verifies `request.raw_post`:

```ruby
# config/routes.rb
post "/webhooks/bullet_train", to: "bullet_train_webhooks#create"

# app/controllers/bullet_train_webhooks_controller.rb
class BulletTrainWebhooksController < ActionController::API
  def create
    webhook = StandardWebhooks::Webhook.new(ENV.fetch("BULLET_TRAIN_WEBHOOK_SECRET"))
    event = webhook.verify(request.raw_post, {
      "webhook-id" => request.headers["Webhook-Id"],
      "webhook-timestamp" => request.headers["Webhook-Timestamp"],
      "webhook-signature" => request.headers["Webhook-Signature"]
    })

    # Process the verified event here.
    head :ok
  rescue StandardWebhooks::WebhookVerificationError
    head :bad_request
  end
end
```

The library returns the verified JSON as a Ruby hash. Use `event.fetch("event_id")` to [avoid processing the same event twice](/docs/webhooks/outgoing/signatures#replays-and-duplicate-events).

## Other, less secure, ways to verify authenticity

Sometimes, platforms that send outgoing webhook events don't have a signature verification mechanism. In this case, you can fall back to other less secure ways of verifying that it's not a random person sending something to your endpoint that is open to the Internet when you do:

```
rails generate super_scaffold: incoming_webhooks LessSecureApp
```

1. If you know the IP addresses the events will come from, you can check for them when receiving the events.
2. Some platforms allow you to set custom headers. There you could set a secret `SecureRandom.hex` key, that you would verify when receiving the event.
3. If you can't set custom headers, your endpoint will need to have a unique "key" in its path param or as a query param.

Here are some examples of how you would implement those less secure options if you would not have the signature verification option.

In the examples below, we will raise an error when there is an issue with the verification. This is for your error tracking. You will usually handle this error in the create action to return a message and status code that you would usually return for non-existent endpoints.

### Verifying IP addresses

Given an env var that you populated with the expected IPs `LESS_SECURE_APP_IP_ALLOWLIST=4.311.354.505,62.9.433.116`, you could write the following code in `app/controllers/webhooks/incoming/less_secure_app_webhooks_controller.rb`:

```ruby
before_action :verify_source_ip, only: [:create]

def verify_source_ip
  source_ip = request.remote_ip
  allowlist = ENV["LESS_SECURE_APP_IP_ALLOWLIST"]&.split(",")&.map(&:strip) || []

  if allowlist.empty?
    raise UnverifiedDomainError, "Not ready to accept LessSecureApp webhooks because no LessSecureApp IP allowlist is configured."
  end

  unless allowlist.include?(source_ip)
    raise UnverifiedDomainError, "Webhook request from unauthorized domain"
  end

  true
end
```

### Verifying a secret

You would first need to generate a secret. You could do so by using Ruby's `SecureRandom.hex` method. Then, store the value in an environment variable like `LESS_SECURE_APP_WEBHOOK_SECRET`. Now you could have an additional before action in the `app/controllers/webhooks/incoming/less_secure_app_webhooks_controller.rb`:

```ruby
before_action :verify_endpoint_secret_param, only: [:create]

def verify_endpoint_secret_param
  expected_secret = ENV["LESS_SECURE_APP_WEBHOOK_SECRET"]
  provided_secret = params[:secret]

  if expected_secret.blank?
    raise InvalidSecretError, "Not ready to accept ClickFunnels webhooks because no endpoint secret is configured."
  end

  unless provided_secret.present? && ActiveSupport::SecurityUtils.secure_compare(provided_secret, expected_secret)
    raise InvalidSecretError, "Invalid webhook secret"
  end

  true
end
```
