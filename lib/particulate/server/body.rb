# frozen_string_literal: true

module Particulate
  class Server
    # Rack response body that yields one multipart part per dispatched
    # call, then the closing delimiter. Because we don't set a
    # Content-Length on the outer response, Rack-compatible servers
    # (Puma, Falcon, etc.) apply Transfer-Encoding: chunked
    # automatically — each chunk we yield from #each lands on the wire
    # as its own HTTP/1.1 chunk. This is the foundation for progressive
    # delivery: in :sequential mode the order is submission order, and
    # in concurrent dispatch modes (added later) the same Enumerable
    # interface yields parts in completion order.
    class Body
      include Enumerable

      def initialize(raw_parts:, encoder:, base_uuid:, dispatch:)
        @raw_parts = raw_parts
        @encoder = encoder
        @base_uuid = base_uuid
        @dispatch = dispatch
      end

      def each
        return enum_for(:each) unless block_given?

        @raw_parts.each_with_index do |raw, positional_index|
          index = raw.call_index || positional_index
          embedded = @dispatch.call(raw, index)
          yield @encoder.encode_part(
            content_id: Protocol.format_response_content_id(@base_uuid, index),
            embedded_message: embedded
          )
        end
        yield @encoder.close_delimiter
      end

      # Rack contract: bodies may respond to #close for resource cleanup.
      # We allocate no per-body resources, so this is a no-op — provided
      # for completeness so downstream middleware (Rack::ConditionalGet,
      # Rack::Deflater, etc.) can call it without surprises.
      def close
      end
    end
  end
end
