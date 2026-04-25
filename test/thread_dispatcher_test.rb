# frozen_string_literal: true

require_relative "test_helper"
require_relative "dispatcher_contract"
require "concurrent-ruby"

class ThreadDispatcherTest < Minitest::Test
  include DispatcherContract

  def dispatcher
    @dispatcher ||= Particulate::ThreadDispatcher.new(max_threads: 4)
  end

  def teardown
    @dispatcher&.shutdown
  end

  # Threaded dispatcher yields in completion order, not submission.
  def order
    :completion
  end

  def test_runs_jobs_off_calling_thread
    calling = Thread.current
    seen = nil
    dispatcher.dispatch([-> { seen = Thread.current }]) { |_| }
    refute_equal calling, seen
  end

  def test_runs_jobs_concurrently_up_to_max_threads
    barrier = Concurrent::CyclicBarrier.new(4)
    # If the dispatcher serializes jobs, the barrier never trips and
    # we time out. With max_threads: 4 they all enter the barrier at
    # once.
    dispatcher.dispatch(Array.new(4) { -> { barrier.wait(2) } }) { |_| }
    assert_equal 0, barrier.number_waiting,
      "barrier should have released cleanly with 4 concurrent jobs"
  end

  def test_caps_concurrency_at_max_threads
    d = Particulate::ThreadDispatcher.new(max_threads: 2)
    in_flight = Concurrent::AtomicFixnum.new(0)
    high_water = Concurrent::AtomicFixnum.new(0)

    jobs = Array.new(8) do
      lambda do
        n = in_flight.increment
        loop do
          break if high_water.value >= n
          high_water.update { |old| (old < n) ? n : old }
        end
        sleep 0.01
        in_flight.decrement
      end
    end

    d.dispatch(jobs) { |_| }
    d.shutdown

    # With max_threads: 2 we should never see more than 2 in flight.
    assert_operator high_water.value, :<=, 2
    assert_operator high_water.value, :>=, 1
  end

  def test_dispatch_waits_for_all_jobs_before_returning
    completed = Concurrent::AtomicFixnum.new(0)
    jobs = Array.new(10) do |i|
      lambda do
        sleep(0.001 * (10 - i)) # later submissions finish faster
        completed.increment
        i
      end
    end

    dispatcher.dispatch(jobs) { |_| }
    assert_equal 10, completed.value,
      "dispatch must not return until every job has terminated"
  end

  def test_drains_pending_work_when_consumer_yield_raises
    completed = Concurrent::AtomicFixnum.new(0)
    jobs = Array.new(5) { ->(_ = nil) { sleep(0.01); completed.increment; :ok } }

    error = assert_raises(RuntimeError) do
      seen = 0
      dispatcher.dispatch(jobs) do |_|
        seen += 1
        raise "consumer aborted" if seen == 2
      end
    end
    assert_equal "consumer aborted", error.message

    # Even though we raised on the second yield, every submitted job
    # had to terminate before dispatch returned.
    assert_equal 5, completed.value,
      "all submitted jobs must terminate before dispatch returns, even on consumer error"
  end

  def test_propagates_first_job_exception_after_draining
    started = Concurrent::AtomicFixnum.new(0)
    jobs = [
      -> { started.increment; sleep(0.02); :a },
      -> { started.increment; raise "boom" },
      -> { started.increment; sleep(0.01); :c }
    ]
    error = assert_raises(RuntimeError) do
      dispatcher.dispatch(jobs) { |_| }
    end
    assert_equal "boom", error.message
    assert_equal 3, started.value, "all jobs must run before exception propagates"
  end

  def test_uses_injected_pool_and_does_not_shut_it_down
    pool = Concurrent::FixedThreadPool.new(2)
    d = Particulate::ThreadDispatcher.new(pool: pool)
    d.dispatch([-> { :ok }]) { |_| }
    d.shutdown # no-op for injected pool

    refute pool.shutdown?, "injected pool's lifecycle is the caller's responsibility"
    pool.shutdown
    pool.wait_for_termination
  end

  def test_owned_pool_is_shut_down_on_shutdown
    d = Particulate::ThreadDispatcher.new(max_threads: 2)
    d.dispatch([-> { :ok }]) { |_| }
    d.shutdown
    # Concurrent::FixedThreadPool exposes #shutdown? after termination.
    assert d.instance_variable_get(:@pool).shutdown?
  end

  def test_rejects_invalid_max_threads
    assert_raises(ArgumentError) { Particulate::ThreadDispatcher.new(max_threads: 0) }
  end
end
