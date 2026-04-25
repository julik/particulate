# frozen_string_literal: true

require "net/http"
require "uri"

module Particulate
  class Client
    module Transports
      # Default transport. Posts the multipart body via Net::HTTP and
      # returns [status, headers (Headers), body_bytes].
      class NetHttp
        def initialize(open_timeout: nil, read_timeout: nil)
          @open_timeout = open_timeout
          @read_timeout = read_timeout
        end

        def call(url, content_type, body, default_headers)
          uri = URI(url)
          http = Net::HTTP.new(uri.host, uri.port)
          http.use_ssl = (uri.scheme == "https")
          http.open_timeout = @open_timeout if @open_timeout
          http.read_timeout = @read_timeout if @read_timeout

          req = Net::HTTP::Post.new(uri.request_uri)
          default_headers.each { |k, v| req[k.to_s] = v.to_s }
          req["Content-Type"] = content_type
          req.body = body

          res = http.request(req)
          headers = HttpMessage::Headers.new
          res.each_capitalized { |name, value| headers.add(name, value) }
          [Integer(res.code, 10), headers, res.body.to_s.b]
        end
      end
    end
  end
end
