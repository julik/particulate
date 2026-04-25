# frozen_string_literal: true

module Particulate
  # Async-map strategy used by {Server} to fan a batch out into per-call
  # invocations. The contract:
  #
  #   dispatcher.dispatch(jobs) { |result| ... }
  #
  # - +jobs+ is an Enumerable of objects responding to +#call+ with no
  #   arguments.
  # - The dispatcher invokes +job.call+ for each entry in +jobs+.
  # - The block is yielded the return value of each invocation, exactly
  #   once per job.
  # - The order of yields is dispatcher-defined: SequentialDispatcher
  #   yields in submission order; future concurrent dispatchers
  #   (ThreadDispatcher, FiberDispatcher) will yield in completion
  #   order.
  # - Without a block, +#dispatch+ returns an Enumerator.
  # - Per-job exception handling is the *caller's* responsibility — the
  #   job itself should rescue if it wants isolation. A dispatcher does
  #   not swallow exceptions; it propagates them, where they will
  #   typically abort iteration.
  #
  # SequentialDispatcher invokes each job on the calling thread, in
  # submission order, with no concurrency. It imposes no thread- or
  # fiber-safety requirements on the inner Rack app and is the default.
  class SequentialDispatcher
    def dispatch(jobs)
      return enum_for(:dispatch, jobs) unless block_given?

      jobs.each { |job| yield job.call }
    end
  end
end
