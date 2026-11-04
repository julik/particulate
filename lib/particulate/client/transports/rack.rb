# frozen_string_literal: true

require "rack/mock"
require "stringio"

module Particulate
  class Client
    module Transports
      # In-process transport that drives a Rack app directly. Unlike
      # +Rack::MockRequest+, which buffers the response body into a
      # single String, this transport hands the response Body's
      # +#each+ enumerator straight through to the client's
      # streaming decoder — so when the wrapped app is a
      # {Particulate::Server} returning its lazy Enumerable Body,
      # the per-subrequest dispatch on the server side runs lazily
      # in step with the client's per-part callback firing.
      class Rack
        def initialize(app)
          @app = app
        end

        def call(url, content_type, body, default_headers)
          env = build_env(url, content_type, body, default_headers)
          status, headers, response_body = @app.call(env)

          out_headers = HttpMessage::Headers.new
          (headers || {}).each do |name, value|
            Array(value).each { |v| out_headers.add(name, v) }
          end

          chunks_enum = body_chunks_for(response_body)
          StreamingResponse.new(status: status, headers: out_headers, body_chunks: chunks_enum)
        end

        private

        def build_env(url, content_type, body, default_headers)
          path = URI(url).request_uri
          env = ::Rack::MockRequest.env_for(
            path,
            method: "POST",
            input: body,
            "CONTENT_TYPE" => content_type
          )
          default_headers.each do |k, v|
            key = k.to_s.upcase.tr("-", "_")
            key = "HTTP_#{key}" unless key.start_with?("CONTENT_")
            env[key] = v.to_s
          end
          env
        end

        # Wrap the Rack body in an Enumerator so callers can pull chunks
        # one at a time, whichever shape it has (+each+, or the Rack 3
        # +call(stream)+ the server answers with by default). Lazy: the
        # body only runs as the consumer iterates the Enumerator.
        # Idempotent close: we call it once after iteration drains.
        def body_chunks_for(response_body)
          Enumerator.new do |y|
            Particulate.each_chunk(response_body) { |chunk| y << chunk }
          ensure
            response_body.close if response_body.respond_to?(:close)
          end
        end
      end
    end
  end
end
