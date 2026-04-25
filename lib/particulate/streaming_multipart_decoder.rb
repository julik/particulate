# frozen_string_literal: true

module Particulate
  # Streaming counterpart to {MultipartDecoder}. Drives a single
  # state machine through two equivalent interfaces:
  #
  # - **Pull mode** ({#each}): the decoder reads from an IO-like in
  #   fixed-size chunks. Used by {Server} for the inbound batch
  #   request body.
  # - **Push mode** ({#feed} + {#finish!}): the caller pushes bytes
  #   in as they arrive. Used by {Client} for the inbound batch
  #   *response* body, where the chunks come from an HTTP transport
  #   (Net::HTTP's +read_body+ block, a Rack response Body
  #   Enumerator, etc.) rather than from a pull-able IO.
  #
  # ==== Wire-level fast path: Content-Length-driven part framing
  #
  # The state machine parses each part's outer MIME headers as soon
  # as the blank line is found. If those headers carry a
  # +Content-Length+ (which both our own {MultipartEncoder} and
  # Google's google-apis-core always emit), the decoder knows
  # exactly how many body bytes belong to the part and yields it
  # the moment those bytes arrive — without waiting for the
  # *next* part's leading boundary to delimit it. That is the
  # difference between callbacks that fire in step with each
  # arriving part vs. callbacks that lag one part behind on the
  # wire.
  #
  # When +Content-Length+ is missing or unparseable, we fall back to
  # boundary-search delimiting (the original behavior), at the cost
  # of the one-part lag on streaming clients.
  #
  # Both modes yield the same value types — {MultipartDecoder::RawPart}
  # on success, {MultipartDecoder::PartError} on per-part failure.
  # Whole-batch structural failures raise +Particulate::ParseError+;
  # total body cap exceeded raises +Particulate::BodyTooLargeError+.
  #
  # Permissive on the outer split (LF or CRLF before the dash-
  # boundary), strict in what we emit ourselves.
  class StreamingMultipartDecoder
    DEFAULT_CHUNK_SIZE = 16 * 1024

    # State machine markers.
    SEEKING_BOUNDARY    = :seeking_boundary    # initial preamble *and* between fixed-body parts
    AFTER_BOUNDARY      = :after_boundary      # boundary token consumed; next 2 bytes choose close vs part
    READING_HEADERS     = :reading_headers     # accumulating outer MIME headers up to blank line
    READING_FIXED_BODY  = :reading_fixed_body  # Content-Length known; consume exactly N body bytes
    READING_OPEN_BODY   = :reading_open_body   # Content-Length absent; search for next boundary
    SKIPPING_OVERSIZE   = :skipping_oversize   # over max_part_bytes; discard until next boundary
    DONE                = :done

    def initialize(boundary:, max_part_bytes: nil, max_body_bytes: nil, chunk_size: DEFAULT_CHUNK_SIZE)
      raise ArgumentError, "boundary required" if boundary.nil? || boundary.empty?

      @boundary_token = "--#{boundary}".b
      @token_size = @boundary_token.bytesize
      @max_part_bytes = max_part_bytes
      @max_body_bytes = max_body_bytes
      @chunk_size = chunk_size
      @next_boundary_re = /\r?\n?--#{Regexp.escape(boundary)}/

      @buffer = String.new(encoding: Encoding::ASCII_8BIT, capacity: @chunk_size * 4)
      @part_buffer = String.new(encoding: Encoding::ASCII_8BIT, capacity: @chunk_size)
      @part_headers_block = nil
      @part_body_target = nil
      @part_body_consumed = 0
      @total_read = 0
      @state = SEEKING_BOUNDARY
      @seen_first_boundary = false
      @overflowed = false
    end

    # Push-mode interface. Append +chunk+ to the internal buffer,
    # advance the state machine as far as the new bytes allow, and
    # yield each completed part. Safe to call with arbitrarily
    # small or large chunks.
    def feed(chunk)
      return enum_for(:feed, chunk) unless block_given?
      return if chunk.nil? || chunk.empty?

      @buffer << chunk.b
      @total_read += chunk.bytesize
      if @max_body_bytes && @total_read > @max_body_bytes
        raise BodyTooLargeError, "body exceeds max_body_bytes (#{@max_body_bytes})"
      end

      progress { |part| yield part }
    end

    # Push-mode interface. Signal end-of-input. Yields any final
    # part recoverable from the trailing buffer; raises ParseError
    # if no boundary has been seen at all.
    def finish!
      return enum_for(:finish!) unless block_given?

      case @state
      when SEEKING_BOUNDARY
        # Initial preamble: we never saw any boundary at all → bad
        # batch. Between-parts: we saw a boundary previously and
        # the body just ended without another one — tolerate as
        # truncation.
        raise ParseError, "no boundary found in body" unless @seen_first_boundary
      when READING_HEADERS, READING_OPEN_BODY
        # EOF mid-part: best-effort fold the trailing buffer into
        # part_buffer and yield it. An empty trailing part is just
        # truncation noise after the last real boundary — skip
        # without yielding a synthetic 400.
        accumulate_open(@buffer)
        @buffer.clear
        if @overflowed
          yield oversize_part_error
        elsif !@part_buffer.empty?
          yield decode_part_bytes(@part_buffer)
        end
      when READING_FIXED_BODY
        # EOF mid-fixed-body: the Content-Length declared more
        # bytes than were actually transmitted. Fold what we have
        # into the body and yield — the consumer will see a
        # truncated body. Better than a synthetic 400, since the
        # truncation source is upstream of us.
        @part_buffer << @buffer
        @buffer.clear
        if @overflowed
          yield oversize_part_error
        else
          headers = parse_outer_headers(@part_headers_block)
          yield MultipartDecoder::RawPart.new(headers: headers, body: @part_buffer)
        end
      when SKIPPING_OVERSIZE
        # Oversize part was never followed by a boundary; surface
        # the 413 anyway so the caller knows we encountered one.
        yield oversize_part_error
      when AFTER_BOUNDARY, DONE
        # Either we received the close delimiter cleanly or the
        # body was truncated immediately after a boundary token
        # with no part content following it.
      end

      @state = DONE
    end

    # Pull-mode interface. Reads from +io+ in chunk_size-sized
    # chunks until EOF, driving the same state machine that
    # {#feed}/{#finish!} use.
    #
    # @param io [#read]
    # @param initial_buffer [String, nil] bytes already pulled by
    #   the caller and primed into the decoder before any io.read.
    def each(io, initial_buffer: nil)
      return enum_for(:each, io, initial_buffer: initial_buffer) unless block_given?

      if initial_buffer && !initial_buffer.empty?
        feed(initial_buffer) { |part| yield part }
      end

      while @state != DONE
        chunk = io.read(@chunk_size)
        if chunk.nil? || chunk.empty?
          finish! { |part| yield part }
          return
        end
        feed(chunk) { |part| yield part }
      end
    end

    private

    # Drain as much of the state machine as the current buffer
    # supports. Returns when the machine cannot advance without
    # more input.
    def progress
      loop do
        case @state
        when SEEKING_BOUNDARY
          idx = @buffer.index(@boundary_token)
          return unless idx
          @buffer = @buffer.byteslice(idx + @token_size..-1) || empty_binary
          @seen_first_boundary = true
          @state = AFTER_BOUNDARY

        when AFTER_BOUNDARY
          return if @buffer.bytesize < 2
          if @buffer.byteslice(0, 2) == "--"
            @state = DONE
            return
          end
          @buffer = @buffer.sub(/\A\r?\n/, "")
          start_part!

        when READING_HEADERS
          # Race: either the blank line appears (normal) or the
          # next boundary appears first (the part is malformed —
          # never finished its headers). Whichever lands first in
          # the buffer wins.
          blank = /\r?\n\r?\n/.match(@buffer)
          boundary_in_headers = @next_boundary_re.match(@buffer)

          if blank && (boundary_in_headers.nil? || blank.begin(0) < boundary_in_headers.begin(0))
            header_bytes = @buffer.byteslice(0, blank.begin(0))
            @buffer = @buffer.byteslice(blank.end(0)..-1) || empty_binary
            @part_headers_block = header_bytes
            choose_body_state(header_bytes)
          elsif boundary_in_headers
            # Malformed: the part body started without ever
            # ending its outer MIME headers (no blank line).
            # Surface a 400 PartError in this slot and continue.
            @buffer = @buffer.byteslice(boundary_in_headers.end(0)..-1) || empty_binary
            yield MultipartDecoder::PartError.new(
              status: 400,
              reason: "missing blank line between part headers and body"
            )
            reset_part_accumulators!
            @state = AFTER_BOUNDARY
          else
            # Need more data. If the un-blank-lined buffer alone
            # already exceeds the per-part cap, stop accumulating
            # and switch to skip mode.
            if @max_part_bytes && @buffer.bytesize > @max_part_bytes
              @overflowed = true
              @state = SKIPPING_OVERSIZE
            end
            return
          end

        when READING_FIXED_BODY
          # Consume up to remaining body bytes from the buffer.
          remaining = @part_body_target - @part_body_consumed
          take = [@buffer.bytesize, remaining].min
          if take > 0
            @part_buffer << @buffer.byteslice(0, take)
            @buffer = @buffer.byteslice(take..-1) || empty_binary
            @part_body_consumed += take
          end

          if @part_body_consumed >= @part_body_target
            headers = parse_outer_headers(@part_headers_block)
            yield MultipartDecoder::RawPart.new(headers: headers, body: @part_buffer)
            # Reset for next part; SEEKING_BOUNDARY will skip past
            # the trailing CRLF and find the next boundary token.
            reset_part_accumulators!
            @state = SEEKING_BOUNDARY
          else
            return
          end

        when READING_OPEN_BODY
          if (m = @next_boundary_re.match(@buffer))
            before = @buffer.byteslice(0, m.begin(0))
            @buffer = @buffer.byteslice(m.end(0)..-1) || empty_binary
            accumulate_open(before)
            yield(@overflowed ? oversize_part_error : decode_part_bytes(@part_buffer))
            reset_part_accumulators!
            @state = AFTER_BOUNDARY
          else
            # Flush prefix into part_buffer, keep lookback window.
            lookback = @token_size + 2
            if @buffer.bytesize > lookback
              flush = @buffer.byteslice(0, @buffer.bytesize - lookback)
              @buffer = @buffer.byteslice(@buffer.bytesize - lookback..-1) || empty_binary
              accumulate_open(flush)
            end
            return
          end

        when SKIPPING_OVERSIZE
          if (m = @next_boundary_re.match(@buffer))
            @buffer = @buffer.byteslice(m.end(0)..-1) || empty_binary
            yield oversize_part_error
            reset_part_accumulators!
            @state = AFTER_BOUNDARY
          else
            # Discard everything except a small lookback window so
            # a partial boundary match is still detected.
            lookback = @token_size + 2
            @buffer = @buffer.byteslice(@buffer.bytesize - lookback..-1) || empty_binary if @buffer.bytesize > lookback
            return
          end

        when DONE
          return
        end
      end
    end

    def start_part!
      @state = READING_HEADERS
      @part_buffer = String.new(encoding: Encoding::ASCII_8BIT, capacity: @chunk_size)
      @part_headers_block = nil
      @part_body_target = nil
      @part_body_consumed = 0
      @overflowed = false
    end

    def reset_part_accumulators!
      @part_buffer = String.new(encoding: Encoding::ASCII_8BIT, capacity: @chunk_size)
      @part_headers_block = nil
      @part_body_target = nil
      @part_body_consumed = 0
      @overflowed = false
    end

    # Decide what to do once a part's outer headers have been read.
    # Sets +@state+ to one of the body-reading states; may set
    # +@overflowed+ and short-circuit to skip mode.
    def choose_body_state(header_bytes)
      if @max_part_bytes && header_bytes.bytesize > @max_part_bytes
        @overflowed = true
        @state = SKIPPING_OVERSIZE
        return
      end

      content_length = parse_content_length(header_bytes)
      if content_length
        # Total estimate: outer headers + the 4-byte blank line + body.
        total = header_bytes.bytesize + 4 + content_length
        if @max_part_bytes && total > @max_part_bytes
          @overflowed = true
          @state = SKIPPING_OVERSIZE
        else
          @part_body_target = content_length
          @state = READING_FIXED_BODY
        end
      else
        # Fallback path: rebuild the part_buffer to hold the full
        # part (headers + blank + body) so decode_part_bytes works
        # the same way it does for the eager decoder.
        @part_buffer << header_bytes << "\r\n\r\n"
        @state = READING_OPEN_BODY
      end
    end

    def parse_content_length(header_bytes)
      header_bytes.split(/\r?\n/, -1).each do |line|
        next if line.empty?
        idx = line.index(":")
        next unless idx
        name = line.byteslice(0, idx).strip
        next unless name.downcase == "content-length"
        value = line.byteslice(idx + 1..).to_s.strip
        return Integer(value, 10)
      end
      nil
    rescue ArgumentError
      nil
    end

    def accumulate_open(bytes)
      return if @overflowed
      if @max_part_bytes && (@part_buffer.bytesize + bytes.bytesize) > @max_part_bytes
        @overflowed = true
        @part_buffer.clear
      else
        @part_buffer << bytes
      end
    end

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
      body = raw.byteslice(m.end(0)..-1) || empty_binary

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

    def empty_binary
      String.new(encoding: Encoding::ASCII_8BIT)
    end
  end
end
