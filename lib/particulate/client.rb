# frozen_string_literal: true

require_relative "client/call"
require_relative "client/result"
require_relative "client/batch"
require_relative "client/streaming_response"

module Particulate
  # Client side of the protocol: buffers N outbound HTTP requests,
  # ships them as a single multipart/mixed POST, fans the
  # multiplexed response back out to per-call callbacks **as parts
  # land** rather than after the full response is buffered.
  #
  #   client = Particulate::Client.new("https://api.example.com/batch",
  #     default_headers: {"Authorization" => "Bearer ..."})
  #
  #   results = client.batch do |b|
  #     b.get("/users/1")          { |r| puts r.json["name"] }
  #     b.post("/orders", json: {item_id: 42}) { |r| puts r.status }
  #   end
  #   # results: Array<Result> in submission order; callbacks
  #   # fired progressively as the streaming server flushed each
  #   # part to the wire.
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
    # callbacks as parts are decoded off the wire.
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

      response = @transport.call(@url, encoder.content_type, body, @default_headers)
      raise TransportError.new(response.status, nil) unless (200..299).cover?(response.status)

      stream_decode_and_correlate(response, batch)
    end

    class TransportError < Error
      attr_reader :status, :body

      def initialize(status, body)
        @status = status
        @body = body
        super("batch endpoint returned #{status}")
      end
    end

    private

    def derive_default_call_headers
      out = {}
      @default_headers.each do |k, v|
        # The outer Authorization is sent on the wrapper request;
        # per-call auth is independent. Don't auto-copy it into
        # every inner call.
        next if k.to_s.downcase == "authorization"
        next if k.to_s.downcase == "content-type"
        out[k] = v
      end
      out
    end

    # Drive the streaming decoder from the response's chunk
    # Enumerator, materializing per-call Results and firing
    # callbacks as soon as each part lands.
    def stream_decode_and_correlate(response, batch)
      boundary = response.boundary
      raise ProtocolError, "response missing multipart/mixed boundary" if boundary.nil?

      decoder = StreamingMultipartDecoder.new(boundary: boundary)
      results = Array.new(batch.calls.size)
      positional_counter = 0

      handle_part = lambda do |raw|
        if raw.is_a?(MultipartDecoder::PartError)
          # Server-side per-part error reached us as a synthesized
          # part (oversize, malformed, max_calls overflow). We
          # surface it as a Result with the error's HTTP-shaped
          # status so the caller's callback sees the same Result
          # type as for normal responses.
          index = positional_counter
          positional_counter += 1
          call = batch.calls[index]
          next if call.nil?
          result = Result.new(
            status: raw.status,
            headers: HttpMessage::Headers.new,
            body: raw.reason.to_s,
            call: call
          )
          results[index] = result
          call.callback&.call(result)
          next
        end

        index = raw.call_index || positional_counter
        positional_counter += 1
        call = batch.calls[index]
        next if call.nil? # spurious extra part — ignore rather than crash

        inner = HttpMessage.parse_response(raw.body)
        result = Result.new(
          status: inner.status,
          headers: inner.headers,
          body: inner.body,
          call: call
        )
        results[index] = result
        call.callback&.call(result)
      end

      response.body_chunks.each do |chunk|
        decoder.feed(chunk, &handle_part)
      end
      decoder.finish!(&handle_part)

      results
    end
  end
end
