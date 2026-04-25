# frozen_string_literal: true

module Particulate
  # Splits a multipart/mixed body into its constituent parts. Buffered (the
  # whole body is in memory) — this is the v1 approach the plan calls for.
  # Each part is returned as a {RawPart} with parsed outer MIME headers and
  # the embedded message body as binary bytes.
  #
  # Permissive on the outer split (matches Google's google-apis-core
  # behavior — accepts LF or CRLF before the dash-boundary). Strict in what
  # we ourselves emit, via {MultipartEncoder}.
  class MultipartDecoder
    RawPart = Struct.new(:headers, :body, keyword_init: true) do
      # Convenience: pull the trailing index out of the Content-ID. Returns
      # nil if absent or unparseable; callers fall back to positional order.
      def call_index
        Protocol.parse_content_id_index(headers["content-id"])
      end

      def content_type
        headers["content-type"]
      end
    end

    # Decode a complete multipart/mixed body. Returns an Array<RawPart> in
    # the order the parts appeared on the wire.
    #
    # @param bytes [String] the full body
    # @param boundary [String] the boundary value (without the leading "--")
    def self.decode(bytes, boundary:)
      new(boundary: boundary).decode(bytes)
    end

    def initialize(boundary:)
      @boundary = boundary
      @split_re = /\r?\n?--#{Regexp.escape(boundary)}/
    end

    def decode(bytes)
      raise ArgumentError, "boundary required" if @boundary.nil? || @boundary.empty?

      bytes = bytes.b
      segments = bytes.split(@split_re, -1)

      # `segments[0]` is the preamble (often empty, but may contain bytes
      # before the first dash-boundary — we discard).
      # The last segment starts with "--" if we hit the close delimiter,
      # or is just the trailing newline / epilogue.
      raise ParseError, "no boundary found in body" if segments.size < 2

      part_segments = segments[1..-2] || []
      # If the body ended without a close delimiter, the last segment is a
      # part too — but per RFC it must end with --boundary--, and we
      # tolerate truncation by treating any non-"--"-prefixed final segment
      # as a terminating part.
      last = segments.last.to_s
      part_segments << last unless last.start_with?("--")

      part_segments.map { |raw| parse_part(raw) }
    end

    private

    def parse_part(raw)
      # Strip the CRLF that immediately follows the boundary.
      raw = raw.sub(/\A\r?\n/, "")

      # Split outer MIME headers from the embedded message body on the
      # first blank line. The trailing CRLF (the one immediately before
      # the next boundary) was already removed by the outer split, so the
      # body is the raw embedded message.
      m = /\r?\n\r?\n/.match(raw)
      raise ParseError, "part is missing the blank line between headers and body" unless m

      header_block = raw.byteslice(0, m.begin(0))
      body = raw.byteslice(m.end(0)..) || ""

      # Buffered split may still leave a trailing CRLF on the body if the
      # boundary was preceded by it but our regex didn't consume it (which
      # it does — but be defensive in case of nested CRLF in chunked input).
      headers = parse_outer_headers(header_block)
      RawPart.new(headers: headers, body: body)
    end

    def parse_outer_headers(block)
      headers = HttpMessage::Headers.new
      block.split(/\r?\n/, -1).each do |line|
        next if line.empty?
        idx = line.index(":")
        raise ParseError, "malformed outer MIME header: #{line.inspect}" unless idx
        name = line.byteslice(0, idx)
        value = line.byteslice(idx + 1..).to_s.strip
        headers.add(name, value)
      end
      headers
    end
  end
end
