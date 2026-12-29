require "socket"
require "resolv"
require "openssl"
require "ipaddr"
require "http/2"

require_relative "./getaddrinfo"

DEBUG = true

class HTTPClient
  AAAA_TYPE  = Resolv::DNS::Resource::IN::AAAA
  A_TYPE     = Resolv::DNS::Resource::IN::A
  HTTPS_TYPE = Resolv::DNS::Resource::IN::HTTPS

  NAT64_PREFIX_RESULT = :nat64_prefix_detected
  NAT64_PREFIX_LENGTHS = [32, 40, 48, 56, 64, 96].freeze

  NAMESERVER = ["127.0.0.1", 5300]
  HOST = "localhost"
  HTTPS_PORT = 8443
  HTTP_PORT = 8080
  RESOLUTION_DELAY = 0.025
  CONNECTION_ATTEMPT_DELAY = 0.25

  def self.run(**options)
    self.new(**options).run
  end

  def initialize(ipv4_address_available: nil, ipv6_address_available: nil)
    @use_ssl = ARGV[0] == "https"
    @port = @use_ssl ? HTTPS_PORT : HTTP_PORT

    @ipv4_address_available = ipv4_address_available
    @ipv6_address_available = ipv6_address_available

    @resolver = Resolv::DNS.new(nameserver_port: [NAMESERVER], raise_timeout_errors: true)
  end

  def run
    count = 0 if DEBUG
    last_error = nil

    loop do
      count += 1 if DEBUG

      break
    end
  end

  class NetworkQueryResultChannel
    HOSTNAME_RESOLUTION_QUEUE_UPDATED = 1

    ResolutionResult = Data.define(:type, :hostname, :records, :error) do
      def success?
        error.nil?
      end

      def unexpected_error?
        case error
        when nil,
             Resolv::ResolvError,
             Resolv::ResolvTimeout,
             SocketError,
             Errno::ECONNREFUSED,
             Errno::ECONNRESET,
             Errno::ENETUNREACH,
             Errno::EHOSTUNREACH,
             Errno::ETIMEDOUT
          false
        else
          true
        end
      end
    end

    attr_reader :notifier

    def initialize
      @pending_counts = {
        HTTPClient::AAAA_TYPE => 0,
        HTTPClient::A_TYPE => 0,
        HTTPClient::HTTPS_TYPE => 0,
        HTTPClient::NAT64_PREFIX_RESULT => 0,
      }
      @rpipe, @wpipe = IO.pipe
      @results = []
      @mutex = Mutex.new
      @notifier = [@rpipe]
    end

    def expect_result(type)
      @pending_counts[type] += 1
    end

    def pending?
      @pending_counts.any? { |_, count| count.positive? }
    end

    def hostname_resolution_pending?
      @pending_counts.any? { |type, count| type != HTTPClient::NAT64_PREFIX_RESULT && count.positive? }
    end

    def add(type, hostname, records: [], error: nil)
      result = ResolutionResult.new(type:, hostname:, records:, error:)
      @mutex.synchronize do
        @results << result
        @wpipe.putc(HOSTNAME_RESOLUTION_QUEUE_UPDATED) if @results.size == 1
      end
    end

    def get
      @mutex.synchronize do
        result = @results.shift
        return unless result

        @rpipe.getbyte if @results.empty?
        @pending_counts[result.type] -= 1
        result
      end
    end

    def close_all
      @rpipe.close
      @notifier = nil
      @wpipe.close
    end
  end

  class NAT64PrefixDiscovery
    WELL_KNOWN_HOSTNAME = "ipv4only.arpa"

    WELL_KNOWN_IPV4_ADDRESSES = [
      IPAddr.new("192.0.0.170").to_i,
      IPAddr.new("192.0.0.171").to_i,
    ].freeze

    attr_reader :prefix

    def initialize(resolver)
      @resolver = resolver
      @prefix = nil
      @status = :not_started
    end

    def start!
      @status = :pending
    end

    def pending?
      @status == :pending
    end

    def discover!
      records = @resolver.getresources(WELL_KNOWN_HOSTNAME, HTTPClient::AAAA_TYPE)
      extract_prefix!(records)
    end

    def complete!(prefix)
      @prefix = prefix
      @status = :completed
    end

    def completed?
      @status == :completed
    end

    private

    def extract_prefix!(records)
      addresses = records.map { |rr| AddrInt.new(IPAddr.new_ntoh(rr.address.address).to_i) }
      prefixed_v4s = {}

      addresses.each do |addr_int|
        HTTPClient::NAT64_PREFIX_LENGTHS.each do |prefix_len|
          next if prefix_len < 96 && !addr_int.u_octet_zero?

          v4 = addr_int.embedded_ipv4(prefix_len)
          next unless WELL_KNOWN_IPV4_ADDRESSES.include?(v4)

          label = addr_int.label(prefix_len)
          existing_v4s = prefixed_v4s[label] || []
          prefixed_v4s[label] = existing_v4s | [v4]

          return label if WELL_KNOWN_IPV4_ADDRESSES.all? { |known| prefixed_v4s[label].include?(known) }
        end
      end

      nil
    end
  end

  class AddrInt
    def initialize(int)
      @int = int
    end

    def u_octet_zero?
      ((@int >> 56) & 0xff).zero?
    end

    def embedded_ipv4(prefix_len)
      case prefix_len
      when 96 then @int & 0xffffffff
      when 64 then (@int >> 24) & 0xffffffff
      when 56 then (((@int >> 64) & 0xff) << 24) | ((@int >> 32) & 0xffffff)
      when 48 then (((@int >> 64) & 0xffff) << 16) | ((@int >> 40) & 0xffff)
      when 40 then (((@int >> 64) & 0xffffff) << 8) | ((@int >> 48) & 0xff)
      when 32 then (@int >> 64) & 0xffffffff
      end
    end

    def label(prefix_len)
      "#{IPAddr.new(nat64_prefix(prefix_len), Socket::AF_INET6)}/#{prefix_len}"
    end

    private

    def nat64_prefix(prefix_len)
      shift = 128 - prefix_len
      (@int >> shift) << shift
    end
  end

  private_constant :AddrInt
end

HTTPClient.run # SSL_CERT_FILE="$HOME/certs/test_cert.pem" ruby ruby/dev/net/hev3/impl06.rb https
