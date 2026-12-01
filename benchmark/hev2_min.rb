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
