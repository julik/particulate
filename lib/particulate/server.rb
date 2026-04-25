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
      allow_methods: DEFAULT_ALLOW_METHODS,
      auth_inheritance: :inherit,
      dispatcher: SequentialDispatcher.new,
      on_error: nil)
      @inner_app = inner_app
      @max_calls = max_calls
      @max_part_bytes = max_part_bytes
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

      body_bytes = read_outer_body(env)

      # Cheap upfront pre-flight: count boundary occurrences and
      # reject the whole batch if it exceeds max_calls. This avoids
      # spending decode work on a request the policy was always
      # going to refuse.
      if @max_calls
        n_parts = [count_boundary_occurrences(body_bytes, boundary) - 1, 0].max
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
      bytes = input.read.to_s.b
      input.rewind if input.respond_to?(:rewind)
      bytes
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
  end
end
