# frozen_string_literal: true

module Particulate
  # Splits a multipart/mixed body into its constituent parts. The
  # primary entry point is {.each}, which yields one decoded result
  # per part as the iteration proceeds — pool workers under
  # concurrent dispatchers can therefore begin processing part 0
  # before the boundary-split has reached the last part. {.decode}
  # is kept as a thin eager wrapper for callers that just want an
  # array.
  #
  # Per-part failures (a part exceeding +max_part_bytes+, malformed
  # outer MIME headers) yield a {PartError} instead of a {RawPart};
  # callers turn those into 4xx response parts without aborting the
  # rest of the batch. Whole-batch structural failures (no boundary
  # in the body at all) raise +Particulate::ParseError+.
  #
  # Permissive on the outer split (matches Google's google-apis-core
  # behavior — accepts LF or CRLF before the dash-boundary). Strict
  # in what we ourselves emit, via {MultipartEncoder}.
  class MultipartDecoder
    RawPart = Struct.new(:headers, :body, keyword_init: true) do
      # Convenience: pull the trailing index out of the Content-ID.
      # Returns nil if absent or unparseable; callers fall back to
      # positional order.
      def call_index
        Protocol.parse_content_id_index(headers["content-id"])
      end

      def content_type
        headers["content-type"]
      end
    end

    # A per-part failure surface. The Server turns this into a 4xx
    # response part for that part's slot, leaving sibling parts
    # unaffected.
    PartError = Struct.new(:status, :reason, keyword_init: true)

    # Eager array form. Equivalent to +each(...).to_a+; preserved so
    # tests and other consumers that don't care about laziness keep
    # the old shape.
    def self.decode(bytes, boundary:)
      new(boundary: boundary).each(bytes).to_a
    end

    # Lazy form. Yields one +RawPart+ or +PartError+ per part as the
    # outer multipart split advances. Without a block, returns an
    # Enumerator the caller can iterate themselves.
    def self.each(bytes, boundary:, max_part_bytes: nil, &block)
      new(boundary: boundary, max_part_bytes: max_part_bytes).each(bytes, &block)
    end

    def initialize(boundary:, max_part_bytes: nil)
      @boundary = boundary
      @max_part_bytes = max_part_bytes
      @split_re = /\r?\n?--#{Regexp.escape(boundary)}/
    end

    def each(bytes)
      return enum_for(:each, bytes) unless block_given?
      raise ArgumentError, "boundary required" if @boundary.nil? || @boundary.empty?

      bytes = bytes.b
      segments = bytes.split(@split_re, -1)
      raise ParseError, "no boundary found in body" if segments.size < 2

      part_segments = segments[1..-2] || []
      # If the body ended without a close delimiter, the last segment
      # is a part too — tolerate truncation by treating any non-"--"-
      # prefixed final segment as a terminating part.
      last = segments.last.to_s
      part_segments << last unless last.start_with?("--")

      part_segments.each do |raw|
        yield decode_part(raw)
      end
    end

    private

    def decode_part(raw)
      if @max_part_bytes && raw.bytesize > @max_part_bytes
        return PartError.new(
          status: 413,
          reason: "part exceeds max_part_bytes (#{raw.bytesize} > #{@max_part_bytes})"
        )
      end

      raw = raw.sub(/\A\r?\n/, "")
      m = /\r?\n\r?\n/.match(raw)
      return PartError.new(status: 400, reason: "missing blank line between part headers and body") unless m

      header_block = raw.byteslice(0, m.begin(0))
      body = raw.byteslice(m.end(0)..) || ""

      headers = parse_outer_headers(header_block)
      RawPart.new(headers: headers, body: body)
    rescue ParseError => e
      PartError.new(status: 400, reason: e.message)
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
