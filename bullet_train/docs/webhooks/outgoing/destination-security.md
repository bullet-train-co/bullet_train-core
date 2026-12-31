# Destination Security

Your users choose the URLs your servers call. Without checks, an endpoint's URL could point at your internal network or at your cloud provider's metadata service, an attack known as server-side request forgery (SSRF). Bullet Train Outgoing Webhooks checks an endpoint's URL when it is saved, and again before every delivery attempt. The checks are always on.

## What Bullet Train Outgoing Webhooks Does
- Allows only `https` in production. `http` is also allowed in development and test.
- Allows only ports 80 and 443.
- Rejects URLs that contain a username or password.
- Delivers only to public IP addresses. Loopback, private, link-local and other special-purpose ranges are blocked.
- Never delivers to cloud metadata addresses, whatever you configure.
- Connects to the address it checked, so a DNS change between the check and the request can't redirect a delivery.
- Never follows redirects. A 3XX response is a failed attempt.
- Ignores the environment's proxy settings (`http_proxy` and `https_proxy`).
- Logs the URLs it blocks.
- Refuses to boot when one of these settings isn't valid.

## Allowing Internal Receivers
To deliver to a receiver inside your own network, allow its address range, and its port if it isn't 80 or 443:

```ruby
# config/application.rb
config.outgoing_webhooks[:allowed_cidrs] = %w[10.20.30.0/24]
config.outgoing_webhooks[:allowed_ports] += [8443]
```

An allowed range can be no broader than a `/16` for IPv4, or a `/48` for IPv6.

## Blocking More
Block your application's own public hostname, and any public ranges that your cloud provider uses for internal services:

```ruby
# config/application.rb
config.outgoing_webhooks[:blocked_hostnames] += ["app.example.com"]
config.outgoing_webhooks[:blocked_cidrs] += ["203.0.113.0/24"]
```

For rules of your own, set a callback. A block callback returns `true` for a URL to refuse. An allow callback returns `true` for a URL to trust, which skips the address check, so keep it narrow.

```ruby
# config/application.rb
config.outgoing_webhooks[:custom_block_callback] = ->(record, uri) { uri.host.end_with?(".internal.example.com") }
config.outgoing_webhooks[:custom_allow_callback] = ->(record, uri) { uri.host == "hooks.partner.example.com" }
```

## Outbound Proxy
If your servers reach the internet through a proxy, name it:

```ruby
# config/application.rb
config.outgoing_webhooks[:proxy] = "http://proxy.internal:3128"
```

## Local Receivers in Development
To deliver to a receiver on your own machine, turn the checks off in development. The setting is ignored in every other environment.

```ruby
# config/environments/development.rb
config.outgoing_webhooks[:allow_unsafe_destinations] = true
```

A system test that delivers to the application's own test server has to allow that host, as the starter application's `test/system/webhooks_system_test.rb` does.
