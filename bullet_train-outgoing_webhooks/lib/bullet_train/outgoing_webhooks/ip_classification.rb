require "ipaddr"

module BulletTrain
  module OutgoingWebhooks
    # Decides whether an IP address is a safe destination for an outgoing webhook.
    #
    # The policy is allow-only-if-public: an address is allowed only when it is
    # outside every block of the IANA IPv4 and IPv6 Special-Purpose Address
    # Registries (including the anycast, AS112, AMT, ORCHIDv2 and DET blocks they
    # mark globally reachable, which no webhook receiver uses) and outside the few
    # non-global ranges those registries don't list (multicast, site-local, IPv6
    # outside 2000::/3). IPv6 addresses that embed IPv4 addresses (IPv4-mapped,
    # 6to4, Teredo and NAT64) are classified by the IPv4 addresses they embed.
    # IPv4-compatible addresses (::/96) are never allowed.
    #
    # The registry data is vendored, unmodified, as CSV next to this file. See
    # ip_classification/README.md for its source, its date and how to update it.
    #
    # This module only classifies addresses. Callers resolve hostnames, require
    # every A and AAAA answer to pass, and pin the connection to a vetted address.
    module IpClassification
      DATA_DIR = File.expand_path("ip_classification", __dir__)

      # The `updated` date of both registries when they were vendored.
      REGISTRY_DATE = "2025-10-09"

      # Cloud instance metadata and credential services, named so a blocked address
      # is reported clearly and so no exception can ever allow them. Most are also
      # link-local, shared address space or unique-local. 168.63.129.16, Azure's
      # WireServer, is in public address space but answers only inside Azure.
      CLOUD_METADATA_ADDRESSES = %w[
        169.254.169.254
        169.254.170.2
        169.254.170.23
        fd00:ec2::254
        fd00:ec2::23
        100.100.100.200
        168.63.129.16
      ].map { |address| IPAddr.new(address) }.freeze

      # Non-global ranges that the special-purpose registries don't list.
      SUPPLEMENTAL_BLOCKS = {
        # IANA IPv4 Multicast Address Space Registry.
        "224.0.0.0/4" => :multicast,
        # IANA IPv6 Multicast Address Space Registry.
        "ff00::/8" => :multicast,
        # Deprecated site-local unicast, RFC 3879.
        "fec0::/10" => :site_local
      }.to_h { |cidr, reason| [IPAddr.new(cidr), reason] }.freeze

      # The IANA IPv6 Address Space registry allocates only 2000::/3 as global
      # unicast. Everything else is reserved, local or multicast.
      IPV6_GLOBAL_UNICAST = IPAddr.new("2000::/3")

      # These are classified by the IPv4 address they embed instead of by their
      # registry entry.
      NAT64_WELL_KNOWN = IPAddr.new("64:ff9b::/96")
      SIX_TO_FOUR = IPAddr.new("2002::/16")
      TEREDO = IPAddr.new("2001::/32")

      # Exceptions must be at least this specific.
      MINIMUM_EXCEPTION_PREFIX = {ipv4: 16, ipv6: 48}.freeze

      # No exception can allow these.
      NEVER_ALLOWED_REASONS = %i[invalid unspecified broadcast multicast ipv4_compatible cloud_metadata].freeze

      RegistryEntry = Data.define(:range, :name, :rfc, :globally_reachable) do
        def prefix = range.prefix

        def cidr = "#{range}/#{range.prefix}"
      end

      Result = Data.define(:address, :reason, :registry_entry, :embedded_ipv4) do
        # `reason` is :public for an allowed address. Otherwise it is one of
        # :invalid, :unspecified, :broadcast, :multicast, :cloud_metadata,
        # :ipv4_compatible, :site_local, :not_global_unicast, :embedded_ipv4 or
        # :special_purpose (any other registry entry). For :embedded_ipv4,
        # `embedded_ipv4` is the first embedded address that isn't public.
        def public? = reason == :public
      end

      class << self
        def public_ip?(ip)
          classify(ip).public?
        end

        # Returns true for a public address, or for an address inside one of the
        # `exceptions` CIDRs (Strings or IPAddrs: the `allowed_cidrs` setting).
        # Exceptions are for known internal receivers, must be narrow (see
        # MINIMUM_EXCEPTION_PREFIX), and never allow invalid, unspecified,
        # broadcast, multicast, IPv4-compatible or cloud metadata addresses. An
        # IPv6 address that embeds IPv4 addresses is allowed only when none of
        # them is one of those, and each one that isn't public is inside an
        # exception (or the IPv6 address itself is). An invalid or too-broad
        # exception raises ArgumentError.
        def allowed?(ip, exceptions: [])
          result = classify(ip)
          return true if result.public?

          # Every embedded address counts: a Teredo address carries a server and a client address.
          embedded = result.address&.ipv6? ? Array(embedded_ipv4_addresses(result.address)).map { |ipv4| classify_ipv4(ipv4) } : []
          return false if [result, *embedded].any? { |classified| NEVER_ALLOWED_REASONS.include?(classified.reason) }

          ranges = parse_exceptions(exceptions)
          covered = ->(address) { ranges.any? { |range| range.family == address.family && range.include?(address) } }
          return true if covered.call(result.address)

          embedded.any? && embedded.reject(&:public?).all? { |inner| covered.call(inner.address) }
        end

        # Parses exceptions (the `allowed_cidrs` setting) into IPAddr ranges. Raises ArgumentError, naming the
        # entry, for one that is invalid or too broad. BulletTrain::OutgoingWebhooks.validate_configuration!
        # calls this at boot, so a bad entry stops the app instead of failing requests and delivery jobs.
        def parse_exceptions(exceptions)
          Array(exceptions).map do |exception|
            label = (exception.is_a?(IPAddr) ? "#{exception}/#{exception.prefix}" : exception.to_s).inspect
            range = begin
              exception.is_a?(IPAddr) ? exception : IPAddr.new(exception.to_s)
            rescue IPAddr::Error
              raise ArgumentError, "config.outgoing_webhooks[:allowed_cidrs] entry #{label} is not a valid IP address or range"
            end
            minimum = MINIMUM_EXCEPTION_PREFIX[range.ipv4? ? :ipv4 : :ipv6]
            if range.prefix < minimum
              raise ArgumentError, "config.outgoing_webhooks[:allowed_cidrs] entry #{label} is too broad: use a /#{minimum} or narrower range"
            end
            range
          end
        end

        def classify(ip)
          address = parse(ip)
          return Result.new(address: nil, reason: :invalid, registry_entry: nil, embedded_ipv4: nil) unless address

          address.ipv4? ? classify_ipv4(address) : classify_ipv6(address)
        end

        def registry
          @registry ||= {
            ipv4: load_registry("iana-ipv4-special-registry-1.csv"),
            ipv6: load_registry("iana-ipv6-special-registry-1.csv")
          }.freeze
        end

        private

        def parse(ip)
          address = ip.is_a?(IPAddr) ? ip : IPAddr.new(ip.to_s.strip.split("%", 2).first)
          # A network such as 10.0.0.0/8 is not a destination.
          return nil unless address.prefix == (address.ipv4? ? 32 : 128)

          # Drop any zone id so it can't affect matching.
          IPAddr.new(address.to_i, address.family)
        rescue ArgumentError # IPAddr::Error is an ArgumentError.
          nil
        end

        def classify_ipv4(address)
          entry = lookup(:ipv4, address)
          return result(address, :unspecified, entry) if address.to_i.zero?
          return result(address, :broadcast, entry) if address.to_i == 0xffff_ffff
          return result(address, :cloud_metadata, entry) if CLOUD_METADATA_ADDRESSES.include?(address)

          SUPPLEMENTAL_BLOCKS.each do |range, reason|
            return result(address, reason) if range.ipv4? && range.include?(address)
          end

          # Every registry block is blocked, even those marked globally reachable: anycast protocol
          # addresses are answered by the nearest server, which can be inside the sender's network.
          return result(address, :special_purpose, entry) if entry

          result(address, :public, entry)
        end

        def classify_ipv6(address)
          return result(address, :unspecified, lookup(:ipv6, address)) if address.to_i.zero?

          if CLOUD_METADATA_ADDRESSES.include?(address)
            return result(address, :cloud_metadata, lookup(:ipv6, address))
          end

          # IPv4-compatible addresses (::/96) are deprecated (RFC 4291). A packet to one is an IPv6 packet to an
          # address outside global unicast, except on hosts with automatic tunnels. ::1 is IPv6 loopback.
          if (address.to_i >> 32).zero? && address.to_i != 1
            return result(address, :ipv4_compatible, lookup(:ipv6, address))
          end

          embedded = embedded_ipv4_addresses(address)
          return classify_embedded(address, embedded) if embedded

          SUPPLEMENTAL_BLOCKS.each do |range, reason|
            return result(address, reason) if range.ipv6? && range.include?(address)
          end

          entry = lookup(:ipv6, address)
          return result(address, :special_purpose, entry) if entry
          return result(address, :not_global_unicast, entry) unless IPV6_GLOBAL_UNICAST.include?(address)

          result(address, :public, entry)
        end

        # Returns the IPv4 addresses an IPv6 address carries, or nil if it carries none.
        def embedded_ipv4_addresses(address)
          value = address.to_i
          low32 = value & 0xffff_ffff

          if address.ipv4_mapped? || NAT64_WELL_KNOWN.include?(address)
            [low32]
          elsif SIX_TO_FOUR.include?(address)
            [(value >> 80) & 0xffff_ffff]
          elsif TEREDO.include?(address)
            # RFC 4380: the server is bits 32-63, the client is the last 32 bits inverted.
            [(value >> 64) & 0xffff_ffff, low32 ^ 0xffff_ffff]
          end&.map { |integer| IPAddr.new(integer, Socket::AF_INET) }
        end

        def classify_embedded(address, embedded)
          entry = lookup(:ipv6, address)
          embedded.each do |ipv4|
            inner = classify_ipv4(ipv4)
            unless inner.public?
              return Result.new(address: address, reason: :embedded_ipv4, registry_entry: inner.registry_entry || entry, embedded_ipv4: ipv4)
            end
          end
          # The IPv4-mapped registry entry is not globally reachable, but the
          # connection actually goes to the embedded public IPv4 address.
          Result.new(address: address, reason: :public, registry_entry: entry, embedded_ipv4: embedded.last)
        end

        def result(address, reason, entry = nil)
          Result.new(address: address, reason: reason, registry_entry: entry, embedded_ipv4: nil)
        end

        # The most specific registry entry wins, as the registries' footnotes require
        # (for example 192.0.0.9/32 is globally reachable inside 192.0.0.0/24).
        def lookup(family, address)
          registry.fetch(family).find { |entry| entry.range.include?(address) }
        end

        def load_registry(filename)
          lines = File.read(File.join(DATA_DIR, filename)).lines(chomp: true).reject(&:empty?)
          header = parse_csv_line(lines.shift)
          columns = %w[Address\ Block Name RFC Globally\ Reachable].map { |column| header.index(column) || raise("#{filename} has no #{column} column") }

          entries = lines.flat_map do |line|
            blocks, name, rfc, reachable = parse_csv_line(line).values_at(*columns)
            # Only a literal "True" counts. "False", "N/A" and the blank values of
            # deprecated entries are all treated as not globally reachable.
            globally_reachable = strip_footnotes(reachable) == "True"
            strip_footnotes(blocks).split(",").map do |block|
              RegistryEntry.new(range: IPAddr.new(block.strip), name: name, rfc: rfc, globally_reachable: globally_reachable)
            end
          end

          entries.sort_by { |entry| -entry.prefix }.freeze
        end

        def strip_footnotes(value)
          value.to_s.gsub(/\[\d+\]/, "").strip
        end

        # The registries are plain RFC 4180 CSV: quoted fields may hold commas and doubled quotes.
        def parse_csv_line(line)
          line.split(/,(?=(?:[^"]*"[^"]*")*[^"]*\z)/, -1).map do |field|
            field.start_with?('"') ? field[1...-1].gsub('""', '"') : field
          end
        end
      end
    end
  end
end
