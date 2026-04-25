# frozen_string_literal: true

# Drives the embedded Rails app, served by a real Puma subprocess
# configured with +isolation_level = :fiber+ at boot, with batches
# sent over real HTTP. Inside the subprocess, the FiberDispatcher
# opens a +Sync { ... }+ block per batch — which spins up a JIT
# Async::Reactor scoped to the single Puma request handler that
# called +Server#call+. That is the load-bearing claim of the
# puma-dispatch supplement: a fiber dispatcher works on Puma so
# long as +isolation_level+ is set per-process at boot.

require_relative "test_helper"
require_relative "support/server_subprocess"

class RailsFiberHttpTest < Minitest::Test
  include ServerSubprocess::Helper
  use_subprocess mode: :fiber

  def make_client
    Particulate::Client.new("#{server_url}/batch")
  end

  def test_routes_through_real_rails_stack_over_http
    client = make_client
    results = client.batch do |b|
      b.get("/echo/alpha")
      b.get("/echo/beta")
      b.get("/echo/gamma")
    end
    assert_equal [200, 200, 200], results.map(&:status)
    assert_equal %w[alpha beta gamma], results.map(&:body)
  end

  def test_isolates_current_attributes_per_call
    # With isolation_level=:fiber set in the subprocess, every fiber
    # spawned by FiberDispatcher gets its own IsolatedExecutionState
    # slot. The Rails Executor's :complete callback fires inside that
    # slot, so concurrent fibers never see each other's Current.user.
    client = make_client
    results = client.batch do |b|
      b.post("/set_user", body: "user=alice") { |_| }
      b.get("/whoami") { |_| }
      b.post("/set_user", body: "user=bob") { |_| }
      b.get("/whoami") { |_| }
      b.post("/set_user", body: "user=carol") { |_| }
      b.get("/whoami") { |_| }
    end

    [results[1], results[3], results[5]].each do |r|
      assert_includes r.body, "user=nil",
        "concurrent fiber-dispatched call leaked Current.user; got #{r.body.inspect}"
    end
  end

  def test_runs_each_call_on_a_distinct_fiber
    client = make_client
    results = client.batch do |b|
      4.times { b.get("/whoami") }
    end
    fibers = results.map { |r| r.body[/fiber=(\d+)/, 1] }
    assert_operator fibers.uniq.size, :>=, 2,
      "expected FiberDispatcher to land each call on its own fiber, got #{fibers.inspect}"
  end

  def test_runs_calls_on_one_thread_inside_the_puma_worker
    # Companion to the distinct-fibers property: under the JIT
    # reactor, every sub-request inside a single batch multiplexes on
    # one Puma worker thread.
    client = make_client
    results = client.batch do |b|
      4.times { b.get("/whoami") }
    end
    threads = results.map { |r| r.body[/thread=(\d+)/, 1] }
    assert_equal 1, threads.uniq.size,
      "fiber-mode dispatch should multiplex on a single thread; saw #{threads.inspect}"
  end

  def test_per_call_exception_becomes_500_part
    client = make_client
    results = client.batch do |b|
      b.get("/echo/before")
      b.get("/boom")
      b.get("/echo/after")
    end
    by_path = results.each_with_object({}) { |r, h| h[r.call.request_target] = r }
    assert_equal 200, by_path["/echo/before"].status
    assert_equal 500, by_path["/boom"].status
    assert_equal 200, by_path["/echo/after"].status
  end
end
