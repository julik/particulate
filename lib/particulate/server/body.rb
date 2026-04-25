# frozen_string_literal: true

module Particulate
  class Server
    # Rack response body that yields one multipart part per dispatched
    # call, then the closing delimiter.
    #
    # The Body builds a list of self-contained job lambdas — one per
    # incoming part — and hands them to the configured dispatcher. The
    # dispatcher decides how the jobs run (sequential, threaded, fiber);
    # the Body just yields each result the dispatcher hands back as a
    # multipart chunk.
    #
    # Because we don't set a Content-Length on the outer response,
    # Rack-compatible servers (Puma, Falcon, etc.) apply
    # Transfer-Encoding: chunked automatically — each chunk we yield
    # from #each lands on the wire as its own HTTP/1.1 chunk.
    class Body
      include Enumerable

      def initialize(raw_parts:, encoder:, base_uuid:, dispatcher:, dispatch_proc:)
        @raw_parts = raw_parts
        @encoder = encoder
        @base_uuid = base_uuid
        @dispatcher = dispatcher
        @dispatch_proc = dispatch_proc
      end

      def each
        return enum_for(:each) unless block_given?

        @dispatcher.dispatch(jobs) do |index, embedded|
          yield @encoder.encode_part(
            content_id: Protocol.format_response_content_id(@base_uuid, index),
            embedded_message: embedded
          )
        end
        yield @encoder.close_delimiter
      end

      # Rack contract: bodies may respond to #close for resource cleanup.
      # We allocate no per-body resources, so this is a no-op.
      def close
      end

      private

      # Build one job per incoming part. Each job, when invoked, dispatches
      # into the inner Rack app and returns [index, embedded_response_bytes].
      # Per-call exception isolation (turning errors into 500 parts) lives
      # inside +@dispatch_proc+, not here — so the dispatcher itself never
      # sees a raised exception in normal operation.
      def jobs
        @raw_parts.each_with_index.map do |raw, positional_index|
          index = raw.call_index || positional_index
          dispatch = @dispatch_proc
          -> { [index, dispatch.call(raw, index)] }
        end
      end
    end
  end
end
