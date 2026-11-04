# frozen_string_literal: true

require "rack"
require_relative "server/env_builder"
require_relative "server/response_encoder"
require_relative "server/body"
require_relative "server/streaming_body"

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
    # Eagerly-read prefix used to validate that the body actually
    # contains a boundary token before we hand a streaming iterator
    # to Rack. Sized small enough to be cheap, large enough to cover
    # the longest reasonable preamble + headers.
    PRIMER_SIZE = 64 * 1024
    READ_CHUNK_SIZE = 16 * 1024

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
    # @param streaming [Boolean, nil] whether to answer with a Rack 3
    #   streaming body (+call(stream)+) instead of an Enumerable one.
    #   +nil+, the default, picks streaming on Rack 3 and Enumerable on
    #   Rack 2.2. See {StreamingBody} for why the shape matters under
    #   Falcon; pass +false+ to keep the Enumerable body on a Rack 3
    #   server that does not implement streaming bodies.
    def initialize(inner_app,
      max_calls: DEFAULT_MAX_CALLS,
      max_part_bytes: DEFAULT_MAX_PART_BYTES,
      max_body_bytes: DEFAULT_MAX_BODY_BYTES,
      allow_methods: DEFAULT_ALLOW_METHODS,
      auth_inheritance: :inherit,
      dispatcher: SequentialDispatcher.new,
      on_error: nil,
      streaming: nil)
      @inner_app = inner_app
      @max_calls = max_calls
      @max_part_bytes = max_part_bytes
      @max_body_bytes = max_body_bytes
      @allow_methods = allow_methods.map(&:upcase).freeze
      @env_builder = EnvBuilder.new(auth_inheritance: auth_inheritance)
      @dispatcher = dispatcher
      @on_error = on_error
      @streaming = streaming.nil? ? Server.rack3? : streaming
    end

    # Rack 3 servers must support streaming bodies; Rack 2.2 ones only
    # +each+. The Rack gem the host loads is the contract we have.
    # @return [Boolean]
    def self.rack3?
      Gem::Version.new(Rack.release) >= Gem::Version.new("3")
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

      input = env["rack.input"] || StringIO.new("".b)

      # Eagerly read a primer so we can validate basic batch
      # structure (boundary presence, max_calls when the whole body
      # fits) before returning a streaming response body. Without
      # this we'd return 200 to Rack and then have the decoder raise
      # mid-stream — too late to switch the outer status. The primer
      # is itself bounded by max_body_bytes, so the read can't be
      # exploited for OOM.
      primer_target = [PRIMER_SIZE, @max_body_bytes || PRIMER_SIZE].min
      primer, primer_complete = read_primer(input, primer_target)

      pattern = "--#{boundary}".b
      unless primer.include?(pattern)
        # Missing in the primer either because the body is
        # malformed or because the preamble is pathologically long.
        # Either way we refuse — we will not stream a 200 for a
        # body whose structure we can't see.
        return bad_request("no boundary found in first #{primer_target} bytes of body")
      end

      if @max_calls && primer_complete
        n_parts = [primer.scan(pattern).size - 1, 0].max
        return bad_request("batch exceeds max_calls (#{@max_calls})") if n_parts > @max_calls
      end

      base_uuid = Protocol.generate_base_uuid
      encoder = MultipartEncoder.new

      parts_iterator = StreamingMultipartDecoder.new(
        boundary: boundary,
        max_part_bytes: @max_part_bytes,
        max_body_bytes: @max_body_bytes,
        chunk_size: READ_CHUNK_SIZE
      ).each(input, initial_buffer: primer)

      # Wrap iteration with a max_calls cap. Past the limit we yield
      # one synthetic 413 PartError and stop pulling further parts
      # from the decoder — the dispatcher therefore never schedules
      # work for parts the policy was always going to refuse.
      capped_iterator = cap_at_max_calls(parts_iterator)

      body = Body.new(
        parts_iterator: capped_iterator,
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
      body = StreamingBody.new(body) if @streaming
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

    def parse_content_length(value)
      return nil if value.nil? || value.empty?
      Integer(value, 10)
    rescue ArgumentError
      nil
    end

    # Reads up to +target+ bytes from +input+. Returns [bytes,
    # complete?]. +complete?+ is true when EOF was reached during the
    # read (so the primer holds the entire body).
    def read_primer(input, target)
      buffer = String.new(encoding: Encoding::ASCII_8BIT, capacity: target)
      complete = true
      while buffer.bytesize < target
        chunk = input.read([READ_CHUNK_SIZE, target - buffer.bytesize].min)
        if chunk.nil? || chunk.empty?
          break
        end
        buffer << chunk.b
      end
      # If the primer filled exactly to target, we don't know whether
      # there are more bytes. Assume not-complete — the streaming
      # decoder will discover EOF naturally via subsequent reads.
      complete = false if buffer.bytesize >= target
      [buffer, complete]
    end

    # Wrap the streaming parts iterator so that no more than
    # +@max_calls+ parts ever reach the dispatcher. The
    # (max_calls+1)th part — if any — is replaced with a synthetic
    # 413 PartError and iteration stops; the underlying decoder
    # therefore never reads further bytes off the socket and we
    # don't allocate dispatch work we'd just throw away.
    def cap_at_max_calls(iterator)
      return iterator if @max_calls.nil?
      max = @max_calls
      Enumerator.new do |y|
        n = 0
        iterator.each do |part|
          n += 1
          if n > max
            y << MultipartDecoder::PartError.new(
              status: 413,
              reason: "batch truncated: max_calls (#{max}) exceeded"
            )
            break
          end
          y << part
        end
      end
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
