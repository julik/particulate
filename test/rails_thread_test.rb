# frozen_string_literal: true

# Drives the embedded Rails app, served by a real Puma subprocess
# under the default :thread isolation level, with batches sent over
# real HTTP. The subprocess owns the +ThreadDispatcher+ choice; the
# test process is a vanilla HTTP client.

require_relative "test_helper"
require_relative "support/server_subprocess"

class RailsThreadHttpTest < Minitest::Test
  include ServerSubprocess::Helper
  use_subprocess mode: :thread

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
    # Each batched sub-request runs through the Rails Executor, which
    # clears CurrentAttributes on :complete. With ThreadDispatcher
    # under default :thread isolation, every concurrent call lives in
    # its own per-thread state, so /whoami never observes user= from
    # an interleaved /set_user.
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
        "concurrent thread-dispatched call leaked Current.user; got #{r.body.inspect}"
    end
  end

  def test_runs_each_call_on_a_distinct_thread
    client = make_client
    results = client.batch do |b|
      4.times { b.get("/whoami") }
    end
    threads = results.map { |r| r.body[/thread=(\d+)/, 1] }
    assert_operator threads.uniq.size, :>=, 2,
      "expected concurrent ThreadDispatcher to land on multiple threads, got #{threads.inspect}"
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
