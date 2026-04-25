# frozen_string_literal: true

require_relative "client/call"
require_relative "client/result"
require_relative "client/batch"

module Particulate
  # Client side of the protocol: buffers N outbound HTTP requests, ships
  # them as a single multipart/mixed POST, fans the multiplexed response
  # back out to per-call callbacks.
  #
  #   client = Particulate::Client.new("https://api.example.com/batch",
  #     default_headers: {"Authorization" => "Bearer ..."})
  #
  #   results = client.batch do |b|
  #     b.get("/users/1")          { |r| puts r.json["name"] }
  #     b.post("/orders", json: {item_id: 42}) { |r| puts r.status }
  #   end
  #   # results: Array<Result> in submission order.
  class Client
    module Transports
      autoload :NetHttp, File.expand_path("client/transports/net_http", __dir__)
      autoload :Rack, File.expand_path("client/transports/rack", __dir__)
    end

    def initialize(url, default_headers: {}, transport: nil)
      @url = url
      @default_headers = default_headers
      @transport = transport || Transports::NetHttp.new
    end

    # Block form: yield a Batch builder, send it, return Array<Result>.
    # Bare form: return a Batch the caller can populate, then call
    # Client#send! to dispatch it.
    def batch
      batch = Batch.new(default_headers: derive_default_call_headers)
      if block_given?
        yield batch
        send!(batch)
      else
        batch
      end
    end

    # Send a populated Batch and return its results, firing per-call
    # callbacks as parts are decoded.
    def send!(batch)
      raise ArgumentError, "empty batch" if batch.calls.empty?

      base_uuid = Protocol.generate_base_uuid
      encoder = MultipartEncoder.new

      parts = batch.calls.each_with_index.map do |call, i|
        call.content_id = Protocol.format_request_content_id(base_uuid, i)
        {
          content_id: call.content_id,
          embedded_message: call.to_embedded_message
        }
      end
      body = encoder.encode(parts)

      status, _headers, response_body = @transport.call(@url, encoder.content_type, body, @default_headers)
      raise TransportError.new(status, response_body) unless (200..299).cover?(status)

      decode_and_correlate(response_body, _headers, batch)
    end

    class TransportError < Error
      attr_reader :status, :body

      def initialize(status, body)
        @status = status
        @body = body
        super("batch endpoint returned #{status}: #{body.to_s.byteslice(0, 200)}")
      end
    end

    private

    def derive_default_call_headers
      out = {}
      @default_headers.each do |k, v|
        # The outer Authorization is sent on the wrapper request; per-call
        # auth is independent. Don't auto-copy it into every inner call.
        next if k.to_s.downcase == "authorization"
        next if k.to_s.downcase == "content-type"
        out[k] = v
      end
      out
    end

    def decode_and_correlate(response_body, response_headers, batch)
      content_type = response_headers["content-type"] || response_headers["Content-Type"]
      boundary = Protocol.extract_boundary(content_type)
      raise ProtocolError, "response missing multipart/mixed boundary" if boundary.nil?

      raw_parts = MultipartDecoder.decode(response_body, boundary: boundary)
      results = Array.new(batch.calls.size)

      raw_parts.each_with_index do |raw, positional_index|
        index = raw.call_index || positional_index
        call = batch.calls[index]
        next if call.nil? # spurious extra part — ignore rather than crash

        inner = HttpMessage.parse_response(raw.body)
        result = Result.new(status: inner.status, headers: inner.headers, body: inner.body, call: call)
        results[index] = result
        call.callback&.call(result)
      end

      results
    end
  end
end
