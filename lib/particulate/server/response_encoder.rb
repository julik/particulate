# frozen_string_literal: true

module Particulate
  class Server
    # Convert a Rack response triple into a serialized embedded HTTP/1.1
    # response — ready to be wrapped in a multipart part.
    module ResponseEncoder
      module_function

      # @param status [Integer]
      # @param headers [Hash, Array] Rack-shaped headers
      # @param body [Array, Enumerable] Rack body
      def encode(status, headers, body)
        body_bytes = read_body(body)

        out_headers = HttpMessage::Headers.new
        normalize_headers(headers).each do |name, value|
          # Skip transfer-encoding entirely — embedded responses are
          # length-delimited. Skip outer Content-Length too; we recompute
          # it ourselves from the actual buffered body bytes.
          next if name.downcase == "transfer-encoding"
          next if name.downcase == "content-length"
          out_headers.add(name, value)
        end
        out_headers.add("Content-Length", body_bytes.bytesize.to_s)

        response = HttpMessage::Response.new(
          status: status,
          headers: out_headers,
          body: body_bytes
        )
        HttpMessage.serialize_response(response)
      end

      def read_body(body)
        return body.b if body.is_a?(String)
        buf = +"".b
        body.each { |chunk| buf << chunk.b }
        buf
      ensure
        body.close if body.respond_to?(:close)
      end

      # Rack 3 allows a Hash with multi-value support via Array values, or
      # arrays of [name, value] pairs. Normalize to a list of [name, value]
      # tuples preserving repetition where multiple values exist.
      def normalize_headers(headers)
        case headers
        when Array
          headers
        when Hash
          flat = []
          headers.each do |name, value|
            Array(value).each { |v| flat << [name.to_s, v.to_s] }
          end
          flat
        else
          raise ProtocolError, "unrecognised Rack headers shape: #{headers.class}"
        end
      end
    end
  end
end
