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
