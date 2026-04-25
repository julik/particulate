# frozen_string_literal: true

require "strscan"

module Particulate
  # Serialize and parse the embedded HTTP/1.1 messages that live inside each
  # multipart part. The embedded message is a literal HTTP/1.1 request or
  # response: request-line/status-line, header fields, blank line, body.
  #
  # Constraints we enforce on emit and assume on parse:
  #
  # - Strict CRLF line terminators.
  # - No Transfer-Encoding: chunked. Bodies are length-delimited via
  #   Content-Length, or empty.
  # - Request-target is origin-form (path + optional query), never an
  #   absolute URI.
  module HttpMessage
    HTTP_VERSION = "HTTP/1.1"
    CRLF = "\r\n"

    # Header value object preserving insertion order. Headers are stored as
    # an array of [name, value] pairs because callers (Set-Cookie, Vary,
    # Link) legitimately repeat the same name.
    class Headers
      include Enumerable

      def initialize(pairs = [])
        @pairs = pairs.map { |n, v| [n.to_s, v.to_s] }
      end

      def each(&block)
        @pairs.each(&block)
      end

      def []=(name, value)
        delete(name)
        add(name, value)
      end

      def [](name)
        get(name)
      end

      def add(name, value)
        @pairs << [name.to_s, value.to_s]
        self
      end

      # Case-insensitive lookup. Returns the first matching value, or nil.
      def get(name)
        target = name.to_s.downcase
        @pairs.each { |n, v| return v if n.downcase == target }
        nil
      end

      # Case-insensitive lookup of all matching values, in order.
      def get_all(name)
        target = name.to_s.downcase
        @pairs.select { |n, _| n.downcase == target }.map(&:last)
      end

      def delete(name)
        target = name.to_s.downcase
        @pairs.reject! { |n, _| n.downcase == target }
        self
      end

      def key?(name)
        !get(name).nil?
      end

      def to_a
        @pairs.map(&:dup)
      end

      def size
        @pairs.size
      end
    end

    Request = Struct.new(:method, :request_target, :version, :headers, :body, keyword_init: true) do
      def initialize(method:, request_target:, version: HTTP_VERSION, headers: Headers.new, body: "")
        headers = Headers.new(headers) unless headers.is_a?(Headers)
        super(method: method.to_s.upcase, request_target: request_target, version: version, headers: headers, body: body || "")
      end

      # The path portion of the request-target.
      def path
        request_target.split("?", 2).first || ""
      end

      # The query portion of the request-target, without the leading "?".
      # Empty string if there is no query.
      def query
        rest = request_target.split("?", 2)[1]
        rest || ""
      end
    end

    Response = Struct.new(:status, :reason, :version, :headers, :body, keyword_init: true) do
      def initialize(status:, reason: nil, version: HTTP_VERSION, headers: Headers.new, body: "")
        headers = Headers.new(headers) unless headers.is_a?(Headers)
        super(status: Integer(status), reason: reason || default_reason(Integer(status)), version: version, headers: headers, body: body || "")
      end

      def ok?
        (200..299).cover?(status)
      end

      private

      DEFAULT_REASONS = {
        200 => "OK", 201 => "Created", 202 => "Accepted", 204 => "No Content",
        301 => "Moved Permanently", 302 => "Found", 304 => "Not Modified",
        400 => "Bad Request", 401 => "Unauthorized", 403 => "Forbidden",
        404 => "Not Found", 405 => "Method Not Allowed", 409 => "Conflict",
        422 => "Unprocessable Entity",
        500 => "Internal Server Error", 502 => "Bad Gateway",
        503 => "Service Unavailable", 504 => "Gateway Timeout"
      }.freeze

      def default_reason(code)
        DEFAULT_REASONS[code] || ""
      end
    end

    module_function

    # Serialize a request into bytes. The caller is responsible for ensuring
    # Content-Length is correct relative to the body; we don't second-guess
    # the headers, but we do refuse Transfer-Encoding: chunked.
    def serialize_request(request)
      reject_chunked(request.headers)
      out = +""
      out << "#{request.method} #{request.request_target} #{request.version}#{CRLF}"
      request.headers.each { |name, value| out << "#{name}: #{value}#{CRLF}" }
      out << CRLF
      out << request.body.to_s
      out.b
    end

    def serialize_response(response)
      reject_chunked(response.headers)
      out = +""
      out << "#{response.version} #{response.status} #{response.reason}#{CRLF}"
      response.headers.each { |name, value| out << "#{name}: #{value}#{CRLF}" }
      out << CRLF
      out << response.body.to_s
      out.b
    end

    # Parse an embedded HTTP request. Permissive on line endings (accepts LF
    # or CRLF). Raises ParseError on malformed input.
    def parse_request(bytes)
      bytes = bytes.b
      head, body = split_head_and_body(bytes)
      lines = split_lines(head)
      raise ParseError, "empty request" if lines.empty?

      request_line = lines.shift
      method, target, version = parse_request_line(request_line)
      headers = parse_header_lines(lines)
      body = trim_body_to_content_length(body, headers)

      Request.new(method: method, request_target: target, version: version, headers: headers, body: body)
    end

    def parse_response(bytes)
      bytes = bytes.b
      head, body = split_head_and_body(bytes)
      lines = split_lines(head)
      raise ParseError, "empty response" if lines.empty?

      status_line = lines.shift
      version, status, reason = parse_status_line(status_line)
      headers = parse_header_lines(lines)
      body = trim_body_to_content_length(body, headers)

      Response.new(status: status, reason: reason, version: version, headers: headers, body: body)
    end

    # --- internals ---

    HEAD_BODY_SEPARATOR_RE = /\r?\n\r?\n/

    def split_head_and_body(bytes)
      m = HEAD_BODY_SEPARATOR_RE.match(bytes)
      raise ParseError, "missing blank line between headers and body" unless m

      [bytes.byteslice(0, m.begin(0)), bytes.byteslice(m.end(0)..) || ""]
    end

    def split_lines(head)
      head.split(/\r?\n/, -1).reject(&:empty?)
    end

    def parse_request_line(line)
      parts = line.split(" ", 3)
      raise ParseError, "malformed request-line: #{line.inspect}" if parts.size < 3
      method, target, version = parts
      raise ParseError, "unsupported HTTP version: #{version.inspect}" unless version.start_with?("HTTP/")
      [method.upcase, target, version]
    end

    def parse_status_line(line)
      m = /\AHTTP\/\d+\.\d+/.match(line)
      raise ParseError, "malformed status-line: #{line.inspect}" unless m
      version = m[0]
      rest = line.byteslice(m.end(0)..).to_s.lstrip
      code, reason = rest.split(" ", 2)
      raise ParseError, "missing status code in #{line.inspect}" if code.nil? || code.empty?
      [version, Integer(code, 10), reason || ""]
    end

    def parse_header_lines(lines)
      headers = Headers.new
      lines.each do |line|
        idx = line.index(":")
        raise ParseError, "malformed header line: #{line.inspect}" unless idx
        name = line.byteslice(0, idx)
        value = line.byteslice(idx + 1..).to_s.strip
        headers.add(name, value)
      end
      headers
    end

    # If a Content-Length is declared, prefer it as the authoritative body
    # length. We never look at Transfer-Encoding: chunked — the caller has
    # already pre-buffered the body, but the part may have trailing bytes
    # if the encoder appended a CRLF. Keep what Content-Length says.
    def trim_body_to_content_length(body, headers)
      cl = headers.get("Content-Length")
      return body if cl.nil?
      n = Integer(cl, 10)
      return body if n == body.bytesize
      return body.byteslice(0, n) if n < body.bytesize
      # Declared length exceeds available body bytes — embedded message was
      # truncated. Surface that loudly rather than silently padding.
      raise ParseError, "Content-Length #{n} exceeds available body bytes (#{body.bytesize})"
    end

    def reject_chunked(headers)
      te = headers.get("Transfer-Encoding")
      return if te.nil? || te.empty?
      raise ProtocolError, "Transfer-Encoding is not allowed in embedded HTTP messages"
    end
  end
end
