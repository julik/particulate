# frozen_string_literal: true

require_relative "server/env_builder"
require_relative "server/response_encoder"
require_relative "server/body"

module Particulate
  # Mountable Rack app that accepts a multipart/mixed batch POST and
  # dispatches each embedded HTTP request into a nested inner Rack
  # app (or any Rack-compatible composition like Rack::URLMap).
  #
  # Default dispatch is sequential: one inner call at a time, in
  # submission order. Plug in {ThreadDispatcher} or {FiberDispatcher}
  # via the +dispatcher:+ kwarg for concurrent fanout.
  #
  # Per-call exceptions become 500 response parts; per-part decoding
  # failures (oversized parts, malformed outer MIME headers) become
  # 413 / 400 response parts in their own slot, leaving sibling
  # parts unaffected. The outer batch only fails (returns a non-200)
  # when the batch itself is structurally bad — wrong content-type,
  # missing boundary, body without any boundary, or part count over
  # +max_calls+.
  #
  # Usage:
  #
  #   run Rack::URLMap.new(
  #     "/"      => HostApp,
  #     "/batch" => Particulate::Server.new(api,
  #                   max_calls: 256,
  #                   max_part_bytes: 32 * 1024 * 1024,
  #                   allow_methods: %w[GET POST PUT PATCH DELETE]),
  #   )
  class Server
    DEFAULT_ALLOW_METHODS = %w[GET HEAD POST PUT PATCH DELETE OPTIONS].freeze
    DEFAULT_MAX_CALLS = 256
    DEFAULT_MAX_PART_BYTES = 32 * 1024 * 1024 # 32 MiB
    DEFAULT_MAX_BODY_BYTES = 256 * 1024 * 1024 # 256 MiB
    READ_CHUNK_SIZE = 16 * 1024 # 16 KiB

    # @param inner_app [#call] the Rack app to dispatch each embedded
    #   request into. May be a plain Rack app, a Rack::URLMap, or
    #   anything else that responds to #call(env).
    # @param max_calls [Integer, nil] reject the batch outright if
    #   it has more parts than this. +nil+ disables the limit.
    # @param max_part_bytes [Integer, nil] reject any single part
    #   larger than this (headers + body) with a 413 in that part's
    #   slot, leaving other parts unaffected. +nil+ disables the
    #   limit. Counted at the multipart-segment level — it is the
    #   earliest opportunity, before any HTTP-level parsing.
    # @param max_body_bytes [Integer, nil] hard cap on the total
    #   outer body size. The body is read from +rack.input+ in
    #   16 KiB chunks; the read is aborted with a 413 outer
    #   response as soon as accumulated bytes exceed this cap. A
    #   declared +Content-Length+ header that already exceeds the
    #   cap is rejected without reading any body bytes. +nil+
    #   disables the limit. This is the backstop against
    #   unbounded-read attacks (50 GiB body, slow chunked-encoding
    #   body, etc.); without it a malicious client can exhaust
    #   memory before any per-part policy gets a chance to run.
    # @param allow_methods [Array<String>] HTTP methods we forward;
    #   others land as 405 in that part's slot.
    # @param auth_inheritance [Symbol] :inherit, :strict, or :ignore.
    # @param dispatcher [#dispatch] strategy that runs the per-call
    #   jobs. Defaults to +SequentialDispatcher.new+; swap in a
    #   threaded or async-fiber variant for concurrent fanout.
    # @param on_error [Proc, nil] optional callback invoked as
    #   on_error.call(request, exception) when an inner call raises.
    def initialize(inner_app,
      max_calls: DEFAULT_MAX_CALLS,
      max_part_bytes: DEFAULT_MAX_PART_BYTES,
      max_body_bytes: DEFAULT_MAX_BODY_BYTES,
      allow_methods: DEFAULT_ALLOW_METHODS,
      auth_inheritance: :inherit,
      dispatcher: SequentialDispatcher.new,
      on_error: nil)
      @inner_app = inner_app
      @max_calls = max_calls
      @max_part_bytes = max_part_bytes
      @max_body_bytes = max_body_bytes
      @allow_methods = allow_methods.map(&:upcase).freeze
      @env_builder = EnvBuilder.new(auth_inheritance: auth_inheritance)
      @dispatcher = dispatcher
      @on_error = on_error
    end

    def call(env)
      return method_not_allowed unless env["REQUEST_METHOD"] == "POST"

      content_type = env["CONTENT_TYPE"] || env["HTTP_CONTENT_TYPE"]
      media_type, params = Protocol.parse_content_type(content_type)
      return unsupported_media_type unless media_type == Protocol::MULTIPART_MIXED

      boundary = params["boundary"]
      return bad_request("missing boundary in Content-Type") if boundary.nil? || boundary.empty?

      # Cheap upfront Content-Length check: if the client declared a
      # body bigger than the cap, reject without reading a single
      # byte off the socket.
      if @max_body_bytes
        declared = parse_content_length(env["CONTENT_LENGTH"])
        if declared && declared > @max_body_bytes
          return payload_too_large("declared Content-Length (#{declared}) exceeds max_body_bytes (#{@max_body_bytes})")
        end
      end

      body_bytes = read_outer_body(env)

      # Cheap upfront pre-flight: count boundary occurrences and
      # apply two whole-batch policies before we hand any work to
      # the dispatcher. Catches both "body has no boundary at all"
      # (which the lazy decoder would otherwise only surface during
      # iteration, after we'd already returned 200 to Rack) and
      # "batch has more parts than max_calls".
      boundary_count = count_boundary_occurrences(body_bytes, boundary)
      return bad_request("no boundary found in body") if boundary_count.zero?
      if @max_calls
        n_parts = [boundary_count - 1, 0].max
        return bad_request("batch exceeds max_calls (#{@max_calls})") if n_parts > @max_calls
      end

      base_uuid = Protocol.generate_base_uuid
      encoder = MultipartEncoder.new

      parts_iterator = MultipartDecoder.each(
        body_bytes,
        boundary: boundary,
        max_part_bytes: @max_part_bytes
      )

      body = Body.new(
        parts_iterator: parts_iterator,
        encoder: encoder,
        base_uuid: base_uuid,
        dispatcher: @dispatcher,
        dispatch_proc: ->(part_or_error, positional_index) {
          dispatch_part(env, part_or_error, positional_index)
        }
      )

      # Deliberately no Content-Length: lets Rack-compatible servers
      # apply Transfer-Encoding: chunked automatically and flush each
      # part as we yield it.
      [200, {"content-type" => encoder.content_type}, body]
    rescue Particulate::BodyTooLargeError => e
      payload_too_large(e.message)
    rescue Particulate::ParseError => e
      bad_request("malformed batch: #{e.message}")
    end

    private

    # Runs *inside the dispatcher's worker* — under ThreadDispatcher
    # this is a pool worker thread, under FiberDispatcher a fiber
    # spawned inside the JIT reactor, under SequentialDispatcher the
    # Puma worker thread itself. Returns +[response_index,
    # embedded_response_bytes]+. The response_index is the original
    # call's index (from Content-ID, with positional fallback) so
    # the response part can be correlated back to the call.
    #
    # Per-part decoding failures (PartError) are handled here too:
    # we synthesize a 4xx response part using the positional index,
    # because we couldn't parse a Content-ID for the original call.
    def dispatch_part(outer_env, part_or_error, positional_index)
      if part_or_error.is_a?(MultipartDecoder::PartError)
        embedded = ResponseEncoder.encode(
          part_or_error.status,
          {"content-type" => "text/plain"},
          [part_or_error.reason]
        )
        return [positional_index, embedded]
      end

      raw_part = part_or_error
      index = raw_part.call_index || positional_index

      request = nil
      begin
        request = HttpMessage.parse_request(raw_part.body)
      rescue Particulate::ParseError => e
        embedded = ResponseEncoder.encode(
          400, {"content-type" => "text/plain"},
          ["malformed embedded request: #{e.message}"]
        )
        return [index, embedded]
      end

      unless @allow_methods.include?(request.method)
        embedded = ResponseEncoder.encode(
          405, {"content-type" => "text/plain"},
          ["method not allowed in batch"]
        )
        return [index, embedded]
      end

      inner_env = @env_builder.build(outer_env, request)
      status, headers, body = @inner_app.call(inner_env)
      [index, ResponseEncoder.encode(status, headers, body)]
    rescue => e
      @on_error&.call(request, e)
      message = "#{e.class}: #{e.message}"
      embedded = ResponseEncoder.encode(
        500, {"content-type" => "text/plain"}, [message]
      )
      [index || positional_index, embedded]
    end

    def read_outer_body(env)
      input = env["rack.input"]
      return "".b if input.nil?

      bytes = if @max_body_bytes
        read_capped(input, @max_body_bytes)
      else
        input.read.to_s.b
      end

      input.rewind if input.respond_to?(:rewind)
      bytes
    end

    # Pulls bytes off +input+ in fixed-size chunks, accumulating
    # them into a binary buffer. Raises {BodyTooLargeError} as soon
    # as the buffer exceeds +max+ — bounding both peak memory and
    # the work any subsequent scan/decode will do. We allow buffer
    # to reach +max+ exactly; the first chunk that takes us strictly
    # above it triggers the rejection.
    def read_capped(input, max)
      buffer = String.new(encoding: Encoding::ASCII_8BIT, capacity: READ_CHUNK_SIZE * 4)
      while (chunk = input.read(READ_CHUNK_SIZE))
        buffer << chunk.b
        if buffer.bytesize > max
          raise BodyTooLargeError, "body exceeds max_body_bytes (#{max})"
        end
      end
      buffer
    end

    def parse_content_length(value)
      return nil if value.nil? || value.empty?
      Integer(value, 10)
    rescue ArgumentError
      nil
    end

    # Counts occurrences of the +"--<boundary>"+ token in the body
    # without materializing an intermediate array. The body of a
    # well-formed N-part batch contains N+1 occurrences (one per
    # part start, plus the close delimiter +"--<boundary>--"+).
    def count_boundary_occurrences(bytes, boundary)
      pattern = "--#{boundary}".b
      count = 0
      bytes.b.scan(pattern) { count += 1 }
      count
    end

    def method_not_allowed
      [405, {"content-type" => "text/plain", "allow" => "POST"}, ["batch endpoint accepts POST only"]]
    end

    def unsupported_media_type
      [415, {"content-type" => "text/plain"}, ["expected Content-Type: multipart/mixed"]]
    end

    def bad_request(message)
      [400, {"content-type" => "text/plain"}, [message]]
    end

    def payload_too_large(message)
      [413, {"content-type" => "text/plain"}, [message]]
    end
  end
end
