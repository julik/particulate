# frozen_string_literal: true

require_relative "test_helper"
require "rack/mock"

# Backstops at the multipart level: max_calls (whole-batch limit)
# and max_part_bytes (per-part limit). Default values are 256 calls
# and 32 MiB per part. Setting either to nil disables the limit.
#
# Per-part decoding failures (size limit, malformed outer headers)
# convert to 4xx response *parts* in their own slot — sibling parts
# are unaffected. Whole-batch structural failures still return a
# non-200 outer response.
class ServerLimitsTest < Minitest::Test
  H = Particulate::HttpMessage

  class EchoApp
    def call(env)
      [200, {"content-type" => "text/plain"}, ["seen:#{env["PATH_INFO"]}"]]
    end
  end

  def setup
    @inner = EchoApp.new
  end

  def make_batch_body(targets, encoder: Particulate::MultipartEncoder.new)
    base = Particulate::Protocol.generate_base_uuid
    parts = targets.each_with_index.map do |target, i|
      req = H::Request.new(method: "GET", request_target: target, headers: [["Host", "ex"]])
      {
        content_id: Particulate::Protocol.format_request_content_id(base, i),
        embedded_message: H.serialize_request(req)
      }
    end
    [encoder.encode(parts), encoder.boundary]
  end

  def call_server(server, body, boundary)
    env = ::Rack::MockRequest.env_for(
      "/batch",
      method: "POST",
      input: body,
      "CONTENT_TYPE" => "multipart/mixed; boundary=#{boundary}"
    )
    server.call(env)
  end

  def decode_response(headers, response_body)
    boundary = Particulate::Protocol.extract_boundary(headers["content-type"])
    full = Particulate.each_chunk(response_body).to_a.join
    Particulate::MultipartDecoder.decode(full, boundary: boundary)
  end

  # ===== max_calls =====

  def test_default_max_calls_is_256
    server = Particulate::Server.new(@inner)
    targets = (0...257).map { |i| "/x#{i}" }
    body, boundary = make_batch_body(targets)
    status, _headers, _body = call_server(server, body, boundary)
    assert_equal 400, status
  end

  def test_max_calls_passes_at_exact_limit
    server = Particulate::Server.new(@inner, max_calls: 3)
    targets = %w[/a /b /c]
    body, boundary = make_batch_body(targets)
    status, headers, response_body = call_server(server, body, boundary)
    assert_equal 200, status
    parts = decode_response(headers, response_body)
    assert_equal 3, parts.size
  end

  def test_max_calls_rejects_one_over_limit
    server = Particulate::Server.new(@inner, max_calls: 2)
    targets = %w[/a /b /c]
    body, boundary = make_batch_body(targets)
    status, _headers, _body = call_server(server, body, boundary)
    assert_equal 400, status
  end

  def test_max_calls_nil_disables_limit
    server = Particulate::Server.new(@inner, max_calls: nil)
    targets = (0...300).map { |i| "/x#{i}" }
    body, boundary = make_batch_body(targets)
    status, headers, response_body = call_server(server, body, boundary)
    assert_equal 200, status
    parts = decode_response(headers, response_body)
    assert_equal 300, parts.size
  end

  # ===== max_part_bytes =====

  def test_default_max_part_bytes_is_32mib
    assert_equal 32 * 1024 * 1024, Particulate::Server::DEFAULT_MAX_PART_BYTES
  end

  def test_part_exceeding_size_limit_yields_413_part_others_unaffected
    # Build one normal-sized request and one overgrown one, then
    # configure a tight per-part cap.
    big_payload = "x" * 8000
    big_request = H::Request.new(
      method: "POST",
      request_target: "/big",
      headers: [["Host", "ex"], ["Content-Length", big_payload.bytesize.to_s]],
      body: big_payload
    )
    small_request = H::Request.new(
      method: "GET",
      request_target: "/small",
      headers: [["Host", "ex"]]
    )

    encoder = Particulate::MultipartEncoder.new
    base = Particulate::Protocol.generate_base_uuid
    body = encoder.encode([
      {
        content_id: Particulate::Protocol.format_request_content_id(base, 0),
        embedded_message: H.serialize_request(small_request)
      },
      {
        content_id: Particulate::Protocol.format_request_content_id(base, 1),
        embedded_message: H.serialize_request(big_request)
      }
    ])
    boundary = encoder.boundary

    server = Particulate::Server.new(@inner, max_part_bytes: 1024)
    status, headers, response_body = call_server(server, body, boundary)
    assert_equal 200, status

    parts = decode_response(headers, response_body)
    by_index = parts.each_with_object({}) { |p, h| h[p.call_index] = H.parse_response(p.body) }

    # The small part went through unscathed.
    assert_equal 200, by_index[0].status
    assert_includes by_index[0].body, "seen:/small"

    # The oversize part is rejected with 413 in its own slot.
    assert_equal 413, by_index[1].status
    assert_includes by_index[1].body, "max_part_bytes"
  end

  def test_max_part_bytes_nil_disables_limit
    big_payload = "x" * (40 * 1024) # 40 KiB > the 32 KiB cap we'd otherwise hit
    big_request = H::Request.new(
      method: "POST",
      request_target: "/big",
      headers: [["Host", "ex"], ["Content-Length", big_payload.bytesize.to_s]],
      body: big_payload
    )
    encoder = Particulate::MultipartEncoder.new
    base = Particulate::Protocol.generate_base_uuid
    body = encoder.encode([
      {
        content_id: Particulate::Protocol.format_request_content_id(base, 0),
        embedded_message: H.serialize_request(big_request)
      }
    ])

    server = Particulate::Server.new(@inner, max_part_bytes: nil)
    status, _headers, response_body = call_server(server, body, encoder.boundary)
    assert_equal 200, status
    parts = Particulate.each_chunk(response_body).to_a
    refute_empty parts
  end

  # ===== max_body_bytes (the unbounded-read backstop) =====

  def test_default_max_body_bytes_is_256_mib
    assert_equal 256 * 1024 * 1024, Particulate::Server::DEFAULT_MAX_BODY_BYTES
  end

  def test_body_exceeding_cap_returns_413_outer_response
    server = Particulate::Server.new(@inner, max_body_bytes: 256)
    # 5 small parts: total body well over 256 bytes once boundaries
    # and outer MIME headers are accounted for.
    targets = (0...5).map { |i| "/long-path-to-add-some-bytes-#{i}" }
    body, boundary = make_batch_body(targets)
    assert_operator body.bytesize, :>, 256

    status, headers, response_body = call_server(server, body, boundary)
    assert_equal 413, status
    full = Particulate.each_chunk(response_body).to_a.join
    assert_includes full, "max_body_bytes"
    refute_equal "multipart/mixed", headers["content-type"][/\Amultipart\/mixed/]&.then { "multipart/mixed" }
  end

  def test_body_exactly_at_cap_passes
    # Build a small batch, then size the cap to its exact bytesize.
    targets = %w[/a /b]
    body, boundary = make_batch_body(targets)
    server = Particulate::Server.new(@inner, max_body_bytes: body.bytesize)
    status, _headers, _body = call_server(server, body, boundary)
    assert_equal 200, status
  end

  def test_declared_content_length_over_cap_rejected_without_reading
    # The body itself is small, but Content-Length lies about its
    # size. We should reject without ever calling input.read.
    body, boundary = make_batch_body(%w[/a])
    huge_declared = 10 * 1024 * 1024 * 1024 # 10 GiB
    server = Particulate::Server.new(@inner, max_body_bytes: 64 * 1024 * 1024)

    read_spy = []
    input = StringIO.new(body)
    input.define_singleton_method(:read) { |*args| read_spy << :called; super(*args) }

    env = ::Rack::MockRequest.env_for(
      "/batch",
      method: "POST",
      input: input,
      "CONTENT_TYPE" => "multipart/mixed; boundary=#{boundary}",
      "CONTENT_LENGTH" => huge_declared.to_s
    )
    status, _headers, response_body = server.call(env)
    assert_equal 413, status
    assert_includes Particulate.each_chunk(response_body).to_a.join, "Content-Length"
    assert_empty read_spy, "we should reject before touching rack.input"
  end

  def test_max_body_bytes_nil_disables_cap
    body, boundary = make_batch_body(%w[/a /b /c])
    server = Particulate::Server.new(@inner, max_body_bytes: nil)
    status, _headers, _body = call_server(server, body, boundary)
    assert_equal 200, status
  end

  def test_chunked_reader_handles_empty_body
    server = Particulate::Server.new(@inner, max_body_bytes: 1024)
    env = ::Rack::MockRequest.env_for(
      "/batch", method: "POST", input: "",
      "CONTENT_TYPE" => "multipart/mixed; boundary=any"
    )
    # Empty body has no boundary, so we expect a 400 (malformed batch),
    # not a crash from the chunked reader.
    status, _headers, _body = server.call(env)
    assert_equal 400, status
  end

  def test_chunked_reader_handles_body_split_across_many_chunks
    # The input stream returns very small chunks per read — exercise
    # the chunked accumulation loop hard.
    body, boundary = make_batch_body(%w[/a /b /c])
    server = Particulate::Server.new(@inner, max_body_bytes: 1024 * 1024)

    input = StringIO.new(body)
    # Force every read() to return at most 7 bytes — pathological
    # chunking. The cap loop should still reassemble the full body.
    original_read = input.method(:read)
    input.define_singleton_method(:read) do |*args|
      length = args.first
      if length.nil?
        original_read.call
      else
        original_read.call([length, 7].min)
      end
    end

    env = ::Rack::MockRequest.env_for(
      "/batch", method: "POST", input: input,
      "CONTENT_TYPE" => "multipart/mixed; boundary=#{boundary}"
    )
    status, headers, response_body = server.call(env)
    assert_equal 200, status
    parts = decode_response(headers, response_body)
    assert_equal 3, parts.size
  end

  # ===== Per-part outer-header parse failures =====

  def test_malformed_outer_part_yields_400_other_parts_succeed
    # Build a body by hand: a valid part, a part missing the blank
    # line between its outer MIME headers and embedded body, and a
    # final valid part. The middle part should land as 400; the
    # other two should go through.
    boundary = "BND-MIXED"
    valid_msg_a = H.serialize_request(
      H::Request.new(method: "GET", request_target: "/a", headers: [["Host", "ex"]])
    )
    valid_msg_c = H.serialize_request(
      H::Request.new(method: "GET", request_target: "/c", headers: [["Host", "ex"]])
    )

    body = +""
    body << "--#{boundary}\r\n"
    body << "Content-Type: application/http\r\n"
    body << "Content-ID: <bad+0>\r\n"
    body << "\r\n"
    body << valid_msg_a
    body << "\r\n--#{boundary}\r\n"
    # Outer headers with no terminating blank line — malformed at
    # the part level.
    body << "Content-Type: application/http\r\nContent-ID: <bad+1>"
    body << "\r\n--#{boundary}\r\n"
    body << "Content-Type: application/http\r\n"
    body << "Content-ID: <bad+2>\r\n"
    body << "\r\n"
    body << valid_msg_c
    body << "\r\n--#{boundary}--\r\n"

    server = Particulate::Server.new(@inner)
    status, headers, response_body = call_server(server, body, boundary)
    assert_equal 200, status

    parts = decode_response(headers, response_body)
    by_index = parts.each_with_object({}) { |p, h| h[p.call_index] = H.parse_response(p.body) }

    assert_equal 200, by_index[0].status, "first valid part should succeed"
    assert_equal 400, by_index[1].status, "malformed outer part should yield 400 in its own slot"
    assert_equal 200, by_index[2].status, "third valid part should succeed regardless of sibling failure"
  end
end
