# frozen_string_literal: true

require_relative "server/env_builder"
require_relative "server/response_encoder"
require_relative "server/body"

module Particulate
  # Mountable Rack app that accepts a multipart/mixed batch POST and
  # dispatches each embedded HTTP request into a nested inner Rack app
  # (or any Rack-compatible composition like Rack::URLMap).
  #
  # Default dispatch is sequential: one inner call at a time, in submission
  # order. Each inner call is wrapped in a rescue so that a per-call
  # exception is reported as a 500 response part — the outer batch stays
  # 200 unless the batch itself is malformed.
  #
  # Usage:
  #
  #   run Rack::URLMap.new(
  #     "/"      => HostApp,
  #     "/batch" => Particulate::Server.new(api,
  #                   max_calls: 100,
  #                   allow_methods: %w[GET POST PUT PATCH DELETE]),
  #   )
  class Server
    DEFAULT_ALLOW_METHODS = %w[GET HEAD POST PUT PATCH DELETE OPTIONS].freeze
    DEFAULT_MAX_CALLS = 100

    # @param inner_app [#call] the Rack app to dispatch each embedded
    #   request into. May be a plain Rack app, a Rack::URLMap, or anything
    #   else that responds to #call(env).
    # @param max_calls [Integer] reject batches with more parts than this.
    # @param allow_methods [Array<String>] HTTP methods we forward; others
    #   are returned as 405 parts to the client.
    # @param auth_inheritance [Symbol] :inherit, :strict, or :ignore.
    # @param dispatcher [#dispatch] strategy that runs the per-call jobs.
    #   Defaults to +Dispatchers::Sequential.new+; swap in a threaded or
    #   async-fiber variant for concurrent fanout.
    # @param on_error [Proc, nil] optional callback invoked as
    #   on_error.call(request, exception) when an inner call raises.
    def initialize(inner_app,
      max_calls: DEFAULT_MAX_CALLS,
      allow_methods: DEFAULT_ALLOW_METHODS,
      auth_inheritance: :inherit,
      dispatcher: SequentialDispatcher.new,
      on_error: nil)
      @inner_app = inner_app
      @max_calls = max_calls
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

      raw_parts = MultipartDecoder.decode(body_bytes, boundary: boundary)
      return bad_request("batch exceeds max_calls (#{@max_calls})") if raw_parts.size > @max_calls

      base_uuid = Protocol.generate_base_uuid
      encoder = MultipartEncoder.new

      body = Body.new(
        raw_parts: raw_parts,
        encoder: encoder,
        base_uuid: base_uuid,
        dispatcher: @dispatcher,
        dispatch_proc: ->(raw, index) { dispatch_part(env, raw, index) }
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
    # Puma worker thread itself. Everything that depends on the
    # subrequest's bytes happens here so that under concurrent
    # dispatchers the work parallelizes:
    #
    # 1. HttpMessage.parse_request — request line, inner headers, body
    # 2. EnvBuilder#build — Rack env construction
    # 3. @inner_app.call — the actual Rails (or other) dispatch
    # 4. ResponseEncoder.encode — Rack triple → embedded HTTP bytes
    #
    # The Puma worker thread only does the cheap upfront work in
    # Server#call: reading rack.input, the multipart boundary split,
    # and per-part outer MIME header parsing.
    def dispatch_part(outer_env, raw_part, _index)
      request = HttpMessage.parse_request(raw_part.body)

      unless @allow_methods.include?(request.method)
        return ResponseEncoder.encode(405, {"content-type" => "text/plain"}, ["method not allowed in batch"])
      end

      inner_env = @env_builder.build(outer_env, request)
      status, headers, body = @inner_app.call(inner_env)
      ResponseEncoder.encode(status, headers, body)
    rescue Particulate::ParseError => e
      ResponseEncoder.encode(400, {"content-type" => "text/plain"}, ["malformed embedded request: #{e.message}"])
    rescue => e
      @on_error&.call(request, e)
      message = "#{e.class}: #{e.message}"
      ResponseEncoder.encode(500, {"content-type" => "text/plain"}, [message])
    end

    def read_outer_body(env)
      input = env["rack.input"]
      return "".b if input.nil?
      bytes = input.read.to_s.b
      input.rewind if input.respond_to?(:rewind)
      bytes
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
