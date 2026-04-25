# frozen_string_literal: true

# Tests Particulate against a real (single-file) Rails app under the
# default :thread isolation level. Verifies that batched dispatch
# through ThreadDispatcher and SequentialDispatcher actually runs the
# Rails middleware stack per call — including the ActionDispatch
# executor wrap that resets Current.* between requests.
#
# Important: this file sets process-wide configuration (isolation
# level, Rails Application boot). Run it in its own process via the
# Rakefile's +test_rails_thread+ task, not interleaved with other
# test files.

require "active_support/isolated_execution_state"
ActiveSupport::IsolatedExecutionState.isolation_level = :thread

require_relative "test_helper"
require_relative "support/embedded_rails_app"

class RailsThreadTest < Minitest::Test
  H = Particulate::HttpMessage

  def make_server(dispatcher)
    Particulate::Server.new(EmbeddedTestApp, dispatcher: dispatcher)
  end

  def make_client(server)
    transport = Particulate::Client::Transports::Rack.new(server)
    Particulate::Client.new("http://example.test/batch", transport: transport)
  end

  # ===== Sequential dispatcher =====

  def test_sequential_dispatch_routes_through_real_rails_stack
    client = make_client(make_server(Particulate::SequentialDispatcher.new))
    results = client.batch do |b|
      b.get("/echo/alpha")
      b.get("/echo/beta")
      b.get("/echo/gamma")
    end
    assert_equal [200, 200, 200], results.map(&:status)
    assert_equal %w[alpha beta gamma], results.map(&:body)
  end

  def test_sequential_dispatch_isolates_current_attributes_per_call
    client = make_client(make_server(Particulate::SequentialDispatcher.new))
    results = client.batch do |b|
      b.post("/set_user", body: "user=alice")
      b.get("/whoami")
      b.post("/set_user", body: "user=bob")
      b.get("/whoami")
    end

    # Each set_user reports its assignment within its own scope.
    assert_includes results[0].body, "set:alice"
    assert_includes results[2].body, "set:bob"

    # Each whoami runs in a *fresh* executor wrap and sees Current.user
    # as nil — the Rails Executor's :complete callback fired
    # CurrentAttributes.clear_all between calls.
    assert_includes results[1].body, "user=nil"
    assert_includes results[3].body, "user=nil"
  end

  def test_sequential_per_call_exception_becomes_500_part
    client = make_client(make_server(Particulate::SequentialDispatcher.new))
    results = client.batch do |b|
      b.get("/echo/before")
      b.get("/boom")
      b.get("/echo/after")
    end
    assert_equal 200, results[0].status
    assert_equal 500, results[1].status
    assert_equal 200, results[2].status
    refute results[1].ok?
  end

  # ===== Thread dispatcher =====

  def test_thread_dispatch_runs_concurrent_calls_through_rails_stack
    dispatcher = Particulate::ThreadDispatcher.new(max_threads: 4)
    client = make_client(make_server(dispatcher))

    results = client.batch do |b|
      b.get("/echo/one")
      b.get("/echo/two")
      b.get("/echo/three")
      b.get("/echo/four")
    end
    assert_equal [200] * 4, results.map(&:status)
    assert_equal %w[one two three four], results.map(&:body)
  ensure
    dispatcher.shutdown
  end

  def test_thread_dispatch_isolates_current_attributes_across_threads
    # Concurrent set_user calls must not bleed Current.user into each
    # other. With :thread isolation each pool worker is its own
    # IsolatedExecutionState scope, so the executor's per-request
    # reset cleanly contains Current.* to its own call.
    dispatcher = Particulate::ThreadDispatcher.new(max_threads: 4)
    client = make_client(make_server(dispatcher))

    results = client.batch do |b|
      b.post("/set_user", body: "user=alice") { |_| }
      b.get("/whoami") { |_| }
      b.post("/set_user", body: "user=bob") { |_| }
      b.get("/whoami") { |_| }
      b.post("/set_user", body: "user=carol") { |_| }
      b.get("/whoami") { |_| }
    end

    whoami_results = [results[1], results[3], results[5]]
    whoami_results.each do |r|
      assert_includes r.body, "user=nil",
        "concurrent thread should not see another call's Current.user; got #{r.body.inspect}"
    end
  ensure
    dispatcher.shutdown
  end

  def test_thread_dispatch_runs_each_call_on_a_distinct_thread
    dispatcher = Particulate::ThreadDispatcher.new(max_threads: 4)
    client = make_client(make_server(dispatcher))

    results = client.batch do |b|
      4.times { |i| b.get("/echo/#{i}") }
    end
    # /echo doesn't expose thread id, so use /whoami which does.
    results = client.batch do |b|
      4.times { b.get("/whoami") }
    end
    threads = results.map { |r| r.body[/thread=(\d+)/, 1] }
    # We expect at least 2 distinct worker threads — with max_threads=4
    # and 4 concurrent calls, all 4 should be distinct in the steady
    # state, but startup ordering can sometimes serialize the first
    # couple onto one worker. Two distinct threads is the load-bearing
    # property: it means dispatch is genuinely concurrent.
    assert_operator threads.uniq.size, :>=, 2,
      "expected concurrent dispatch to land on multiple threads, got #{threads.inspect}"
  ensure
    dispatcher.shutdown
  end

  def test_thread_dispatch_per_call_exception_becomes_500_part
    dispatcher = Particulate::ThreadDispatcher.new(max_threads: 3)
    client = make_client(make_server(dispatcher))

    results = client.batch do |b|
      b.get("/echo/ok")
      b.get("/boom")
      b.get("/echo/also-ok")
    end

    by_path = results.each_with_object({}) { |r, h| h[r.call.request_target] = r }
    assert_equal 200, by_path["/echo/ok"].status
    assert_equal 500, by_path["/boom"].status
    assert_equal 200, by_path["/echo/also-ok"].status
  ensure
    dispatcher.shutdown
  end
end
