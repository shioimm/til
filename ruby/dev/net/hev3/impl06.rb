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
    @connection_planner = ConnectionPlanner.new(
      origin_port: @port,
      ipv6_address_available: ipv6_address_available?,
      ipv4_address_available: ipv4_address_available?,
    )
    @network_query_result_channel = NetworkQueryResultChannel.new
    @network_query_threads = []

    @tcp_connecting_sockets = {}  # { TCPSocket => [SSLContext, Addrinfo], ... }
    @tls_handshaking_sockets = {} # { SSLSocket => :read / :write, ... }

    @tcp_connected_socket = nil
    @tls_connected_socket = nil

    # Resolution Delayの超過後、初回接続試行の開始前に別の名前解決結果を処理する場合がある
    # この際Resolution Delayを再設定しないよう、過去に一回以上設定済みかどうかを記録する
    @resolution_delay_already_set = false
    @resolution_delay_expires_at = nil
    @connection_attempt_delay_expires_at = nil
  end

  def run
    now = current_clock_time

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

      if !@resolution_delay_expires_at &&
          !@connection_attempt_delay_expires_at &&
          (target = @connection_planner.next_connection_target)

        plan, address = target
        addrinfo = Addrinfo.tcp(address.to_s, plan.port)
        socket = Socket.new(addrinfo.afamily, Socket::SOCK_STREAM)

        begin
          socket.connect_nonblock(addrinfo)

          if @use_ssl
            if (error = nonblocking_connect_with_tls(socket, plan.ctx))
              last_error = error
              next
            end

            break if @tls_connected_socket

            @connection_attempt_delay_expires_at = now + CONNECTION_ATTEMPT_DELAY
          else
            @tcp_connected_socket = socket
            break
          end
        rescue IO::WaitWritable
          @connection_attempt_delay_expires_at = now + CONNECTION_ATTEMPT_DELAY
          @tcp_connecting_sockets[socket] = [plan.ctx, addrinfo]
        rescue SystemCallError => e
          socket.close
          last_error = e

          if e.is_a?(Errno::ENETUNREACH) &&
              addrinfo.ipv4? &&
              (@nat64_discovery.pending? || @nat64_discovery.prefix)
            @connection_planner.queue_nat64_retry(target)
          end

          # この時点で待機対象のIOがない場合無期限に待機する可能性があるため、
          # 未試行の候補がある場合は待機せずに次のエンドポイントを試す
          next if @connection_planner.connection_target_available?
        end
      end

      ends_at =
        if @connection_planner.connection_target_available?
          @resolution_delay_expires_at || @connection_attempt_delay_expires_at
        else
          Float::INFINITY
        end

      wait_for_pref64 =
        @nat64_discovery.pending? &&
        (!queryable_record_types.include?(A_TYPE) || @connection_planner.nat64_retry_pending?)

      if @tcp_connecting_sockets.empty? &&
          @tls_handshaking_sockets.empty? &&
          !@network_query_result_channel.hostname_resolution_pending? &&
          !wait_for_pref64
        # No delay remains: try the next connection target without waiting for IO.
        next if ends_at.nil?

        if ends_at == Float::INFINITY
          raise last_error || SocketError.new("no addresses resolved for #{HOST}")
        end
      end

      waiting_rfds =
        (@network_query_result_channel.notifier || []) +
        @tls_handshaking_sockets.select { |_, direction| direction == :read }.keys
      waiting_wfds =
        @tcp_connecting_sockets.keys +
        @tls_handshaking_sockets.select { |_, direction| direction == :write }.keys

      timeout = second_to_timeout(current_clock_time, ends_at)

      puts "[DEBUG] #{count}: ** Start to wait **" if DEBUG
      puts "[DEBUG] #{count}: IO.select(#{waiting_rfds}, #{waiting_wfds}, nil, #{timeout.inspect})" if DEBUG
      readable_fds, writable_fds, _ = IO.select(waiting_rfds, waiting_wfds, nil, timeout)

      now = current_clock_time
      if expired?(now, @resolution_delay_expires_at)
        puts "[DEBUG] #{count}: Resolution Delay expired" if DEBUG
        @resolution_delay_expires_at = nil
      end

      if expired?(now, @connection_attempt_delay_expires_at)
        puts "[DEBUG] #{count}: Connection Attempt Delay expired" if DEBUG
        @connection_attempt_delay_expires_at = nil
      end

      ssl_writable_sockets, tcp_writable_sockets = (writable_fds || []).partition {
        @tls_handshaking_sockets.key?(it)
      }

      if tcp_writable_sockets.any?
        while (writable_socket = tcp_writable_sockets.pop)
          is_connected = (
            sockopt = writable_socket.getsockopt(Socket::SOL_SOCKET, Socket::SO_ERROR)
            sockopt.int.zero?
          )

          if is_connected
            ctx, _ = @tcp_connecting_sockets.delete(writable_socket)

            if @use_ssl
              if (error = nonblocking_connect_with_tls(writable_socket, ctx))
                last_error = error
                @connection_attempt_delay_expires_at = nil
              end

              break if @tls_connected_socket
            else
              @tcp_connected_socket = writable_socket
              break
            end
          else
            _, failed_ai = @tcp_connecting_sockets.delete writable_socket
            writable_socket.close
            ip_address = failed_ai.ipv6? ? "[#{failed_ai.ip_address}]" : failed_ai.ip_address
            last_error = SystemCallError.new("connect(2) for #{ip_address}:#{failed_ai.ip_port}", sockopt.int)

            if tcp_writable_sockets.any? || @tcp_connecting_sockets.any? || @tls_handshaking_sockets.any?
              # Try other writable socket
            elsif @connection_planner.connection_target_available? || @network_query_result_channel.pending?
              @connection_attempt_delay_expires_at = nil
            else
              raise last_error
            end
          end
        end
      end

      ssl_ready_sockets, hostname_resolved = (readable_fds || []).partition {
        @tls_handshaking_sockets.key?(it)
      }

      (ssl_ready_sockets + ssl_writable_sockets).uniq.each do |ssl_socket|
        break if @tls_connected_socket

        if (error = advance_tls_handshake(ssl_socket))
          last_error = error
          @connection_attempt_delay_expires_at = nil
        end
      end

      break if @tcp_connected_socket || @tls_connected_socket

      if last_error && @tls_handshaking_sockets.empty? && @tcp_connecting_sockets.empty? &&
          !@connection_planner.connection_target_available? && !@network_query_result_channel.pending?
        raise last_error
      end

      next if hostname_resolved.empty?

      while (result = @network_query_result_channel.get)
        raise result.error if result.unexpected_error?

        case
        when result.type == NAT64_PREFIX_RESULT # PREF64
          prefix = result.success? ? result.records.first : nil
          puts "[DEBUG] #{count}: PREF64 #{prefix || 'not found'}" if DEBUG

          if prefix
            @connection_planner.apply_nat64_prefix!(prefix)
            queryable_record_types << A_TYPE unless queryable_record_types.include?(A_TYPE)
          else
            @connection_planner.discard_nat64_retries
          end

          @nat64_discovery.complete!(prefix)
        when result.type == HTTPS_TYPE # HTTPS
          if !result.success?
            last_error = result.error
          elsif (alias_record = result.records.select(&:alias_mode?).sample) # AliasMode
            alias_redirect_count += 1

            if alias_redirect_count <= MAX_ALIAS_REDIRECTS
              resolve_hostname_asynchronously!(HTTPS_TYPE, alias_record.target.to_s)
            end
          else # ServiceMode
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
          @name_resolution_status.mark_resolved(HTTPS_TYPE)
        elsif address_record_type?(result.type)
          @name_resolution_status.mark_resolved(result.type)
        end

        # draft-05 4.2.1 (対応する実回答が届くまでは利用可能なヒントも肯定応答として扱う)
        if !@name_resolution_status.resolved?(AAAA_TYPE) && @connection_planner.ipv6_address_hints?
          @name_resolution_status.mark_resolved(AAAA_TYPE)
        end

        # (実装判断) IPv4送信元がない場合、PREF64取得後にA問い合わせとIPv4ヒントを同時に有効にする
        if !@name_resolution_status.resolved?(A_TYPE) && @connection_planner.ipv4_address_hints?
          @name_resolution_status.mark_resolved(A_TYPE)
        end
      end

      @network_query_result_channel.close_if_done

      if @connection_planner.connection_target_available?
        if @name_resolution_status.resolved?(HTTPS_TYPE) &&
           @name_resolution_status.resolved?(@connection_planner.preferred_type)
          puts "[DEBUG] #{count}: Ready to start connecting" if DEBUG
          @resolution_delay_expires_at = nil
        elsif !@resolution_delay_already_set
          puts "[DEBUG] #{count}: Resolution Delay is ready" if DEBUG
          @resolution_delay_already_set = true
          @resolution_delay_expires_at = now + RESOLUTION_DELAY
        end
      end
    end

    cancel_pending_operations

    socket = @tls_connected_socket || @tcp_connected_socket
    request(socket)
  ensure
    cancel_pending_operations
    close_socket(@tls_connected_socket)
    close_socket(@tcp_connected_socket)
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

  def request(socket)
    # WIP
  end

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

  # (実装判断)
  # デフォルト経路の有無を送信元アドレス候補の有無で代用する
  # (Rubyレベルでデフォルトゲートウェイを取得する手段がないため)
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

  def close_socket(socket)
    socket.close if socket && !socket.closed?
  rescue IOError, SystemCallError, OpenSSL::SSL::SSLError
    # Continue cleanup without replacing the original connection/request error.
    nil
  end

  def cancel_pending_operations
    @connection_planner.discard_nat64_retries

    [@tcp_connecting_sockets, @tls_handshaking_sockets].each do |connections|
      connections.each_key do |socket|
        close_socket(socket)
      end
      connections.clear
    end

    @network_query_threads.each(&:exit)
    @network_query_threads.each(&:join)
    @network_query_result_channel.close_all
  end

  def nonblocking_connect_with_tls(tcp_socket, ctx)
    ssl_socket = OpenSSL::SSL::SSLSocket.new(tcp_socket, ctx)
    ssl_socket.sync_close = true
    # RFC 9460 Section 9.4: SNI identifies the origin, not the TargetName.
    ssl_socket.hostname = HOST

    advance_tls_handshake(ssl_socket)
  rescue OpenSSL::SSL::SSLError, SystemCallError => e
    close_socket(ssl_socket)
    close_socket(tcp_socket)
    e
  end

  # Return nil on success or IO wait, and the exception on failure.
  def advance_tls_handshake(ssl_socket)
    ssl_socket.connect_nonblock
    @tls_handshaking_sockets.delete(ssl_socket)
    @tls_connected_socket = ssl_socket
    nil
  rescue IO::WaitReadable
    @tls_handshaking_sockets[ssl_socket] = :read
    nil
  rescue IO::WaitWritable
    @tls_handshaking_sockets[ssl_socket] = :write
    nil
  rescue OpenSSL::SSL::SSLError, SystemCallError => e
    @tls_handshaking_sockets.delete(ssl_socket)
    close_socket(ssl_socket)
    e
  end

  def current_clock_time
    Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end

  def second_to_timeout(started_at, ends_at)
    return nil if ends_at == Float::INFINITY || ends_at.nil?

    remaining = (ends_at - started_at)
    remaining.negative? ? 0 : remaining
  end

  def expired?(started_at, ends_at)
    second_to_timeout(started_at, ends_at)&.zero?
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

  class AddressTranslator
    # HEv3 draft-05 Section 8.3: these IPv4 ranges do not require NAT64 synthesis.
    NAT64_SYNTHESIS_EXCLUDED_IPV4_RANGES = [
      IPAddr.new("0.0.0.0/8"),
      IPAddr.new("127.0.0.0/8"),
      IPAddr.new("169.254.0.0/16"),
      IPAddr.new("255.255.255.255/32"),
    ].freeze

    attr_reader :nat64_prefix

    def initialize
      @nat64_prefix = nil
      @synthesized_addresses = {}
      @desynthesized_addresses = {}
    end

    def nat64_prefix=(prefix)
      return if prefix == @nat64_prefix

      @nat64_prefix = prefix
      @synthesized_addresses.clear
      @desynthesized_addresses.clear
    end

    def synthesize(address)
      @synthesized_addresses[address] ||= begin
        ipv4_int = IPAddr.new_ntoh(address.address).to_i
        AddrInt.synthesize(ipv4_int, @nat64_prefix).to_ipaddr
      end
    end

    def desynthesize(address)
      return address unless @nat64_prefix
      return address if address.is_a?(Resolv::IPv4)

      @desynthesized_addresses[address] ||= desynthesize_ipv6(address)
    end

    def same_endpoint?(a, b)
      a == b || desynthesize(a) == desynthesize(b)
    end

    def synthesis_excluded?(address)
      ipv4_address = IPAddr.new(address.to_s)
      NAT64_SYNTHESIS_EXCLUDED_IPV4_RANGES.any? { it.include?(ipv4_address) }
    end

    private

    def desynthesize_ipv6(address)
      ipv6_address = IPAddr.new_ntoh(address.address)
      prefix = IPAddr.new(@nat64_prefix)
      prefix_len = prefix.prefix
      return address unless prefix.ipv6? && NAT64_PREFIX_LENGTHS.include?(prefix_len)
      return address unless prefix.include?(ipv6_address)

      addr_int = AddrInt.new(ipv6_address.to_i)
      return address unless addr_int.u_octet_zero?

      # RFC 6052 Section 2.2: ignore suffix bits when extracting IPv4.
      ipv4_address = IPAddr.new(addr_int.embedded_ipv4(prefix_len), Socket::AF_INET)
      Resolv::IPv4.create(ipv4_address.to_s)
    end
  end

  class ConnectionPlanner
    class ConnectionPlan
      attr_reader :rr, :port, :ctx

      def initialize(rr:, port:, ctx:, address_translator:, ipv6_address_hints:, ipv4_address_hints:, ipv4_address_available:)
        @rr = rr
        @port = port
        @ctx = ctx
        @address_translator = address_translator
        @ipv6_address_hints = ipv6_address_hints
        @ipv4_address_hints = ipv4_address_hints
        @ipv4_address_available = ipv4_address_available
        @selected_endpoints = []
      end

      def ipv6_address_hints
        @ipv6_address_hints
      end

      def ipv4_address_hints
        if @ipv4_address_available || @address_translator.nat64_prefix
          @ipv4_address_hints
        else
          []
        end
      end

      def next_endpoint(family, resolved)
        address = unselected_endpoint(family, resolved)
        return unless address

        @selected_endpoints << address
        address
      end

      def last_family
        return if @selected_endpoints.empty?

        case @address_translator.desynthesize(@selected_endpoints.last)
        when Resolv::IPv4 then Socket::AF_INET
        when Resolv::IPv6 then Socket::AF_INET6
        end
      end

      def endpoint_available?(family, resolved)
        !!unselected_endpoint(family, resolved)
      end

      def selected_endpoint?(address)
        @selected_endpoints.any? { @address_translator.same_endpoint?(it, address) }
      end

      def selected_exact_endpoint?(address)
        @selected_endpoints.include?(address)
      end

      private

      def unselected_endpoint(family, resolved)
        address_class = family == Socket::AF_INET6 ? Resolv::IPv6 : Resolv::IPv4

        [AAAA_TYPE, A_TYPE].each do |record_type|
          hints = (record_type == AAAA_TYPE) ? ipv6_address_hints : ipv4_address_hints
          addresses = resolved.fetch(record_type, hints)

          addresses.each do |original_address|
            address = @address_translator.desynthesize(original_address)

            next unless address.is_a?(address_class)
            next if selected_endpoint?(address)
            return address
          end
        end

        nil
      end
    end

    PRIORITY_ON_V6 = [Socket::AF_INET6, Socket::AF_INET]
    PRIORITY_ON_V4 = [Socket::AF_INET, Socket::AF_INET6]
    SUPPORTED_PROTOCOLS = ["h2", "http/1.1"].freeze
    DEFAULT_ALPN = ["http/1.1"].freeze
    # mandatory, alpn, no-default-alpn, port, ipv4hint, ipv6hint
    SUPPORTED_SVC_PARAM_KEYS = [0, 1, 2, 3, 4, 6].freeze

    attr_writer :alias_fallback_hostname

    def initialize(origin_port:, ipv6_address_available:, ipv4_address_available:)
      @origin_port = origin_port
      @ipv6_address_available = ipv6_address_available
      @ipv4_address_available = ipv4_address_available
      @address_translator = AddressTranslator.new
      @nat64_retries = []
      @resolved_addresses = {}
      @connection_plans = {}
      @plan_order = {}
      @alias_fallback_hostname = nil
    end

    def apply_nat64_prefix!(prefix)
      return if prefix.nil? || prefix == @address_translator.nat64_prefix

      @address_translator.nat64_prefix = prefix

      discard_attempted_nat64_retries!
    end

    def queue_nat64_retry(target)
      _plan, address = target
      return if @address_translator.synthesis_excluded?(address)

      @nat64_retries << target
    end

    def discard_nat64_retries
      @nat64_retries.clear
    end

    def nat64_retry_pending?
      @nat64_retries.any?
    end

    def next_connection_target
      # (実装判断)
      # 先にIPv4経路を試して失敗 -> NAT64 prefixを取得して再試行できるようになったもの
      # リストと無関係に接続試行することになるけど、
      # NAT64 prefixを非同期で取得する仕様自体が実装判断なので実装上の事情に合わせている
      # (NAT64 prefixを取得済みの場合は即時合成した方がいいかもしれないが検討中...)
      if @address_translator.nat64_prefix && @nat64_retries.any?
        plan, address = @nat64_retries.shift
        return [plan, @address_translator.synthesize(address)]
      end

      ordered_plans.each do |(hostname, _priority, _https_rr), plan|
        resolved = fetch_resolved_addresses(hostname)
        precedences(plan.last_family).each do |family|
          address = plan.next_endpoint(family, resolved)

          next unless address

          return [plan, address]
        end
      end

      nil
    end

    def connection_target_available?
      return true if @address_translator.nat64_prefix && @nat64_retries.any?

      @connection_plans.any? { |(hostname, _priority, _https_rr), plan|
        resolved = fetch_resolved_addresses(hostname)
        [Socket::AF_INET6, Socket::AF_INET].any? { |family| plan.endpoint_available?(family, resolved) }
      }
    end

    def preferred_type
      @ipv6_address_available ? AAAA_TYPE : A_TYPE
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
        address_translator: @address_translator,
        ipv6_address_hints: ipv6_hint_addresses.uniq,
        ipv4_address_hints: ipv4_hint_addresses.uniq,
        ipv4_address_available: @ipv4_address_available,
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
        address_translator: @address_translator,
        ipv6_address_hints: [],
        ipv4_address_hints: [],
        ipv4_address_available: @ipv4_address_available,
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

    # Skip a retry only if this plan already selected the synthesized IPv6 address.
    def discard_attempted_nat64_retries!
      @nat64_retries.delete_if do |plan, address|
        synthesized_address = Resolv::IPv6.create(@address_translator.synthesize(address).to_s)
        plan.selected_exact_endpoint?(synthesized_address)
      end
    end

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

    def precedences(last_family)
      if last_family == Socket::AF_INET6 then PRIORITY_ON_V4
      elsif last_family == Socket::AF_INET then PRIORITY_ON_V6
      elsif @ipv6_address_available then PRIORITY_ON_V6
      else PRIORITY_ON_V4
      end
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
    def self.synthesize(ipv4_int, nat64_prefix_str)
      prefix_addr, prefix_len_str = nat64_prefix_str.split("/")
      prefix_len = prefix_len_str.to_i
      prefix_int = IPAddr.new(prefix_addr).to_i

      ipv6_int = case prefix_len
      when 96 then prefix_int | ipv4_int
      when 64 then prefix_int | (ipv4_int << 24)
      when 56 then prefix_int | (((ipv4_int >> 24) & 0xff) << 64) | ((ipv4_int & 0xffffff) << 32)
      when 48 then prefix_int | (((ipv4_int >> 16) & 0xffff) << 64) | ((ipv4_int & 0xffff) << 40)
      when 40 then prefix_int | (((ipv4_int >> 8) & 0xffffff) << 64) | ((ipv4_int & 0xff) << 48)
      when 32 then prefix_int | (ipv4_int << 64)
      end

      new(ipv6_int)
    end

    def initialize(int)
      @int = int
    end

    def to_ipaddr
      IPAddr.new(@int, Socket::AF_INET6)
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
