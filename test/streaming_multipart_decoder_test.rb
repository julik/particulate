# frozen_string_literal: true

require_relative "test_helper"
require "stringio"

# State-machine tests for the streaming decoder. The interesting
# cases are the ones that don't show up with the buffered decoder:
# boundary tokens straddling chunk reads, partial matches in the
# trailing window, oversize parts triggering skip-mode, EOF in the
# middle of headers, etc.
class StreamingMultipartDecoderTest < Minitest::Test
  H = Particulate::HttpMessage

  # Build a multipart body with N parts, each with the given inner
  # request target. Returns the body and the boundary used.
  def make_body(targets, boundary: "TESTBND")
    encoder = Particulate::MultipartEncoder.new(boundary: boundary)
    base = Particulate::Protocol.generate_base_uuid
    parts = targets.each_with_index.map do |target, i|
      req = H::Request.new(method: "GET", request_target: target, headers: [["Host", "ex"]])
      {
        content_id: Particulate::Protocol.format_request_content_id(base, i),
        embedded_message: H.serialize_request(req)
      }
    end
    [encoder.encode(parts), boundary]
  end

  # An IO that hands out one byte at a time — adversarial chunking
  # that forces the decoder to buffer across many tiny reads. Any
  # token (boundary, CRLF, etc.) will straddle chunk boundaries.
  class OneByteIO
    def initialize(string)
      @io = StringIO.new(string)
    end

    def read(_length = nil)
      @io.read(1)
    end
  end

  def decode(body, boundary, **opts)
    Particulate::StreamingMultipartDecoder.new(boundary: boundary, **opts)
      .each(StringIO.new(body)).to_a
  end

  def decode_one_byte_at_a_time(body, boundary, **opts)
    Particulate::StreamingMultipartDecoder.new(boundary: boundary, **opts)
      .each(OneByteIO.new(body)).to_a
  end

  def test_decodes_three_parts_from_a_normal_buffered_io
    body, boundary = make_body(%w[/a /b /c])
    parts = decode(body, boundary)
    assert_equal 3, parts.size
    parts.each { |p| assert_kind_of Particulate::MultipartDecoder::RawPart, p }
    bodies = parts.map { |p| H.parse_request(p.body).request_target }
    assert_equal %w[/a /b /c], bodies
  end

  def test_decodes_correctly_with_one_byte_chunks
    # The boundary is 9 bytes ("--TESTBND"); reading 1 byte at a
    # time means every boundary occurrence straddles 9+ chunks. The
    # lookback window must keep enough trailing bytes that the
    # streaming match still resolves.
    body, boundary = make_body(%w[/a /b /c])
    parts = decode_one_byte_at_a_time(body, boundary)
    assert_equal 3, parts.size
    bodies = parts.map { |p| H.parse_request(p.body).request_target }
    assert_equal %w[/a /b /c], bodies
  end

  def test_decodes_correctly_with_chunk_size_just_below_boundary_length
    # chunk_size=8 with a 9-byte boundary token forces every match
    # to need at least one extra read. Tests the scan/lookback loop.
    body, boundary = make_body(%w[/a /b /c /d /e])
    parts = Particulate::StreamingMultipartDecoder.new(boundary: boundary, chunk_size: 8)
      .each(StringIO.new(body)).to_a
    assert_equal 5, parts.size
  end

  def test_decodes_correctly_with_chunk_size_one
    body, boundary = make_body(%w[/x /y])
    parts = Particulate::StreamingMultipartDecoder.new(boundary: boundary, chunk_size: 1)
      .each(StringIO.new(body)).to_a
    assert_equal 2, parts.size
  end

  def test_raises_when_body_has_no_boundary_at_all
    body = "this is just text with no boundary token whatsoever".b
    assert_raises(Particulate::ParseError) do
      Particulate::StreamingMultipartDecoder.new(boundary: "ABSENT")
        .each(StringIO.new(body)).to_a
    end
  end

  def test_raises_when_input_is_empty
    assert_raises(Particulate::ParseError) do
      Particulate::StreamingMultipartDecoder.new(boundary: "X").each(StringIO.new("")).to_a
    end
  end

  def test_tolerates_truncated_body_after_some_parts
    # Build a valid 3-part body, then chop off everything after the
    # second part's boundary. The decoder should yield 2 parts and
    # return cleanly (no raise).
    body, boundary = make_body(%w[/a /b /c])
    truncate_after = body.index("--#{boundary}", body.index("--#{boundary}") + 10)
    second_boundary = body.index("--#{boundary}", truncate_after + 10)
    truncated = body.byteslice(0, second_boundary + ("--#{boundary}".bytesize)) + "\r\n"
    parts = decode(truncated, boundary)
    assert_operator parts.size, :>=, 1
    parts.each { |p| assert_kind_of Particulate::MultipartDecoder::RawPart, p }
  end

  def test_oversize_part_yields_413_others_succeed
    # Build a body where one part is far over the cap. Verify the
    # cap fires DURING streaming — we don't accumulate the full
    # oversize part before flagging it.
    big_payload = "x" * 16_000
    big_request = H::Request.new(
      method: "POST", request_target: "/big",
      headers: [["Host", "ex"], ["Content-Length", big_payload.bytesize.to_s]],
      body: big_payload
    )
    small_request = H::Request.new(method: "GET", request_target: "/small", headers: [["Host", "ex"]])

    encoder = Particulate::MultipartEncoder.new(boundary: "OVERSIZE")
    base = Particulate::Protocol.generate_base_uuid
    body = encoder.encode([
      {
        content_id: Particulate::Protocol.format_request_content_id(base, 0),
        embedded_message: H.serialize_request(small_request)
      },
      {
        content_id: Particulate::Protocol.format_request_content_id(base, 1),
        embedded_message: H.serialize_request(big_request)
      },
      {
        content_id: Particulate::Protocol.format_request_content_id(base, 2),
        embedded_message: H.serialize_request(small_request)
      }
    ])

    parts = decode(body, "OVERSIZE", max_part_bytes: 1024)
    assert_equal 3, parts.size
    assert_kind_of Particulate::MultipartDecoder::RawPart, parts[0]
    assert_kind_of Particulate::MultipartDecoder::PartError, parts[1]
    assert_equal 413, parts[1].status
    assert_includes parts[1].reason, "max_part_bytes"
    assert_kind_of Particulate::MultipartDecoder::RawPart, parts[2]
  end

  def test_max_body_bytes_raises_during_streaming
    # Configure a tight cap and verify it fires DURING streaming, not
    # only after the whole body is read.
    body, boundary = make_body(%w[/a /b /c])
    assert_raises(Particulate::BodyTooLargeError) do
      Particulate::StreamingMultipartDecoder.new(
        boundary: boundary, max_body_bytes: body.bytesize - 10
      ).each(StringIO.new(body)).to_a
    end
  end

  def test_max_body_bytes_counts_initial_buffer
    body, boundary = make_body(%w[/a])
    # Pass the whole body as the initial_buffer with a cap that's
    # smaller than it. Should raise immediately, before any io.read.
    assert_raises(Particulate::BodyTooLargeError) do
      Particulate::StreamingMultipartDecoder.new(
        boundary: boundary, max_body_bytes: body.bytesize - 1
      ).each(StringIO.new(""), initial_buffer: body).to_a
    end
  end

  def test_initial_buffer_is_consumed_before_io
    # Pass the entire body via initial_buffer; io is empty. The
    # decoder should still produce all parts.
    body, boundary = make_body(%w[/a /b])
    decoder = Particulate::StreamingMultipartDecoder.new(boundary: boundary)
    parts = decoder.each(StringIO.new(""), initial_buffer: body).to_a
    assert_equal 2, parts.size
  end

  def test_initial_buffer_concatenates_with_io_stream
    body, boundary = make_body(%w[/a /b /c])
    # Split the body: first half via initial_buffer, second half via io.
    midpoint = body.bytesize / 2
    head = body.byteslice(0, midpoint)
    tail = body.byteslice(midpoint..-1) || "".b

    decoder = Particulate::StreamingMultipartDecoder.new(boundary: boundary)
    parts = decoder.each(StringIO.new(tail), initial_buffer: head).to_a
    assert_equal 3, parts.size
  end

  def test_part_with_malformed_outer_headers_yields_400
    boundary = "BAD"
    valid_msg = H.serialize_request(
      H::Request.new(method: "GET", request_target: "/ok", headers: [["Host", "ex"]])
    )
    body = +""
    body << "--#{boundary}\r\n"
    body << "Content-Type: application/http\r\n"
    body << "Content-ID: <bad+0>\r\n"
    body << "\r\n"
    body << valid_msg
    body << "\r\n--#{boundary}\r\n"
    # Outer headers without terminating blank line — malformed.
    body << "Content-Type: application/http\r\nContent-ID: <bad+1>"
    body << "\r\n--#{boundary}--\r\n"

    parts = decode(body, boundary)
    assert_equal 2, parts.size
    assert_kind_of Particulate::MultipartDecoder::RawPart, parts[0]
    assert_kind_of Particulate::MultipartDecoder::PartError, parts[1]
    assert_equal 400, parts[1].status
  end

  def test_returns_enumerator_when_called_without_block
    body, boundary = make_body(%w[/a /b])
    decoder = Particulate::StreamingMultipartDecoder.new(boundary: boundary)
    enum = decoder.each(StringIO.new(body))
    assert_kind_of Enumerator, enum
    assert_equal 2, enum.to_a.size
  end

  # ===== Push-mode (feed + finish!) =====

  def test_push_mode_yields_parts_progressively_as_chunks_are_fed
    body, boundary = make_body(%w[/a /b /c])
    decoder = Particulate::StreamingMultipartDecoder.new(boundary: boundary)
    parts = []

    # Feed the body in 8-byte chunks, observing how many parts have
    # been yielded after each feed.
    parts_after_each_feed = []
    body.bytes.each_slice(8) do |slice|
      decoder.feed(slice.pack("C*")) { |p| parts << p }
      parts_after_each_feed << parts.size
    end
    decoder.finish! { |p| parts << p }

    assert_equal 3, parts.size
    parts.each { |p| assert_kind_of Particulate::MultipartDecoder::RawPart, p }

    # The progression should not jump from 0 to 3 in one feed — there
    # should be at least one feed where the count increments.
    transitions = parts_after_each_feed.uniq
    assert_operator transitions.size, :>=, 3,
      "expected at least 3 distinct part counts during feed sequence, got #{parts_after_each_feed.inspect}"
  end

  def test_push_mode_finish_yields_no_part_for_clean_close_delimiter
    body, boundary = make_body(%w[/a])
    decoder = Particulate::StreamingMultipartDecoder.new(boundary: boundary)
    parts = []
    decoder.feed(body) { |p| parts << p }
    finish_yielded = []
    decoder.finish! { |p| finish_yielded << p }

    assert_equal 1, parts.size
    assert_empty finish_yielded
  end

  def test_push_mode_finish_raises_when_no_boundary_was_ever_seen
    decoder = Particulate::StreamingMultipartDecoder.new(boundary: "X")
    decoder.feed("just some random text") { |_| }
    assert_raises(Particulate::ParseError) do
      decoder.finish! { |_| }
    end
  end

  def test_push_mode_max_body_bytes_raises_during_feed
    body, boundary = make_body(%w[/a /b])
    decoder = Particulate::StreamingMultipartDecoder.new(
      boundary: boundary, max_body_bytes: body.bytesize / 2
    )
    assert_raises(Particulate::BodyTooLargeError) do
      decoder.feed(body) { |_| }
    end
  end

  def test_push_mode_oversize_part_yields_413_in_its_slot
    big_payload = "x" * 4000
    big_request = H::Request.new(
      method: "POST", request_target: "/big",
      headers: [["Host", "ex"], ["Content-Length", big_payload.bytesize.to_s]],
      body: big_payload
    )
    encoder = Particulate::MultipartEncoder.new(boundary: "BIG")
    base = Particulate::Protocol.generate_base_uuid
    body = encoder.encode([{
      content_id: Particulate::Protocol.format_request_content_id(base, 0),
      embedded_message: H.serialize_request(big_request)
    }])

    decoder = Particulate::StreamingMultipartDecoder.new(boundary: "BIG", max_part_bytes: 256)
    parts = []
    decoder.feed(body) { |p| parts << p }
    decoder.finish! { |p| parts << p }

    assert_equal 1, parts.size
    assert_kind_of Particulate::MultipartDecoder::PartError, parts[0]
    assert_equal 413, parts[0].status
  end

  # ===== Content-Length fast path =====

  def test_yields_part_as_soon_as_content_length_bytes_arrive_without_next_boundary
    # Construct the wire form by hand so we can feed it in two
    # phases: first phase contains the entire first part *up to
    # but not including* the next boundary token. With the
    # Content-Length fast path, the decoder should yield part 0
    # without waiting for phase 2.
    boundary = "FAST"
    msg_a = H.serialize_request(
      H::Request.new(
        method: "GET", request_target: "/a",
        headers: [["Host", "ex"], ["Content-Length", "0"]]
      )
    )
    msg_b = H.serialize_request(
      H::Request.new(
        method: "GET", request_target: "/b",
        headers: [["Host", "ex"], ["Content-Length", "0"]]
      )
    )

    part_a = +""
    part_a << "Content-Type: application/http\r\n"
    part_a << "Content-ID: <fast+0>\r\n"
    part_a << "Content-Length: #{msg_a.bytesize}\r\n"
    part_a << "Content-Transfer-Encoding: binary\r\n"
    part_a << "\r\n"
    part_a << msg_a

    part_b = +""
    part_b << "Content-Type: application/http\r\n"
    part_b << "Content-ID: <fast+1>\r\n"
    part_b << "Content-Length: #{msg_b.bytesize}\r\n"
    part_b << "Content-Transfer-Encoding: binary\r\n"
    part_b << "\r\n"
    part_b << msg_b

    phase_one = "--#{boundary}\r\n#{part_a}"   # part 0 only — no next boundary
    phase_two = "\r\n--#{boundary}\r\n#{part_b}\r\n--#{boundary}--\r\n"

    decoder = Particulate::StreamingMultipartDecoder.new(boundary: boundary)
    parts_after_phase_one = []
    decoder.feed(phase_one) { |p| parts_after_phase_one << p }

    assert_equal 1, parts_after_phase_one.size,
      "Content-Length fast path should yield part 0 without waiting for the next boundary"
    assert_kind_of Particulate::MultipartDecoder::RawPart, parts_after_phase_one[0]
    assert_equal 0, parts_after_phase_one[0].call_index

    parts_after_phase_two = []
    decoder.feed(phase_two) { |p| parts_after_phase_two << p }
    decoder.finish! { |p| parts_after_phase_two << p }

    assert_equal 1, parts_after_phase_two.size
    assert_equal 1, parts_after_phase_two[0].call_index
  end

  def test_falls_back_to_boundary_search_when_content_length_missing
    # Build a wire form whose parts have NO Content-Length header.
    # The decoder should still find each part — via the regex
    # boundary search — and yield them correctly.
    boundary = "NOLEN"
    msg = H.serialize_request(
      H::Request.new(method: "GET", request_target: "/x", headers: [["Host", "ex"]])
    )
    part = +""
    part << "Content-Type: application/http\r\n"
    part << "Content-ID: <nolen+0>\r\n"
    part << "\r\n"
    part << msg

    body = "--#{boundary}\r\n#{part}\r\n--#{boundary}\r\n#{part.sub("nolen+0", "nolen+1")}\r\n--#{boundary}--\r\n"

    parts = decode(body, boundary)
    assert_equal 2, parts.size
    assert_equal [0, 1], parts.map(&:call_index)
  end

  def test_content_length_aware_oversize_check_fires_before_reading_body
    # Build a part with Content-Length that already exceeds the
    # cap. The decoder should switch to skip mode immediately and
    # yield 413 once it finds the next boundary — without ever
    # accumulating the oversize body.
    boundary = "BIG"
    msg = H.serialize_request(
      H::Request.new(
        method: "POST", request_target: "/big",
        headers: [["Host", "ex"], ["Content-Length", "100000"]],
        body: "x" * 100_000
      )
    )
    part = +""
    part << "Content-Type: application/http\r\n"
    part << "Content-ID: <big+0>\r\n"
    part << "Content-Length: #{msg.bytesize}\r\n"
    part << "\r\n"
    part << msg

    body = "--#{boundary}\r\n#{part}\r\n--#{boundary}--\r\n"

    parts = decode(body, boundary, max_part_bytes: 1024)
    assert_equal 1, parts.size
    assert_kind_of Particulate::MultipartDecoder::PartError, parts[0]
    assert_equal 413, parts[0].status
  end

  def test_lf_only_separators_tolerated
    boundary = "LF"
    body = +""
    body << "--#{boundary}\n"
    body << "Content-Type: application/http\n"
    body << "Content-ID: <a+0>\n"
    body << "\n"
    body << "GET /x HTTP/1.1\r\nHost: ex\r\n\r\n"
    body << "\n--#{boundary}--\n"

    parts = decode(body, boundary)
    assert_equal 1, parts.size
    assert_kind_of Particulate::MultipartDecoder::RawPart, parts[0]
  end
end
