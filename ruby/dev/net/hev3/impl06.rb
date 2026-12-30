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
  MAX_ALIAS_REDIRECTS = 8

  def self.run(**options)
    self.new(**options).run
  end

  def initialize(ipv4_address_available: nil, ipv6_address_available: nil)
    @use_ssl = ARGV[0] == "https"
    @port = @use_ssl ? HTTPS_PORT : HTTP_PORT

    @ipv4_address_available = ipv4_address_available
    @ipv6_address_available = ipv6_address_available

    @resolver = Resolv::DNS.new(nameserver_port: [NAMESERVER], raise_timeout_errors: true)
    @nat64_discovery = NAT64PrefixDiscovery.new(@resolver)
    @name_resolution_status = NameResolutionStatus.new
    @connection_planner = ConnectionPlanner.new(origin_port: @port, ipv6_address_available: ipv6_address_available?)
    @network_query_result_channel = NetworkQueryResultChannel.new
    @network_query_threads = []
  end

  def run
    if ipv6_address_available?
      # (実装判断)
      # IPv4経路がない場合はPREF64を取得してアドレス合成する (MUST) 、
      # かつRAからPREF64を得られない場合はDNSによる検出を行う (SHOULD) 、
      # なんだけどRAからPREF64を得る手段がないのでこうなる
      resolve_nat64_prefix_asynchronously!
    else
      puts "[DEBUG] Skipping PREF64 discovery: no IPv6 source address available" if DEBUG
    end

    queryable_record_types = initial_record_types

    queryable_record_types.each do |type|
      resolve_hostname_asynchronously!(type)
    end

    count = 0 if DEBUG
    last_error = nil
    alias_redirect_count = 0

    loop do
      count += 1 if DEBUG

      break unless @network_query_result_channel.pending?

      ends_at = Float::INFINITY # TEMP
      timeout = second_to_timeout(current_clock_time, ends_at)

      puts "[DEBUG] #{count}: ** Start to wait **" if DEBUG
      puts "[DEBUG] #{count}: IO.select(#{@network_query_result_channel.notifier}, nil, nil, #{timeout.inspect})" if DEBUG
      IO.select(
        @network_query_result_channel.notifier,
        nil,
        nil,
        timeout
      )

      while (result = @network_query_result_channel.get)
        raise result.error if result.unexpected_error?

        case
        when result.type == NAT64_PREFIX_RESULT # PREF64
          prefix = result.success? ? result.records.first : nil
          puts "[DEBUG] #{count}: PREF64 #{prefix || 'not found'}" if DEBUG

          if prefix
            queryable_record_types << A_TYPE unless queryable_record_types.include?(A_TYPE)
          end

          @nat64_discovery.complete!(prefix)
        when result.type == HTTPS_TYPE # HTTPS
          if !result.success?
            last_error = result.error
          elsif (alias_record = result.records.select(&:alias_mode?).sample)
            alias_redirect_count += 1

            if alias_redirect_count <= MAX_ALIAS_REDIRECTS
              resolve_hostname_asynchronously!(HTTPS_TYPE, alias_record.target.to_s)
            end
          else
            result.records.each do |rr|
              plan = @connection_planner.build_service_plan(rr)
              next unless plan

              target_name = plan.rr.target.to_s
              hostname = target_name.empty? ? result.hostname : target_name
              @connection_planner.add_service_plan(hostname, plan)
            end

            if alias_redirect_count.positive?
              @connection_planner.alias_fallback_hostname = result.hostname
              @connection_planner.add_fallback_plan(result.hostname)
            end
          end
        when address_record_type?(result.type) # A/AAAA
          if result.success?
            addresses = result.records.map(&:address)
            @connection_planner.store_resolved_addresses(result.hostname, result.type, addresses)

            if result.hostname == HOST
              @connection_planner.add_fallback_plan(result.hostname)
            end
          else
            last_error = result.error
          end
        end

        @connection_planner.target_hostnames.each do |hostname|
          if queryable_record_types.include?(AAAA_TYPE) && !@connection_planner.queried?(hostname, AAAA_TYPE)
            resolve_hostname_asynchronously!(AAAA_TYPE, hostname)
          end

          if queryable_record_types.include?(A_TYPE) && !@connection_planner.queried?(hostname, A_TYPE)
            resolve_hostname_asynchronously!(A_TYPE, hostname)
          end
        end

        # (実装判断)
        # タイムアウトなどで応答を受け取れなかった場合もResolution Delayの判定上は完了とする
        # 否定応答としては保存しない
        if result.type == HTTPS_TYPE && !@network_query_result_channel.https_pending?
          # (実装判断) AliasModeの追跡上限に達した場合もHTTPSの待機を終える
          @name_resolution_status.mark_resolved(HTTPS_TYPE)
        elsif address_record_type?(result.type)
          @name_resolution_status.mark_resolved(result.type)
        end

        # draft-05 4.2.1 (対応する実回答が届くまでは利用可能なヒントも肯定応答として扱う)
        if !@name_resolution_status.resolved?(AAAA_TYPE) && @connection_planner.ipv6_address_hints?
          @name_resolution_status.mark_resolved(AAAA_TYPE)
        end

        # (実装判断) IPv4送信元がない場合、PREF64取得後にA問い合わせとIPv4ヒントを同時に有効にする
        if queryable_record_types.include?(A_TYPE) &&
            !@name_resolution_status.resolved?(A_TYPE) &&
            @connection_planner.ipv4_address_hints?
          @name_resolution_status.mark_resolved(A_TYPE)
        end
      end

      @network_query_result_channel.close_if_done
    end
  ensure
    @network_query_threads.each(&:exit)
    @network_query_threads.each(&:join)
    @network_query_result_channel.close_all
  end

  def resolve_hostname_asynchronously!(type, hostname = HOST)
    @connection_planner.mark_queried(hostname, type) if address_record_type?(type)

    query_asynchronously!(type, hostname) do
      if hostname == HOST && address_record_type?(type)
        # (実装判断)
        # 仕様にnsswitch.confについての記述がないので、
        # ServiceModeで取得したホスト名の名前解決はDNSに問い合わせていいんじゃないかと思っている
        initial_getresources(type) # => HTTPClient#initial_getresources
      else
        @resolver.getresources(hostname, type)
      end
    end
  end

  private

  # HTTPClient#initial_getresources
  def initial_getresources(type)
    family = type == AAAA_TYPE ? Socket::AF_INET6 : Socket::AF_INET

    Addrinfo.getaddrinfo(HOST, @port, family, :STREAM).filter_map {
      type.new(it.ip_address) if !it.ipv6_linklocal?
    }.uniq
  end

  def address_record_type?(type)
    [AAAA_TYPE, A_TYPE].include?(type)
  end

  def initial_record_types
    if ipv6_address_available? && ipv4_address_available?
      [HTTPS_TYPE, AAAA_TYPE, A_TYPE]
    elsif ipv6_address_available?
      [HTTPS_TYPE, AAAA_TYPE]
    elsif ipv4_address_available?
      [HTTPS_TYPE, A_TYPE]
    else
      raise "no available IP addresses"
    end
  end

  def ipv4_address_available?
    if @ipv4_address_available.nil?
      available_address_families.include?(Socket::AF_INET)
    else
      @ipv4_address_available
    end
  end

  def ipv6_address_available?
    if @ipv6_address_available.nil?
      available_address_families.include?(Socket::AF_INET6)
    else
      @ipv6_address_available
    end
  end

  def available_address_families
    @available_address_families ||= Socket.getifaddrs.filter_map { |ifaddr|
      next if (ifaddr.flags & Socket::IFF_UP).zero?
      next if (ifaddr.flags & Socket::IFF_LOOPBACK).positive?

      addr = ifaddr.addr
      next unless addr&.ip?

      ip = IPAddr.new(addr.ip_address.partition("%").first)
      next if ip.to_i.zero? || ip.loopback? || ip.link_local?

      addr.afamily
    }.uniq
  end

  def resolve_nat64_prefix_asynchronously!
    puts "[DEBUG] Starting PREF64 discovery: #{NAT64PrefixDiscovery::WELL_KNOWN_HOSTNAME} AAAA" if DEBUG
    @nat64_discovery.start!

    query_asynchronously!(NAT64_PREFIX_RESULT, NAT64PrefixDiscovery::WELL_KNOWN_HOSTNAME) do
      [@nat64_discovery.discover!].compact
    end
  end

  def query_asynchronously!(type, hostname)
    @network_query_result_channel.expect_result(type)

    thread = Thread.new do
      records = yield
      @network_query_result_channel.add(type, hostname, records:)
    rescue => e
      @network_query_result_channel.add(type, hostname, error: e)
    end

    Thread.pass
    @network_query_threads.push(thread)
  end

  def current_clock_time
    Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end

  def second_to_timeout(started_at, ends_at)
    return nil if ends_at == Float::INFINITY || ends_at.nil?

    remaining = (ends_at - started_at)
    remaining.negative? ? 0 : remaining
  end

  # (実装判断)
  # draft-05 4.2では複数のホストを名前解決する場合、
  # どのホストの応答をもって優先アドレスファミリの応答を取得したとみなすかは明記されていないため
  # いずれかのホストの応答を取得したことをもって優先アドレスファミリの応答を取得したとみなす
  class NameResolutionStatus
    def initialize
      @resolved_types = Set.new
    end

    def mark_resolved(type)
      @resolved_types << type
    end

    def resolved?(type)
      @resolved_types.include?(type)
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

    def https_pending?
      @pending_counts[HTTPClient::HTTPS_TYPE].positive?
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

    def close_if_done
      return if @notifier.nil?
      close_all unless pending?
    end

    def close_all
      @rpipe.close
      @notifier = nil
      @wpipe.close
    end
  end

  class ConnectionPlanner
    class ConnectionPlan
      attr_reader :rr, :port, :ctx, :ipv6_address_hints, :ipv4_address_hints

      def initialize(rr:, port:, ctx:, ipv6_address_hints:, ipv4_address_hints:)
        @rr = rr
        @port = port
        @ctx = ctx
        @ipv6_address_hints = ipv6_address_hints
        @ipv4_address_hints = ipv4_address_hints
      end
    end

    SUPPORTED_PROTOCOLS = ["h2", "http/1.1"].freeze
    DEFAULT_ALPN = ["http/1.1"].freeze
    # mandatory, alpn, no-default-alpn, port, ipv4hint, ipv6hint
    SUPPORTED_SVC_PARAM_KEYS = [0, 1, 2, 3, 4, 6].freeze

    attr_writer :alias_fallback_hostname

    def initialize(origin_port:, ipv6_address_available:)
      @origin_port = origin_port
      @ipv6_address_available = ipv6_address_available
      @resolved_addresses = {}
      @connection_plans = {}
      @plan_order = {}
      @alias_fallback_hostname = nil
    end

    def queried?(hostname, type)
      @resolved_addresses.fetch(hostname, {}).key?(type)
    end

    def mark_queried(hostname, type)
      @resolved_addresses[hostname] ||= {}
      @resolved_addresses[hostname][type] ||= nil
    end

    def fetch_resolved_addresses(hostname)
      @resolved_addresses.fetch(hostname, {}).compact
    end

    def store_resolved_addresses(hostname, type, addresses)
      @resolved_addresses[hostname] ||= {}
      @resolved_addresses[hostname][type] = addresses.uniq
    end

    def build_service_plan(rr)
      return unless mandatory_params_supported?(rr)
      return if extract_alpn_protocols_from_rr(rr).empty?

      ipv6_hint_addresses = @ipv6_address_available && rr.params[6]&.addresses || []
      ipv4_hint_addresses = rr.params[4]&.addresses || []

      ConnectionPlan.new(
        rr: rr,
        port: rr.params[3]&.port || @origin_port,
        ctx: build_ssl_context,
        ipv6_address_hints: ipv6_hint_addresses.uniq,
        ipv4_address_hints: ipv4_hint_addresses.uniq,
      )
    end

    def add_service_plan(hostname, plan)
      service_plan_key = [hostname, plan.rr.priority, plan.rr]
      @connection_plans[service_plan_key] ||= plan
    end

    def add_fallback_plan(hostname)
      key = [hostname, Float::INFINITY]
      @connection_plans[key] ||= ConnectionPlan.new(
        rr: nil,
        port: @origin_port,
        ctx: build_ssl_context,
        ipv6_address_hints: [],
        ipv4_address_hints: [],
      )
    end

    def ipv6_address_hints?
      @connection_plans.each_value.any? { |plan| plan.ipv6_address_hints.any? }
    end

    def ipv4_address_hints?
      @connection_plans.each_value.any? { |plan| plan.ipv4_address_hints.any? }
    end

    def target_hostnames
      # オリジンのPlanが登録される前にPREF64を取得する場合もある
      ordered_plans.map { |(hostname, _priority, _https_rr), _plan| hostname } | [HOST]
    end

    private

    def ordered_plans
      @connection_plans.sort_by { |(hostname, priority, _), plan|
        group =
          if    plan.rr then 0
          elsif hostname == @alias_fallback_hostname then 1
          else  2
          end

        @plan_order[plan] ||= rand
        [group, priority, @plan_order[plan]]
      }
    end

    def build_ssl_context
      ctx = ::OpenSSL::SSL::SSLContext.new
      ctx.set_params
      ctx.alpn_protocols = SUPPORTED_PROTOCOLS
      ctx
    end

    def mandatory_params_supported?(rr)
      mandatory = rr.params[0]
      return true unless mandatory

      keys = mandatory.keys
      return false if keys.empty?
      return false if keys.include?(0)
      return false unless keys == keys.sort.uniq

      keys.all? { SUPPORTED_SVC_PARAM_KEYS.include?(it) && !rr.params[it].nil? }
    end

    def extract_alpn_protocols_from_rr(rr)
      alpn_param = rr.params[1]&.protocol_ids
      no_default_alpn = rr.params[2]

      return [] if no_default_alpn && alpn_param.nil?
      return [] if alpn_param&.empty?

      svcb_alpn_set =
        if alpn_param.nil?
          DEFAULT_ALPN
        elsif no_default_alpn
          alpn_param
        else
          (alpn_param + DEFAULT_ALPN).uniq
        end

      svcb_alpn_set & SUPPORTED_PROTOCOLS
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
