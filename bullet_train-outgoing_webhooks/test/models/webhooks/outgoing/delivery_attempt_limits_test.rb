require "test_helper"
require "minitest/mock"
require "socket"

# Timeouts, the overall per-attempt deadline, and the response body cap.
class Webhooks::Outgoing::DeliveryAttemptLimitsTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  setup do
    @team = Team.create!(name: "test-team")
    endpoint = Webhooks::Outgoing::Endpoint.create!(url: "https://example.com/webhook", name: "test", team: @team)
    event = Webhooks::Outgoing::Event.create!(
      team: @team, subject: @team, uuid: SecureRandom.uuid, payload: {"test" => "data"},
      event_type_id: "team.created", data: {}, api_version: 1
    )
    @delivery = Webhooks::Outgoing::Delivery.create!(endpoint: endpoint, event: event, endpoint_url: "https://example.com/webhook")
  end

  test "configured timeouts are applied to the HTTP client" do
    stub_request(:post, "https://example.com/webhook").to_return(status: 200)
    clients = []
    real_new = Net::HTTP.method(:new)

    with_webhooks_config(http_open_timeout: 2, http_read_timeout: 3, http_write_timeout: 4) do
      Net::HTTP.stub(:new, ->(*args) { real_new.call(*args).tap { |http| clients << http } }) do
        assert attempt.attempt
      end
    end

    http = clients.sole
    assert_equal [2, 3, 4], [http.open_timeout, http.read_timeout, http.write_timeout]
    # Net::HTTP would otherwise retry an idempotent request after a timeout, inside the one-shot deadline.
    assert_equal 0, http.max_retries
  end

  test "missing or nil limits fall back to their defaults instead of removing the limit" do
    stub_request(:post, "https://example.com/webhook").to_return(status: 200, body: "q" * 5_000)
    clients = []
    real_new = Net::HTTP.method(:new)
    limits = %i[http_open_timeout http_read_timeout http_write_timeout delivery_attempt_timeout max_response_body_bytes]

    a = attempt
    with_webhooks_config(limits.index_with(nil)) do
      Net::HTTP.stub(:new, ->(*args) { real_new.call(*args).tap { |http| clients << http } }) do
        assert a.attempt
      end
    end

    http = clients.sole
    assert_equal [5, 10, 10], [http.open_timeout, http.read_timeout, http.write_timeout]
    assert a.reload.response_body.start_with?("q" * 4096 + "\n[truncated")
  end

  test "a connect timeout is recorded as a failed attempt and retried on the webhooks queue" do
    stub_request(:post, "https://example.com/webhook").to_timeout

    assert_enqueued_with(job: Webhooks::Outgoing::DeliveryJob, args: [@delivery], queue: "webhooks") do
      @delivery.deliver
    end

    failed = @delivery.delivery_attempts.sole
    assert failed.failed?
    assert_equal 0, failed.response_code
    assert_equal "Timed out: no connection within 5 seconds", failed.error_message
    refute @delivery.reload.delivered?
  end

  test "a read timeout from WebMock is recorded as a timed-out attempt" do
    stub_request(:post, "https://example.com/webhook").to_raise(Net::ReadTimeout)

    a = attempt
    refute a.attempt
    assert_equal "Timed out: no data received for 10 seconds", a.reload.error_message
  end

  test "a server that stops responding hits the read timeout" do
    with_http_server(->(socket) { sleep 5 }) do |url|
      @delivery.update!(endpoint_url: url)
      a = attempt
      elapsed = with_webhooks_config(http_read_timeout: 0.3) { measure { refute a.attempt } }

      assert_equal "Timed out: no data received for 0.3 seconds", a.error_message
      assert_operator elapsed, :<, 2
    end
  end

  test "a response trickled just inside the read timeout is stopped by the overall deadline" do
    with_http_server(trickle("500 Internal Server Error")) do |url|
      @delivery.update!(endpoint_url: url)
      a = attempt
      elapsed = with_webhooks_config(http_read_timeout: 1, delivery_attempt_timeout: 0.5) do
        measure { refute a.attempt }
      end

      assert_equal 500, a.response_code
      assert_equal "Timed out: the attempt took longer than 0.5 seconds", a.error_message
      assert_operator elapsed, :<, 2
      assert a.reload.failed?
    end
  end

  # See Webhooks::Outgoing::DeliveryAttemptSupport::UNFINISHED_SUCCESS_IS_DELIVERED.
  test "a 2xx response whose body doesn't finish in time counts as delivered" do
    with_http_server(trickle("200 OK")) do |url|
      @delivery.update!(endpoint_url: url)

      assert_no_enqueued_jobs(only: Webhooks::Outgoing::DeliveryJob) do
        with_webhooks_config(delivery_attempt_timeout: 0.5) { @delivery.deliver }
      end

      stored = @delivery.delivery_attempts.sole
      assert_equal [200, "OK"], [stored.response_code, stored.response_message]
      assert_equal "The response body didn't finish: Timed out: the attempt took longer than 0.5 seconds", stored.error_message
      assert_match(/\Ax+\z/, stored.response_body)
      assert stored.successful?
      assert @delivery.reload.delivered?
    end
  end

  test "a response whose status line and headers don't end is cut off at the byte limit" do
    total = 200.megabytes
    sent = 0
    flood = ->(socket) do
      socket.write("HTTP/1.1 200 OK\r\nX-Flood: ")
      chunk = "a" * 16.kilobytes
      while sent < total
        socket.write(chunk)
        sent += chunk.bytesize
      end
    end

    with_http_server(flood) do |url, server_thread|
      @delivery.update!(endpoint_url: url)
      a = attempt
      elapsed = with_webhooks_config(delivery_attempt_timeout: 5) { measure { refute a.attempt } }

      assert_equal 0, a.response_code
      assert_equal "Response too large: stopped reading after 69632 bytes", a.error_message
      assert_operator elapsed, :<, 1
      assert_equal :client_closed, server_thread.join(5)&.value
      # What the server wrote before it saw the close also includes what the socket buffers held.
      assert_operator sent, :<, total / 10
    end
  end

  test "an endpoint name that resolves slowly is stopped by the overall deadline" do
    stub_request(:post, "https://example.com/webhook").to_return(status: 200)
    slow_lookup = ->(_hostname) do
      sleep 2
      [TEST_PUBLIC_IP]
    end
    a = attempt

    elapsed = with_webhooks_config(resolver: slow_lookup, delivery_attempt_timeout: 0.5) { measure { refute a.attempt } }

    assert_operator elapsed, :<, 1
    assert_equal "Timed out: the attempt took longer than 0.5 seconds", a.reload.error_message
    assert_not_requested :post, "https://example.com/webhook"
  end

  test "NUL bytes in the response body are dropped instead of failing the save" do
    stub_request(:post, "https://example.com/webhook").to_return(status: 200, body: "ok\u0000ok")

    a = attempt
    assert a.attempt

    assert_equal "okok", a.reload.response_body
  end

  test "a reason phrase that isn't UTF-8 is stored as valid UTF-8" do
    stub_request(:post, "https://example.com/webhook").to_return(status: [200, "\xFF\xFEOK".b])

    a = attempt
    assert a.attempt

    assert_equal [200, "OK"], [a.reload.response_code, a.response_message]
  end

  test "an error message with a NUL byte is stored without it" do
    stub_request(:post, "https://example.com/webhook").to_raise(StandardError.new("broken\u0000pipe"))

    a = attempt
    refute a.attempt

    assert_equal "brokenpipe", a.reload.error_message
  end

  test "an attempt whose response can't be stored is saved without the response instead of raising" do
    stub_request(:post, "https://example.com/webhook").to_return(status: 200, body: "ok")
    a = attempt
    saves = 0
    real_save = a.method(:save)
    failing_once = ->(**options) do
      saves += 1
      raise ActiveRecord::StatementInvalid, "PG::CharacterNotInRepertoire" if saves == 1
      real_save.call(**options)
    end

    a.stub(:save, failing_once) { assert a.attempt }

    stored = a.reload
    assert_equal 200, stored.response_code
    assert_nil stored.response_body
    assert_equal "The response could not be stored (ActiveRecord::StatementInvalid)", stored.error_message
  end

  test "a large response body is truncated to the cap and marked as truncated" do
    stub_request(:post, "https://example.com/webhook").to_return(status: 200, body: "a" * 5_000 + "b" * 5_000)

    a = attempt
    assert a.attempt

    assert_equal "a" * 4096 + "\n[truncated: response body exceeded 4096 bytes]", a.reload.response_body
  end

  test "a body of exactly the cap is stored whole and not marked as truncated" do
    stub_request(:post, "https://example.com/webhook").to_return(status: 200, body: "z" * 10)

    a = attempt
    with_webhooks_config(max_response_body_bytes: 10) { assert a.attempt }

    assert_equal "z" * 10, a.reload.response_body
  end

  test "truncating inside a multibyte character still stores valid UTF-8" do
    stub_request(:post, "https://example.com/webhook").to_return(status: 200, body: "é" * 100)

    a = attempt
    with_webhooks_config(max_response_body_bytes: 7) { assert a.attempt }

    assert_equal "ééé\n[truncated: response body exceeded 7 bytes]", a.reload.response_body
  end

  test "reading stops at the cap instead of downloading the whole body" do
    total = 200.megabytes
    sent = 0
    flood = ->(socket) do
      socket.write("HTTP/1.1 200 OK\r\nContent-Length: #{total}\r\n\r\n")
      chunk = "y" * 16.kilobytes
      while sent < total
        socket.write(chunk)
        sent += chunk.bytesize
      end
    end

    with_http_server(flood) do |url, server_thread|
      @delivery.update!(endpoint_url: url)
      a = attempt
      assert a.attempt
      assert_equal 200, a.response_code
      assert a.response_body.start_with?("y" * 4096 + "\n[truncated")
      assert_equal :client_closed, server_thread.join(5)&.value
      assert_operator sent, :<, total / 10
    end
  end

  private

  def attempt
    @delivery.delivery_attempts.new
  end

  def measure
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    yield
    Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
  end

  # Sends the status line and headers at once, then the body a byte at a time.
  def trickle(status)
    ->(socket) do
      socket.write("HTTP/1.1 #{status}\r\nContent-Length: 1000\r\n\r\n")
      1000.times do
        socket.write("x")
        sleep 0.05
      end
    end
  end

  # A one-request HTTP server on a real socket, for behavior WebMock can't simulate (slow or endless responses).
  # WebMock is disabled meanwhile because it reads real responses in full before yielding them.
  # The thread's value is `:client_closed` when the client hung up before the handler finished writing.
  def with_http_server(handler)
    server = TCPServer.new("127.0.0.1", 0)
    thread = Thread.new do
      socket = server.accept
      headers = +""
      headers << socket.readline until headers.end_with?("\r\n\r\n")
      socket.read(headers[/content-length: (\d+)/i, 1].to_i)
      handler.call(socket)
      :finished
    rescue Errno::EPIPE, Errno::ECONNRESET, IOError
      :client_closed
    ensure
      socket&.close
    end
    thread.report_on_exception = false
    WebMock.disable!
    port = server.addr[1]
    # Destination checks (when enabled) would otherwise reject a loopback endpoint.
    with_webhooks_config(resolver: ->(_) { ["127.0.0.1"] }, allowed_cidrs: %w[127.0.0.1/32], allowed_ports: [port]) do
      yield "http://127.0.0.1:#{port}/webhook", thread
    end
  ensure
    WebMock.enable!
    thread&.kill
    server&.close
  end
end
