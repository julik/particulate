# frozen_string_literal: true

require "concurrent-ruby"

module Particulate
  # Concurrent dispatcher: runs each batch's jobs on a fixed-size thread
  # pool and yields each result in completion order.
  #
  # Per-request scoping is the load-bearing property here. Every call to
  # +#dispatch+ submits all jobs, waits until every one of them has
  # terminated (either by returning a value or by rescuing a
  # StandardError), and only then returns. There are no detached
  # workers still running our business after dispatch returns. This
  # holds even if the consumer block raises mid-iteration: we keep
  # draining the result queue so that all in-flight jobs surface,
  # then re-raise whatever came up.
  #
  # The worker callable rescues StandardError to guarantee the result
  # queue receives exactly one item per submitted job. That is the
  # contract anchor: +#dispatch+ pops N items for N jobs, and never
  # blocks forever waiting for a missing one.
  #
  # In the typical Server::Body usage, +Server#dispatch_part+ already
  # rescues per-call exceptions and produces a 500 multipart part.
  # The worker rescue here is defense in depth for catastrophic
  # paths (e.g. response encoding bugs).
  class ThreadDispatcher
    # @param max_threads [Integer] size of the auto-created
    #   FixedThreadPool. Ignored when +pool:+ is given.
    # @param pool [Concurrent::ExecutorService, nil] inject your own
    #   pool — useful for sharing one pool across multiple servers in
    #   the same process. The injected pool is *not* shut down by us;
    #   the caller owns its lifecycle.
    def initialize(max_threads: 5, pool: nil)
      if pool
        @pool = pool
        @owned_pool = false
      else
        raise ArgumentError, "max_threads must be >= 1" if max_threads < 1
        @pool = Concurrent::FixedThreadPool.new(max_threads)
        @owned_pool = true
      end
    end

    def dispatch(jobs)
      return enum_for(:dispatch, jobs) unless block_given?

      queue = Thread::Queue.new
      submitted = 0
      submission_error = nil

      # Iterate jobs lazily — each post happens as the source
      # enumerable yields the next job. Pool workers can therefore
      # start on early jobs while later ones are still being
      # produced (e.g. by an in-progress multipart split).
      begin
        jobs.each do |job|
          submitted += 1
          @pool.post do
            queue << [:ok, job.call]
          rescue StandardError => e
            queue << [:err, e]
          end
        end
      rescue StandardError => e
        submission_error = e
      end

      return if submitted.zero? && submission_error.nil?

      yield_error = nil
      pending_error = nil

      submitted.times do
        tag, payload = queue.pop

        # Once a yield has raised (e.g. EPIPE from the Rack stream),
        # stop yielding — but keep draining the queue so workers can
        # surface their results and we honor the per-request scoping
        # guarantee.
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

    # Shut the auto-created pool down. No-op for an injected pool —
    # the caller owns its lifecycle.
    def shutdown
      return unless @owned_pool
      @pool.shutdown
      @pool.wait_for_termination
    end
  end
end
