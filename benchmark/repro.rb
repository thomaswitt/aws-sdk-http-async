# frozen_string_literal: true

# Reproduction for https://github.com/aws/aws-sdk-ruby/issues/2621
#
# Measures N concurrent DynamoDB Query calls through the real SDK code path against a local fake DynamoDB (TLS,
# HTTP/1.1 keep-alive, forked child processes): threads and Async fibers on the SDK's default Net::HTTP transport,
# and fibers on async-http (the aws-sdk-http-async gem). "cold" rows open new connections, "warm" rows reuse pooled
# ones. The rows run first with a fast resolver and then with a slow one.
#
# Run from benchmark/ (Ruby >= 3.4 on Linux or macOS; no AWS account, no root; bundler/inline installs the gems from
# rubygems.org):
#   ruby repro.rb
#   docker run --rm -v "$PWD:/w:ro" -e REAL_DNS_MS=100 ruby:3.4 ruby /w/repro.rb
#
# Plain mode SIMULATES the slow resolver, because a really slow one needs root:
# - Net::HTTP connects with TCPSocket.open, which since Ruby 3.4 does Happy Eyeballs v2: getaddrinfo(3) runs in
#   helper threads and the caller waits for them in a select(2) that bypasses the fiber scheduler
#   (https://bugs.ruby-lang.org/issues/21270). Ruby's own test hook (test_mode_settings) makes the helper threads
#   sleep before they report. So the lookup is simulated; the wait for it is Ruby's real code path.
# - The rows marked "*" (Socket.tcp_fast_fallback = false, and async-http) resolve through
#   Fiber.scheduler.address_resolve, which that hook does not reach. A fiber sleep there stands in for the lookup,
#   so these two rows cannot block the reactor by construction: they only show what overlapping lookups cost.
# With REAL_DNS_MS nothing is simulated: the script starts a slow DNS server on 127.0.0.1:53, points
# /etc/resolv.conf at it and uses the name ddb.repro.test. It refuses to run outside a Linux Docker container.
# The tcp_fast_fallback=false and async-http rows resolve with Ruby's Resolv. It asks for A only when the host has no
# global IPv6 address (the default Docker network); otherwise it asks for AAAA and then A, one after the other.
#
# Columns: "vs seq" is the median divided by the median of the first row (the same N calls one after another on one
# warm connection). "max late" and "blocked" come from a fiber that only sleeps 1 ms at a time: the largest lateness
# of one wake-up, and the sum of all lateness above 2 ms during one fan-out (median over the runs). In the thread
# rows both show the main thread waiting for the GVL, not a blocked reactor.
#
# ENV  N=10 LATENCY_MS=50 ITEMS=4 REPEAT=5   calls per fan-out, server latency, items per response, runs per row
#        (LATENCY_MS=0 N=50 DNS_DELAY_MS=0 compares the per-request overhead of the transports in the warm rows)
#      HOST=localhost      plain mode: a name for 127.0.0.1 and/or ::1
#      DNS_DELAY_MS=100    plain mode: the simulated lookup time; 0 skips the slow-resolver rows
#      REAL_DNS_MS=100     the DNS server answers A after this long and its empty AAAA answer after
#                          REAL_DNS_AAAA_MS (default: the same)
#      TRANSPORTS=net_http,async_http   net_http alone does not load aws-sdk-http-async
#      SERVERS=4           fake DynamoDB processes
#      REPRO_NO_INLINE=1   no bundler/inline: the gems are installed already, or come from your own Gemfile
#      V_<GEM>=<version>   pins: V_AWS_SDK_DYNAMODB V_AWS_SDK_CORE V_ASYNC V_ASYNC_HTTP V_IO_EVENT V_NET_HTTP
#                          V_TIMEOUT V_OPENSSL V_AWS_SDK_HTTP_ASYNC
#      RUBY_TCP_NO_FAST_FALLBACK=1   Ruby's own switch: any value except "0" turns Happy Eyeballs off

N = Integer(ENV.fetch('N', '10'))
LATENCY_MS = Integer(ENV.fetch('LATENCY_MS', '50'))
ITEMS = Integer(ENV.fetch('ITEMS', '4'))
REPEAT = Integer(ENV.fetch('REPEAT', '5'))
DNS_DELAY_MS = Integer(ENV.fetch('DNS_DELAY_MS', '100'))
REAL_DNS_MS = (Integer(ENV['REAL_DNS_MS']) if ENV['REAL_DNS_MS'])
REAL_DNS_AAAA_MS = Integer(ENV.fetch('REAL_DNS_AAAA_MS', REAL_DNS_MS || 0))
HOST = REAL_DNS_MS ? 'ddb.repro.test' : ENV.fetch('HOST', 'localhost')
IP_LITERAL = HOST.match?(/\A[\d.]+\z/)
SERVERS = Integer(ENV.fetch('SERVERS', '4'))
TRANSPORTS = ENV.fetch('TRANSPORTS', 'net_http,async_http').split(',')
ASYNC_HTTP = TRANSPORTS.include?('async_http')
pin = ->(gem_name) { ENV["V_#{gem_name.upcase.tr('-', '_')}"] }

abort 'This script needs Ruby >= 3.4.' if Gem::Version.new(RUBY_VERSION) < Gem::Version.new('3.4')
if [DNS_DELAY_MS, REAL_DNS_MS.to_i, REAL_DNS_AAAA_MS].min.negative?
  abort 'DNS_DELAY_MS, REAL_DNS_MS and REAL_DNS_AAAA_MS must not be negative.'
end
abort "HOST=#{HOST}: an IPv6 address is not supported, use 127.0.0.1 or a name." if HOST.include?(':')
unless [%w[net_http], %w[async_http net_http]].include?(TRANSPORTS.sort)
  abort "TRANSPORTS=#{ENV['TRANSPORTS']} is not supported. Usage: TRANSPORTS=net_http or TRANSPORTS=net_http,async_http"
end
if ASYNC_HTTP && %w[1 true yes].include?(ENV['AWS_SDK_HTTP_ASYNC_FORCE_NET_HTTP'].to_s.strip.downcase)
  abort 'AWS_SDK_HTTP_ASYNC_FORCE_NET_HTTP is set, so the async-http rows would run on Net::HTTP. Unset it, or use ' \
        'TRANSPORTS=net_http.'
end
if REAL_DNS_MS && !(RUBY_PLATFORM.include?('linux') && Process.uid.zero? && File.exist?('/.dockerenv'))
  abort 'REAL_DNS_MS binds 127.0.0.1:53 and rewrites /etc/resolv.conf, so it only runs as root in a Linux Docker ' \
        'container: docker run --rm -v "$PWD:/w:ro" -e REAL_DNS_MS=100 ruby:3.4 ruby /w/repro.rb'
end

unless ENV['REPRO_NO_INLINE']
  require 'bundler/inline'
  warn 'bundler/inline: resolving gems; a fresh container installs them first, which takes about a minute ...'
  gemfile do
    source 'https://rubygems.org'
    gem 'aws-sdk-dynamodb', *pin['aws-sdk-dynamodb']
    gem 'async', *pin['async']
    # require: false, because requiring the gem itself patches every AWS client.
    gem 'aws-sdk-http-async', *pin['aws-sdk-http-async'], require: false if ASYNC_HTTP
    %w[aws-sdk-core async-http io-event net-http timeout openssl].each do |name| # transitive: only when pinned
      gem name, pin[name], require: false if pin[name]
    end
  end
end
require 'aws-sdk-dynamodb'
require 'async'
require 'async/barrier'
require 'aws-sdk-http-async/core' if ASYNC_HTTP # "/core" loads the plugin without the global patch
require 'json'
require 'openssl'
require 'socket'
require 'zlib'

versions = { 'aws-sdk-core' => Aws::CORE_GEM_VERSION, 'aws-sdk-dynamodb' => Aws::DynamoDB::GEM_VERSION,
             'net-http' => Net::HTTP::VERSION, 'openssl' => OpenSSL::VERSION, 'timeout' => Timeout::VERSION,
             'async' => Async::VERSION, 'io-event' => IO::Event::VERSION }
versions.update('async-http' => Async::HTTP::VERSION, 'aws-sdk-http-async' => Async::Aws::VERSION) if ASYNC_HTTP
versions.each do |name, loaded|
  # RubyGems loads openssl to download gems, so a run that installs gems cannot switch to another openssl.
  next if pin[name].nil? || Gem::Requirement.new(pin[name]).satisfied_by?(Gem::Version.new(loaded))

  abort "#{name} #{loaded} is loaded instead of the pinned #{pin[name]}. If this run installed gems, run it again in " \
        'the same container (not with --rm), or install the gems into an image and set REPRO_NO_INLINE=1.'
end

def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

def elapsed_ms
  started = now
  yield
  (now - started) * 1000
end

# Forks a child that never runs this process's at_exit handlers and is killed and reaped when this process exits.
# The child inherits this process's whole heap (bundler, the SDK), where one major GC takes about 50 ms and would
# look like server or resolver latency. The children allocate little, so they run without GC.
def fork_child
  pid = fork do
    GC.disable
    yield
  ensure
    exit!
  end
  at_exit { Process.kill(:KILL, pid) && Process.wait(pid) }
  pid
end

# --- Fake DynamoDB --------------------------------------------------------
# Runs in forked children, so it shares neither the reactor nor the GVL with the client. One thread per connection,
# HTTP/1.1 keep-alive. Every request is answered after LATENCY_MS with a Query page of ITEMS items of ~740 bytes.
def serve_fake_dynamodb(listeners, tls, control, reply)
  item = { 'pk' => { 'S' => 'ITEM#0001' }, 'sk' => { 'S' => 'META' }, 'gsi1pk' => { 'S' => 'CELL#8a1f' },
           'lat' => { 'N' => '48.000000' }, 'lon' => { 'N' => '11.000000' }, 'notes' => { 'S' => '' } }
  item['notes']['S'] = 'x' * (740 - JSON.generate(item).bytesize)
  body = JSON.generate('Count' => ITEMS, 'Items' => [item] * ITEMS, 'ScannedCount' => ITEMS)
  response = "HTTP/1.1 200 OK\r\ncontent-type: application/x-amz-json-1.0\r\nx-amzn-requestid: FAKE\r\n" \
             "x-amz-crc32: #{Zlib.crc32(body)}\r\ncontent-length: #{body.bytesize}\r\n\r\n#{body}"
  seen = { connections: 0, requests: 0 }
  lock = Mutex.new

  listeners.each do |listener|
    Thread.new do
      loop do
        Thread.new(listener.accept) do |socket|
          lock.synchronize { seen[:connections] += 1 }
          ssl = OpenSSL::SSL::SSLSocket.new(socket, tls)
          ssl.accept
          while (head = ssl.gets("\r\n\r\n"))
            ssl.read(head[/^content-length: *(\d+)/i, 1].to_i)
            lock.synchronize { seen[:requests] += 1 }
            sleep LATENCY_MS / 1000.0
            ssl.write(response)
          end
        rescue OpenSSL::SSL::SSLError, SystemCallError, IOError
          nil # the client went away
        ensure
          socket.close
        end
      end
    end
  end

  # The parent asks with one line and gets the counters since its previous question. EOF means the parent is gone.
  while control.gets
    lock.synchronize do
      reply.puts seen.values.join(' ')
      seen.transform_values! { 0 }
    end
  end
end

# --- Slow DNS server (REAL_DNS_MS only) -----------------------------------
# UDP, one thread per query, so a delayed answer never holds back another query. HOST has one A record (127.0.0.1)
# and no AAAA record, like dynamodb.<region>.amazonaws.com; any other name does not exist. Answers at once until
# it gets SIGUSR1, and from then on after REAL_DNS_MS (A) or REAL_DNS_AAAA_MS (AAAA).
def serve_slow_dns(socket)
  delays = { 1 => 0, 28 => 0 } # seconds by query type: 1 = A, 28 = AAAA
  trap(:USR1) { delays.update(1 => REAL_DNS_MS / 1000.0, 28 => REAL_DNS_AAAA_MS / 1000.0) }
  host = "#{HOST.split('.').map { |label| label.size.chr + label }.join}\0" # the name as a query spells it
  loop do
    query, sender = socket.recvfrom(512)
    Thread.new do
      name_end = query.index("\0", 12)
      question = query[12..(name_end + 4)] # name, type, class
      type = question[-4, 2].unpack1('n')
      known = query[12..name_end].casecmp?(host)
      sleep delays.fetch(type, 0) if known
      answer = known && type == 1 ? [0xC00C, 1, 1, 5, 4, 127, 0, 0, 1].pack('nnnNnC4') : '' # A 127.0.0.1, TTL 5 s
      # Header: the query's id, flags (authoritative answer; 3 = NXDOMAIN), 1 question, the answer count, 0, 0.
      header = query[0, 2] + [known ? 0x8580 : 0x8583, 1, answer.empty? ? 0 : 1, 0, 0].pack('n5')
      socket.send(header + question + answer, 0, sender[3], sender[1])
    end
  end
end

key = OpenSSL::PKey::RSA.new(2048)
cert = OpenSSL::X509::Certificate.new
cert.version = 2
cert.serial = 1
cert.subject = cert.issuer = OpenSSL::X509::Name.new([%w[CN fake-dynamodb]])
cert.public_key = key.public_key
cert.not_before = Time.now - 60
cert.not_after = Time.now + 86_400
extensions = OpenSSL::X509::ExtensionFactory.new(cert, cert)
cert.add_extension(extensions.create_extension('basicConstraints', 'CA:TRUE', true))
cert.add_extension(extensions.create_extension('subjectAltName', "#{IP_LITERAL ? 'IP' : 'DNS'}:#{HOST}"))
cert.sign(key, 'SHA256')
tls = OpenSSL::SSL::SSLContext.new
tls.cert = cert
tls.key = key

# Listen on both loopback addresses, so the client connects at once whichever address family comes first.
listeners = [TCPServer.new('127.0.0.1', 0)]
PORT = listeners.first.addr[1]
begin
  listeners << TCPServer.new('::1', PORT)
rescue Errno::EADDRNOTAVAIL, Errno::EAFNOSUPPORT
  nil # no IPv6 loopback (some containers): ::1 fails at once and the client moves on to 127.0.0.1
end

# Several server processes, so that TLS handshakes do not queue behind one GVL.
PIPES = Array.new(SERVERS) do
  control_in, control = IO.pipe
  reply, reply_out = IO.pipe
  fork_child do
    [control, reply].each(&:close)
    serve_fake_dynamodb(listeners, tls, control_in, reply_out)
  end
  [control_in, reply_out].each(&:close)
  [control, reply]
end
listeners.each(&:close)

if REAL_DNS_MS # only now: bundler/inline needed the container's own resolver to download the gems
  dns_socket = UDPSocket.new
  dns_socket.bind('127.0.0.1', 53)
  parent_gone, PARENT_ALIVE = IO.pipe # closes when this process ends, however it ends
  DNS_SERVER_PID = fork_child do
    [PARENT_ALIVE, *PIPES.flatten].each(&:close) # or the fake DynamoDB processes would never see their EOF
    Thread.new { parent_gone.read && exit! }
    serve_slow_dns(dns_socket)
  end
  [dns_socket, parent_gone].each(&:close)
  resolv_conf = File.read('/etc/resolv.conf')
  at_exit { File.write('/etc/resolv.conf', resolv_conf) } # a container that lives on keeps its resolver
  File.write('/etc/resolv.conf', "nameserver 127.0.0.1\n")
  # libc notices the new file by itself. Ruby's Resolv (what async resolves with) read the old one when it was
  # loaded, so its default resolver is built again, exactly as it is on start-up.
  Resolv::DefaultResolver.replace_resolvers([Resolv::Hosts.new, Resolv::DNS.new])
end

# @return [Array(Integer, Integer)] TCP connections accepted and requests served since the previous call
def server_counters
  PIPES.each { |control, _| control.puts }
  PIPES.map { |_, reply| reply.gets.split.map(&:to_i) }.transpose.map(&:sum)
end

# --- SDK clients ----------------------------------------------------------
options = { endpoint: "https://#{HOST}:#{PORT}", region: 'eu-central-1',
            credentials: Aws::Credentials.new('AKIAFAKE', 'fake'),
            ssl_ca_store: OpenSSL::X509::Store.new.add_cert(cert), retry_limit: 0, max_attempts: 1 } # no retries
NET_HTTP = Aws::DynamoDB::Client.new(options) # stock SDK
ASYNC = (Aws::DynamoDB::Client.new(**options, plugins: [Async::Aws::HttpPlugin]) if ASYNC_HTTP) # this client only

def send_handler(client) = client.handlers.entries.find { |entry| entry.step == :send }.handler_class

def query(client)
  page = client.query(table_name: 'items', index_name: 'gsi1', key_condition_expression: 'gsi1pk = :cell',
                      expression_attribute_values: { ':cell' => 'CELL#8a1f' })
  raise "unexpected response: #{page.items.size} items" unless page.items.size == ITEMS
end

def sequential(client) = N.times { query(client) }

def threads(client) = Array.new(N) { Thread.new { query(client) } }.each(&:join) # join raises what a query raised

def fibers(client) # the fan-out from the issue
  barrier = Async::Barrier.new
  N.times { barrier.async { query(client) } }
  barrier.wait # raises what a query raised
ensure
  barrier.stop
end

def drop_connections
  Seahorse::Client::NetHttp::ConnectionPool.pools.each(&:empty!)
  # aws-sdk-http-async before 0.1.1 has no ClientCache.default.
  Async::Aws::ClientCache.default.clear! if ASYNC_HTTP && Async::Aws::ClientCache.respond_to?(:default)
end

# --- Measurement ----------------------------------------------------------
ROWS = [] # filled by measure
TABLE = "%-62s %9s %13s %7s %9s %9s %9s\n"

# Times one fan-out REPEAT times. "cold" drops every pooled connection before each run. "warm" first repeats the
# fan-out, untimed, until it opens no new connection (a serialised fan-out leaves fewer than N connections behind).
def measure(label, cold:, &fan_out)
  unless cold
    5.times do
      server_counters
      fan_out.call
      break if server_counters.first.zero?
    end
  end
  runs = Array.new(REPEAT) do
    drop_connections if cold
    server_counters # reset
    max_late = blocked = 0.0
    probe = Async do # the fiber behind "max late" and "blocked", see "Columns" at the top
      loop do
        before = now
        sleep 0.001
        late = now - before - 0.001
        max_late = late if late > max_late
        blocked += late if late > 0.002
      end
    end
    begin
      wall = elapsed_ms(&fan_out)
      sleep 0.003 # the probe wakes up once more and so also counts a delay that ended together with the fan-out
    ensure
      probe.stop # a probe left running after a failed query would keep the reactor alive forever
    end
    connections, requests = server_counters
    raise "#{label}: the server saw #{requests} requests instead of #{N}" unless requests == N

    [wall, connections, max_late * 1000, blocked * 1000]
  end
  walls, connections, lates, blocked = runs.transpose
  walls.sort!
  median, blocked = [walls, blocked.sort].map { |sorted| (sorted[(REPEAT - 1) / 2] + sorted[REPEAT / 2]) / 2 }
  blocked = blocked.round(1)
  ROWS << { scenario: label, median_ms: median.round(1), min_ms: walls.first.round(1), max_ms: walls.last.round(1),
            vs_sequential: (median / (ROWS.first&.fetch(:median_ms) || median)).round(2),
            new_connections: connections, max_late_ms: lates.max.round(1), blocked_ms: blocked }
  printf(TABLE, label, median.round(1), "#{walls.first.round(1)}-#{walls.last.round(1)}",
         format('%.2fx', ROWS.last[:vs_sequential]), connections.minmax.uniq.join('-'), lates.max.round(1), blocked)
  return if cold || connections.max.zero?

  puts '  note: this warm row still opened new connections (see "new conns"), so it does not measure pooled connections'
end

# Plain mode: delays every name resolution by DNS_DELAY_MS, as described at the top.
# @return [String, nil] why the slow-resolver rows would mean nothing here, or nil when the delay is in place
def simulate_slow_resolver
  return 'DNS_DELAY_MS=0' if DNS_DELAY_MS.zero?
  return "HOST=#{HOST} is an IP address, so nothing is resolved" if IP_LITERAL
  unless Socket.tcp_fast_fallback
    return 'Happy Eyeballs is off (Socket.tcp_fast_fallback=false), so the test hook cannot delay lookups; see REAL_DNS_MS'
  end

  # Ruby 3.4 and 4.0 read the hook's Integer as its tagged VALUE and sleep 2n+1 ms, Ruby 4.1 sleeps n ms. A probe
  # with n = 50 tells the two apart whatever DNS_DELAY_MS is (median of 3: a helper thread can wake some ms late).
  open_ms = lambda do |n = nil|
    options = n ? { test_mode_settings: { delay: { ipv4: n, ipv6: n } } } : {}
    Array.new(3) { elapsed_ms { TCPSocket.open(HOST, PORT, **options).close } }.sort[1]
  end
  undelayed = open_ms.call
  probe = open_ms.call(50) - undelayed
  return "the test hook delays TCPSocket.open by #{probe.round} ms, not by 50 or 101 ms" unless probe.between?(40, 130)

  n = probe > 75 ? (DNS_DELAY_MS - 1) / 2 : DNS_DELAY_MS
  hook = { delay: { ipv4: n, ipv6: n } }
  measured = open_ms.call(n) - undelayed

  TCPSocket.singleton_class.prepend(Module.new do # TCPSocket.open is what Net::HTTP connects with
    define_method(:open) do |*args, **kwargs|
      equal?(TCPSocket) ? super(*args, **kwargs, test_mode_settings: hook) : super(*args, **kwargs)
    end
  end)
  Fiber.scheduler.singleton_class.prepend(Module.new do # the rows marked "*"
    define_method(:address_resolve) do |hostname|
      sleep DNS_DELAY_MS / 1000.0
      super(hostname)
    end
  end)
  puts '', "slow resolver, simulated: one name resolution takes #{measured.round} ms in TCPSocket.open (Ruby's test " \
           "hook) and #{DNS_DELAY_MS} ms in the rows marked * (fiber sleep)"
end

# REAL_DNS_MS mode: tells the DNS server to delay its answers from here on and shows that libc now waits for them.
def slow_down_dns_server
  Process.kill(:USR1, DNS_SERVER_PID)
  sleep 0.1
  lookup = Thread.new { elapsed_ms { Addrinfo.getaddrinfo(HOST, PORT, nil, :STREAM) } }.value # no scheduler: libc
  puts '', "slow resolver, real: the DNS server answers A after #{REAL_DNS_MS} ms and AAAA (no record) after " \
           "#{REAL_DNS_AAAA_MS} ms; one getaddrinfo(3) call for #{HOST} takes #{lookup.round} ms"
end

env = { ruby: RUBY_DESCRIPTION, selector: IO::Event::Selector.default.name, tcp_fast_fallback: Socket.tcp_fast_fallback,
        openssl_library: OpenSSL::OPENSSL_LIBRARY_VERSION, versions:,
        send_handlers: [NET_HTTP, ASYNC].compact.map { |client| send_handler(client).name },
        n: N, latency_ms: LATENCY_MS, items: ITEMS, repeat: REPEAT, host: HOST,
        dns_delay_ms: DNS_DELAY_MS, real_dns_ms: REAL_DNS_MS, real_dns_aaaa_ms: (REAL_DNS_AAAA_MS if REAL_DNS_MS) }
puts RUBY_DESCRIPTION
puts "selector #{env[:selector]}, Socket.tcp_fast_fallback=#{env[:tcp_fast_fallback]}, #{env[:openssl_library]}"
puts versions.map { |name, version| "#{name} #{version}" }.join(', ')
puts "send handlers: #{env[:send_handlers].join(' / ')}"
puts "#{N} queries per fan-out, server latency #{LATENCY_MS} ms, #{ITEMS} items per response, " \
     "#{REPEAT} runs per row, host #{HOST}", ''
limit = ASYNC&.config&.async_http_connection_limit
if limit && N > limit
  puts "note: N=#{N} exceeds async_http_connection_limit=#{limit}: the async-http rows queue, the Net::HTTP rows do not", ''
end
printf(TABLE, 'scenario', 'median ms', 'min-max', 'vs seq', 'new conns', 'max late', 'blocked')

# One long-lived reactor for everything, as in a Falcon worker.
Sync do
  measure('sequential, Net::HTTP, warm', cold: false) { sequential(NET_HTTP) }
  measure('threads + Net::HTTP, cold', cold: true) { threads(NET_HTTP) }
  measure('fibers + Net::HTTP, cold', cold: true) { fibers(NET_HTTP) }
  measure('fibers + Net::HTTP, warm', cold: false) { fibers(NET_HTTP) }
  if ASYNC_HTTP
    measure('fibers + async-http, cold', cold: true) { fibers(ASYNC) }
    measure('fibers + async-http, warm', cold: false) { fibers(ASYNC) }
  end

  skip = REAL_DNS_MS ? slow_down_dns_server : simulate_slow_resolver
  next puts('', "slow-resolver rows skipped: #{skip}") if skip

  mark = (' *' unless REAL_DNS_MS)
  unless env[:tcp_fast_fallback]
    puts 'note: Happy Eyeballs was off at start, so the two cold fibers + Net::HTTP rows below are the same case'
  end
  measure('slow DNS: threads + Net::HTTP, cold', cold: true) { threads(NET_HTTP) }
  # Fewer than N new connections in the next row means the fan-out was serialised: a fiber started so late that
  # it reused a connection an earlier query had already returned to the pool.
  measure('slow DNS: fibers + Net::HTTP, cold', cold: true) { fibers(NET_HTTP) }
  begin
    Socket.tcp_fast_fallback = false
    measure("slow DNS: fibers + Net::HTTP, cold, tcp_fast_fallback=false#{mark}", cold: true) { fibers(NET_HTTP) }
  ensure
    Socket.tcp_fast_fallback = env[:tcp_fast_fallback]
  end
  measure("slow DNS: fibers + async-http, cold#{mark}", cold: true) { fibers(ASYNC) } if ASYNC_HTTP
  # A fan-out of threads fills the pool with N connections whatever the resolver does to the reactor.
  threads(NET_HTTP)
  measure('slow DNS: fibers + Net::HTTP, warm', cold: false) { fibers(NET_HTTP) }
  measure("slow DNS: fibers + async-http, warm#{mark}", cold: false) { fibers(ASYNC) } if ASYNC_HTTP
  if mark
    puts '* lookup simulated by a fiber sleep in Fiber.scheduler.address_resolve: these rows cannot block the reactor',
         '  by construction. Measured for real: threads against fibers on Net::HTTP (same hook, same code path).'
  end
end
puts '', 'max late, blocked: largest and summed lateness (ms) of a fiber that only sleeps 1 ms at a time. The sum ' \
         'grows with the duration of a row; in the thread rows the fiber waits for the GVL.'
puts '', "JSON: #{JSON.generate(env.merge(rows: ROWS))}"
