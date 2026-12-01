# aws-sdk-http-async

Async HTTP handler plugin for the AWS SDK for Ruby, built on `async-http`.

## Do you need this gem?

Probably not. If AWS calls stall your fibers under Falcon or Async on Ruby 3.4
or later, try this first:

```ruby
# In a Rails app: config/initializers/tcp_fast_fallback.rb
require 'socket'
Socket.tcp_fast_fallback = false
```

Or set `RUBY_TCP_NO_FAST_FALLBACK=1` in the environment, which needs no code.
Either way it is process-wide. Its trade-offs are listed under
[Benchmark](#benchmark).

How this gem came about:

1. **I had a performance problem.** Requests that fan out DynamoDB queries in
   fibers under Falcon were slow in production.
2. **I thought async-http would solve it, and it did.** The same fan-out in
   threads was fast, so I concluded that the SDK’s Net::HTTP transport
   serializes fibers. I wrote this gem to put the SDK on async-http, and the
   problem went away.
3. **What I can reproduce is a different cause: a bug in Ruby.** Since Ruby
   3.4, every new Net::HTTP connection to a host name blocks the event loop
   during its DNS lookup
   ([Ruby Bug #21270](https://bugs.ruby-lang.org/issues/21270)). It hits
   fibers and not threads, and async-http does not use that code path. On
   pooled connections, fibers overlap fully on the SDK’s Net::HTTP transport.
   I never measured DNS latency in production, so I can’t prove that the bug
   explains everything I saw.
4. **That problem has a one-line fix,** the one above. The gem works and does
   what it should, but it is now more of a technology exercise.

The numbers are in [Benchmark](#benchmark). The discussion with the AWS SDK
team is in
[aws/aws-sdk-ruby#2621](https://github.com/aws/aws-sdk-ruby/issues/2621), and
the story behind the gem is in
[my blog post](https://thomas-witt.com/blog/aws-sdk-http-async/).

What the gem still does differently from the SDK’s Net::HTTP transport:

- **The Ruby bug does not affect it,** and it needs no process-wide switch.
- **Its connection pool is bounded** per reactor and endpoint
  (`async_http_connection_limit`). The SDK’s Net::HTTP pool has no limit.
- **It has an optional total request deadline** (`async_http_total_timeout`).

What it costs: about 0.1–0.2 ms more per request than Net::HTTP on pooled
connections, and one more dependency in the request path.

## Installation

This gem uses async-http when an Async reactor is present (Falcon provides
this). When no reactor is running, it falls back to Net::HTTP by default so CLI
tools, tests, and console sessions work without extra setup.

Add to your Gemfile:

```ruby
gem 'aws-sdk-http-async'
```

That's it.

### Recommended AWS Client Initialization

Create AWS clients once per process and reuse them (singleton or dependency
injection). This keeps connection pooling effective and avoids rebuilding
clients for every request.

#### Singleton Repository Pattern

```ruby
require 'async/semaphore'
require 'async/task'

INIT_SEMAPHORE = Async::Semaphore.new(1)
INIT_MUTEX = Mutex.new

def client
  return @client if defined?(@client) && @client

  if Async::Task.current?
    INIT_SEMAPHORE.acquire do
      return @client if defined?(@client) && @client
      @client = Aws::DynamoDB::Client.new
    end
  else
    INIT_MUTEX.synchronize do
      return @client if defined?(@client) && @client
      @client = Aws::DynamoDB::Client.new
    end
  end

  @client
end
```

Initializer shortcut:

```ruby
# config/initializers/aws_clients.rb
DDB = Database::DynamodbRepository.instance unless defined?(DDB)
# or Rails.application.config.x.ddb = Database::DynamodbRepository.instance
```

Usage:

```ruby
DDB.client.list_tables
```

#### Dependency Injection Pattern

Alternative dependency injection example (ideal for tests or per‑context configs):

```ruby
class WorldDominationService
  def initialize(dynamodb:)
    @dynamodb = dynamodb
  end

  def list_tables
    @dynamodb.list_tables
  end
end

service = WorldDominationService.new(dynamodb: Aws::DynamoDB::Client.new)
# or Rails.application.config.x.dynamodb_client = Aws::DynamoDB::Client.new
```

### Advanced Configuration (Force Async Outside Falcon)

To force async execution for all Rake tasks, add this line at the very top of
your `Rakefile`, before any task definitions or Rails app loading:

```ruby
require 'aws-sdk-http-async/rake'
```

### File Handle Limits (EMFILE)

If you see `Errno::EMFILE` or "Too many open files", raise your file descriptor
limit. This commonly occurs when processing many records with concurrent AWS
calls, especially when combined with Redis, OpenSearch, or database connections.

Each AWS request can hold open multiple file descriptors (TCP sockets, SSL
contexts). Combined with Redis pub/sub, OpenSearch indexing, or database
connections, you can quickly exceed the default limit (256 on macOS, 1024 on
many Linux distros). Verify via `ulimit -n`.

#### Recommended Dev Env: Add to Your Shell Profile

Add to your `~/.zshrc` or `~/.bashrc`:

```sh
ulimit -n 65536 2>/dev/null || ulimit -n 4096 2>/dev/null || true
```

This applies to all terminal sessions (Falcon, rake tasks, console). Re-open
your terminal or run `source ~/.zshrc` for changes to take effect.

#### For Falcon/bin/dev

If you prefer per-project configuration, add to your `bin/dev`:

```sh
if command -v ulimit >/dev/null; then
  current_limit=$(ulimit -n)
  if [ "$current_limit" -lt 4096 ]; then
    echo "Warning: ulimit -n is $current_limit. Falcon/Propshaft may hit EMFILE. Trying to raise to 65536..."
    ulimit -n 65536 || echo "Warning: failed to raise ulimit. Set it manually (ulimit -n 65536) before bin/dev."
  fi
fi
```

#### For Docker

Add `ULIMIT_NOFILE=65536` to your environment and include in
`bin/docker-entrypoint`:

```sh
if command -v ulimit >/dev/null; then
  ulimit -n "${ULIMIT_NOFILE:-65536}" || echo "Warning: unable to raise ulimit -n"
fi
```

## Configuration

### Fallback Behavior (No Reactor)

Fallback mode is configurable:

```ruby
# Default: use Net::HTTP when no reactor exists
Aws.config[:async_http_fallback] = :net_http

# Run the async-http path inside a transient reactor
Aws.config[:async_http_fallback] = :sync

# Strict mode: raise if no reactor is running
Aws.config[:async_http_fallback] = :raise
```

You can also ENV set `AWS_SDK_HTTP_ASYNC_FALLBACK=net_http|sync|raise`.

Event stream operations (e.g., Transcribe/Bedrock streaming) always require an
Async reactor and will raise `NoReactorError` when none is running.

### Sync vs Async

If you want the async-http path in rake/CLI/tests, wrap the code you run in
`Sync`:

```ruby
Sync do
  client = Aws::DynamoDB::Client.new
  client.list_tables
end
```

`Sync { }` is the recommended wrapper outside Falcon. It is more efficient than
`Async { }` and returns the block’s value directly.

### Configuration options inherited from Net::HTTP plugin

Supported options (inherited from Net::HTTP plugin):

- `http_open_timeout`
- `http_read_timeout`
- `http_idle_timeout` (default: 5; a pooled connection is closed once it has been unused for one to two times this many seconds)
- `ssl_verify_peer`
- `ssl_ca_store`
- `ssl_ca_bundle`
- `ssl_ca_directory`
- `ssl_cert`
- `ssl_key`
- `http_proxy`

Ignored Net::HTTP options:

- `http_continue_timeout`
- `http_wire_trace`

#### SSL and certificates

If you pass file paths for `ssl_cert` / `ssl_key`, this gem loads them with
`File.read`, which is **blocking I/O**. For production, prefer pre‑loading at
boot and passing OpenSSL objects instead:

```ruby
Aws::DynamoDB::Client.new(
  ssl_cert: OpenSSL::X509::Certificate.new(File.read('/path/to/cert.pem')),
  ssl_key: OpenSSL::PKey.read(File.read('/path/to/key.pem'))
)
```

Tip: Reuse OpenSSL certificate/key objects across client instances to keep cache keys stable.

Certificate and key **files** are read once per cached client, not per request.
After rotating files in place, call `clear!` on the cache in use (by default
`Async::Aws::ClientCache.default`) inside each reactor, or restart, so new
connections present the new certificate.

#### Proxy Support Notes

`http_proxy` accepts a full URL, e.g.:

```ruby
Aws::DynamoDB::Client.new(http_proxy: 'http://user:pass@proxy.local:8080')
```

Limitations:

- Does **not** read `HTTP_PROXY`/`HTTPS_PROXY`/`NO_PROXY` env vars.
- No PAC or proxy auto‑discovery.
- HTTPS uses CONNECT; proxy auth must be embedded in the URL.
- Proxy auth uses HTTP Basic based on `user:pass@` in the proxy URL.
- HTTPS proxies reuse the same SSL verification options as the target (CA
store/bundle/dir).
- All requests for the client go through the configured proxy.
- Tunnels are pooled like direct connections. A tunnel belongs to its reactor,
  not to the request that opened it: cancelling that request leaves the tunnel
  usable for other calls, and an open tunnel does not keep a short‑lived
  `Sync { }` block from finishing.
- A tunnel socket gets the same I/O timeout as a direct connection
  (`http_open_timeout`), so a tunnel the proxy dropped fails the request
  instead of leaving it waiting.
- When the reactor is stopped (SIGINT), idle tunnels are closed at once and a
  tunnel in use is closed after its request, like direct connections: requests
  that a server is still answering (`defer_stop`) can finish.

### Plugin options

- `async_http_connection_limit` (default: 50; max connections per reactor and endpoint, `nil` or `0` for unlimited, see [Connection limit](#connection-limit))
- `async_http_force_accept_encoding` (default: true)
- `async_http_body_warn_bytes` (default: 5_242_880)
- `async_http_max_buffer_bytes` (default: 5MB; raise if buffering exceeds this; set to `nil` or `0` for unlimited)
- `async_http_header_timeout` (default: nil; optional timeout for response headers, applied even for streaming request bodies)
- `async_http_total_timeout` (default: nil; total request deadline in seconds)
- `async_http_idle_timeout` (default: 30; used as endpoint timeout when `http_open_timeout` is not set; changing this at runtime requires clearing the client cache)
- `async_http_max_cached_clients` (default: 100; LRU eviction per reactor when exceeded)
- `async_http_streaming_uploads` (default: :auto; values: :auto, :force, :off)
- `async_http_fallback` (default: :net_http; values: :net_http, :sync, :raise)
- `async_http_client_cache` (default: nil, which uses the process-wide `Async::Aws::ClientCache.default`; inject a cache for lifecycle control)

### Timeout semantics

`http_open_timeout` applies to the connection phase. `http_read_timeout` is
enforced **per read chunk**, not as a total request deadline. For streaming
uploads, the request body is **not** wrapped by `http_read_timeout` to avoid
premature upload timeouts. Use `async_http_header_timeout` if you want a timeout
for waiting on response headers even when the request body is streaming. A
slow‑loris response that sends a byte before each timeout can remain open
indefinitely; add your own total deadline if needed. Use
`async_http_total_timeout` to enforce an overall deadline (upload + headers +
body).

When one of these timeouts expires, the call fails with a
`Seahorse::Client::NetworkingError`, which the SDK may retry. A timeout you put
around a call yourself is not one of them: `task.with_timeout(2) {
client.get_item(...) }` raises `Async::TimeoutError` to your code after 2
seconds and the call is not retried. (Up to 0.1.0 such a timeout was reported
as a networking error and the request was sent again without a deadline.)

One case is not covered: an upload to a peer that has stopped reading. Closing
that connection waits for the socket timeout (`http_open_timeout`), so your
timeout arrives that much later, and if one of the transport's timeouts has
already expired for the attempt, your timeout is lost and the attempt is
reported as a networking error (see "Known limits" in the RFC).

### Opt-out of auto-patching

If you want to load the handler without global patching:

```ruby
require 'aws-sdk-http-async/core'

# Explicit plugin usage:
Aws::DynamoDB::Client.add_plugin(Async::Aws::HttpPlugin)
# or client = Aws::DynamoDB::Client.new(plugins: [Async::Aws::HttpPlugin])
```

If you explicitly add the plugin, only the clients you configure are affected.

For the global patcher (default auto‑patch), registration is retroactive for
already‑loaded AWS service clients. For test isolation, you can undo it:

```ruby
Async::Aws::Patcher.unpatch(:all)
```

Note: `unpatch(:all)` only removes the plugin from clients patched by the
patcher. If you define custom subclasses of AWS service clients, they will
inherit the plugin from their parent class and are not tracked for removal.

Note: patching scans existing classes at load time; require this gem early in
boot for best results.

## Connection reuse

The gem keeps one `Async::HTTP::Client` (a connection pool) per **reactor +
endpoint + connection‑relevant config** in a process‑wide cache,
`Async::Aws::ClientCache.default`. Every AWS client and every API call in the
process shares it, so calls inside one reactor reuse connections instead of
opening a new one each time. There is nothing to configure.

- **Per reactor.** A pool belongs to the reactor that created it, so each
  Falcon worker (or each thread running its own reactor) has its own pools.
  When a reactor finishes, its pools close their connections and the cache
  drops the entries.
- **Transient reactors.** `Sync { }` around a single call, and the `:sync`
  fallback mode, create one reactor per call, so each call opens and closes its
  own connection. Wrap the whole unit of work in one `Sync { }` to reuse
  connections.
- **Bounded.** `async_http_max_cached_clients` (default: 100) caps the cached
  clients per reactor with LRU eviction; an evicted client is closed. Clients
  with a request in flight are never evicted, so a burst can exceed the cap
  until those requests finish. Set it to `nil` or `0` to disable eviction.
  All AWS clients in a reactor share the cache: the cap is applied whenever a
  client is added, with the cap of the AWS client that adds it, to all of that
  reactor's cached clients.
- **Idle connections.** A connection is closed once it has been unused for one
  to two times `http_idle_timeout` (default: 5 seconds), so a quiet pool
  shrinks again and does not hand out connections that a NAT gateway or
  firewall dropped in the meantime.
- **Reused connections can fail once.** A server may close a kept‑alive
  connection at the moment a call reuses it. Connections that were already
  closed when they are picked are replaced, but a request that crosses the
  close on the wire fails with `Seahorse::Client::NetworkingError`
  (`EOFError` or `Errno::ECONNRESET`), as with the SDK's Net::HTTP pool. The
  SDK retries it on a new connection; with retries disabled
  (`max_attempts: 1`; `retry_limit: 0` only in the `legacy` retry mode) the
  error reaches your code.
- **Fork‑safe.** A forked child starts with an empty cache and writes nothing
  to the parent's connections (it closes its own copies of the sockets the
  first time it uses the cache; a child that only makes reactorless
  Net::HTTP fallback calls keeps them until it exits). Fork outside a reactor, as preforking servers do;
  forking in the middle of a running reactor is not supported. A connection
  that another thread's reactor was still opening at the moment of the fork
  (connect or TLS handshake) is not in a pool yet: the child's copy of that
  socket stays open until it is garbage collected.

### Connection limit

`async_http_connection_limit` (default: 50) is the maximum number of
connections of one cached client, i.e. **per reactor and endpoint** (AWS
clients whose connection config differs, e.g. another `http_open_timeout`, TLS
setting or proxy, get separate clients with their own limit). The gem speaks
HTTP/1.1, where one connection carries one request at a time, so it is also
the maximum number of requests in flight to that endpoint. Further calls wait
their turn. New connections are opened concurrently, so a cold burst does not
queue behind one handshake. The limit counts requests: a connection that is
still finishing an upload after the server answered early is not counted, so
the pool can hold more connections than the limit. The surplus goes when it
has been idle for `http_idle_timeout`; with `http_idle_timeout: 0` it stays
until the client is closed. `nil`, `0` or a negative value means no limit.

- **Higher** allows more parallel calls (a request that fans out 32–64
  concurrent calls needs at least that many to avoid queueing), at the cost of
  more sockets and more load that AWS may throttle. Budget up to `limit` file
  descriptors per cached client (three per connection through a proxy), see
  [File Handle Limits](#file-handle-limits-emfile).
- **Lower** keeps the socket count small; excess calls queue.

A call that waits its turn is bounded by `async_http_header_timeout` (the wait
for a turn and the wait for response headers each get that long) and by
`async_http_total_timeout`. Both are off by default: without one of them a
queued call waits indefinitely. A call that gives up fails with a networking
error, which the SDK may retry.

Stopping a batch of calls that is larger than the limit (for example
`Async::Barrier#stop`) stops them one after the other, and each stopped call
hands its turn to a queued one, which may open a connection before it is
stopped too.

A call made **inside a streaming block** (e.g. `get_object { |chunk| ... }`)
to the same endpoint needs a second connection while the outer response still
holds its own. If every connection is held by such an outer response, the
nested calls can never start. Keep the limit above the number of concurrent
streaming responses that make nested calls, or move the nested call out of
the block. The same goes for a call made from a response listener
(`on_headers`, `on_data`, `on_done`, `on_error` of the HTTP response): the
outer call keeps its turn until its listeners have run.

```ruby
Aws.config[:async_http_connection_limit] = 100 # per reactor and endpoint
```

Before 0.1.1 the limit only applied when you injected a shared cache;
otherwise every call got its own pool (and leaked it).

### Cache injection

```ruby
  cache = Async::Aws::ClientCache.new
  client = Aws::DynamoDB::Client.new(async_http_client_cache: cache)
```

An injected cache replaces the default cache for that AWS client. It caches
**async‑http client instances** (connection pools), not AWS responses. **Most
apps should ignore this** and use the default cache. Inject a cache only when
you need one of these:

- **Deterministic shutdown** in tests or short‑lived scripts (so servers don’t
  hang waiting for pooled connections to drain).
- **A separate pool** for some AWS clients, isolated from the rest of the
  process.
- **Custom lifecycle hooks** (e.g., you want to clear the pool on reload).

If you inject a cache, call `clear!`/`close!` during shutdown to close pooled
connections; `Async::Aws::ClientCache.default.clear!` does the same for the
default cache. `clear!` closes the clients of the reactor it is called in, plus
those of reactors that have already finished. It never closes the clients of
another running reactor (their sockets belong to that reactor's thread), so in
cross‑reactor apps call it inside each reactor.

Without a timeout, `clear!` waits for the calling reactor's in‑flight requests.
`clear!(timeout: 5)` waits up to 5 seconds in total, then closes their
connections; those attempts fail with a networking error, which the SDK may
retry on a new connection. A request that is still opening a direct
connection when the timeout expires is not interrupted; its client is closed
when it finishes. The same holds for a real request made while WebMock is
enabled, if WebMock allows that request but not its endpoint as a whole
(a path-specific `allow:`). `clear!` closes what exists at that moment: it does not stop later
calls from opening new connections. Inside a request's own block (for example
a streaming block), always pass a timeout: without one, `clear!` would wait
for that very request.

Cold‑start behavior: the cache is **not** gated. If multiple fibers hit a
totally cold cache for the same endpoint at the same time, they may build
duplicate clients; the extra client is closed immediately. This trades a tiny
one‑time overhead for simpler, more reliable concurrency.

Memory note: `async_http_max_buffer_bytes` is per request. For high‑concurrency
or memory‑constrained environments, consider lowering it further to avoid
aggregate spikes.

## Test Notes

WebMock works for unit tests, but connection pooling can keep sockets open. Use
`WebMock.disable_net_connect!(allow_localhost: true)` and isolate tests that
rely on real IO.

The default client cache is process‑wide, so it outlives a single example. An
example that runs in its own `Sync { }` leaves no open connections behind,
because its reactor ends with it. If your examples share one long‑lived
reactor, call `Async::Aws::ClientCache.default.clear!` in an `after` hook; that
also matters when WebMock is switched on or off between examples.

To stub a network timeout, use WebMock's `to_timeout` (or
`to_raise(IO::TimeoutError)`, `to_raise(Errno::ETIMEDOUT)`): the call fails with
a `Seahorse::Client::NetworkingError` and is retried. `to_raise(Async::TimeoutError)`
looks like a timeout you put around the call yourself, so it reaches your code
as it is, without a retry.

With WebMock enabled, a real (allowed) request through `http_proxy` waits
forever: WebMock reads the body of the CONNECT request, which stays open for
as long as the tunnel does. Use `WebMock.disable!` around examples that go
through a real proxy.

### Docker integration tests

RSpec Integration tests run against DynamoDB Local + RustFS,
and proxy tests use tinyproxy + toxiproxy.

### RSpec/rails test setup

By default, when no Async reactor is present, the gem falls back to Net::HTTP.
To exercise the async-http code path in tests, use one of these approaches:

#### Option A: Global `around` hook (Recommended)

Tag specs with `:async` and wrap them in a reactor:

```ruby
# spec/support/async.rb
RSpec.configure do |config|
  config.around(:each, :async) do |example|
    Sync { example.run }
  end
end
```

```ruby
# spec/integration/dynamodb_spec.rb
RSpec.describe 'DynamoDB operations', :async do
  let(:client) { Aws::DynamoDB::Client.new }

  it 'lists tables' do
    expect(client.list_tables.table_names).to be_an(Array)
  end
end
```

#### Option B: Set fallback to `:sync`

Force all AWS calls to use async-http inside a transient reactor:

```ruby
# spec/spec_helper.rb
Aws.config[:async_http_fallback] = :sync
```

Or via environment variable:

```bash
AWS_SDK_HTTP_ASYNC_FALLBACK=sync bundle exec rspec
```

#### Option C: Wrap individual tests

For selective async testing:

```ruby
it 'performs async operation' do
  Sync do
    client = Aws::DynamoDB::Client.new
    client.list_tables
  end
end
```

#### Cache injection for deterministic cleanup

Inject a cache to control connection lifecycle and avoid test hangs:

```ruby
RSpec.describe 'AWS operations', :async do
  let(:cache) { Async::Aws::ClientCache.new }
  let(:client) do
    Aws::DynamoDB::Client.new(
      async_http_client_cache: cache,
      async_http_fallback: :raise
    )
  end

  after { cache.close! }

  it 'lists tables' do
    expect(client.list_tables.table_names).to be_an(Array)
  end
end
```

#### Testing concurrent fiber execution

```ruby
it 'handles parallel calls', :async do
  results = Async do |task|
    5.times.map do
      task.async { client.list_tables.table_names }
    end.map(&:wait)
  end.wait

  expect(results).to all(be_an(Array))
end
```

The gem also supplies a simple `async-rake` script for testing async behavior in Rake

## Current Limitations

- **Streaming uploads (`:auto`)** only stream rewindable bodies with known size.
Non‑rewindable or unknown‑size bodies are buffered for retry safety. Buffering
is capped by `async_http_max_buffer_bytes` (default: 5MB).
- **`:force` streaming** raises when retries are enabled for non‑rewindable
bodies.
- **Event streams** are delegated to the SDK's native HTTP/2 handler (Async
clients only).
- **Multipart uploads** stream when the body is rewindable and size is known
(File, StringIO, or explicit Content‑Length).
- **Duplicate headers** are merged with commas (Net::HTTP parity); Set‑Cookie
and Set‑Cookie2 values are joined with "\n" to preserve cookie boundaries.

### Next Steps

- Native event stream support on async-http HTTP/2 (non‑trivial; SDK’s native handler already works with HTTP/2)
- Smarter proxy support (env vars, PAC)

See `md-docs/aws-sdk-http-async-rfc.md` for current design notes.

## Benchmark

Ten concurrent DynamoDB `Query` calls through the SDK on cold connections (an
empty pool), against a local TLS endpoint with 50 ms of latency and a real,
slow DNS server. My January 2026 stack: Ruby 3.4.8, aws-sdk-core 3.241.3,
async 2.35.3, async-http 0.94.0, net-http 0.9.1 and 0.1.0 of this gem, in
Docker on an arm64 laptop. Median wall-clock ms:

| DNS server answers after | threads + Net::HTTP | fibers + Net::HTTP | fibers + Net::HTTP, `Socket.tcp_fast_fallback = false` | fibers + this gem |
| --- | ---: | ---: | ---: | ---: |
| 1 ms | 69 | 94 | 70 | 69 |
| 5 ms | 71 | 136 | 71 | 70 |
| 20 ms | 84 | 238 | 85 | 87 |
| 100 ms | 172 | 630 | 175 | 178 |

Each cell is the mean of two runs, each the median of five fan-outs.

- **Pooled connections are unaffected.** With a filled pool and 0.1.1 or later
  of this gem, both transports take about 60 ms with fast or slow DNS.
- **Not version specific.** On Ruby 4.0.10 with 0.2.0 of this gem the 100 ms
  row is 174 / 630 / 176 / 175. The fibers cell varies with machine load
  (575–630).
- **630 ms, not 10 × 100 ms,** because only five of the ten calls open a
  connection. The others start late enough to reuse one.
- **Cold connections are common at low traffic.** The SDK pool drops sessions
  idle for more than 5 s (`http_idle_timeout`), and the regional DynamoDB name
  has a 5 s TTL.
- **A fix in Ruby is proposed:**
  [ruby/ruby#18370](https://github.com/ruby/ruby/pull/18370), open since
  August 2026.

The one-line fix has trade-offs of its own:

- It is process-wide: it turns Happy Eyeballs off by default for every socket.
- Under Async, lookups then go through Ruby’s `Resolv` instead of libc. On a
  dual-stack host `Resolv` asks for AAAA and then A, one after the other.
- On Ruby 4.0 that lookup is not covered by `http_open_timeout`: with a DNS
  server that never answers, a connect took 75 s to fail (Ruby 4.0.6).

The last two points apply to this gem as well: async-http resolves through
`Resolv` too.

### Run it yourself

The scripts are in [`benchmark/`](benchmark). They need no AWS account.

```sh
cd benchmark

# The Ruby bug without the SDK (Ruby >= 3.4)
ruby hev2_min.rb

# One row of the table (100 ms; REAL_DNS_MS=1, 5 or 20 for the others), on Ruby 4.0
# with current gems. It starts a slow DNS server inside a disposable container.
docker run --rm -v "$PWD:/w:ro" -e REAL_DNS_MS=100 ruby:4.0 ruby /w/repro.rb

# Without Docker: the slow resolver is simulated (see the header of repro.rb)
ruby repro.rb
```

`hev2_min.rb` opens five connections with `TCPSocket.new`, each with a
simulated 200 ms lookup. On Ruby 4.0.10 (macOS) that took 209 ms in threads
and 1021 ms in fibers. With `fast_fallback: false`, which is what
`Socket.tcp_fast_fallback = false` makes the default, the fibers took 202 ms;
in that row the lookup delay is a fiber sleep, because Ruby’s test hook does
not reach `Resolv`.

<details>
<summary>benchmark/hev2_min.rb</summary>

```ruby
# frozen_string_literal: true

# Minimal illustration of https://bugs.ruby-lang.org/issues/21270, without the AWS SDK. From benchmark/:  ruby hev2_min.rb
# Since Ruby 3.4, TCPSocket.new does Happy Eyeballs v2 and waits for its getaddrinfo(3) helper threads in a
# select(2) that bypasses the fiber scheduler: while a name resolves, no other fiber on that thread runs.
require 'bundler/inline'
gemfile do
  source 'https://rubygems.org'
  gem 'async'
end
require 'socket'

N = 5
DELAY_MS = 200 # per name resolution

def elapsed_ms
  started = Process.clock_gettime(Process::CLOCK_MONOTONIC, :float_millisecond)
  yield
  Process.clock_gettime(Process::CLOCK_MONOTONIC, :float_millisecond) - started
end

servers = [TCPServer.new('127.0.0.1', 0)] # "localhost" may resolve to either loopback address: listen on both
PORT = servers.first.addr[1]
servers << TCPServer.new('::1', PORT) if Socket.ip_address_list.any?(&:ipv6_loopback?)
servers.each { |server| Thread.new { loop { server.accept.close } } }
connect = ->(**options) { TCPSocket.new('localhost', PORT, **options).close }

# The slow resolver is simulated. With Happy Eyeballs, Ruby's own test hook makes the helper threads sleep before
# they report: 2n+1 ms on Ruby 3.4 and 4.0, n ms on Ruby 4.1, so keep the candidate that measures closest to DELAY_MS.
HAPPY = [(DELAY_MS - 1) / 2, DELAY_MS]
  .map { |n| { fast_fallback: true, test_mode_settings: { delay: { ipv4: n, ipv6: n } } } }
  .min_by { |options| (elapsed_ms { connect.call(**options) } - DELAY_MS).abs }
# Without Happy Eyeballs, TCPSocket.new resolves through the fiber scheduler, which that hook does not reach.
# There the same delay is a fiber sleep, so the row marked * cannot block the reactor by construction.
Async::Scheduler.prepend(Module.new do
  def address_resolve(hostname)
    sleep DELAY_MS / 1000.0
    super
  end
end)

lookup = elapsed_ms { connect.call(**HAPPY) }.round
puts RUBY_DESCRIPTION, "async #{Async::VERSION}, Socket.tcp_fast_fallback=#{Socket.tcp_fast_fallback}",
     "#{N} x TCPSocket.new('localhost', port); one of them alone, lookup delayed by the test hook, takes #{lookup} ms"
wall = elapsed_ms { Array.new(N) { Thread.new { connect.call(**HAPPY) } }.each(&:join) }
printf("%-32s wall %4d ms\n", 'threads, fast_fallback: true', wall)

rows = { 'fibers, fast_fallback: true' => HAPPY, 'fibers, fast_fallback: false *' => { fast_fallback: false } }
rows.each do |label, options|
  Sync do |task|
    late = 0.0 # the most a fiber that only sleeps 1 ms at a time was late
    probe = task.async { loop { late = [late, elapsed_ms { sleep 0.001 } - 1].max } }
    wall = elapsed_ms { Array.new(N) { task.async { connect.call(**options) } }.each(&:wait) }
    sleep 0.003 # lets the timer fiber wake up once more, so it also counts a delay that ended with the last connect
    printf("%-32s wall %4d ms; a 1 ms timer fiber was up to %3d ms late\n", label, wall, late)
  ensure
    probe&.stop
  end
end
puts '* lookup delay simulated by a fiber sleep in the scheduler (Fiber.scheduler.address_resolve)'
```

</details>

## Development

```bash
bundle install
# Do your development stuff.
bundle exec rake formatter
bundle exec rspec
bin/ci
```

### Release (maintainers)

Quick reference:

```bash
VERSION=0.2.1

# Build + push (after version bump + changelog)
gem build aws-sdk-http-async.gemspec
gem push "aws-sdk-http-async-${VERSION}.gem"

# Tag + push
git tag -a "v${VERSION}" -m "Release v${VERSION}"
git push origin main --tags
```

GitHub release (optional, via `gh`):

```bash
gh release create "v${VERSION}" \
  --title "v${VERSION}" \
  --generate-notes \
  "aws-sdk-http-async-${VERSION}.gem"
```

### Requirements

- Ruby 4.0+
- aws-sdk-core >= 3.241.0
- async >= 2.46.0
- async-http >= 0.105.0

No backwards compatibility is maintained for older Ruby/AWS SDK versions.

# Author

Author: [Thomas Witt](https://thomas-witt.com)
Github: <https://github.com/thomaswitt/aws-sdk-http-async>
