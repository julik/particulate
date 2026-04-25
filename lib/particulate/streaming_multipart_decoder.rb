# frozen_string_literal: true

module Particulate
  # Streaming counterpart to {MultipartDecoder}. Pulls bytes from an
  # IO-like object in fixed-size chunks and yields parts as soon as
  # their terminating boundary lands. Used by {Server} so that a
  # 1 GiB single-part attack can be rejected at the +max_part_bytes+
  # mark instead of at the 1 GiB mark, and so that the boundary
  # scan never operates on more bytes than +max_body_bytes+.
  #
  # Yields the same value types as {MultipartDecoder} —
  # {MultipartDecoder::RawPart} on success, {MultipartDecoder::PartError}
  # on per-part failure. Whole-batch structural failures raise
  # +Particulate::ParseError+; total body cap exceeded raises
  # +Particulate::BodyTooLargeError+.
  #
  # Permissive on the outer split (LF or CRLF before the dash-
  # boundary), strict in what we emit ourselves.
  class StreamingMultipartDecoder
    DEFAULT_CHUNK_SIZE = 16 * 1024

    # Internal state machine markers. The decoder threads through
    # these as it consumes bytes; transitions happen as soon as
    # enough buffered bytes are available to disambiguate.
    #
    #   PREAMBLE        — searching for the first boundary token
    #   AFTER_BOUNDARY  — boundary token consumed; must read 2 more
    #                     bytes to disambiguate close-delim ("--")
    #                     from CRLF + part-content
    #   IN_PART         — accumulating part bytes until the next
    #                     boundary; may transition into oversize
    #                     skip-mode if the part exceeds max_part_bytes
    #   DONE            — saw the close delimiter, iteration ends
    PREAMBLE = :preamble
    AFTER_BOUNDARY = :after_boundary
    IN_PART = :in_part
    DONE = :done

    def initialize(boundary:, max_part_bytes: nil, max_body_bytes: nil, chunk_size: DEFAULT_CHUNK_SIZE)
      raise ArgumentError, "boundary required" if boundary.nil? || boundary.empty?

      @boundary_token = "--#{boundary}".b
      @token_size = @boundary_token.bytesize
      @max_part_bytes = max_part_bytes
      @max_body_bytes = max_body_bytes
      @chunk_size = chunk_size
      @next_boundary_re = /\r?\n?--#{Regexp.escape(boundary)}/
    end

    # @param io [#read] source of additional bytes to consume.
    #   +read(n)+ should return up to +n+ bytes as a String, or nil
    #   at EOF.
    # @param initial_buffer [String, nil] bytes already pulled from
    #   the upstream input by the caller (e.g. a primer for upfront
    #   validation in {Server}). The decoder treats these as if it
    #   had read them itself: they count toward +max_body_bytes+
    #   and seed the lookback window for boundary detection.
    def each(io, initial_buffer: nil)
      return enum_for(:each, io, initial_buffer: initial_buffer) unless block_given?

      buffer = String.new(encoding: Encoding::ASCII_8BIT, capacity: @chunk_size * 4)
      buffer << initial_buffer.b if initial_buffer && !initial_buffer.empty?
      total_read = buffer.bytesize
      if @max_body_bytes && total_read > @max_body_bytes
        raise BodyTooLargeError, "body exceeds max_body_bytes (#{@max_body_bytes})"
      end
      eof = false

      # ===== Phase 1: skip the preamble until we hit the first boundary.
      until (idx = buffer.index(@boundary_token))
        chunk = io.read(@chunk_size)
        if chunk.nil? || chunk.empty?
          raise ParseError, "no boundary found in body"
        end
        total_read += chunk.bytesize
        if @max_body_bytes && total_read > @max_body_bytes
          raise BodyTooLargeError, "body exceeds max_body_bytes (#{@max_body_bytes})"
        end
        buffer << chunk.b
      end
      buffer = buffer.byteslice(idx + @token_size..-1) || String.new(encoding: Encoding::ASCII_8BIT)

      # ===== Phase 2: parts loop.
      loop do
        # We're sitting just after a boundary token. Need 2 more
        # bytes to know whether this is the close delimiter ("--")
        # or the lead-in to a part (CRLF or LF).
        until buffer.bytesize >= 2
          chunk = io.read(@chunk_size)
          if chunk.nil? || chunk.empty?
            # Truncated batch — close delimiter never arrived. Tolerate
            # silently: we've already yielded everything we can.
            return
          end
          total_read += chunk.bytesize
          if @max_body_bytes && total_read > @max_body_bytes
            raise BodyTooLargeError, "body exceeds max_body_bytes (#{@max_body_bytes})"
          end
          buffer << chunk.b
        end

        return if buffer.byteslice(0, 2) == "--" # close delimiter

        # Strip leading CRLF or LF (be permissive — match the eager
        # decoder's tolerance for non-strict producers).
        buffer = buffer.sub(/\A\r?\n/, "")

        # ===== Inner loop: accumulate this part until next boundary.
        part_buffer = String.new(encoding: Encoding::ASCII_8BIT, capacity: @chunk_size)
        overflowed = false

        loop do
          if (m = @next_boundary_re.match(buffer))
            # Found the next boundary. Bytes before match.begin are
            # the tail of the part body.
            before = buffer.byteslice(0, m.begin(0))
            buffer = buffer.byteslice(m.end(0)..-1) || String.new(encoding: Encoding::ASCII_8BIT)

            unless overflowed
              if @max_part_bytes && (part_buffer.bytesize + before.bytesize) > @max_part_bytes
                overflowed = true
                part_buffer.clear
              else
                part_buffer << before
              end
            end

            yield(overflowed ? oversize_part_error : decode_part_bytes(part_buffer))
            break
          end

          # No boundary in the current buffer. Commit a prefix of
          # the buffer to part_buffer; keep a small trailing window
          # so a partial boundary match split across chunks can be
          # detected on the next iteration.
          lookback = @token_size + 2 # +2 covers an optional CRLF before the dash
          if buffer.bytesize > lookback
            flush = buffer.byteslice(0, buffer.bytesize - lookback)
            buffer = buffer.byteslice(buffer.bytesize - lookback..-1) || String.new(encoding: Encoding::ASCII_8BIT)
            unless overflowed
              if @max_part_bytes && (part_buffer.bytesize + flush.bytesize) > @max_part_bytes
                overflowed = true
                part_buffer.clear
              else
                part_buffer << flush
              end
            end
          end

          chunk = io.read(@chunk_size)
          if chunk.nil? || chunk.empty?
            # EOF mid-part: best-effort treat the trailing buffer as
            # the rest of this part and yield it. Subsequent boundary
            # detection isn't possible.
            unless overflowed
              if @max_part_bytes && (part_buffer.bytesize + buffer.bytesize) > @max_part_bytes
                overflowed = true
              else
                part_buffer << buffer
              end
            end
            # Don't yield a synthetic 400 for an empty trailing part
            # — that's just truncation after the last boundary, not
            # a real malformed part. Genuinely-broken parts (content
            # but no blank line) still surface as PartError via
            # decode_part_bytes.
            if overflowed
              yield oversize_part_error
            elsif !part_buffer.empty?
              yield decode_part_bytes(part_buffer)
            end
            eof = true
            break
          end

          total_read += chunk.bytesize
          if @max_body_bytes && total_read > @max_body_bytes
            raise BodyTooLargeError, "body exceeds max_body_bytes (#{@max_body_bytes})"
          end
          buffer << chunk.b
        end

        return if eof
      end
    end

    private

    def oversize_part_error
      MultipartDecoder::PartError.new(
        status: 413,
        reason: "part exceeds max_part_bytes (#{@max_part_bytes})"
      )
    end

    def decode_part_bytes(raw)
      m = /\r?\n\r?\n/.match(raw)
      return MultipartDecoder::PartError.new(status: 400, reason: "missing blank line between part headers and body") unless m

      header_block = raw.byteslice(0, m.begin(0))
      body = raw.byteslice(m.end(0)..-1) || String.new(encoding: Encoding::ASCII_8BIT)

      headers = parse_outer_headers(header_block)
      MultipartDecoder::RawPart.new(headers: headers, body: body)
    rescue ParseError => e
      MultipartDecoder::PartError.new(status: 400, reason: e.message)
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
