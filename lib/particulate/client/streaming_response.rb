# frozen_string_literal: true

module Particulate
  class Client
    # The shape transports return to the client. +status+ and
    # +headers+ are eagerly available; +body_chunks+ is an
    # Enumerator over String chunks lazily produced as the
    # underlying transport reads them off the wire (or off an
    # in-process Rack body). Iterating it consumes the response;
    # the Client feeds each chunk through the streaming decoder so
    # per-call callbacks fire as parts land rather than after the
    # full response is buffered.
    class StreamingResponse
      attr_reader :status, :headers, :body_chunks

      def initialize(status:, headers:, body_chunks:)
        @status = status
        @headers = headers
        @body_chunks = body_chunks
      end

      # Convenience: pull the +multipart/mixed+ boundary out of the
      # response Content-Type. Returns nil if the header is missing
      # or non-multipart.
      def boundary
        Protocol.extract_boundary(headers["content-type"] || headers["Content-Type"])
      end
    end
  end
end
