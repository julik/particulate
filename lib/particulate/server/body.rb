# frozen_string_literal: true

module Particulate
  class Server
    # Rack response body that yields one multipart part per dispatched
    # call, then the closing delimiter.
    #
    # Pull-based: the body wraps a lazy Enumerator over decoded parts
    # (a stream of {MultipartDecoder::RawPart} or
    # {MultipartDecoder::PartError}). For each part, it builds a job
    # lambda and hands the lambda to the dispatcher. Under concurrent
    # dispatchers (Thread / Fiber) the dispatcher submits each job to
    # its worker pool as it arrives — pool workers can therefore start
    # on part 0 while we're still finding boundary delimiters for
    # part 5. Sequential dispatch falls out of the same code: each
    # job runs on the calling thread before the next is pulled.
    #
    # Because we don't set a Content-Length on the outer response,
    # Rack-compatible servers (Puma, Falcon, etc.) apply
    # Transfer-Encoding: chunked automatically — each chunk we yield
    # from #each lands on the wire as its own HTTP/1.1 chunk.
    class Body
      include Enumerable

      def initialize(parts_iterator:, encoder:, base_uuid:, dispatcher:, dispatch_proc:)
        @parts_iterator = parts_iterator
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

      # Rack contract: bodies may respond to #close for resource
      # cleanup. We allocate no per-body resources, so this is a
      # no-op.
      def close
      end

      private

      # Lazy stream of job lambdas. Each lambda, when invoked by the
      # dispatcher's worker, calls dispatch_proc with the part and
      # its positional index, returning [response_index,
      # embedded_response_bytes].
      def jobs
        Enumerator.new do |y|
          @parts_iterator.each_with_index do |part_or_error, positional_index|
            dispatch = @dispatch_proc
            y << -> { dispatch.call(part_or_error, positional_index) }
          end
        end
      end
    end
  end
end
