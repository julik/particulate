# frozen_string_literal: true

module Particulate
  # Builds the multipart/mixed body that wraps embedded application/http
  # messages. The encoder stays buffered for v1 — we concatenate bytes into
  # a single String. The streaming server path will call #encode_part
  # directly to push individual parts to a Rack stream.
  #
  # Wire shape (matches google-apis-core):
  #
  #   --<boundary>\r\n
  #   Content-Type: application/http\r\n
  #   Content-ID: <uuid+0>\r\n
  #   Content-Length: <bytesize>\r\n
  #   Content-Transfer-Encoding: binary\r\n
  #   \r\n
  #   <embedded HTTP message>\r\n
  #   --<boundary>\r\n
  #   ...
  #   --<boundary>--\r\n
  class MultipartEncoder
    CRLF = Protocol::CRLF

    attr_reader :boundary

    def initialize(boundary: nil)
      @boundary = boundary || Protocol.generate_boundary
    end

    # Encode a single part. The +embedded_message+ is the already-serialized
    # HTTP request or response bytes (e.g. from HttpMessage.serialize_*).
    # The +content_id+ is the bracketed string to use verbatim.
    def encode_part(content_id:, embedded_message:)
      embedded_message = embedded_message.b
      out = +""
      out << "--#{@boundary}#{CRLF}"
      out << "Content-Type: #{Protocol::APPLICATION_HTTP}#{CRLF}"
      out << "Content-ID: #{content_id}#{CRLF}"
      out << "Content-Length: #{embedded_message.bytesize}#{CRLF}"
      out << "Content-Transfer-Encoding: #{Protocol::BINARY}#{CRLF}"
      out << CRLF
      out << embedded_message
      out << CRLF
      out.b
    end

    # Closing delimiter for a multipart body.
    def close_delimiter
      "--#{@boundary}--#{CRLF}".b
    end

    # Convenience: encode a full multipart body from a list of pre-encoded
    # parts. Each entry is { content_id:, embedded_message: }.
    def encode(parts)
      parts.map { |p| encode_part(**p) }.join.b + close_delimiter
    end

    # Content-Type header value to advertise on the outer request/response.
    def content_type
      "#{Protocol::MULTIPART_MIXED}; boundary=#{@boundary}"
    end
  end
end
