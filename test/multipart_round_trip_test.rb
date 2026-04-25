# frozen_string_literal: true

require_relative "test_helper"

# End-to-end test: encode N requests through MultipartEncoder, decode them
# through MultipartDecoder + HttpMessage, verify the originals come back
# byte-for-byte. This is the protocol contract — both sides of the wire
# operate against this shape, regardless of whether the peer is a fellow
# Particulate process or a Google batch endpoint.
class MultipartRoundTripTest < Minitest::Test
  H = Particulate::HttpMessage

  def setup
    @base_uuid = Particulate::Protocol.generate_base_uuid
    @encoder = Particulate::MultipartEncoder.new
  end

  def encode_request_batch(requests)
    parts = requests.each_with_index.map do |req, i|
      {
        content_id: Particulate::Protocol.format_request_content_id(@base_uuid, i),
        embedded_message: H.serialize_request(req)
      }
    end
    @encoder.encode(parts)
  end

  def decode_request_batch(body, boundary: @encoder.boundary)
    Particulate::MultipartDecoder.decode(body, boundary: boundary).map do |raw|
      [raw.call_index, H.parse_request(raw.body)]
    end
  end

  def test_three_request_round_trip_preserves_order_and_content_ids
    requests = [
      H::Request.new(method: "GET", request_target: "/users/1", headers: [["Host", "api.example.com"]]),
      H::Request.new(
        method: "POST", request_target: "/orders",
        headers: [["Host", "api.example.com"], ["Content-Type", "application/json"], ["Content-Length", "11"]],
        body: %({"item":42})
      ),
      H::Request.new(method: "DELETE", request_target: "/sessions/abc", headers: [["Host", "api.example.com"]])
    ]

    body = encode_request_batch(requests)

    assert body.start_with?("--#{@encoder.boundary}\r\n")
    assert body.end_with?("--#{@encoder.boundary}--\r\n")
    assert_equal Encoding::ASCII_8BIT, body.encoding

    decoded = decode_request_batch(body)
    assert_equal [0, 1, 2], decoded.map(&:first)

    assert_equal "GET", decoded[0][1].method
    assert_equal "/users/1", decoded[0][1].request_target
    assert_equal "api.example.com", decoded[0][1].headers["host"]

    assert_equal "POST", decoded[1][1].method
    assert_equal %({"item":42}), decoded[1][1].body

    assert_equal "DELETE", decoded[2][1].method
  end

  def test_response_round_trip_with_status_codes
    body_text = %({"id":42,"name":"alice"})
    responses = [
      H::Response.new(status: 200,
        headers: [["Content-Type", "application/json"], ["Content-Length", body_text.bytesize.to_s]],
        body: body_text),
      H::Response.new(status: 404, headers: [["Content-Length", "0"]]),
      H::Response.new(status: 500, headers: [["Content-Length", "0"]])
    ]

    encoder = Particulate::MultipartEncoder.new
    parts = responses.each_with_index.map do |res, i|
      {
        content_id: Particulate::Protocol.format_response_content_id(@base_uuid, i),
        embedded_message: H.serialize_response(res)
      }
    end
    body = encoder.encode(parts)

    decoded = Particulate::MultipartDecoder.decode(body, boundary: encoder.boundary).map do |raw|
      [raw.call_index, H.parse_response(raw.body)]
    end

    assert_equal [0, 1, 2], decoded.map(&:first)
    assert_equal 200, decoded[0][1].status
    assert_equal body_text, decoded[0][1].body
    assert_equal 404, decoded[1][1].status
    assert_equal 500, decoded[2][1].status

    # Response-side Content-IDs must follow the "<response-...+N>" form.
    assert_match(/<response-[^>]+\+0>/, Particulate::MultipartDecoder.decode(body, boundary: encoder.boundary)[0].headers["content-id"])
  end

  def test_decoder_handles_out_of_order_indices
    # Server is allowed to deliver responses in completion order rather
    # than submission order. Correlation must work via Content-ID, not
    # positional ordering.
    encoder = Particulate::MultipartEncoder.new
    parts_in_completion_order = [2, 0, 1].map do |i|
      res = H::Response.new(status: 200, headers: [["Content-Length", "1"]], body: i.to_s)
      {
        content_id: Particulate::Protocol.format_response_content_id(@base_uuid, i),
        embedded_message: H.serialize_response(res)
      }
    end
    body = encoder.encode(parts_in_completion_order)

    decoded = Particulate::MultipartDecoder.decode(body, boundary: encoder.boundary)
    assert_equal [2, 0, 1], decoded.map(&:call_index)
    decoded.each do |raw|
      res = H.parse_response(raw.body)
      assert_equal raw.call_index.to_s, res.body
    end
  end

  def test_decoder_handles_lf_only_outer_separators
    # Google's parser is permissive on the outer split (`\r?\n?`); we
    # match that behaviour. Hand-build a body that uses only LF before
    # boundaries.
    boundary = "BND_LF_TEST"
    body = +""
    body << "--#{boundary}\n"
    body << "Content-Type: application/http\n"
    body << "Content-ID: <abc+0>\n"
    body << "\n"
    body << "GET /x HTTP/1.1\r\nHost: ex\r\n\r\n"
    body << "\n--#{boundary}--\n"

    decoded = Particulate::MultipartDecoder.decode(body, boundary: boundary)
    assert_equal 1, decoded.size
    assert_equal 0, decoded[0].call_index
    parsed = H.parse_request(decoded[0].body)
    assert_equal "GET", parsed.method
  end

  def test_outer_content_type_announces_boundary
    encoder = Particulate::MultipartEncoder.new(boundary: "MYBOUND")
    assert_equal "multipart/mixed; boundary=MYBOUND", encoder.content_type
    assert_equal "MYBOUND", Particulate::Protocol.extract_boundary(encoder.content_type)
  end

  def test_empty_part_list_produces_just_a_close_delimiter
    body = @encoder.encode([])
    # Decoder considers a body without any boundary occurrences malformed.
    # An empty batch on the wire is just the close delimiter, which has
    # exactly one boundary occurrence — yielding zero parts.
    parts = Particulate::MultipartDecoder.decode(body, boundary: @encoder.boundary)
    assert_equal 0, parts.size
  end

  def test_part_body_can_contain_the_word_boundary_safely
    # Bodies are length-delimited inside the embedded HTTP message, but
    # the outer split is purely textual. As long as the boundary token
    # itself does not appear inside a part, we're fine. With 40-hex
    # boundaries this is collision-safe in practice; verify a harmless
    # near-collision here.
    near_collision = "this body mentions BND but isn't a delimiter"
    encoder = Particulate::MultipartEncoder.new(boundary: "BND-STRICT")
    req = H::Request.new(
      method: "POST", request_target: "/x",
      headers: [["Host", "ex"], ["Content-Length", near_collision.bytesize.to_s]],
      body: near_collision
    )
    body = encoder.encode([
      content_id: "<abc+0>",
      embedded_message: H.serialize_request(req)
    ])
    decoded = Particulate::MultipartDecoder.decode(body, boundary: encoder.boundary)
    assert_equal 1, decoded.size
    assert_equal near_collision, H.parse_request(decoded[0].body).body
  end
end
