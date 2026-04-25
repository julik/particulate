# frozen_string_literal: true

require_relative "test_helper"

# Pin the streaming-client property: callbacks fire progressively
# as the server flushes each part to the wire, NOT in one batch
# after the full response has been buffered. With the in-process
# Rack transport driving a real Particulate::Server backed by a
# concurrent dispatcher, we can observe the actual ordering by
# instrumenting the inner app to record when each call completes
# vs. when the callback fires.
class ClientStreamingTest < Minitest::Test
  H = Particulate::HttpMessage

  # Inner app whose latency we control per path. /slow takes 50ms,
  # /fast finishes immediately, /medium 20ms.
  class TimedApp
    def initialize
      @completion_log = Concurrent::Array.new
    end

    attr_reader :completion_log

    def call(env)
      path = env["PATH_INFO"]
      case path
      when "/slow"
        sleep 0.05
      when "/medium"
        sleep 0.02
      end
      @completion_log << [path, monotonic_now]
      [200, {"content-type" => "text/plain"}, ["done:#{path}"]]
    end

    def monotonic_now
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end
  end

  def setup
    @inner = TimedApp.new
    @dispatcher = Particulate::ThreadDispatcher.new(max_threads: 4)
    @server = Particulate::Server.new(@inner, dispatcher: @dispatcher)
    @transport = Particulate::Client::Transports::Rack.new(@server)
    @client = Particulate::Client.new("http://example.test/batch", transport: @transport)
  end

  def teardown
    @dispatcher&.shutdown
  end

  def test_callbacks_fire_in_completion_order_as_parts_land
    # Three calls — /fast finishes first, /medium second, /slow last.
    # Under threaded dispatch, parts are flushed to the wire in
    # completion order. The streaming client decodes each part as
    # it arrives, so callback fires reflect that order.
    callback_order = Concurrent::Array.new

    @client.batch do |b|
      b.get("/slow")   { |r| callback_order << [:slow, r.body] }
      b.get("/fast")   { |r| callback_order << [:fast, r.body] }
      b.get("/medium") { |r| callback_order << [:medium, r.body] }
    end

    assert_equal 3, callback_order.size
    paths = callback_order.map(&:first)
    assert_equal %i[fast medium slow], paths,
      "expected callbacks to fire in completion order; got #{paths.inspect}"
    callback_order.each { |kind, body| assert_includes body, kind.to_s }
  end

  def test_fast_callback_fires_before_slow_completes_when_a_third_part_lands_between_them
    # Each part can only be yielded by the streaming decoder once
    # the *next* part's leading boundary arrives — that is what
    # delimits the previous part's body in the multipart wire
    # format. So with two parts (fast + slow), the fast callback
    # can't fire until slow's chunk arrives, which is when slow
    # completes; the streaming benefit is degenerate for that
    # specific shape.
    #
    # With three parts where fast and medium both finish well
    # before slow, the picture lights up: fast's callback fires
    # when medium's chunk lands (at ~20 ms), and that is well
    # before /slow completes (~50 ms). This is the property
    # streaming actually provides.
    #
    # A future Content-Length-aware decoder could yield each part
    # as soon as its declared bytes arrive, without waiting for
    # the next boundary, eliminating the one-part lag entirely.
    fast_callback_time = nil

    @client.batch do |b|
      b.get("/slow")   { |_| }
      b.get("/medium") { |_| }
      b.get("/fast")   { |_| fast_callback_time = Process.clock_gettime(Process::CLOCK_MONOTONIC) }
    end

    slow_completion_time = @inner.completion_log.find { |path, _| path == "/slow" }&.last
    refute_nil slow_completion_time
    refute_nil fast_callback_time

    assert_operator fast_callback_time, :<, slow_completion_time,
      "fast callback should have fired before /slow completed; " \
      "fast=#{fast_callback_time}, slow_done=#{slow_completion_time}"
  end

  def test_results_array_is_in_submission_order_regardless_of_arrival
    # The Array<Result> returned from #batch correlates by Content-ID,
    # so it stays in submission order even when callbacks fired in a
    # different order.
    results = @client.batch do |b|
      b.get("/slow")
      b.get("/fast")
      b.get("/medium")
    end

    assert_equal 3, results.size
    assert_includes results[0].body, "slow"
    assert_includes results[1].body, "fast"
    assert_includes results[2].body, "medium"
  end

  def test_streams_through_real_buffered_body_too
    # Sanity: when the server uses a sequential dispatcher (so the
    # response body is yielded in submission order, not completion
    # order), callbacks still fire correctly — they just match
    # submission order.
    server = Particulate::Server.new(@inner, dispatcher: Particulate::SequentialDispatcher.new)
    client = Particulate::Client.new(
      "http://example.test/batch",
      transport: Particulate::Client::Transports::Rack.new(server)
    )

    order = []
    client.batch do |b|
      b.get("/medium") { |r| order << r.body }
      b.get("/fast")   { |r| order << r.body }
      b.get("/slow")   { |r| order << r.body }
    end
    assert_equal %w[done:/medium done:/fast done:/slow], order
  end
end
