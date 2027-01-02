require "test_helper"

class Webhooks::Outgoing::DeliveryAttemptTest < ActiveSupport::TestCase
  setup do
    @team = Team.create!(name: "test-team")
    @endpoint = Webhooks::Outgoing::Endpoint.create!(
      url: "https://example.com/webhook",
      name: "test",
      team: @team
    )

    @event = Webhooks::Outgoing::Event.create!(
      team: @team,
      subject: @team,
      uuid: SecureRandom.uuid,
      payload: {"test" => "data"},
      event_type_id: "team.created",
      data: {"good" => "data"},
      api_version: 1
    )

    @delivery = Webhooks::Outgoing::Delivery.create!(
      endpoint: @endpoint,
      event: @event,
      endpoint_url: "https://example.com/webhook"
    )

    @attempt = @delivery.delivery_attempts.new

    stub_request(:any, "https://example.com/webhook")
      .to_return(status: 200, body: "Success", headers: {})
  end

  test "#attempt creates a request with valid x-webhook-headers and payload" do
    @attempt.attempt

    assert_requested :post, "https://example.com/webhook", {
      headers: {
        "X-Webhook-Bullet-Train-Timestamp" => /.+/,
        "X-Webhook-Bullet-Train-Signature" => /.+/,
        "X-Webhook-Bullet-Train-Id" => @event.uuid,
        "Content-Type" => "application/json"
      },
      body: {
        "event_id" => @event.uuid,
        "event_type" => "team.created",
        "subject_id" => @team.id,
        "subject_type" => "Team",
        "data" => {
          "good" => "data"
        }
      }
    }
  end

  def captured_request
    request = nil
    stub_request(:post, "https://example.com/webhook").to_return do |req|
      request = req
      {status: 200, body: "ok"}
    end
    # Loaded from the database, as DeliveryJob loads it, so the attempt sends the stored payload.
    Webhooks::Outgoing::Delivery.find(@delivery.id).delivery_attempts.new.attempt
    request
  end

  def header(request, name)
    request.headers.find { |key, _| key.casecmp?("X-Webhook-Bullet-Train-#{name}") }&.last
  end

  Signature = BulletTrain::OutgoingWebhooks::Signature

  # What an endpoint that existed before the signature_version migration looks like after it.
  def make_legacy(endpoint)
    Webhooks::Outgoing::Endpoint.where(id: endpoint.id).update_all(signature_version: "legacy")
    endpoint.reload
  end

  def signature_headers(request)
    request.headers.select { |key, _| key.downcase.start_with?("x-webhook-bullet-train-") }.transform_keys(&:downcase)
  end

  test "a legacy endpoint gets exactly the headers and bytes it got before" do
    make_legacy(@endpoint)
    freeze_time do
      request = captured_request
      timestamp = Time.now.to_i.to_s
      body = Webhooks::Outgoing::Event.find(@event.id).payload.to_json # what main sent: the stored payload, serialized
      expected = OpenSSL::HMAC.hexdigest("SHA256", @endpoint.webhook_secret, "#{timestamp}.#{body}")

      assert_equal body, request.body, "the body is the same JSON serialization as before"
      assert_equal({
        "x-webhook-bullet-train-signature" => expected,
        "x-webhook-bullet-train-timestamp" => timestamp,
        "x-webhook-bullet-train-id" => @event.uuid
      }, signature_headers(request))
      assert Signature.verify(request.body, header(request, "Signature"), header(request, "Timestamp"), @endpoint.webhook_secret)
    end
  end

  test "a legacy endpoint keeps signing with only the current secret during a rotation overlap" do
    make_legacy(@endpoint)
    old_secret = @endpoint.webhook_secret
    @endpoint.rotate_webhook_secret!(overlap: 1.hour)
    request = captured_request

    assert_match(/\A\h{64}\z/, header(request, "Signature"))
    assert Signature.verify(request.body, header(request, "Signature"), header(request, "Timestamp"), @endpoint.reload.webhook_secret)
    assert_not Signature.verify(request.body, header(request, "Signature"), header(request, "Timestamp"), old_secret)
  end

  test "Standard Webhooks signs the exact request with both active keys, including a prefixed Base64 key" do
    old_secret = @endpoint.webhook_secret
    key = SecureRandom.random_bytes(32)
    @endpoint.rotate_webhook_secret!(overlap: 1.hour)
    @endpoint.update!(webhook_secret: "whsec_#{Base64.strict_encode64(key)}")

    request = captured_request
    assert_equal @event.uuid, request.headers["Webhook-Id"]
    assert_equal header(request, "Timestamp"), request.headers["Webhook-Timestamp"]
    message = "#{@event.uuid}.#{header(request, "Timestamp")}.#{request.body}"
    signatures = [key, Base64.strict_decode64(old_secret)].map do |bytes|
      "v1,#{OpenSSL::HMAC.base64digest("SHA256", bytes, message)}"
    end
    assert_equal signatures.join(" "), request.headers["Webhook-Signature"]

    travel 1.hour + 1.second do
      retry_request = captured_request
      assert_equal @event.uuid, retry_request.headers["Webhook-Id"]
      assert_not_equal request.headers["Webhook-Timestamp"], retry_request.headers["Webhook-Timestamp"]
      assert_match(/\Av1,\S+\z/, retry_request.headers["Webhook-Signature"])
    end
  end

  test "an app already using the Webhook namespace keeps its original headers without duplicates" do
    with_webhooks_config(webhook_headers_namespace: "webHOOK") do
      request = captured_request
      assert_equal @event.uuid, request.headers["Webhook-Id"]
      assert_match(/\Av2=\h{64}\z/, request.headers["Webhook-Signature"])
    end
  end

  test "a new endpoint signs with the current method over the exact body it sends" do
    assert_equal "v2", @endpoint.signature_version
    request = captured_request
    signature = header(request, "Signature")

    assert_match(/\Av2=\h{64}\z/, signature)
    assert_equal 3, signature_headers(request).size, "no second signature header"
    assert Signature.verify_current(request.body, signature, header(request, "Timestamp"), header(request, "Id"), @endpoint.webhook_secret)
    assert_not Signature.verify(request.body, signature, header(request, "Timestamp"), @endpoint.webhook_secret)
  end

  test "a retry after rotation verifies with the old secret during the overlap and with the new one" do
    old_secret = @endpoint.webhook_secret
    @endpoint.rotate_webhook_secret!(overlap: 1.hour)
    request = captured_request
    args = [request.body, header(request, "Signature"), header(request, "Timestamp"), header(request, "Id")]

    assert_equal 2, header(request, "Signature").split(",").size
    assert Signature.verify_current(*args, old_secret)
    assert Signature.verify_current(*args, @endpoint.reload.webhook_secret)

    travel 1.hour + 1.second do
      request = captured_request
      assert_not Signature.verify_current(request.body, header(request, "Signature"), header(request, "Timestamp"), header(request, "Id"), old_secret)
    end
  end

  test "an attempt sent after an upgrade uses the method the endpoint has when it's sent" do
    make_legacy(@endpoint)
    first = captured_request
    assert_match(/\A\h{64}\z/, header(first, "Signature"))

    # The delivery is still retrying when the endpoint is upgraded.
    @endpoint.upgrade_signature!
    @delivery.reload
    retry_request = captured_request

    assert_match(/\Av2=/, header(retry_request, "Signature"))
    assert Signature.verify_current(retry_request.body, header(retry_request, "Signature"), header(retry_request, "Timestamp"), @event.uuid, @endpoint.webhook_secret)
  end

  # Records every Net::HTTP client the attempt builds.
  def capture_http_clients
    clients = []
    original_new = Net::HTTP.method(:new)
    Net::HTTP.stub(:new, ->(*args) { original_new.call(*args).tap { |http| clients << http } }) { yield clients }
  end

  test "#attempt pins the connection to the checked IP and keeps the hostname for TLS" do
    with_webhooks_config(resolver: ->(_) { ["2606:2800:21f:cb07:6820:80da:af6b:8b2c"] }) do
      ENV["http_proxy"], ENV["https_proxy"] = "http://proxy.internal:3128", "http://proxy.internal:3128"
      capture_http_clients do |clients|
        assert @attempt.attempt
        http = clients.sole
        assert_equal "example.com", http.address
        assert_equal "2606:2800:21f:cb07:6820:80da:af6b:8b2c", http.ipaddr
        assert http.use_ssl?
        assert_nil http.verify_mode, "certificate verification keeps the default (VERIFY_PEER)"
        refute http.proxy?, "the environment's proxy is ignored"
      end
    ensure
      ENV.delete("http_proxy")
      ENV.delete("https_proxy")
    end
  end

  test "#attempt re-resolves before sending, so DNS rebinding after save is blocked" do
    answers = [["93.184.215.14"], ["127.0.0.1"]]
    with_webhooks_config(resolver: ->(_) { answers.shift || ["127.0.0.1"] }) do
      endpoint = Webhooks::Outgoing::Endpoint.create!(url: "https://rebind.example.com/webhook", name: "rebind", team: @team)
      delivery = Webhooks::Outgoing::Delivery.create!(endpoint: endpoint, event: @event, endpoint_url: endpoint.url)
      attempt = delivery.delivery_attempts.new

      refute attempt.attempt
      assert attempt.persisted?
      assert_equal 0, attempt.response_code
      assert_equal "URI is not allowed: https://rebind.example.com/webhook", attempt.error_message
      assert_not_requested :any, /rebind\.example\.com/
    end
  end

  test "#attempt records a failed attempt when DNS fails at send time" do
    [Resolv::ResolvError.new("no address"), SocketError.new("getaddrinfo failed"), Timeout::Error.new("timeout")].each do |error|
      with_webhooks_config(resolver: ->(_) { raise error }) do
        attempt = @delivery.delivery_attempts.new
        refute attempt.attempt
        assert attempt.persisted?
        assert attempt.failed?
        assert_equal 0, attempt.response_code
        assert_equal "URI could not be resolved: https://example.com/webhook", attempt.error_message
      end
    end
    assert_not_requested :post, "https://example.com/webhook"
  end

  test "#attempt skips the destination check only with the development opt-out" do
    stub_request(:post, "http://127.0.0.1:3000/webhook").to_return(status: 200)
    @delivery.update_column(:endpoint_url, "http://127.0.0.1:3000/webhook")

    with_webhooks_config(allow_unsafe_destinations: true) do
      with_env("development") { assert @delivery.delivery_attempts.new.attempt }
      %w[test production].each do |env|
        with_env(env) { refute @delivery.delivery_attempts.new.attempt, env }
      end
    end

    assert_requested :post, "http://127.0.0.1:3000/webhook", times: 1
  end

  test "#attempt records a failed attempt for a stored URL without a host, even with the development opt-out" do
    @delivery.update_column(:endpoint_url, "foo")
    with_webhooks_config(allow_unsafe_destinations: true) do
      with_env("development") do
        attempt = @delivery.reload.delivery_attempts.new
        refute attempt.attempt
        assert attempt.persisted?
        assert_equal 0, attempt.response_code
      end
    end
  end

  test "http_verify_mode is honored only in development and test" do
    BulletTrain::OutgoingWebhooks.stub(:http_verify_mode, OpenSSL::SSL::VERIFY_NONE) do
      %w[test development production staging].each do |env|
        capture_http_clients do |clients|
          with_env(env) { assert @delivery.delivery_attempts.new.attempt }
          if %w[test development].include?(env)
            assert_equal OpenSSL::SSL::VERIFY_NONE, clients.sole.verify_mode, env
          else
            assert_nil clients.sole.verify_mode, env
          end
        end
      end
    end
  end

  test "#attempt tries the next checked address when one can't be reached" do
    WebMock.disable!
    server = start_http_server
    with_webhooks_config(resolver: ->(_) { ["127.0.0.2", "127.0.0.1"] }, allowed_cidrs: %w[127.0.0.1/32 127.0.0.2/32], allowed_ports: [server[:port]]) do
      @delivery.update_column(:endpoint_url, "http://hooks.example.test:#{server[:port]}/webhook")
      capture_http_clients do |clients|
        attempt = @delivery.delivery_attempts.new
        assert attempt.attempt, attempt.error_message
        assert_nil attempt.error_message
        assert_equal ["127.0.0.2", "127.0.0.1"], clients.map(&:ipaddr)
      end
      server[:thread].join(5)
      assert_equal "hooks.example.test:#{server[:port]}", server[:host], "the Host header keeps a non-default port"

      # Nothing listens on the server's port any more, so both addresses refuse the connection.
      capture_http_clients do |clients|
        attempt = @delivery.delivery_attempts.new
        refute attempt.attempt
        assert_equal 0, attempt.response_code
        assert_match(/refused/i, attempt.error_message)
        assert_equal ["127.0.0.2", "127.0.0.1"], clients.map(&:ipaddr)
      end
    end
  ensure
    WebMock.enable!
  end

  test "#attempt delivers https through the configured proxy, which CONNECTs to the checked IP" do
    ca_key = OpenSSL::PKey::RSA.new(2048)
    ca = build_certificate("CN=Test Webhooks CA", ca_key, ca_key, nil, ca: true)
    leaf_key = OpenSSL::PKey::RSA.new(2048)
    cert = build_certificate("CN=hooks.example.test", leaf_key, ca_key, ca, san: "DNS:hooks.example.test")
    store = OpenSSL::X509::Store.new.tap { |s| s.add_cert(ca) }

    WebMock.disable!
    original_new = Net::HTTP.method(:new)
    Net::HTTP.stub(:new, ->(*args) { original_new.call(*args).tap { |http| http.cert_store = store } }) do
      server = start_tls_server(cert, leaf_key)
      proxy = start_proxy
      config = {resolver: ->(_) { ["127.0.0.1"] }, allowed_cidrs: %w[127.0.0.1/32], allowed_ports: [server[:port]],
                proxy: "http://hooks%40example:s3cret@127.0.0.1:#{proxy[:port]}"}
      with_webhooks_config(config) do
        @delivery.update_column(:endpoint_url, "https://hooks.example.test:#{server[:port]}/webhook")
        attempt = @delivery.delivery_attempts.new
        assert attempt.attempt, attempt.error_message
      end
      proxy[:thread].join(5)
      server[:thread].join(5)

      assert_equal "CONNECT 127.0.0.1:#{server[:port]} HTTP/1.1", proxy[:request_line]
      assert_equal "Basic #{["hooks@example:s3cret"].pack("m0")}", proxy[:authorization]
      assert_equal "hooks.example.test", server[:sni]
      assert_equal "hooks.example.test:#{server[:port]}", server[:host]
    end
  ensure
    WebMock.enable!
  end

  test "#attempt sends plain http through the configured proxy, which resolves the hostname itself" do
    WebMock.disable!
    proxy = start_proxy
    # Nothing listens on this port, so a delivery that bypassed the proxy would fail right away.
    closed_port = TCPServer.open("127.0.0.1", 0) { |server| server.addr[1] }
    config = {resolver: ->(_) { ["127.0.0.1"] }, allowed_cidrs: %w[127.0.0.1/32], allowed_ports: [closed_port],
              proxy: "http://127.0.0.1:#{proxy[:port]}"}
    with_webhooks_config(config) do
      @delivery.update_column(:endpoint_url, "http://hooks.example.test:#{closed_port}/webhook")
      attempt = @delivery.delivery_attempts.new
      assert attempt.attempt, attempt.error_message
    end
    proxy[:thread].join(5)
    assert_equal "POST http://hooks.example.test:#{closed_port}/webhook HTTP/1.1", proxy[:request_line]
  ensure
    WebMock.enable!
  end

  test "#attempt refuses addresses outside the default blocked_cidrs that aren't public" do
    stub_request(:post, %r{\Ahttp://}).to_return(status: 200, body: "internal")
    {"http://0.0.0.0/webhook" => nil, "http://[::]/webhook" => nil, "http://unspecified.example.com/webhook" => "0.0.0.0",
     "http://link-local.example.com/webhook" => "169.254.170.2"}.each do |url, address|
      with_webhooks_config(resolver: ->(_) { [address] }) do
        @delivery.update_column(:endpoint_url, url)
        attempt = @delivery.delivery_attempts.new
        refute attempt.attempt, url
        assert_equal "URI is not allowed: #{url}", attempt.error_message
      end
    end
    assert_not_requested :post, %r{\Ahttp://}
  end

  test "#attempt records a failed attempt instead of raising when allowed_cidrs is too broad" do
    with_webhooks_config(allowed_cidrs: %w[10.0.0.0/8], resolver: ->(_) { ["10.1.2.3"] }) do
      attempt = @delivery.delivery_attempts.new
      refute attempt.attempt
      assert attempt.persisted?
      assert_equal "URI is not allowed: https://example.com/webhook", attempt.error_message
    end
  end

  test "#attempt records a failed attempt for a malformed stored URL" do
    @delivery.update_column(:endpoint_url, "https://exa mple.com")
    attempt = @delivery.reload.delivery_attempts.new
    refute attempt.attempt
    assert attempt.persisted?
    assert_equal 0, attempt.response_code
  end

  test "#attempt never follows redirects and treats them as failures" do
    stub_request(:post, "https://example.com/webhook")
      .to_return(status: 301, headers: {"Location" => "http://169.254.169.254/latest/meta-data/"})

    refute @attempt.attempt
    assert @attempt.failed?
    assert_equal 301, @attempt.response_code
    assert_equal "Redirect not followed", @attempt.error_message
    assert_not_requested :any, "http://169.254.169.254/latest/meta-data/"
  end

  test "#attempt over real HTTPS connects to the pinned IP and verifies the certificate for the hostname" do
    ca_key = OpenSSL::PKey::RSA.new(2048)
    ca = build_certificate("CN=Test Webhooks CA", ca_key, ca_key, nil, ca: true)
    leaf_key = OpenSSL::PKey::RSA.new(2048)
    good_cert = build_certificate("CN=hooks.example.test", leaf_key, ca_key, ca, san: "DNS:hooks.example.test")
    wrong_cert = build_certificate("CN=other.example.test", leaf_key, ca_key, ca, san: "DNS:other.example.test")
    store = OpenSSL::X509::Store.new.tap { |s| s.add_cert(ca) }

    WebMock.disable!
    original_new = Net::HTTP.method(:new)
    Net::HTTP.stub(:new, ->(*args) { original_new.call(*args).tap { |http| http.cert_store = store } }) do
      # `.test` never resolves in real DNS, so a successful request proves the socket went to the pinned IP.
      server = start_tls_server(good_cert, leaf_key)
      with_webhooks_config(resolver: ->(_) { ["127.0.0.1"] }, allowed_cidrs: %w[127.0.0.1/32], allowed_ports: [server[:port]]) do
        @delivery.update_column(:endpoint_url, "https://hooks.example.test:#{server[:port]}/webhook")
        attempt = @delivery.delivery_attempts.new
        assert attempt.attempt, attempt.error_message
        server[:thread].join(5)
        assert_equal "hooks.example.test", server[:sni]
        assert_equal "hooks.example.test:#{server[:port]}", server[:host]
      end

      server = start_tls_server(wrong_cert, leaf_key)
      with_webhooks_config(resolver: ->(_) { ["127.0.0.1"] }, allowed_cidrs: %w[127.0.0.1/32], allowed_ports: [server[:port]]) do
        @delivery.update_column(:endpoint_url, "https://hooks.example.test:#{server[:port]}/webhook")
        attempt = @delivery.delivery_attempts.new
        refute attempt.attempt
        assert_match(/certificate verify failed|hostname .* does not match/, attempt.error_message)
        server[:thread].join(5)
      end
    end
  ensure
    WebMock.enable!
  end

  private

  def build_certificate(subject, key, issuer_key, issuer, ca: false, san: nil)
    cert = OpenSSL::X509::Certificate.new
    cert.version = 2
    cert.serial = SecureRandom.random_number(2**64)
    cert.subject = OpenSSL::X509::Name.parse(subject)
    cert.issuer = issuer ? issuer.subject : cert.subject
    cert.public_key = key.public_key
    cert.not_before = Time.now - 60
    cert.not_after = Time.now + 3600
    extensions = OpenSSL::X509::ExtensionFactory.new
    extensions.subject_certificate = cert
    extensions.issuer_certificate = issuer || cert
    cert.add_extension(extensions.create_extension("basicConstraints", ca ? "CA:TRUE" : "CA:FALSE", true))
    cert.add_extension(extensions.create_extension("subjectAltName", san)) if san
    cert.sign(issuer_key, OpenSSL::Digest.new("SHA256"))
    cert
  end

  # A one-shot HTTP server on 127.0.0.1 that records the Host header it receives.
  def start_http_server
    tcp = TCPServer.new("127.0.0.1", 0)
    server = {port: tcp.addr[1]}
    server[:thread] = Thread.new do
      socket = tcp.accept
      request = +""
      request << socket.readpartial(4096) until request.include?("\r\n\r\n")
      server[:host] = request[/^Host: ([^\r]+)/i, 1]
      socket.write("HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok")
      socket.close
    ensure
      tcp.close
    end
    server
  end

  # A one-shot HTTP proxy on 127.0.0.1 that records the request line and Proxy-Authorization it receives.
  # It tunnels a CONNECT to the address the request names, and answers any other request itself.
  def start_proxy
    tcp = TCPServer.new("127.0.0.1", 0)
    proxy = {port: tcp.addr[1]}
    proxy[:thread] = Thread.new do
      client = tcp.accept
      head = +""
      head << client.readpartial(4096) until head.include?("\r\n\r\n")
      proxy[:request_line] = head.lines.first.chomp
      proxy[:authorization] = head[/^Proxy-Authorization: ([^\r]+)/i, 1]
      if proxy[:request_line].start_with?("CONNECT ")
        host, _, port = proxy[:request_line].split[1].rpartition(":")
        upstream = TCPSocket.new(host, port.to_i)
        client.write("HTTP/1.1 200 Connection established\r\n\r\n")
        downstream = Thread.new { IO.copy_stream(upstream, client) }
        IO.copy_stream(client, upstream)
        downstream.join(5)
      else
        client.write("HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok")
      end
    rescue IOError, SystemCallError
      nil
    ensure
      client&.close
      upstream&.close
      tcp.close
    end
    proxy
  end

  # A one-shot HTTPS server on 127.0.0.1 that records the SNI name and Host header it receives.
  def start_tls_server(cert, key)
    tcp = TCPServer.new("127.0.0.1", 0)
    server = {port: tcp.addr[1]}
    context = OpenSSL::SSL::SSLContext.new
    context.cert = cert
    context.key = key
    context.servername_cb = ->((socket, name)) {
      server[:sni] = name
      socket.context
    }
    ssl_server = OpenSSL::SSL::SSLServer.new(tcp, context)
    server[:thread] = Thread.new do
      socket = ssl_server.accept
      request = +""
      request << socket.readpartial(4096) until request.include?("\r\n\r\n")
      headers, body = request.split("\r\n\r\n", 2)
      body << socket.readpartial(4096) while body.bytesize < headers[/^Content-Length: (\d+)/i, 1].to_i
      server[:host] = request[/^Host: ([^\r]+)/i, 1]
      socket.write("HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok")
      socket.close
    rescue OpenSSL::SSL::SSLError, EOFError, Errno::ECONNRESET
      nil
    ensure
      ssl_server.close
    end
    server
  end
end
