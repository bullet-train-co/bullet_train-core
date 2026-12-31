require "test_helper"

class BulletTrain::OutgoingWebhooks::IpClassificationTest < ActiveSupport::TestCase
  Classifier = BulletTrain::OutgoingWebhooks::IpClassification

  # One row per block in the vendored registries: [block, sample address inside
  # it (and outside any more specific block), allowed?]. Every block is blocked,
  # including the anycast, AS112, AMT, ORCHIDv2 and DET blocks the registries mark
  # globally reachable, except the embedded-IPv4 blocks, whose samples embed a
  # public address and so are allowed.
  IPV4_REGISTRY = [
    ["0.0.0.0/8", "0.1.2.3", false],
    ["0.0.0.0/32", "0.0.0.0", false],
    ["10.0.0.0/8", "10.200.3.4", false],
    ["100.64.0.0/10", "100.127.255.254", false],
    ["127.0.0.0/8", "127.0.0.1", false],
    ["169.254.0.0/16", "169.254.1.1", false],
    ["172.16.0.0/12", "172.31.255.255", false],
    ["192.0.0.0/24", "192.0.0.200", false],
    ["192.0.0.0/29", "192.0.0.1", false],
    ["192.0.0.8/32", "192.0.0.8", false],
    ["192.0.0.9/32", "192.0.0.9", false],
    ["192.0.0.10/32", "192.0.0.10", false],
    ["192.0.0.170/32", "192.0.0.170", false],
    ["192.0.0.171/32", "192.0.0.171", false],
    ["192.0.2.0/24", "192.0.2.55", false],
    ["192.31.196.0/24", "192.31.196.1", false],
    ["192.52.193.0/24", "192.52.193.1", false],
    ["192.88.99.0/24", "192.88.99.1", false],
    ["192.88.99.2/32", "192.88.99.2", false],
    ["192.168.0.0/16", "192.168.1.1", false],
    ["192.175.48.0/24", "192.175.48.1", false],
    ["198.18.0.0/15", "198.19.255.255", false],
    ["198.51.100.0/24", "198.51.100.7", false],
    ["203.0.113.0/24", "203.0.113.9", false],
    ["240.0.0.0/4", "250.1.2.3", false],
    ["255.255.255.255/32", "255.255.255.255", false]
  ]

  IPV6_REGISTRY = [
    ["::1/128", "::1", false],
    ["::/128", "::", false],
    ["::ffff:0:0/96", "::ffff:8.8.8.8", true],
    ["64:ff9b::/96", "64:ff9b::808:808", true],
    ["64:ff9b:1::/48", "64:ff9b:1::808:808", false],
    ["100::/64", "100::1", false],
    ["100:0:0:1::/64", "100:0:0:1::1", false],
    ["2001::/23", "2001:100::1", false],
    # Teredo with public server 8.8.8.8 and public client 1.1.1.1 (stored inverted).
    ["2001::/32", "2001:0:808:808:0:0:fefe:fefe", true],
    ["2001:1::1/128", "2001:1::1", false],
    ["2001:1::2/128", "2001:1::2", false],
    ["2001:1::3/128", "2001:1::3", false],
    ["2001:2::/48", "2001:2::1", false],
    ["2001:3::/32", "2001:3::1", false],
    ["2001:4:112::/48", "2001:4:112::1", false],
    ["2001:10::/28", "2001:10::1", false],
    ["2001:20::/28", "2001:20::1", false],
    ["2001:30::/28", "2001:30::1", false],
    ["2001:db8::/32", "2001:db8::1", false],
    ["2002::/16", "2002:808:808::1", true],
    ["2620:4f:8000::/48", "2620:4f:8000::1", false],
    ["3fff::/20", "3fff::1", false],
    ["5f00::/16", "5f00::1", false],
    ["fc00::/7", "fd12:3456::1", false],
    ["fe80::/10", "fe80::1", false]
  ]

  def normalized(cidr)
    range = IPAddr.new(cidr)
    "#{range}/#{range.prefix}"
  end

  test "the tables cover every block in the vendored registries" do
    {ipv4: IPV4_REGISTRY, ipv6: IPV6_REGISTRY}.each do |family, table|
      vendored = Classifier.registry.fetch(family).map(&:cidr).sort
      assert_equal vendored, table.map { |cidr, _, _| normalized(cidr) }.sort, "#{family} registry changed: review the new entries"
    end
  end

  (IPV4_REGISTRY + IPV6_REGISTRY).each do |cidr, sample, allowed|
    test "#{cidr} registry entry: #{sample} is #{allowed ? "allowed" : "blocked"}" do
      assert IPAddr.new(cidr).include?(IPAddr.new(sample)), "#{sample} is not inside #{cidr}"
      assert_equal allowed, Classifier.public_ip?(sample)
      assert_equal allowed, Classifier.public_ip?(IPAddr.new(sample))
    end
  end

  test "blocked registry entries are reported with their registry name" do
    result = Classifier.classify("192.168.4.4")
    assert_equal :special_purpose, result.reason
    assert_equal "Private-Use", result.registry_entry.name
    assert_equal "192.168.0.0/16", result.registry_entry.cidr

    # The most specific entry wins over the enclosing 192.0.0.0/24.
    assert_equal "Port Control Protocol Anycast", Classifier.classify("192.0.0.9").registry_entry.name
  end

  {
    "8.8.8.8" => true,
    "1.1.1.1" => true,
    "3.3.3.3" => true,
    "223.255.255.255" => true,
    "2001:4860:4860::8888" => true,
    "2606:4700:4700::1111" => true,
    "2A00:1450:4001:82B::200E" => true,
    # Boundaries just outside blocked ranges.
    "9.255.255.255" => true,
    "11.0.0.0" => true,
    "100.63.255.255" => true,
    "100.128.0.0" => true,
    "172.15.255.255" => true,
    "172.32.0.0" => true,
    "198.17.255.255" => true,
    "198.20.0.0" => true,
    # Cloud metadata.
    "169.254.169.254" => false,
    "169.254.170.2" => false,
    "fd00:ec2::254" => false,
    "100.100.100.200" => false,
    "168.63.129.16" => false,
    "169.254.170.23" => false,
    "fd00:ec2::23" => false,
    # Multicast, site-local and IPv6 outside global unicast.
    "224.0.0.1" => false,
    "239.255.255.250" => false,
    "ff02::1" => false,
    "ff0e::1" => false,
    "fec0::1" => false,
    "4000::1" => false,
    "1fff:ffff::1" => false,
    "e000::1" => false,
    "fbff:ffff:ffff:ffff:ffff:ffff:ffff:ffff" => false,
    # IPv4-mapped and IPv4-compatible IPv6 are judged by the embedded address.
    "::ffff:127.0.0.1" => false,
    "::ffff:10.0.0.1" => false,
    "::ffff:169.254.169.254" => false,
    "::ffff:0.0.0.0" => false,
    "::ffff:7f00:1" => false,
    "::127.0.0.1" => false,
    "::10.0.0.1" => false,
    # IPv4-compatible addresses don't reach the IPv4 address they spell, so they are never allowed.
    "::8.8.8.8" => false,
    "::0.0.0.2" => false,
    # 6to4, Teredo and NAT64 that embed non-public IPv4 addresses.
    "2002:7f00:1::1" => false,
    "2002:a9fe:a9fe::1" => false,
    "2002:c0a8:101::1" => false,
    "2001:0:a00:1:0:0:fefe:fefe" => false, # Teredo server 10.0.0.1
    "2001:0:808:808:0:0:80ff:fffe" => false, # Teredo client 127.0.0.1
    "64:ff9b::7f00:1" => false,
    "64:ff9b::a9fe:a9fe" => false,
    "64:ff9b::ffff:ffff" => false,
    # Zone ids are ignored for matching.
    "fe80::1%eth0" => false,
    "2001:4860:4860::8888%eth0" => true,
    # Not a single valid address.
    "" => false,
    "not an ip" => false,
    "example.com" => false,
    "10.0.0.0/8" => false,
    "8.8.8.0/24" => false,
    "010.0.0.1" => false,
    "256.1.1.1" => false,
    "0x7f.0.0.1" => false,
    "2130706433" => false
  }.each do |address, allowed|
    test "#{address.inspect} is #{allowed ? "allowed" : "blocked"}" do
      assert_equal allowed, Classifier.public_ip?(address)
    end
  end

  test "nil and non-address objects are invalid" do
    assert_equal :invalid, Classifier.classify(nil).reason
    assert_equal :invalid, Classifier.classify(Object.new).reason
    refute Classifier.public_ip?(nil)
  end

  test "classify names the reason and the embedded address" do
    assert_equal :public, Classifier.classify("8.8.8.8").reason
    assert_equal :unspecified, Classifier.classify("0.0.0.0").reason
    assert_equal :unspecified, Classifier.classify("::").reason
    assert_equal :broadcast, Classifier.classify("255.255.255.255").reason
    assert_equal :multicast, Classifier.classify("224.0.0.251").reason
    assert_equal :cloud_metadata, Classifier.classify("169.254.169.254").reason
    assert_equal :cloud_metadata, Classifier.classify("fd00:ec2::254").reason
    assert_equal :cloud_metadata, Classifier.classify("168.63.129.16").reason
    assert_equal :ipv4_compatible, Classifier.classify("::8.8.8.8").reason
    assert_equal :site_local, Classifier.classify("fec0::1").reason
    assert_equal :not_global_unicast, Classifier.classify("4000::1").reason
    assert_equal :special_purpose, Classifier.classify("::1").reason

    result = Classifier.classify("2001:0:808:808:0:0:80ff:fffe")
    assert_equal :embedded_ipv4, result.reason
    assert_equal IPAddr.new("127.0.0.1"), result.embedded_ipv4
    assert_equal "Loopback", result.registry_entry.name

    assert_equal IPAddr.new("8.8.8.8"), Classifier.classify("::ffff:8.8.8.8").embedded_ipv4
  end

  test "an IPAddr with a zone id is classified without it" do
    result = Classifier.classify(IPAddr.new("fe80::1%eth0"))
    assert_equal "Link-Local Unicast", result.registry_entry.name
    assert_nil result.address.zone_id
  end

  test "exceptions allow only addresses inside them" do
    exceptions = ["10.20.0.0/16", "fd12:3456:789a::/48"]

    assert Classifier.allowed?("10.20.30.40", exceptions: exceptions)
    assert Classifier.allowed?("::ffff:10.20.30.40", exceptions: exceptions)
    assert Classifier.allowed?("fd12:3456:789a::1", exceptions: exceptions)
    assert Classifier.allowed?("8.8.8.8", exceptions: exceptions)
    assert Classifier.allowed?("10.20.30.40", exceptions: [IPAddr.new("10.20.30.40/32")])

    refute Classifier.allowed?("10.21.0.1", exceptions: exceptions)
    refute Classifier.allowed?("127.0.0.1", exceptions: exceptions)
    refute Classifier.allowed?("fd12:3456:789b::1", exceptions: exceptions)
    refute Classifier.allowed?("10.20.30.40")
  end

  test "exceptions never allow metadata, unspecified, broadcast, multicast or invalid addresses" do
    {
      "169.254.169.254" => "169.254.169.0/24",
      "::ffff:169.254.169.254" => "169.254.169.0/24",
      "169.254.170.2" => "169.254.170.2/32",
      "fd00:ec2::254" => "fd00:ec2::/48",
      "168.63.129.16" => "168.63.0.0/16",
      "169.254.170.23" => "169.254.170.0/24",
      "fd00:ec2::23" => "fd00:ec2::/48",
      "::10.20.30.40" => "10.20.0.0/16",
      "0.0.0.0" => "0.0.0.0/16",
      "255.255.255.255" => "255.255.0.0/16",
      "239.1.2.3" => "239.1.0.0/16",
      "ff02::1" => "ff02::/48",
      "bogus" => "10.0.0.0/16"
    }.each do |address, exception|
      refute Classifier.allowed?(address, exceptions: [exception]), "#{address} was allowed by #{exception}"
    end
  end

  test "every IPv4 address a Teredo address embeds must pass" do
    # Server 10.20.0.1 and client 169.254.169.254 (stored inverted, as RFC 4380 requires).
    refute Classifier.allowed?("2001:0:a14:1:0:0:5601:5601", exceptions: ["10.20.0.0/16", "169.254.169.0/24"])
    # Server 10.20.0.1 and client 10.30.0.1: both are private, so both need an exception.
    refute Classifier.allowed?("2001:0:a14:1:0:0:f5e1:fffe", exceptions: ["10.20.0.0/16"])
    refute Classifier.allowed?("2001:0:a14:1:0:0:f5e1:fffe", exceptions: ["10.30.0.0/16"])
    assert Classifier.allowed?("2001:0:a14:1:0:0:f5e1:fffe", exceptions: ["10.20.0.0/16", "10.30.0.0/16"])
  end

  test "exceptions must be narrow" do
    ["10.0.0.0/8", "172.16.0.0/12", "0.0.0.0/0", "fc00::/7", "fd00::/32", "::/0"].each do |exception|
      assert_raises(ArgumentError, exception) { Classifier.allowed?("10.0.0.1", exceptions: [exception]) }
    end

    assert Classifier.allowed?("192.168.7.7", exceptions: ["192.168.0.0/16"])
    assert Classifier.allowed?("fd00:1:2::9", exceptions: ["fd00:1:2::/48"])
  end

  test "an invalid exception raises" do
    error = assert_raises(ArgumentError) { Classifier.allowed?("10.0.0.1", exceptions: ["internal"]) }
    assert_includes error.message, '"internal"'
  end

  test "error messages name the allowed_cidrs entry" do
    error = assert_raises(ArgumentError) { Classifier.parse_exceptions(["10.20.0.0/16", "10.0.0.0/8"]) }
    assert_equal "config.outgoing_webhooks[:allowed_cidrs] entry \"10.0.0.0/8\" is too broad: use a /16 or narrower range", error.message
  end
end
