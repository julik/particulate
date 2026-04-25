# frozen_string_literal: true

# Shared assertions every dispatcher implementation must satisfy. Mix
# this module into a Minitest::Test subclass and define +#dispatcher+ to
# return a fresh instance under test. Order-sensitive assertions stay
# behind the +#order+ method so completion-order dispatchers can opt
# into looser checks.
module DispatcherContract
  # +:submission+ for dispatchers that yield in submission order;
  # +:completion+ for dispatchers that yield in completion order. Test
  # subclasses override.
  def order
    :submission
  end

  def test_dispatch_invokes_each_job_exactly_once
    invocations = []
    jobs = (0...5).map { |i| -> { invocations << i; i } }
    results = []
    dispatcher.dispatch(jobs) { |r| results << r }
    assert_equal 5, invocations.size
    assert_equal [0, 1, 2, 3, 4], invocations.sort
    assert_equal [0, 1, 2, 3, 4], results.sort
  end

  def test_dispatch_yields_in_submission_order_when_applicable
    skip unless order == :submission
    results = []
    jobs = (0...5).map { |i| -> { i } }
    dispatcher.dispatch(jobs) { |r| results << r }
    assert_equal [0, 1, 2, 3, 4], results
  end

  def test_dispatch_returns_enumerator_when_no_block
    jobs = [-> { :a }, -> { :b }, -> { :c }]
    enum = dispatcher.dispatch(jobs)
    assert_kind_of Enumerator, enum
    collected = enum.to_a
    if order == :submission
      assert_equal %i[a b c], collected
    else
      assert_equal %i[a b c].sort, collected.sort
    end
  end

  def test_dispatch_with_empty_jobs_yields_nothing
    seen = false
    dispatcher.dispatch([]) { |_| seen = true }
    refute seen
  end

  def test_dispatch_propagates_job_exceptions_to_caller
    jobs = [-> { :ok }, -> { raise "boom" }, -> { :unreached }]
    error = assert_raises(RuntimeError) do
      dispatcher.dispatch(jobs) { |_| }
    end
    assert_equal "boom", error.message
  end

  def test_dispatch_passes_each_result_through_unchanged
    payload = {x: 1, y: [2, 3]}
    jobs = [-> { payload }]
    seen = nil
    dispatcher.dispatch(jobs) { |r| seen = r }
    assert_same payload, seen
  end
end
