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
- Logs the URLs it blocks, through `audit_callback`.
- Refuses to boot when one of these settings isn't valid.

## Allowing Internal Receivers
To deliver to a receiver inside your own network, allow its address range, and its port if it isn't 80 or 443:

```ruby
config.outgoing_webhooks[:allowed_cidrs] = %w[10.20.30.0/24]
config.outgoing_webhooks[:allowed_ports] += [8443]
```

An `allowed_cidrs` entry can be no broader than a `/16` for IPv4, or a `/48` for IPv6.

## Blocking More
- Add your application's own public hostname to `blocked_hostnames`.
- Add public ranges that your cloud provider uses for internal services to `blocked_cidrs`.
- For rules of your own, set `custom_block_callback` and `custom_allow_callback`, or override `check_destination` on the endpoint and delivery attempt models.

## Outbound Proxy
If your servers reach the internet through a proxy, name it:

```ruby
config.outgoing_webhooks[:proxy] = "http://proxy.internal:3128"
```

## Local Receivers in Development
To deliver to a receiver on your own machine, turn the checks off in `config/environments/development.rb`. The setting is ignored in every other environment.

```ruby
config.outgoing_webhooks[:allow_unsafe_destinations] = true
```

A system test that delivers to the application's own test server has to allow that host, as the starter application's `test/system/webhooks_system_test.rb` does.
