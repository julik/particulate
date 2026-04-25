# frozen_string_literal: true

require "async"
require "async/queue"
require "async/semaphore"

module Particulate
  # Concurrent dispatcher that runs each batch's jobs on cooperative
  # fibers under an Async reactor and yields each result in completion
  # order. Mirrors {ThreadDispatcher} structurally; the difference is
  # that fibers cost ~32 KB of stack each (vs ~1 MB for threads) and
  # cooperate via I/O yield points rather than preemption.
  #
  # The dispatcher uses +Sync { ... }+, which inherits the ambient
  # +Fiber.scheduler+ when one is installed (Falcon, or a process
  # already configured for fiber mode) and otherwise spins up a fresh
  # +Async::Reactor+ scoped to the call. The same code therefore
  # works on Falcon (native fiber mode) and on Puma (just-in-time
  # reactor per request).
  #
  # Per-request scoping is the load-bearing property: by the time
  # +#dispatch+ returns, every job has either reported a result or
  # surfaced a +StandardError+ via the worker's rescue. The Sync
  # block then tears down the reactor (when it owns one), so no
  # detached fibers outlive the request.
  #
  # ==== A note on Rails state isolation
  #
  # If the inner Rack app is a Rails app, fiber-mode dispatch
  # requires +ActiveSupport::IsolatedExecutionState.isolation_level+
  # to be set to +:fiber+ process-wide. Otherwise +Current.*+,
  # AR connection leases, and the executor active flag will all
  # collide between concurrently-running fibers because they default
  # to per-thread storage. This is *not* enforced here — that
  # decision belongs to the host process. See the supplementary
  # plans for the gory details.
  class FiberDispatcher
    DEFAULT_MAX_CONCURRENCY = 25

    # @param max_concurrency [Integer] cap on the number of fibers
    #   running simultaneously inside a single dispatch call.
    def initialize(max_concurrency: DEFAULT_MAX_CONCURRENCY)
      raise ArgumentError, "max_concurrency must be >= 1" if max_concurrency < 1
      @max_concurrency = max_concurrency
    end

    def dispatch(jobs)
      return enum_for(:dispatch, jobs) unless block_given?

      Sync do |parent_task|
        queue = Async::Queue.new
        semaphore = Async::Semaphore.new(@max_concurrency, parent: parent_task)
        submitted = 0
        submission_error = nil

        # Lazy iteration: each fiber is spawned as the source
        # enumerable yields its next job. The first fibers can
        # therefore start running before later parts of a streaming
        # multipart body have even been decoded.
        begin
          jobs.each do |job|
            submitted += 1
            semaphore.async do
              queue.enqueue([:ok, job.call])
            rescue StandardError => e
              queue.enqueue([:err, e])
            end
          end
        rescue StandardError => e
          submission_error = e
        end

        next if submitted.zero? && submission_error.nil?

        yield_error = nil
        pending_error = nil

        submitted.times do
          tag, payload = queue.dequeue

          # Once a yield has raised, stop yielding — but keep
          # dequeuing so every spawned fiber gets to surface its
          # result and the per-request scoping guarantee holds.
          next if yield_error

          case tag
          when :ok
            begin
              yield payload
            rescue StandardError => e
              yield_error = e
            end
          when :err
            pending_error ||= payload
          end
        end

        raise yield_error if yield_error
        raise submission_error if submission_error
        raise pending_error if pending_error
      end
    end
  end
end
