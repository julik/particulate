# frozen_string_literal: true

require_relative "test_helper"
require_relative "dispatcher_contract"
require "async"

class FiberDispatcherTest < Minitest::Test
  include DispatcherContract

  def dispatcher
    @dispatcher ||= Particulate::FiberDispatcher.new(max_concurrency: 4)
  end

  def order
    :completion
  end

  def test_jobs_run_inside_a_reactor
    seen_scheduler = nil
    seen_in_task = nil
    dispatcher.dispatch([-> {
      seen_scheduler = Fiber.scheduler
      seen_in_task = Async::Task.current?
    }]) { |_| }
    refute_nil seen_scheduler, "Sync should install a Fiber.scheduler for the duration of the job"
    assert seen_in_task, "the job runs inside an Async::Task"
  end

  def test_yields_cooperatively_when_jobs_perform_io
    # Three "I/O" sleeps run cooperatively under one thread. Sequentially
    # this would be ~150 ms; under the fiber scheduler all three sleeps
    # overlap and we finish in roughly 50 ms.
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    dispatcher.dispatch([
      -> { sleep 0.05 },
      -> { sleep 0.05 },
      -> { sleep 0.05 }
    ]) { |_| }
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
    assert elapsed < 0.12,
      "expected cooperative I/O to overlap, took #{(elapsed * 1000).round} ms"
  end

  def test_caps_concurrency_at_max
    d = Particulate::FiberDispatcher.new(max_concurrency: 2)
    in_flight = 0
    high_water = 0

    jobs = Array.new(8) do
      lambda do
        in_flight += 1
        high_water = in_flight if in_flight > high_water
        sleep 0.005
        in_flight -= 1
      end
    end

    d.dispatch(jobs) { |_| }
    assert_operator high_water, :<=, 2
    assert_operator high_water, :>=, 1
  end

  def test_dispatch_waits_for_every_job_to_terminate
    completed = 0
    jobs = Array.new(10) do |i|
      lambda do
        sleep(0.001 * (10 - i))
        completed += 1
        i
      end
    end
    dispatcher.dispatch(jobs) { |_| }
    assert_equal 10, completed,
      "dispatch must not return until every fiber has terminated"
  end

  def test_drains_pending_work_when_consumer_yield_raises
    completed = 0
    jobs = Array.new(5) do
      lambda do
        sleep 0.005
        completed += 1
        :ok
      end
    end

    error = assert_raises(RuntimeError) do
      seen = 0
      dispatcher.dispatch(jobs) do |_|
        seen += 1
        raise "consumer aborted" if seen == 2
      end
    end
    assert_equal "consumer aborted", error.message
    assert_equal 5, completed,
      "all submitted fibers must terminate before dispatch returns, even on consumer error"
  end

  def test_propagates_first_job_exception_after_draining
    started = 0
    jobs = [
      -> { started += 1; sleep(0.01); :a },
      -> { started += 1; raise "boom" },
      -> { started += 1; sleep(0.005); :c }
    ]
    error = assert_raises(RuntimeError) do
      dispatcher.dispatch(jobs) { |_| }
    end
    assert_equal "boom", error.message
    assert_equal 3, started, "all fibers must run before exception propagates"
  end

  def test_rejects_invalid_max_concurrency
    assert_raises(ArgumentError) { Particulate::FiberDispatcher.new(max_concurrency: 0) }
  end

  def test_reuses_ambient_reactor_when_one_exists
    # When the host process already runs a Fiber.scheduler (Falcon, or
    # any process that has set up Async beforehand), Sync inside the
    # dispatcher should reuse it rather than spinning up a fresh one.
    outer_scheduler = nil
    inner_scheduler = nil
    Sync do
      outer_scheduler = Fiber.scheduler
      Particulate::FiberDispatcher.new.dispatch([-> { inner_scheduler = Fiber.scheduler }]) { |_| }
    end
    refute_nil outer_scheduler
    assert_same outer_scheduler, inner_scheduler,
      "FiberDispatcher should attach to the ambient scheduler instead of creating a new one"
  end
end
