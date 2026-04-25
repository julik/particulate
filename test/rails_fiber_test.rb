# frozen_string_literal: true

# Tests Particulate against a real (single-file) Rails app under
# :fiber isolation. With +isolation_level = :fiber+ set process-wide,
# IsolatedExecutionState keys per-execution-context state on
# +Fiber.current+ instead of +Thread.current+. Each fiber spawned by
# FiberDispatcher therefore gets its own Current.* slot, AR
# connection lease, and executor active flag — even though all those
# fibers share the calling thread.
#
# Important: this file mutates a process-wide setting before booting
# Rails. Run it in its own process via the Rakefile's
# +test_rails_fiber+ task. Mixing with +rails_thread_test.rb+ in one
# process would cause one of the two to misbehave.

require "active_support/isolated_execution_state"
ActiveSupport::IsolatedExecutionState.isolation_level = :fiber

require_relative "test_helper"
require_relative "support/embedded_rails_app"

class RailsFiberTest < Minitest::Test
  H = Particulate::HttpMessage

  def make_server(dispatcher)
    Particulate::Server.new(EmbeddedTestApp, dispatcher: dispatcher)
  end

  def make_client(server)
    transport = Particulate::Client::Transports::Rack.new(server)
    Particulate::Client.new("http://example.test/batch", transport: transport)
  end

  def test_isolation_level_is_actually_fiber
    # Sanity-check: if some other code set this back to :thread, the
    # rest of this file's claims fall over. Catch that early.
    assert_equal :fiber,
      ActiveSupport::IsolatedExecutionState.instance_variable_get(:@isolation_level),
      "isolation_level must be :fiber for this file's tests to be meaningful"
  end

  def test_fiber_dispatch_routes_through_real_rails_stack
    client = make_client(make_server(Particulate::FiberDispatcher.new(max_concurrency: 4)))
    results = client.batch do |b|
      b.get("/echo/alpha")
      b.get("/echo/beta")
      b.get("/echo/gamma")
    end
    assert_equal [200, 200, 200], results.map(&:status)
    assert_equal %w[alpha beta gamma], results.map(&:body)
  end

  def test_fiber_dispatch_isolates_current_attributes_per_call
    # Each fiber gets its own IsolatedExecutionState slot. The Rails
    # Executor's :complete callback fires CurrentAttributes.clear_all
    # within that slot — so concurrent fibers never see each other's
    # Current.user.
    client = make_client(make_server(Particulate::FiberDispatcher.new(max_concurrency: 4)))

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
        "concurrent fiber should not see another call's Current.user; got #{r.body.inspect}"
    end
  end

  def test_fiber_dispatch_runs_each_call_on_a_distinct_fiber
    client = make_client(make_server(Particulate::FiberDispatcher.new(max_concurrency: 4)))

    results = client.batch do |b|
      4.times { b.get("/whoami") }
    end
    fibers = results.map { |r| r.body[/fiber=(\d+)/, 1] }
    assert_operator fibers.uniq.size, :>=, 2,
      "expected concurrent fiber dispatch to land on multiple fibers, got #{fibers.inspect}"
  end

  def test_fiber_dispatch_runs_calls_on_one_thread
    # The companion property to "distinct fibers": with FiberDispatcher
    # under a JIT reactor on the calling thread, every sub-request
    # runs cooperatively on the same OS thread.
    client = make_client(make_server(Particulate::FiberDispatcher.new(max_concurrency: 4)))

    results = client.batch do |b|
      4.times { b.get("/whoami") }
    end
    threads = results.map { |r| r.body[/thread=(\d+)/, 1] }
    assert_equal 1, threads.uniq.size,
      "fiber-mode dispatch should multiplex on a single thread; saw #{threads.inspect}"
  end

  def test_fiber_dispatch_per_call_exception_becomes_500_part
    dispatcher = Particulate::FiberDispatcher.new(max_concurrency: 3)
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
  end
end
