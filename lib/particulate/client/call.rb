# frozen_string_literal: true

module Particulate
  class Client
    # One outbound call inside a batch. Holds the method/target/headers/body
    # the caller asked for, plus its content-id (assigned at submission
    # time) and an optional per-call callback.
    class Call
      attr_reader :method, :request_target, :headers, :body
      attr_accessor :content_id, :callback

      def initialize(method:, request_target:, headers: nil, body: "", callback: nil)
        @method = method.to_s.upcase
        @request_target = request_target
        @headers = HttpMessage::Headers.new(headers || [])
        @body = body || ""
        @callback = callback
        @content_id = nil
      end

      def on_response(&block)
        @callback = block
        self
      end

      # Build the embedded HTTP request bytes. Defers serialization to
      # client send time so callers can keep mutating headers up to that
      # point.
      def to_embedded_message
        request = HttpMessage::Request.new(
          method: @method,
          request_target: @request_target,
          headers: @headers,
          body: @body
        )
        HttpMessage.serialize_request(request)
      end
    end
  end
end
