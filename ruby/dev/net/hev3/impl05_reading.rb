# 実装判断:
#   - IPv6/IPv4接続性確認をUDPSocket#connectではなくSocket.getifaddrsで行うようにした
#     - Google Public DNSへの経路がなくても実際の宛先への経路が存在する場合があった
#     - Google Public DNSへの問い合わせに依存しているのは違和感があった
#     - 経路の確認は実際の接続時にTCPSocket#connect_nonblockで行う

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

    # PREF64の検出・検出の進捗管理・検出結果の保持
    @nat64_discovery = NAT64PrefixDiscovery.new(@resolver)
    # => NAT64PrefixDiscovery#initialize

    # 非同期で実行したネットワーク問い合わせの結果を各実行スレッドからメインスレッドへ受け渡す
    @network_query_result_channel = NetworkQueryResultChannel.new
    # => NetworkQueryResultChannel#initialize

    @network_query_threads = []

    # 名前解決の結果をもとに、接続候補を構築・管理し、次に接続を試みる宛先を決定する
    @connection_planner = ConnectionPlanner.new(record_types, self, origin_port: @port)
    # => HTTPClient#record_types
    # => ConnectionPlanner#initialize

    @tcp_connecting_sockets = {}  # { TCPSocket => [SSLContext, Addrinfo] }
    @tls_handshaking_sockets = {} # { SSLSocket => :read / :write }

    @tcp_connected_socket = nil
    @tls_connected_socket = nil

    @first_connection_attempted = false # 最初の接続試行開始後、Resolution Delayが再設定されることを防ぐ
    @resolution_delay_expires_at = nil
    @connection_attempt_delay_expires_at = nil
  end

  def run
    now = current_clock_time # Process.clock_gettime(Process::CLOCK_MONOTONIC)

    # PREF64の検出を開始
    resolve_nat64_prefix_asynchronously! if ipv6_address_available?
    # => HTTPClient#ipv6_address_available?
    # => HTTPClient#resolve_nat64_prefix_asynchronously!

    # A/AAAA/HTTPS DNS問い合わせを開始
    @connection_planner.query_record_types.each do |type| # => ConnectionPlanner#query_record_types
      resolve_hostname_asynchronously!(type)
      # => HTTPClient#resolve_hostname_asynchronously!
    end

    count = 0 if DEBUG
    last_error = nil

    loop do
      count += 1 if DEBUG

      puts "[DEBUG] #{count}: ** Check for readying to connect **" if DEBUG
      puts "[DEBUG] #{count}: @connection_planner #{@connection_planner.instance_variable_get(:@connection_plans)}" if DEBUG
      puts "[DEBUG] #{count}: resolution_delay_expires_at #{@resolution_delay_expires_at}" if DEBUG

      if !@resolution_delay_expires_at &&
          !@connection_attempt_delay_expires_at &&
          (target = @connection_planner.next_connection_target) # => ConnectionPlanner#next_connection_target

        @first_connection_attempted = true
        plan, address = target
        addrinfo = Addrinfo.tcp(address.to_s, plan.port)
        socket = Socket.new(addrinfo.afamily, Socket::SOCK_STREAM)

        begin
          socket.connect_nonblock(addrinfo)

          if @use_ssl
            if (error = nonblocking_connect_with_tls(socket, plan.ctx))
              # => HTTPClient#nonblocking_connect_with_tls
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

      puts "[DEBUG] #{count}: resolution_delay_expires_at #{@resolution_delay_expires_at || 'nil'}" if DEBUG
      puts "[DEBUG] #{count}: connection_attempt_delay_expires_at #{@connection_attempt_delay_expires_at || 'nil'}" if DEBUG

      ends_at =
        if @connection_planner.connection_target_available? # => ConnectionPlanner#connection_target_available?
          @resolution_delay_expires_at || @connection_attempt_delay_expires_at
        else
          Float::INFINITY
        end

      puts "[DEBUG] #{count}: ends_at #{ends_at || 'nil'}" if DEBUG

      # 待機するべきIOイベントがない
      if @tcp_connecting_sockets.empty? && @tls_handshaking_sockets.empty? && !wait_for_query_results?
        # => HTTPClient#wait_for_query_results?
        # No delay remains: try the next connection target without waiting for IO.
        next if ends_at.nil?
        # 未試行の接続候補が存在する
        # or Resolution Delayが設定されていない
        # or Connection Attempt Delayが設定されていない

        if ends_at == Float::INFINITY
          raise last_error || SocketError.new("no addresses resolved for #{HOST}")
        end
      end

      puts "[DEBUG] #{count}: ** Start to wait **" if DEBUG
      puts "[DEBUG] #{count}: IO.select(#{@network_query_result_channel.notifier}, #{@tcp_connecting_sockets}, nil, 0)" if DEBUG
      puts "[DEBUG] #{count}: connection_attempt_delay_expires_at #{@connection_attempt_delay_expires_at || 'nil'}" if DEBUG

      # waiting_rfds = [名前解決通知用パイプの読み取り側, TLSハンドシェイク中の読み取り待ちソケット]
      waiting_rfds =
        (@network_query_result_channel.notifier || []) +
        @tls_handshaking_sockets.select { |_, direction| direction == :read }.keys

      # waiting_wfds = [TCP接続試行中のソケット, TLSハンドシェイク中の書き込み待ちソケット]
      waiting_wfds =
        @tcp_connecting_sockets.keys +
        @tls_handshaking_sockets.select { |_, direction| direction == :write }.keys

      readable_fds, writable_fds, _ = IO.select(
        waiting_rfds, waiting_wfds, nil, second_to_timeout(current_clock_time, ends_at),
      )

      now = current_clock_time
      @resolution_delay_expires_at = nil if expired?(now, @resolution_delay_expires_at)
      @connection_attempt_delay_expires_at = nil if expired?(now, @connection_attempt_delay_expires_at)

      puts "[DEBUG] #{count}: ** Check for writable_fds **" if DEBUG
      puts "[DEBUG] #{count}: writable_fds #{writable_fds || 'nil'}" if DEBUG
      puts "[DEBUG] #{count}: tcp_connecting_sockets #{@tcp_connecting_sockets}" if DEBUG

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
                # => HTTPClient#nonblocking_connect_with_tls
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

        if (error = advance_tls_handshake(ssl_socket)) # => HTTPClient#advance_tls_handshake
          last_error = error
          @connection_attempt_delay_expires_at = nil
        end
      end

      if last_error &&
          !@tcp_connected_socket &&
          !@tls_connected_socket &&
          @tls_handshaking_sockets.empty? &&
          @tcp_connecting_sockets.empty? &&
          !@connection_planner.connection_target_available? && # => ConnectionPlanner#connection_target_available?
          !@network_query_result_channel.pending? # => NetworkQueryResultChannel#pending?

        raise last_error
      end

      puts "[DEBUG] #{count}: ** Check for hostname resolution finish **" if DEBUG
      puts "[DEBUG] #{count}: hostname_resolved #{hostname_resolved}" if DEBUG
      if hostname_resolved.any?
        while (result = @network_query_result_channel.get) # => NetworkQueryResultChannel#get
          # result = HTTPClient::NetworkQueryResultChannel::ResolutionResult(:type, :hostname, :records, :error)

          raise result.error if result.unexpected_error?

          if result.type == NAT64_PREFIX_RESULT # PREF64を得られた場合
            prefix = result.success? ? result.records.first : nil
            # result.records.first = [detect_nat64_prefix!]

            if prefix
              # PREF64を取得できた
              @connection_planner.apply_nat64_prefix!(prefix) # => ConnectionPlanner#apply_nat64_prefix!
            else
              # PREF64を特定できなかった
              @connection_planner.discard_nat64_retries # => ConnectionPlanner#discard_nat64_retries
              # ConnectionPlannerの@nat64_retriesをクリアする
            end

            @nat64_discovery.complete!(prefix) # => NAT64PrefixDiscovery#complete!
            # PREF64を保存して進捗を:completedにする
          else # 名前解決の回答を得られた場合
            @connection_planner.add(result) # ConnectionPlanner#add
            last_error = result.error unless result.success?
          end
        end

        @network_query_result_channel.close_if_done # => NetworkQueryResultChannel#close_if_done

        if @connection_planner.connection_target_available? # => ConnectionPlanner#connection_target_available?
          if @connection_planner.resolved?(HTTPS_TYPE) &&
             @connection_planner.resolved?(@connection_planner.preferred_type)
            puts "[DEBUG] #{count}: Ready to start connecting" if DEBUG
            @resolution_delay_expires_at = nil
          elsif @resolution_delay_expires_at.nil? && !@first_connection_attempted
            puts "[DEBUG] #{count}: Resolution Delay is ready" if DEBUG
            @resolution_delay_expires_at = now + RESOLUTION_DELAY
          end
        end
      end

      puts "------------------------" if DEBUG

      break if @tcp_connected_socket || @tls_connected_socket
    end

    cancel_pending_operations # => HTTPClient#cancel_pending_operations

    socket = @tls_connected_socket || @tcp_connected_socket
    request(socket)
  ensure
    cancel_pending_operations # => HTTPClient#cancel_pending_operations
    close_socket(@tls_connected_socket)
    close_socket(@tcp_connected_socket)
  end

  # HTTPClient#resolve_hostname_asynchronously!
  def resolve_hostname_asynchronously!(type, hostname = HOST)
    query_asynchronously!(type, hostname) do # => HTTPClient#query_asynchronously!
      if hostname == HOST && [AAAA_TYPE, A_TYPE].include?(type)
        initial_getresources(type) # => HTTPClient#initial_getresources getaddrinfoを利用して名前解決
      else
        @resolver.getresources(hostname, type)
      end
    end
  end

  private

  # HTTPClient#wait_for_query_results?
  def wait_for_query_results?
    # PREF64の検出待ち
    if @nat64_discovery.pending? && @network_query_result_channel.waiting_for_last_result?
      # => NAT64PrefixDiscovery#pending?
      # => NetworkQueryResultChannel#waiting_for_last_result?

      return @connection_planner.needs_nat64_prefix?
      # => ConnectionPlanner#needs_nat64_prefix? PREF64の検出結果が必要?
    end

    @network_query_result_channel.pending?
    # => NetworkQueryResultChannel#pending? 未回収の問い合わせ結果がある?
  end

  # HTTPClient#resolve_nat64_prefix_asynchronously!
  def resolve_nat64_prefix_asynchronously!
    @nat64_discovery.start! # => NAT64PrefixDiscovery#start! @nat64_discoveryのステータスを:pendingにする

    query_asynchronously!(NAT64_PREFIX_RESULT, NAT64PrefixDiscovery::WELL_KNOWN_HOSTNAME) do
      # => HTTPClient#query_asynchronously!
      [detect_nat64_prefix!] # => HTTPClient#detect_nat64_prefix!
    end
  end

  # HTTPClient#query_asynchronously!
  #   - type = レコードタイプ or :nat64_prefix_detected
  #   - hostname = 問い合わせるホスト名
  def query_asynchronously!(type, hostname)
    @network_query_result_channel.expect_result # => NetworkQueryResultChannel#expect_result
    # @network_query_result_channelの@pending_countをインクリメント

    thread = Thread.new do
      records = yield
      # e.g.
      #   - HTTPClient#resolve_nat64_prefix_asynchronously!
      #     => [HTTPClient#detect_nat64_prefix!]
      #   - HTTPClient#resolve_hostname_asynchronously!
      #     => HTTPClient#initial_getresources (A/AAAA) か Resolv::DNS#getresources (HTTPS)

      @network_query_result_channel.add(type, hostname, records:) # => NetworkQueryResultChannel#add
    rescue => e
      @network_query_result_channel.add(type, hostname, error: e) # => NetworkQueryResultChannel#add
    end

    Thread.pass
    @network_query_threads.push(thread)
  end

  def request(socket)
    protocol = @use_ssl ? socket.alpn_protocol : nil

    case protocol
    when "h2"
      request_http2(socket)
    when nil, "http/1.1"
      request_http1(socket)
    else
      raise IOError, "unsupported negotiated ALPN: #{protocol}"
    end
  end

  def request_http1(socket)
    request_message = "GET / HTTP/1.1\r\nHost: #{HOST}:#{@port}\r\nConnection: close\r\n\r\n"
    socket.write request_message

    response_message = socket.read
    header_section, body = response_message.split("\r\n\r\n", 2)
    status_line = header_section.split("\r\n", 2).first

    puts status_line
    puts body
  end

  def request_http2(socket)
    connection = HTTP2::Client.new
    connection.on(:frame) { |bytes| socket.write(bytes) }

    stream = connection.new_stream
    status = nil
    body = "".b
    completed = false
    stream_error = nil
    goaway_error = nil

    stream.on(:headers) do |headers|
      response_status = headers.to_h[":status"]
      status = response_status if response_status && !response_status.start_with?("1")
    end

    stream.on(:data) { |chunk| body << chunk }

    stream.on(:close) do |error|
      stream_error = error
      completed = true
    end

    connection.on(:goaway) do |last_stream, error, _payload|
      next if completed

      if error != :no_error || stream.id > last_stream
        goaway_error ||= IOError.new("HTTP/2 GOAWAY: #{error}, last_stream=#{last_stream}, stream=#{stream.id}")
      end
    end

    stream.headers({
      ":method"    => "GET",
      ":scheme"    => "https",
      ":authority" => "#{HOST}:#{@port}",
      ":path"      => "/",
    }, end_stream: true)

    until completed || goaway_error
      connection << socket.readpartial(16_384)
    end

    raise goaway_error if goaway_error
    raise IOError, "HTTP/2 stream failed: #{stream_error}" if stream_error
    raise IOError, "HTTP/2 response missing final status" unless status

    puts "HTTP/2 #{status}"
    puts body
  end

  def close_socket(socket)
    socket.close if socket && !socket.closed?
  rescue IOError, SystemCallError, OpenSSL::SSL::SSLError
    # Continue cleanup without replacing the original connection/request error.
    nil
  end

  # HTTPClient#cancel_pending_operations
  def cancel_pending_operations
    @connection_planner.discard_nat64_retries # => ConnectionPlanner#discard_nat64_retries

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

  # HTTPClient#initial_getresources
  def initial_getresources(type)
    family = type == AAAA_TYPE ? Socket::AF_INET6 : Socket::AF_INET

    Addrinfo.getaddrinfo(HOST, @port, family, :STREAM).filter_map {
      type.new(it.ip_address) if !it.ipv6_linklocal?
    }.uniq
  end

  # HTTPClient#record_types
  def record_types
    if ipv6_address_available? && ipv4_address_available?
      [HTTPS_TYPE, AAAA_TYPE, A_TYPE]
    elsif ipv6_address_available?
      [HTTPS_TYPE, AAAA_TYPE]
    elsif ipv4_address_available?
      [HTTPS_TYPE, A_TYPE]
    else
      raise "no available IP addresses"
    end
    # => HTTPClient#ipv6_address_available?
    # => HTTPClient#ipv4_address_available?
  end

  # HTTPClient#ipv4_address_available?
  def ipv4_address_available?
    if @ipv4_address_available.nil?
      available_address_families.include?(Socket::AF_INET) # => HTTPClient#available_address_families
    else
      # 渡された設定値がある場合はそのまま利用
      @ipv4_address_available
    end
  end

  # HTTPClient#ipv6_address_available?
  def ipv6_address_available?
    if @ipv6_address_available.nil?
      available_address_families.include?(Socket::AF_INET6) # => HTTPClient#available_address_families
    else
      # 渡された設定値がある場合はそのまま利用
      @ipv6_address_available
    end
  end

  # HTTPClient#available_address_families
  def available_address_families
    # ネットワークインターフェースのアドレス情報を取得
    @available_address_families ||= Socket.getifaddrs.filter_map { |ifaddr|
      next if (ifaddr.flags & Socket::IFF_UP).zero? # 無効なインターフェースを除外
      next if (ifaddr.flags & Socket::IFF_LOOPBACK).positive? # ループバックインターフェースを除外

      addr = ifaddr.addr
      next unless addr&.ip? # IPアドレスが設定されていないインターフェースを除外

      ip = IPAddr.new(addr.ip_address.partition("%").first)
      next if ip.to_i.zero? || ip.loopback? || ip.link_local? # 未指定・ループバック・リンクローカルアドレスを除外

      addr.afamily # アドレスファミリを取得
    }.uniq
  end

  # HTTPClient#detect_nat64_prefix!
  def detect_nat64_prefix!
    @nat64_discovery.discover! # => NAT64PrefixDiscovery#discover!
  rescue Resolv::ResolvError, Resolv::ResolvTimeout
    nil
  end

  # HTTPClient#nonblocking_connect_with_tls
  def nonblocking_connect_with_tls(tcp_socket, ctx)
    ssl_socket = OpenSSL::SSL::SSLSocket.new(tcp_socket, ctx)
    ssl_socket.sync_close = true
    # RFC 9460 Section 9.4: SNI identifies the origin, not the TargetName.
    ssl_socket.hostname = HOST

    advance_tls_handshake(ssl_socket) # => HTTPClient#advance_tls_handshake
  rescue OpenSSL::SSL::SSLError, SystemCallError => e
    close_socket(ssl_socket)
    close_socket(tcp_socket)
    e
  end

  # HTTPClient#advance_tls_handshake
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

    # NetworkQueryResultChannel#initialize
    def initialize
      @pending_count = 0
      @rpipe, @wpipe = IO.pipe
      @results = []
      @mutex = Mutex.new
      @notifier = [@rpipe]
    end

    # NetworkQueryResultChannel#expect_result
    def expect_result
      @pending_count += 1
    end

    # NetworkQueryResultChannel#pending?
    def pending?
      @pending_count.positive?
    end

    # NetworkQueryResultChannel#waiting_for_last_result?
    def waiting_for_last_result?
      @pending_count == 1 && @mutex.synchronize { @results.empty? }
    end

    # NetworkQueryResultChannel#add
    def add(type, hostname, records: [], error: nil)
      @mutex.synchronize do
        result = ResolutionResult.new(type:, hostname:, records:, error:)
        @results.push(result)
        @wpipe.putc(HOSTNAME_RESOLUTION_QUEUE_UPDATED) unless @wpipe.closed?
      rescue Errno::EPIPE
        # rpipe is closed
      end
    end

    # NetworkQueryResultChannel#get
    def get
      return nil if @results.empty?

      res = nil

      @mutex.synchronize do
        @rpipe.getbyte
        res = @results.shift
      end

      @pending_count -= 1
      res
    end

    # NetworkQueryResultChannel#close_if_done
    def close_if_done
      return if @notifier.nil?
      close_all if @pending_count.zero?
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

    # NAT64PrefixDiscovery#initialize
    def initialize(resolver)
      @resolver = resolver
      @prefix = nil
      @status = :not_started # PREF64の検出状況を管理する
    end

    # NAT64PrefixDiscovery#start!
    def start!
      @status = :pending
    end

    # NAT64PrefixDiscovery#pending?
    def pending?
      @status == :pending
    end

    # NAT64PrefixDiscovery#discover!
    def discover!
      records = @resolver.getresources(WELL_KNOWN_HOSTNAME, AAAA_TYPE) # ipv4only.arpaのAAAAレコードを問い合わせる
      extract_prefix!(records) # => NAT64PrefixDiscovery#extract_prefix! PREF64を抽出
    end

    # NAT64PrefixDiscovery#complete!
    def complete!(prefix)
      @prefix = prefix
      @status = :completed
    end

    def completed?
      @status == :completed
    end

    private

    # NAT64PrefixDiscovery#extract_prefix!
    def extract_prefix!(records)
      # IPv6アドレスを整数で取得
      addresses = records.map { |rr| AddrInt.new(IPAddr.new_ntoh(rr.address.address).to_i) }
      prefixed_v4s = {}

      addresses.each do |addr_int|
        NAT64_PREFIX_LENGTHS.each do |prefix_len|
          next if prefix_len < 96 && !addr_int.u_octet_zero?

          v4 = addr_int.embedded_ipv4(prefix_len) # 埋め込まれたIPv4アドレスを取得
          next unless WELL_KNOWN_IPV4_ADDRESSES.include?(v4) # 既知のIPv4アドレスと一致しない場合

          # prefixed_v4s = { プレフィックス => [既知のIPv4アドレス] }
          label = addr_int.label(prefix_len)
          existing_v4s = prefixed_v4s[label] || []
          prefixed_v4s[label] = existing_v4s | [v4]

          # 同じプレフィックスに対してWELL_KNOWN_IPV4_ADDRESSESが揃ったらプレフィックスを返す
          return label if WELL_KNOWN_IPV4_ADDRESSES.all? { |known| prefixed_v4s[label].include?(known) }
        end
      end

      nil
    end
  end

  class NameResolutionStatus
    # NameResolutionStatus#initialize
    def initialize
      @resolved_types = Set.new
    end

    # NameResolutionStatus#mark_resolved
    def mark_resolved(type)
      @resolved_types << type
    end

    def resolved?(type)
      @resolved_types.include?(type)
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
      @synthesized_addresses = {} # Resolv::IPv4 => IPAddr (IPv6)
      @desynthesized_addresses = {} # Resolv::IPv6 => Resolv::IPv4 または元のResolv::IPv6
    end

    def nat64_prefix=(prefix)
      return if prefix == @nat64_prefix

      @nat64_prefix = prefix
      @synthesized_addresses.clear
      @desynthesized_addresses.clear
    end

    # AddressTranslator#synthesize
    def synthesize(address)
      @synthesized_addresses[address] ||= begin
        ipv4_int = IPAddr.new_ntoh(address.address).to_i
        AddrInt.synthesize(ipv4_int, @nat64_prefix).to_ipaddr
      end
    end

    # AddressTranslator#desynthesize
    def desynthesize(address)
      return address unless @nat64_prefix
      return address if address.is_a?(Resolv::IPv4)

      # PREF64に一致しないIPv6アドレスも判定結果を再利用する
      @desynthesized_addresses[address] ||= desynthesize_ipv6(address) # => AddressTranslator#desynthesize_ipv6
    end

    # AddressTranslator#same_endpoint?
    def same_endpoint?(a, b)
      a == b || desynthesize(a) == desynthesize(b) # => AddressTranslator#desynthesize
    end

    def synthesis_excluded?(address)
      ipv4_address = IPAddr.new(address.to_s)
      NAT64_SYNTHESIS_EXCLUDED_IPV4_RANGES.any? { it.include?(ipv4_address) }
    end

    private

    # AddressTranslator#desynthesize_ipv6
    #   - address = #<Resolv::IPv6>
    def desynthesize_ipv6(address)
      ipv6_address = IPAddr.new_ntoh(address.address) # Resolv::IPv6をIPAddrに変換
      prefix = IPAddr.new(@nat64_prefix) # NAT64 prefixをIPAddrに変換
      prefix_len = prefix.prefix # プレフィックス長を取得

      # NAT64 prefixがIPv6アドレスである && 対応しているプレフィックス長である
      return address unless prefix.ipv6? && NAT64_PREFIX_LENGTHS.include?(prefix_len)

      # IPv6アドレスがNAT64 prefixに含まれる
      return address unless prefix.include?(ipv6_address)

      addr_int = AddrInt.new(ipv6_address.to_i) # IPv6アドレスをAddrIntに変換
      # uオクテットが0である
      return address unless addr_int.u_octet_zero?

      # 合成IPv6アドレスからIPv4アドレスを取得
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

      # ConnectionPlan#ipv6_address_hints
      def ipv6_address_hints
        @ipv6_address_hints
      end

      # ConnectionPlan#ipv4_address_hints
      def ipv4_address_hints
        if @ipv4_address_available || @address_translator.nat64_prefix
          @ipv4_address_hints
        else
          []
        end
      end

      # ConnectionPlan#discard_address_hints
      def discard_address_hints(resolved_types:)
        if resolved_types.include?(AAAA_TYPE)
          @ipv6_address_hints.clear
        end

        if resolved_types.include?(A_TYPE)
          @ipv4_address_hints.clear
        end
      end

      # ConnectionPlan#next_endpoint
      def next_endpoint(family, resolved)
        address = unselected_endpoint(family, resolved) # => ConnectionPlan#unselected_endpoint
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

      # ConnectionPlan#endpoint_available?
      def endpoint_available?(family, resolved)
        !!unselected_endpoint(family, resolved) # => ConnectionPlan#unselected_endpoint
      end

      # ConnectionPlan#selected_endpoint?
      def selected_endpoint?(address)
        @selected_endpoints.any? { @address_translator.same_endpoint?(it, address) }
        # => AddressTranslator#same_endpoint?
      end

      # ConnectionPlan#selected_exact_endpoint?
      # NAT64再試行の重複確認では、合成先のIPv6アドレス自体を選択したか調べる
      def selected_exact_endpoint?(address)
        @selected_endpoints.include?(address)
      end

      private

      # ConnectionPlan#unselected_endpoint
      # 指定されたファミリの未選択アドレスを1つ返す
      #   - resolved はレコード種別ごとに名前解決で取得したアドレスを配列で保持する
      #     { AAAA_TYPE => [#<Resolv::IPv6>, ...], A_TYPE => [#<Resolv::IPv4>, ...] }
      def unselected_endpoint(family, resolved)
        version = family == Socket::AF_INET6 ? Resolv::IPv6 : Resolv::IPv4

        [AAAA_TYPE, A_TYPE].each do |record_type|
          # そのレコード種別の名前解決結果がまだ存在しなければHTTPSレコードのアドレスヒントを使用する
          hints = (record_type == AAAA_TYPE) ? ipv6_address_hints : ipv4_address_hints
          # => ConnectionPlan#ipv6_address_hints
          # => ConnectionPlan#ipv4_address_hints

          # addresses = resolvedから取得したアドレスの配列 || アドレスヒントの配列
          addresses = resolved.fetch(record_type, hints)

          addresses.each do |original_address|
            # DNS64で合成されたIPv6アドレスは逆合成してからファミリと選択履歴を確認する
            address = @address_translator.desynthesize(original_address) # => AddressTranslator#desynthesize

            next unless address.is_a?(version)
            next if selected_endpoint?(address) # => ConnectionPlan#selected_endpoint?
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
    MAX_ALIAS_REDIRECTS = 8 # RFC 9460

    attr_reader :query_record_types

    # ConnectionPlanner#initialize
    def initialize(query_record_types, client, origin_port:)
      # HTTPClientから受け取る情報
      @client = client # HTTPClientインスタンス
      @origin_port = origin_port

      # 名前解決の管理
      # PREF64取得後にA_TYPEが追加されるため、初期の問い合わせ種別からIPv4の送信元候補の有無を記録する
      @ipv4_address_available = query_record_types.include?(A_TYPE)
      @query_record_types = query_record_types # 名前解決の問い合わせ対象となるDNSレコード種別
      @queried_hostnames = [HOST]
      @resolved_addresses = {}
      @name_resolution_status = NameResolutionStatus.new # レコード種別ごとの名前解決進捗管理
      # => NameResolutionStatus#initialize

      # 接続候補の管理
      @connection_plans = {}
      # { [#{ホスト名}, #{優先度}, #{Resolv::DNS::Resource::IN::HTTPS}] => #<ConnectionPlan> }
      @plan_order = {}
      # { [#{ホスト名}, #{優先度}, #{Resolv::DNS::Resource::IN::HTTPS}] => 乱数 (ソート時に使う) }

      # NAT64の管理
      @address_translator = AddressTranslator.new # 全ConnectionPlanでPREF64と変換結果を共有する
      @nat64_retries = [] # IPv4の接続試行時にENETUNREACHが発生した場合にNAT64経由で再試行する接続先
      # [[#<ConnectionPlan>, #<Resolv::IPv4>], ...]

      # AliasModeの管理
      @alias_redirect_count = 0
      @alias_fallback_hostname = nil
    end

    # ConnectionPlanner#apply_nat64_prefix
    def apply_nat64_prefix!(prefix)
      return if prefix.nil? || prefix == @address_translator.nat64_prefix

      # AddressTranslator にPREF64を設定
      @address_translator.nat64_prefix = prefix

      # NAT64経由で再試行する予定の接続先のうち、合成後のIPv6アドレスを既に試行しているエンドポイントを除外する
      discard_attempted_nat64_retries! # => ConnectionPlanner#discard_attempted_nat64_retries

      # PREF64の取得によって新たにIPv4アドレスヒントが利用可能になった場合、それを名前解決の進捗に反映させる
      if @connection_plans.each_value.any? { |plan| plan.ipv4_address_hints.any? }
        @name_resolution_status.mark_resolved(A_TYPE) # => NameResolutionStatus#mark_resolved
      end

      resolve_ipv4_addresses! unless @query_record_types.include?(A_TYPE)
      # => ConnectionPlanner#resolve_ipv4_addresses!
    end

    # ConnectionPlanner#add
    def add(result)
      if result.type == HTTPS_TYPE
        add_https_result(result) # => ConnectionPlanner#add_https_result
      else
        add_address_result(result) # => ConnectionPlanner#add_address_result
      end
    end

    # ConnectionPlanner#needs_nat64_prefix?
    def needs_nat64_prefix?
      !@query_record_types.include?(A_TYPE) || @nat64_retries.any?
    end

    def queue_nat64_retry(target)
      _plan, address = target
      return if @address_translator.synthesis_excluded?(address)

      @nat64_retries << target
    end

    # ConnectionPlanner#discard_nat64_retries
    def discard_nat64_retries
      @nat64_retries.clear
    end

    # ConnectionPlanner#next_connection_target
    # 接続候補があれば [plan, address]、なければ nil を返す
    def next_connection_target
      # 先にIPv4経路を試して失敗 -> NAT64 prefixを取得して再試行できるようになったもの
      # リストと無関係に接続試行することになるけど、
      # NAT64 prefixを非同期で取得する仕様自体が実装判断なので実装上の事情に合わせている
      # (NAT64 prefixを取得済みの場合は即時合成した方がいいかもしれないが検討中...)
      if @address_translator.nat64_prefix && @nat64_retries.any?
        plan, address = @nat64_retries.shift
        return [plan, @address_translator.synthesize(address)]
      end

      ordered_plans.each do |(hostname, _priority, _https_rr), plan| # => ConnectionPlanner#ordered_plans
        resolved = fetch_resolved_addresses(hostname) # => ConnectionPlanner#fetch_resolved_addresses

        precedences(plan.last_family).each do |family| # => ConnectionPlanner#precedences
          # まだ接続を試行していないエンドポイントを選択
          address = plan.next_endpoint(family, resolved) # => ConnectionPlan#next_endpoint

          next unless address

          return [plan, address]
        end
      end

      nil
    end

    def resolved?(type)
      @name_resolution_status.resolved?(type)
    end

    def preferred_type
      ipv6_addresses_usable? ? AAAA_TYPE : A_TYPE
    end

    # ConnectionPlanner#connection_target_available?
    def connection_target_available?
      # 検出済みのPREF64があり、かつPREF64を使って再試行するべき接続候補が存在する?
      return true if @address_translator.nat64_prefix && @nat64_retries.any?

      # 未選択の接続候補をもつConnectionPlanがある?
      @connection_plans.any? { |(hostname, _priority, _https_rr), plan|
        # ホスト名に対応する名前解決結果を取得
        resolved = fetch_resolved_addresses(hostname) # => ConnectionPlanner#fetch_resolved_addresses
        # resolved はレコード種別ごとに名前解決で取得したアドレスの配列
        # { AAAA_TYPE => [#<Resolv::IPv6>, ...], A_TYPE => [#<Resolv::IPv4>, ...] }

        # IPv6とIPv4それぞれに未選択の接続候補が存在するか確認する
        [Socket::AF_INET6, Socket::AF_INET].any? { |family|
          plan.endpoint_available?(family, resolved) # => ConnectionPlan#endpoint_available?
        }
      }
    end

    private

    # ConnectionPlanner#discard_attempted_nat64_retries!
    # Skip a retry only if this plan already selected the synthesized IPv6 address.
    # NAT64経由で再試行する予定の接続先のうち、合成後のIPv6アドレスを既に試行しているエンドポイントを除外する
    def discard_attempted_nat64_retries!
      # @nat64_retries = IPv4でTCP接続試行を行い、即座にENETUNREACHが発生した接続先
      # [[#<ConnectionPlan>, #<Resolv::IPv4>], ...]
      @nat64_retries.delete_if do |plan, address|
        synthesized_address = Resolv::IPv6.create(@address_translator.synthesize(address).to_s)
        # => AddressTranslator#synthesize

        # 合成先のIPv6アドレスを選択済みなら再試行候補から削除する
        plan.selected_exact_endpoint?(synthesized_address)
        # => ConnectionPlan#selected_exact_endpoint?
      end
    end

    # ConnectionPlanner#resolve_ipv4_addresses!
    def resolve_ipv4_addresses!
      @query_record_types << A_TYPE

      @queried_hostnames.each do |hostname|
        @client.resolve_hostname_asynchronously!(A_TYPE, hostname)
        # => HTTPClient#resolve_hostname_asynchronously!
      end
    end

    # ConnectionPlanner#add_https_result
    def add_https_result(result)
      if result.records.empty? # HTTPS RRの問い合わせ結果が空だった場合
        handle_empty_https_rr!(result) # => ConnectionPlanner#handle_empty_https_rr!
        return
      end

      # RFC 9460 Section 2.4.1: if the RRset contains any AliasMode record,
      # all ServiceMode records in the same set MUST be ignored.
      # Section 2.4.2: if multiple AliasMode records are present, pick one at random.
      if (alias_record = result.records.select(&:alias_mode?).sample)
        resolve_alias!(alias_record) # => ConnectionPlanner#resolve_alias!
        return
      end

      # mandatoryやALPNの条件を満たさないレコードを除外してConnectionPlanを作成
      available_plans = result.records.filter_map { |rr| build_service_plan(rr) }
      # => ConnectionPlanner#build_service_plan

      # 作成したConnectionPlanを優先度でソート
      sorted_plans = available_plans.sort_by { |plan| plan.rr.priority }

      sorted_plans.each do |plan|
        target_name = plan.rr.target.to_s
        # TargetNameが`.`の場合は問い合わせ対象のホスト名を使用する
        hostname = target_name.empty? ? result.hostname : target_name

        # @connection_plansにConnectionPlanを登録
        add_service_plan(hostname, plan) # => ConnectionPlanner#add_service_plan
      end

      # AliasModeを辿った先でServiceModeのHTTPS RRを取得した場合も
      # AliasModeのリダイレクト先に対するフォールバック用の接続候補を用意する
      if result.success? && @alias_redirect_count.positive?
        @alias_fallback_hostname = result.hostname
        add_fallback_plan(result.hostname) # => ConnectionPlanner#add_fallback_plan

        # フォールバック先のアドレスをまだ問い合わせていなければ開始する
        resolve_target_addresses!(result.hostname) unless queried_hostname?(result.hostname)
        # => ConnectionPlanner#queried_hostname?
        # => ConnectionPlanner#resolve_target_addresses!
      end

      @name_resolution_status.mark_resolved(result.type) # => NameResolutionStatus#mark_resolved
    end

    # ConnectionPlanner#add_address_result
    def add_address_result(result)
      if result.success?
        addresses = result.records.map(&:address) # アドレスを取得

        # @connection_plans = { [ホスト名, 優先度, #<Resolv::DNS::Resource::IN::HTTPS>] => #<ConnectionPlan>, ... }
        @connection_plans.each do |(hostname, _priority, _https_rr), plan|
          next if hostname != result.hostname

          # アドレスヒントは不要になるので破棄
          plan.discard_address_hints(resolved_types: [result.type]) # => ConnectionPlan#discard_address_hints
        end

        # 名前解決結果を保存
        store_resolved_addresses(result.hostname, result.type, addresses)
        # => ConnectionPlanner#store_resolved_addresses

        # HTTPS RRの設定を使用しないConnectionPlanを作成する
        if result.hostname == HOST || @connection_plans.keys.none? { |(hostname, _)| hostname == result.hostname }
          # ホスト名がオリジン (フォールバック用の接続候補)
          # もしくは名前解決したホスト名に対応するConnectionPlanが1つも存在しない

          add_fallback_plan(result.hostname) # => ConnectionPlanner#add_fallback_plan
        end
      end

      @name_resolution_status.mark_resolved(result.type) # => NameResolutionStatus#mark_resolved
    end

    # ConnectionPlanner#fetch_resolved_addresses
    def fetch_resolved_addresses(hostname)
      @resolved_addresses.fetch(hostname, {})
    end

    # ConnectionPlanner#store_resolved_addresses
    def store_resolved_addresses(hostname, type, addresses)
      @resolved_addresses[hostname] ||= {}
      @resolved_addresses[hostname][type] = addresses.uniq
    end

    # ConnectionPlanner#handle_empty_https_rr!
    def handle_empty_https_rr!(result)
      # 問い合わせが成功、かつAliasModeによるリダイレクトを1回以上行っている
      if result.success? && @alias_redirect_count.positive?
        # フォールバック先のホスト名を記録
        @alias_fallback_hostname = result.hostname

        # まだフォールバック先のホストの名前解決を開始していない場合は開始
        resolve_target_addresses!(result.hostname) unless queried_hostname?(result.hostname)
        # => ConnectionPlanner#queried_hostname?
        # => ConnectionPlanner#resolve_target_addresses!
      end

      @name_resolution_status.mark_resolved(HTTPS_TYPE) # => NameResolutionStatus#mark_resolved
    end

    # ConnectionPlanner#resolve_alias!
    def resolve_alias!(alias_record)
      @alias_redirect_count += 1

      if @alias_redirect_count <= MAX_ALIAS_REDIRECTS
        @client.resolve_hostname_asynchronously!(HTTPS_TYPE, alias_record.target.to_s)
        # => HTTPClient#resolve_hostname_asynchronously!
      else
        @name_resolution_status.mark_resolved(HTTPS_TYPE) # HTTPSは解決済みとしてA/AAAAへフォールバック
        # => NameResolutionStatus#mark_resolved
      end
    end

    # ConnectionPlanner#add_service_plan
    def add_service_plan(hostname, plan)
      if hostname != HOST && hostname != @alias_fallback_hostname
        @connection_plans.delete([hostname, Float::INFINITY])
      end

      resolved = fetch_resolved_addresses(hostname) # => ConnectionPlanner#fetch_resolved_addresses

      # @connection_plansにConnectionPlanを登録する
      service_plan_key = [hostname, plan.rr.priority, plan.rr]
      @connection_plans[service_plan_key] ||= plan

      plan = @connection_plans[service_plan_key]
      # 先にA/AAAA名前解決が完了している場合はアドレスヒントを削除
      plan.discard_address_hints(resolved_types: resolved.keys) # => ConnectionPlan#discard_address_hints

      # HEv3 draft Section 4.2.1: address hints in ServiceMode records SHOULD be
      # treated as positive answers until the real AAAA/A records arrive.
      @name_resolution_status.mark_resolved(AAAA_TYPE) if plan.ipv6_address_hints.any?
      @name_resolution_status.mark_resolved(A_TYPE) if plan.ipv4_address_hints.any?
      # => NameResolutionStatus#mark_resolved

      # まだhostnameの名前解決を開始していなかった場合は開始
      resolve_target_addresses!(hostname) unless queried_hostname?(hostname)
      # => ConnectionPlanner#queried_hostname?
      # => ConnectionPlanner#resolve_target_addresses!
    end

    # ConnectionPlanner#add_fallback_plan
    # オリジンのポートを使い、アドレスヒントなしで接続候補を作成する
    def add_fallback_plan(hostname)
      key = [hostname, Float::INFINITY] # HTTPS RR由来の接続候補よりも優先度が低い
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

    # ConnectionPlanner#ipv6_addresses_usable?
    def ipv6_addresses_usable?
      @query_record_types.include?(AAAA_TYPE)
    end

    # ConnectionPlanner#queried_hostname?
    def queried_hostname?(hostname)
      @queried_hostnames.include?(hostname)
    end

    # ConnectionPlanner#resolve_target_addresses!
    def resolve_target_addresses!(target_name)
      @client.resolve_hostname_asynchronously!(AAAA_TYPE, target_name) if @query_record_types.include?(AAAA_TYPE)
      @client.resolve_hostname_asynchronously!(A_TYPE, target_name) if @query_record_types.include?(A_TYPE)
      # => HTTPClient#resolve_hostname_asynchronously!
      @queried_hostnames << target_name
    end

    def build_ssl_context
      ctx = ::OpenSSL::SSL::SSLContext.new
      ctx.set_params
      ctx.alpn_protocols = SUPPORTED_PROTOCOLS
      ctx
    end

    # ConnectionPlanner#build_service_plan
    def build_service_plan(rr)
      return unless mandatory_params_supported?(rr)
      # => ConnectionPlanner#mandatory_params_supported? 必須パラメータの検証
      return if extract_alpn_protocols_from_rr(rr).empty?
      # => ConnectionPlanner#extract_alpn_protocols_from_rr 利用可能なアプリケーションプロトコル一覧を取得

      # HTTPS RRのSvcParamKey 6 (ipv6hint) からアドレス一覧を取得
      ipv6_hint_addresses = ipv6_addresses_usable? && rr.params[6]&.addresses || []
      # => ConnectionPlanner#ipv6_addresses_usable?

      # HTTPS RRのSvcParamKey 4 (ipv4hint) からアドレス一覧を取得
      ipv4_hint_addresses = rr.params[4]&.addresses || []

      # ConnectionPlanを作成
      ConnectionPlan.new(
        rr: rr, # HTTPS RR
        port: rr.params[3]&.port || @origin_port, # SvcParamKey 3 (port) || オリジンのポート番号
        ctx: build_ssl_context, # => ConnectionPlanner#build_ssl_context 新しいSSLContextを作成
        address_translator: @address_translator, # #<AddressTranslator>
        ipv6_address_hints: ipv6_hint_addresses.uniq, # IPv6ヒント
        ipv4_address_hints: ipv4_hint_addresses.uniq, # IPv4ヒント
        ipv4_address_available: @ipv4_address_available, # HTTPClient#ipv4_address_available?の結果
      )
    end

    # ConnectionPlanner#mandatory_params_supported?
    def mandatory_params_supported?(rr)
      mandatory = rr.params[0] # 必須パラメータを取得
      return true unless mandatory

      keys = mandatory.keys # 必須パラメータのキーを取得
      return false if keys.empty?
      return false if keys.include?(0) # 0 = mandatory
      return false unless keys == keys.sort.uniq # 昇順でない、または重複がある

      # すべての必須パラメータをサポートし、実際に存在する
      keys.all? { SUPPORTED_SVC_PARAM_KEYS.include?(it) && !rr.params[it].nil? }
      # ConnectionPlanner::SUPPORTED_SVC_PARAM_KEYS
      # [0, 1, 2, 3, 4, 6] (mandatory, alpn, no-default-alpn, port, ipv4hint, ipv6hint)
    end

    # ConnectionPlanner#extract_alpn_protocols_from_rr
    def extract_alpn_protocols_from_rr(rr)
      # ALPN関連のパラメータを取得
      alpn_param = rr.params[1]&.protocol_ids
      no_default_alpn = rr.params[2]

      # 不正な指定を除外
      return [] if no_default_alpn && alpn_param.nil?
      return [] if alpn_param&.empty?

      # HTTPSレコードから利用可能なプロトコルの一覧を組み立てる
      svcb_alpn_set =
        if alpn_param.nil?
          DEFAULT_ALPN
        elsif no_default_alpn
          alpn_param
        else
          (alpn_param + DEFAULT_ALPN).uniq
        end

      # クライアントがサポートするプロトコルに絞り込む
      svcb_alpn_set & SUPPORTED_PROTOCOLS
    end

    # ConnectionPlanner#ordered_plans
    def ordered_plans
      @connection_plans.sort_by { |(hostname, priority, _), plan|
        # 接続候補を0/1/2に分類
        group =
          if    plan.rr then 0 # ServiceMode由来
          elsif hostname == @alias_fallback_hostname then 1 # AliasModeのフォールバック
          else  2 # オリジンへのフォールバックなど
          end

        @plan_order[plan] ||= rand
        # グループ > 優先度 > 乱数でソート
        [group, priority, @plan_order[plan]]
      }
    end

    # ConnectionPlanner#precedences
    def precedences(last_family)
      if last_family == Socket::AF_INET6 then PRIORITY_ON_V4 # 前回IPv6を選択した場合
      elsif last_family == Socket::AF_INET then PRIORITY_ON_V6 # 前回IPv4を選択した場合
      elsif ipv6_addresses_usable? then PRIORITY_ON_V6 # 初回かつIPv6が利用できる場合
      else PRIORITY_ON_V4 # 初回かつIPv6が利用できない場合
      end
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

HTTPClient.run
