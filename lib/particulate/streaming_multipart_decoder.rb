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
  # Both modes yield the same value types — {MultipartDecoder::RawPart}
  # on success, {MultipartDecoder::PartError} on per-part failure.
  # Whole-batch structural failures raise +Particulate::ParseError+;
  # total body cap exceeded raises +Particulate::BodyTooLargeError+.
  #
  # Permissive on the outer split (LF or CRLF before the dash-
  # boundary), strict in what we emit ourselves.
  class StreamingMultipartDecoder
    DEFAULT_CHUNK_SIZE = 16 * 1024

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

      @buffer = String.new(encoding: Encoding::ASCII_8BIT, capacity: @chunk_size * 4)
      @part_buffer = String.new(encoding: Encoding::ASCII_8BIT, capacity: @chunk_size)
      @total_read = 0
      @state = PREAMBLE
      @overflowed = false
    end

    # Push-mode interface. Append +chunk+ to the internal buffer,
    # advance the state machine as far as the new bytes allow, and
    # yield each completed part. Safe to call with arbitrarily small
    # or large chunks.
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
      when PREAMBLE
        raise ParseError, "no boundary found in body"
      when IN_PART
        # EOF mid-part: best-effort fold the trailing buffer into
        # part_buffer and yield it. An empty trailing part is just
        # truncation noise after the last real boundary — skip
        # without yielding a synthetic 400.
        accumulate(@buffer)
        @buffer.clear
        if @overflowed
          yield oversize_part_error
        elsif !@part_buffer.empty?
          yield decode_part_bytes(@part_buffer)
        end
        @state = DONE
      when AFTER_BOUNDARY, DONE
        # Nothing to do — either we received the close delimiter
        # cleanly or the body was truncated immediately after a
        # boundary token with no part content following it.
      end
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
        when PREAMBLE
          idx = @buffer.index(@boundary_token)
          return unless idx
          @buffer = @buffer.byteslice(idx + @token_size..-1) || empty_binary
          @state = AFTER_BOUNDARY

        when AFTER_BOUNDARY
          return if @buffer.bytesize < 2
          if @buffer.byteslice(0, 2) == "--"
            @state = DONE
            return
          end
          @buffer = @buffer.sub(/\A\r?\n/, "")
          @state = IN_PART
          @part_buffer = String.new(encoding: Encoding::ASCII_8BIT, capacity: @chunk_size)
          @overflowed = false

        when IN_PART
          if (m = @next_boundary_re.match(@buffer))
            before = @buffer.byteslice(0, m.begin(0))
            @buffer = @buffer.byteslice(m.end(0)..-1) || empty_binary
            accumulate(before)
            yield(@overflowed ? oversize_part_error : decode_part_bytes(@part_buffer))
            @state = AFTER_BOUNDARY
          else
            # No boundary in the current buffer. Flush a prefix into
            # part_buffer; keep a small trailing window so a partial
            # match split across feeds can be detected on the next
            # progress call. Then return — we need more input.
            lookback = @token_size + 2 # +2 covers an optional CRLF before the dash
            if @buffer.bytesize > lookback
              flush = @buffer.byteslice(0, @buffer.bytesize - lookback)
              @buffer = @buffer.byteslice(@buffer.bytesize - lookback..-1) || empty_binary
              accumulate(flush)
            end
            return
          end

        when DONE
          return
        end
      end
    end

    def accumulate(bytes)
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
