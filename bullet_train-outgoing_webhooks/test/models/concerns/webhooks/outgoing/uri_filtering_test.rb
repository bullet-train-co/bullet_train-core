require "test_helper"

class Webhooks::Outgoing::UriFilteringTest < ActiveSupport::TestCase
  class DummyModel
    include Webhooks::Outgoing::UriFiltering

    def cache_key_with_version
      "dummy"
    end

    def to_global_id
      "dummy_id"
    end

    def persisted?
      true
    end
  end

  def allowed?(url)
    DummyModel.new.allowed_uri?(URI.parse(url))
  end

  def destination(url)
    DummyModel.new.check_destination(URI.parse(url))
  end

  # Resolves every hostname in `records` to its addresses; any other hostname fails like NXDOMAIN.
  def with_dns(records, &block)
    resolver = ->(hostname) { records.fetch(hostname) { raise Resolv::ResolvError, "no address for #{hostname}" } }
    with_webhooks_config(resolver: resolver, &block)
  end

  # Every address a hostname resolves to goes through `allowed_ip?`, IPv4-mapped IPv6 included.
  # The first rows are the default `blocked_cidrs`; the rest are blocked only by `IpClassification`.
  ADDRESSES = {
    "93.184.215.14" => true,
    "2606:2800:21f:cb07:6820:80da:af6b:8b2c" => true,
    "10.1.2.3" => false,
    "172.16.0.1" => false,
    "172.31.255.255" => false,
    "192.168.1.1" => false,
    "100.64.1.1" => false,
    "127.0.0.1" => false,
    "127.10.0.1" => false,
    "169.254.169.254" => false,
    "fd12:3456:789a:1::1" => false,
    "fc00::1" => false,
    "::1" => false,
    "::ffff:127.0.0.1" => false,
    "::ffff:10.0.0.1" => false,
    "::ffff:169.254.169.254" => false,
    "172.32.0.1" => true,
    "11.0.0.1" => true,
    "0.0.0.0" => false,
    "::" => false,
    "::ffff:0.0.0.0" => false,
    "169.254.0.1" => false,
    "169.254.170.2" => false,
    "169.254.170.23" => false,
    "fd00:ec2::23" => false,
    "168.63.129.16" => false,
    "fe80::1" => false,
    "fec0::1" => false,
    "198.18.0.1" => false,
    "192.0.0.1" => false,
    "192.0.0.9" => false,
    "192.31.196.1" => false,
    "2001:1::1" => false,
    "203.0.113.10" => false,
    "224.0.0.1" => false,
    "240.0.0.1" => false,
    "255.255.255.255" => false,
    "ff02::1" => false,
    "64:ff9b::a9fe:a9fe" => false,
    "2002:7f00:1::1" => false,
    "::8.8.8.8" => false,
    "8.8.8.8" => true,
    "64:ff9b::808:808" => true,
    "2002:808:808::1" => true
  }

  test "every resolved address is checked, IPv4 and IPv6" do
    ADDRESSES.each do |address, expected|
      with_dns("hooks.example.com" => [address]) do
        assert_equal expected, allowed?("https://hooks.example.com/webhook"), "resolved #{address}"
      end

      literal = address.include?(":") ? "[#{address}]" : address
      assert_equal expected, allowed?("https://#{literal}/webhook"), "literal #{address}"
    end
  end

  test "a host is blocked when any one of its A or AAAA records is blocked" do
    with_dns("hooks.example.com" => ["2606:2800:21f:cb07:6820:80da:af6b:8b2c", "93.184.215.14"]) do
      assert_equal ["93.184.215.14", "2606:2800:21f:cb07:6820:80da:af6b:8b2c"], destination("https://hooks.example.com").addresses, "IPv4 first"
    end

    with_dns("hooks.example.com" => ["2606:2800:21f:cb07:6820:80da:af6b:8b2c"]) do
      assert_equal ["2606:2800:21f:cb07:6820:80da:af6b:8b2c"], destination("https://hooks.example.com").addresses
    end

    with_dns("hooks.example.com" => ["93.184.215.14", "::1"]) do
      refute allowed?("https://hooks.example.com")
    end

    with_dns("hooks.example.com" => ["93.184.215.14", "10.0.0.1"]) do
      refute allowed?("https://hooks.example.com")
    end
  end

  test "names the system resolver turns into blocked addresses are blocked" do
    with_webhooks_config(resolver: :system) do
      # getaddrinfo reads these as 0.0.0.0 and 127.0.0.1 without asking DNS.
      assert_equal :blocked_address, destination("http://0/").reason
      assert_equal :blocked_address, destination("http://127.1/").reason
    end
  end

  test "allowed_cidrs exceptions work with the default blocked_cidrs, and win over blocked_cidrs" do
    # The documented example, with the default `blocked_cidrs` (which include 10.0.0.0/8).
    with_webhooks_config(allowed_cidrs: %w[10.20.30.0/24], resolver: ->(_) { ["10.20.30.5"] }) do
      assert allowed?("https://internal.example.com")
    end
    with_webhooks_config(allowed_cidrs: %w[10.20.30.0/24], resolver: ->(_) { ["10.20.31.5"] }) do
      refute allowed?("https://internal.example.com")
    end
    with_webhooks_config(allowed_cidrs: %w[192.168.0.0/16 fd12:3456:789a::/48], resolver: ->(_) { ["192.168.4.4", "fd12:3456:789a::1"] }) do
      assert allowed?("https://internal.example.com")
    end

    # `blocked_cidrs` can block public addresses, such as a provider's internal ranges, and `allowed_cidrs` still wins.
    blocked = Rails.configuration.outgoing_webhooks[:blocked_cidrs] + %w[93.184.215.0/24]
    with_webhooks_config(blocked_cidrs: blocked) do
      refute allowed?("https://hooks.example.com")
      with_dns("hooks.example.com" => ["::ffff:93.184.215.14"]) { refute allowed?("https://hooks.example.com"), "the IPv4-mapped form is blocked too" }
      with_webhooks_config(allowed_cidrs: %w[93.184.215.14/32]) { assert allowed?("https://hooks.example.com") }
    end

    # No exception allows cloud metadata services.
    with_webhooks_config(allowed_cidrs: %w[169.254.169.0/24], resolver: ->(_) { ["169.254.169.254"] }) do
      refute allowed?("https://metadata.example.com")
    end
  end

  test "an allowed_cidrs entry that became invalid after boot blocks non-public addresses instead of raising" do
    with_webhooks_config(allowed_cidrs: %w[10.0.0.0/8], resolver: ->(_) { ["10.1.2.3"] }) do
      assert_equal :blocked_address, destination("https://internal.example.com").reason
    end
    with_webhooks_config(allowed_cidrs: %w[internal], resolver: ->(_) { ["10.1.2.3"] }) do
      assert_equal :blocked_address, destination("https://internal.example.com").reason
    end
  end

  test "allowed_cidrs override the blocklist" do
    with_webhooks_config(allowed_cidrs: %w[10.20.0.0/16], resolver: ->(_) { ["10.20.1.1"] }) do
      assert allowed?("https://internal.example.com")
    end

    with_webhooks_config(allowed_cidrs: %w[10.20.0.0/16], resolver: ->(_) { ["10.21.1.1"] }) do
      refute allowed?("https://internal.example.com")
    end
  end

  test "hostnames that don't resolve are blocked instead of raising" do
    [
      Resolv::ResolvError.new("DNS result has no information"),
      SocketError.new("getaddrinfo: Name or service not known"),
      Timeout::Error.new("execution expired")
    ].each do |error|
      with_webhooks_config(resolver: ->(_) { raise error }) do
        refute allowed?("https://hooks.example.com"), error.class.name
      end
    end

    with_webhooks_config(resolver: ->(_) { [] }) do
      refute allowed?("https://hooks.example.com")
    end

    with_webhooks_config(resolver: ->(_) { ["not-an-ip"] }) do
      refute allowed?("https://hooks.example.com")
    end
  end

  test "the system resolver returns A and AAAA records and handles NXDOMAIN" do
    with_webhooks_config(resolver: :system) do
      model = DummyModel.new
      v4 = Addrinfo.tcp("93.184.215.14", nil)
      v6 = Addrinfo.tcp("2606:2800:21f:cb07:6820:80da:af6b:8b2c", nil)

      Addrinfo.stub(:getaddrinfo, ->(*) { [v4, v6] }) do
        assert_equal ["93.184.215.14", "2606:2800:21f:cb07:6820:80da:af6b:8b2c"], model.resolve_addresses("hooks.example.com").map(&:to_s)
      end

      Addrinfo.stub(:getaddrinfo, ->(*) { raise SocketError, "getaddrinfo: Name or service not known" }) do
        assert_equal [], model.resolve_addresses("hooks.example.com")
      end
    end
  end

  test "the system resolver gives up after dns_timeout seconds" do
    timeouts = []
    lookup = ->(*, timeout: nil) {
      timeouts << timeout
      [Addrinfo.tcp("93.184.215.14", nil)]
    }
    Addrinfo.stub(:getaddrinfo, lookup) do
      Webhooks::Outgoing::UriFiltering.stub(:getaddrinfo_timeout_supported?, true) do
        with_webhooks_config(resolver: :system) { assert allowed?("https://hooks.example.com") }
        with_webhooks_config(resolver: :system, dns_timeout: 0.5) { assert allowed?("https://hooks.example.com") }
      end
    end
    assert_equal [3, 0.5], timeouts

    # When `timeout:` runs out, Ruby 4.0 raises `ArgumentError: NULL pointer given`, and Ruby's master branch raises
    # IO::TimeoutError.
    [ArgumentError.new("NULL pointer given"), IO::TimeoutError.new("user specified timeout for slow.example.com port ")].each do |error|
      Addrinfo.stub(:getaddrinfo, ->(*, **) { raise error }) do
        Webhooks::Outgoing::UriFiltering.stub(:getaddrinfo_timeout_supported?, true) do
          with_webhooks_config(resolver: :system) do
            assert_equal :unresolvable, destination("https://slow.example.com").reason, error.class.name
          end
        end
      end
    end
  end

  test "where getaddrinfo can't time out safely, the system resolver is interrupted after dns_timeout seconds" do
    timeouts = []
    slow_lookup = ->(*, timeout: nil) {
      timeouts << timeout
      sleep 5
      [Addrinfo.tcp("93.184.215.14", nil)]
    }
    Addrinfo.stub(:getaddrinfo, slow_lookup) do
      Webhooks::Outgoing::UriFiltering.stub(:getaddrinfo_timeout_supported?, false) do
        with_webhooks_config(resolver: :system, dns_timeout: 0.2) do
          started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          assert_equal :unresolvable, destination("https://slow.example.com").reason
          assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 2
        end
      end
    end
    # getaddrinfo's own timeout is never passed on these versions.
    assert_equal [nil], timeouts
  end

  test "getaddrinfo's own timeout is used only from Ruby 4.0.5" do
    # Ruby before 4.0 ignores it, and Ruby 4.0.0 to 4.0.4 can crash when it runs out (CVE-2026-46727).
    %w[3.3.10 3.4.7 4.0.0 4.0.3 4.0.4].each { |version| refute Webhooks::Outgoing::UriFiltering.getaddrinfo_timeout_supported?(version), version }
    %w[4.0.5 4.0.10 4.1.0].each { |version| assert Webhooks::Outgoing::UriFiltering.getaddrinfo_timeout_supported?(version), version }
  end

  test "a resolver called with the wrong arguments raises instead of blocking every URL" do
    with_webhooks_config(resolver: ->(_hostname, _family) { [TEST_PUBLIC_IP] }) do
      assert_raises(ArgumentError) { allowed?("https://hooks.example.com") }
    end
  end

  test "the authoritative resolver is opt-in and handles resolution errors" do
    model = DummyModel.new
    model.stub(:resolve_ip_from_authoritative, "10.0.0.1") do
      with_webhooks_config(resolver: :authoritative) { refute model.allowed_uri?(URI.parse("https://hooks.example.com")) }
    end
    model.stub(:resolve_ip_from_authoritative, "93.184.215.14") do
      with_webhooks_config(resolver: :authoritative) { assert model.allowed_uri?(URI.parse("https://hooks.example.com")) }
    end

    # A CNAME-only answer or NXDOMAIN raises Resolv::ResolvError, which now resolves to nil.
    failing_dns = Object.new
    failing_dns.define_singleton_method(:timeouts=) { |_| }
    failing_dns.define_singleton_method(:getresource) { |*| raise Resolv::ResolvError, "DNS result has no information" }
    Resolv::DNS.stub(:new, failing_dns) do
      assert_nil model.resolve_ip_from_authoritative("hooks.example.com")
    end
  end

  test "schemes, userinfo, ports and hostnames" do
    assert allowed?("https://hooks.example.com")
    assert allowed?("http://hooks.example.com"), "http is allowed in test"
    assert allowed?("https://hooks.example.com:443/path")
    assert allowed?("http://hooks.example.com:80/path")

    refute allowed?("foo")
    refute allowed?("/relative/path")
    refute allowed?("ftp://hooks.example.com")
    refute allowed?("telnet://hooks.example.com")
    refute allowed?("https://user:pw@hooks.example.com")
    refute allowed?("https://user@hooks.example.com")
    refute allowed?("https://hooks.example.com:8443")
    refute allowed?("http://hooks.example.com:6379")
    refute allowed?("https://localhost")
    refute allowed?("https://LOCALHOST")

    with_webhooks_config(allowed_ports: [8443]) do
      assert allowed?("https://hooks.example.com:8443")
      refute allowed?("https://hooks.example.com:8444")
    end

    with_webhooks_config(allowed_schemes: %w[https]) do
      refute allowed?("http://hooks.example.com")
      assert allowed?("https://hooks.example.com")
    end
  end

  test "allowed hostnames skip the address check but are still resolved" do
    with_webhooks_config(allowed_hostnames: ["internal.example.com"], resolver: ->(_) { ["10.0.0.5"] }) do
      assert_equal ["10.0.0.5"], destination("https://internal.example.com").addresses
    end

    with_webhooks_config(allowed_hostnames: ["internal.example.com"], resolver: ->(_) { raise Resolv::ResolvError }) do
      refute allowed?("https://internal.example.com")
    end
  end

  test "blocked URIs are reported to the audit callback, and URLs that don't parse or resolve are not" do
    audited = []
    with_dns("hooks.example.com" => [TEST_PUBLIC_IP]) do
      with_webhooks_config(audit_callback: ->(_obj, uri) { audited << uri.to_s }) do
        refute allowed?("https://127.0.0.1")
        refute allowed?("ftp://hooks.example.com/")
        refute allowed?("file:///etc/passwd")
        assert allowed?("https://hooks.example.com")
        refute allowed?("foo")
        refute allowed?("https://")
        refute allowed?("https://nxdomain.example.com")
      end
    end
    assert_equal ["https://127.0.0.1", "ftp://hooks.example.com/", "file:///etc/passwd"], audited
  end

  test "each blocked destination says why" do
    with_dns("hooks.example.com" => [TEST_PUBLIC_IP], "internal.example.com" => ["10.0.0.1"]) do
      {
        "foo" => :invalid,
        "https://" => :invalid,
        "ftp://hooks.example.com" => :scheme,
        "javascript:alert(1)" => :scheme,
        "https://user:pw@hooks.example.com" => :credentials,
        "https://hooks.example.com:8443" => :port,
        "https://localhost" => :blocked_hostname,
        "https://nxdomain.example.com" => :unresolvable,
        "https://internal.example.com" => :blocked_address
      }.each do |url, reason|
        assert_equal reason, destination(url).reason, url
      end
      assert_nil destination("https://hooks.example.com").reason
    end
  end

  test "allowed_ports is the whole list of allowed ports" do
    assert_equal [80, 443], Rails.configuration.outgoing_webhooks[:allowed_ports]

    with_webhooks_config(allowed_schemes: %w[https], allowed_ports: [443]) do
      assert allowed?("https://hooks.example.com/")
      refute allowed?("https://hooks.example.com:80/")
    end

    with_webhooks_config(allowed_ports: [8443]) do
      assert allowed?("https://hooks.example.com:8443/")
      refute allowed?("https://hooks.example.com/")
    end
  end

  test "in the test environment a loopback host the app trusts may use any port, like a system test's server" do
    # What the starter app's webhooks system test configures for Capybara's server, which listens on a random port.
    with_webhooks_config(allowed_hostnames: %w[localhost], blocked_hostnames: [], resolver: ->(_) { ["::1", "127.0.0.1"] }) do
      assert_equal ["127.0.0.1", "::1"], destination("http://localhost:31337/webhooks").addresses
      with_env("production") { assert_equal :port, destination("http://localhost:31337/webhooks").reason }
    end

    # Untrusted loopback is still blocked on any port, and other hosts still need an allowed port.
    with_dns("hooks.example.com" => [TEST_PUBLIC_IP]) do
      assert_equal :blocked_hostname, destination("http://localhost:31337").reason
      assert_equal :blocked_address, destination("http://127.0.0.1:6379").reason
      assert_equal :blocked_address, destination("http://[::1]:6379").reason
      assert_equal :port, destination("https://hooks.example.com:31337").reason
    end
  end

  test "hostnames with empty labels are rejected, so trailing dots can't get past blocked_hostnames" do
    with_webhooks_config(blocked_hostnames: %w[app.example.com]) do
      refute allowed?("https://app.example.com/")
      refute allowed?("https://app.example.com./")
      refute allowed?("https://app.example.com../")
      refute allowed?("https://APP.example.com./")
    end

    refute allowed?("https://hooks..example.com/")
    refute allowed?("https://hooks.example.com../")
    assert allowed?("https://hooks.example.com./"), "one trailing dot is a fully qualified name"
  end

  test "hostname lists match Regexp entries as well as strings" do
    resolver = ->(hostname) { hostname.start_with?("trusted-") ? ["10.0.0.5"] : [TEST_PUBLIC_IP] }
    with_webhooks_config(resolver: resolver, blocked_hostnames: [/\.internal\.example\.com\z/], allowed_hostnames: [/\Atrusted-\d+\.example\.com\z/]) do
      refute allowed?("https://api.internal.example.com/")
      assert allowed?("https://api.example.com/")
      assert allowed?("https://trusted-42.example.com/"), "an allowed name skips the address check"
      refute allowed?("https://trusted-x.example.com/")
    end
  end

  test "custom_allow_callback runs first and skips the address check, custom_block_callback rejects the rest" do
    calls = []
    allow = ->(_model, uri) {
      calls << [:allow, uri.host]
      uri.host == "internal.example.com"
    }
    block = ->(_model, uri) {
      calls << [:block, uri.host]
      uri.host.end_with?(".blocked.example.com")
    }
    resolver = ->(hostname) { (hostname == "internal.example.com") ? ["10.0.0.5"] : [TEST_PUBLIC_IP] }

    with_webhooks_config(resolver: resolver, custom_allow_callback: allow, custom_block_callback: block) do
      assert allowed?("https://internal.example.com/")
      refute allowed?("https://hooks.blocked.example.com/")
      assert allowed?("https://hooks.example.com/")
    end

    assert_equal [
      [:allow, "internal.example.com"],
      [:allow, "hooks.blocked.example.com"], [:block, "hooks.blocked.example.com"],
      [:allow, "hooks.example.com"], [:block, "hooks.example.com"]
    ], calls
  end

  test "only https is allowed by default outside development and test" do
    with_env("production") { assert_equal %w[https], BulletTrain::OutgoingWebhooks.default_allowed_schemes }
    with_env("staging") { assert_equal %w[https], BulletTrain::OutgoingWebhooks.default_allowed_schemes }
    with_env("development") { assert_equal %w[http https], BulletTrain::OutgoingWebhooks.default_allowed_schemes }
    with_env("test") { assert_equal %w[http https], BulletTrain::OutgoingWebhooks.default_allowed_schemes }
  end

  test "allow_unsafe_destinations only works in development" do
    refute Webhooks::Outgoing::UriFiltering.unsafe_destinations_allowed?

    with_webhooks_config(allow_unsafe_destinations: true) do
      with_env("development") { assert Webhooks::Outgoing::UriFiltering.unsafe_destinations_allowed? }
      with_env("production") { refute Webhooks::Outgoing::UriFiltering.unsafe_destinations_allowed? }
      with_env("test") { refute Webhooks::Outgoing::UriFiltering.unsafe_destinations_allowed? }
    end
  end
end
