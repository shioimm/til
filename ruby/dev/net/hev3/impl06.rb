require "socket"
require "resolv"
require "openssl"
require "ipaddr"
require "http/2"

require_relative "./getaddrinfo"

DEBUG = true

class HTTPClient
  def self.run(**options)
    self.new(**options).run
  end

  def initialize(ipv4_address_available: nil, ipv6_address_available: nil)
  end

  def run
  end
end
