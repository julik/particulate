# frozen_string_literal: true

require "rack/mock"

module Particulate
  class Client
    module Transports
      # In-process transport that drives a Rack app via Rack::MockRequest.
      # Useful for tests, in-process composition, and benchmarks where
      # spinning up a real HTTP server is wasted ceremony.
      class Rack
        def initialize(app)
          @app = app
        end

        def call(url, content_type, body, default_headers)
          path = URI(url).request_uri
          req = ::Rack::MockRequest.new(@app)
          headers = {"CONTENT_TYPE" => content_type}
          default_headers.each do |k, v|
            key = k.to_s.upcase.tr("-", "_")
            key = "HTTP_#{key}" unless key.start_with?("CONTENT_")
            headers[key] = v.to_s
          end
          res = req.post(path, headers.merge(input: body))

          out_headers = HttpMessage::Headers.new
          res.headers.each do |name, value|
            Array(value).each { |v| out_headers.add(name, v) }
          end
          [res.status, out_headers, res.body.to_s.b]
        end
      end
    end
  end
end
