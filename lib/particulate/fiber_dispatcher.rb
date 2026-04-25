# frozen_string_literal: true

require "async"
require "async/queue"
require "async/semaphore"

module Particulate
  # Concurrent dispatcher that runs each batch's jobs on cooperative
  # fibers under an Async reactor and yields each result in
  # completion order. Mirrors {ThreadDispatcher} structurally; the
  # difference is that fibers cost ~32 KB of stack each (vs ~1 MB
  # for threads) and cooperate via I/O yield points rather than
  # preemption.
  #
  # ==== Per-request reactor (the important behavioural property)
  #
  # The +FiberDispatcher+ instance itself is essentially stateless —
  # it holds nothing but the +max_concurrency+ knob. The reactor,
  # the +Async::Queue+ that ferries results, and the
  # +Async::Semaphore+ that caps fanout are *all created inside the
  # +Sync { ... }+ block on every single call to +#dispatch+*, and
  # torn down when that call returns.
  #
  # That means: when this dispatcher is shared across multiple
  # outer requests (e.g. mounted once in +Particulate::Middleware+
  # at boot and serving a Puma worker pool), **each outer request
  # gets its own reactor and its own semaphore**. Two Puma worker
  # threads handling concurrent batches do not contend on
  # +max_concurrency+ — they each get the full budget for their own
  # batch. The number is therefore a *per-batch* cap, not a
  # process-wide one.
  #
  # The operational consequence for AR pool sizing under Puma is:
  #
  #   ar_pool >= puma_max_threads * max_concurrency
  #
  # If you instead want a process-wide cap on in-flight sub-requests,
  # you have three options: live with the per-batch cap and size AR
  # accordingly, run on Falcon (where +Sync+ attaches to the ambient
  # process-wide scheduler), or use {ThreadDispatcher} (whose pool
  # *is* shared across calls).
  #
  # ==== Sync detection: Falcon vs Puma
  #
  # +Sync { ... }+ inherits the ambient +Fiber.scheduler+ when one
  # is installed (Falcon, or a process already configured for fiber
  # mode) and otherwise spins up a fresh +Async::Reactor+ scoped to
  # the call. The same dispatcher code therefore works in both
  # native-fiber-mode Falcon and just-in-time-reactor-on-Puma.
  #
  # ==== Per-request scoping (the safety property)
  #
  # By the time +#dispatch+ returns, every job has either reported a
  # result or surfaced a +StandardError+ via the worker's rescue.
  # The +Sync+ block tears down the reactor (when it owns one) on
  # exit, so no detached fibers outlive the request.
  #
  # ==== A note on Rails state isolation
  #
  # If the inner Rack app is a Rails app, fiber-mode dispatch
  # requires +ActiveSupport::IsolatedExecutionState.isolation_level+
  # to be set to +:fiber+ process-wide. Otherwise +Current.*+, AR
  # connection leases, and the executor active flag all collide
  # between concurrently-running fibers because they default to
  # per-thread storage. This is *not* enforced here — that decision
  # belongs to the host process. Set it in +config/boot.rb+ before
  # Rails is required.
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
