# frozen_string_literal: true

require_relative "test_helper"

class HttpMessageTest < Minitest::Test
  H = Particulate::HttpMessage

  def test_serialize_request_uses_strict_crlf
    req = H::Request.new(
      method: "GET",
      request_target: "/users/1",
      headers: [["Host", "api.example.com"], ["Accept", "application/json"]]
    )
    bytes = H.serialize_request(req)

    assert_equal Encoding::ASCII_8BIT, bytes.encoding
    assert_equal "GET /users/1 HTTP/1.1\r\nHost: api.example.com\r\nAccept: application/json\r\n\r\n", bytes
  end

  def test_serialize_request_with_body
    body = %({"item":42})
    req = H::Request.new(
      method: "POST",
      request_target: "/orders?dry_run=1",
      headers: [["Host", "api.example.com"], ["Content-Type", "application/json"], ["Content-Length", body.bytesize.to_s]],
      body: body
    )
    bytes = H.serialize_request(req)
    assert bytes.include?("\r\n\r\n")
    assert bytes.end_with?(body)
  end

  def test_serialize_response
    body = %({"id":1})
    res = H::Response.new(
      status: 200,
      headers: [["Content-Type", "application/json"], ["Content-Length", body.bytesize.to_s]],
      body: body
    )
    bytes = H.serialize_response(res)
    assert_equal "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 8\r\n\r\n{\"id\":1}", bytes
  end

  def test_serialize_response_uses_default_reason
    res = H::Response.new(status: 404)
    assert_includes H.serialize_response(res), "404 Not Found\r\n"
  end

  def test_serialize_request_rejects_chunked
    req = H::Request.new(
      method: "POST",
      request_target: "/x",
      headers: [["Transfer-Encoding", "chunked"]]
    )
    assert_raises(Particulate::ProtocolError) { H.serialize_request(req) }
  end

  def test_serialize_response_rejects_chunked
    res = H::Response.new(status: 200, headers: [["Transfer-Encoding", "chunked"]])
    assert_raises(Particulate::ProtocolError) { H.serialize_response(res) }
  end

  def test_parse_request_round_trip
    body = %({"item":42})
    req = H::Request.new(
      method: "POST",
      request_target: "/orders?dry_run=1",
      headers: [["Host", "api.example.com"], ["Content-Type", "application/json"], ["Content-Length", body.bytesize.to_s]],
      body: body
    )
    parsed = H.parse_request(H.serialize_request(req))

    assert_equal "POST", parsed.method
    assert_equal "/orders?dry_run=1", parsed.request_target
    assert_equal "/orders", parsed.path
    assert_equal "dry_run=1", parsed.query
    assert_equal "HTTP/1.1", parsed.version
    assert_equal "api.example.com", parsed.headers["host"]
    assert_equal body, parsed.body
  end

  def test_parse_response_round_trip
    body = %({"id":42})
    res = H::Response.new(
      status: 201,
      headers: [["Content-Type", "application/json"], ["Content-Length", body.bytesize.to_s]],
      body: body
    )
    parsed = H.parse_response(H.serialize_response(res))
    assert_equal 201, parsed.status
    assert_equal "Created", parsed.reason
    assert_equal body, parsed.body
    assert parsed.ok?
  end

  def test_parse_request_tolerates_lf_only_line_endings
    raw = "GET /x HTTP/1.1\nHost: ex\n\n"
    parsed = H.parse_request(raw)
    assert_equal "GET", parsed.method
    assert_equal "/x", parsed.request_target
    assert_equal "ex", parsed.headers["host"]
  end

  def test_parse_request_no_body
    raw = "DELETE /sessions/abc HTTP/1.1\r\nHost: ex\r\n\r\n"
    parsed = H.parse_request(raw)
    assert_equal "DELETE", parsed.method
    assert_equal "", parsed.body
  end

  def test_parse_request_raises_on_missing_blank_line
    raw = "GET /x HTTP/1.1\r\nHost: ex"
    assert_raises(Particulate::ParseError) { H.parse_request(raw) }
  end

  def test_parse_request_raises_on_malformed_request_line
    raw = "GET\r\nHost: ex\r\n\r\n"
    assert_raises(Particulate::ParseError) { H.parse_request(raw) }
  end

  def test_parse_request_raises_on_malformed_header
    raw = "GET /x HTTP/1.1\r\nNoColonHere\r\n\r\n"
    assert_raises(Particulate::ParseError) { H.parse_request(raw) }
  end

  def test_parse_response_raises_on_truncated_body
    raw = "HTTP/1.1 200 OK\r\nContent-Length: 100\r\n\r\nshort"
    assert_raises(Particulate::ParseError) { H.parse_response(raw) }
  end

  def test_parse_request_trims_body_to_content_length
    # Outer encoder may append a trailing CRLF; Content-Length is canonical.
    raw = "POST /x HTTP/1.1\r\nContent-Length: 5\r\n\r\nhello\r\n"
    parsed = H.parse_request(raw)
    assert_equal "hello", parsed.body
  end

  def test_headers_preserve_duplicate_set_cookie
    h = H::Headers.new
    h.add("Set-Cookie", "a=1")
    h.add("Set-Cookie", "b=2")
    assert_equal ["a=1", "b=2"], h.get_all("set-cookie")
  end

  def test_request_path_and_query_with_no_query
    req = H::Request.new(method: "GET", request_target: "/users/1")
    assert_equal "/users/1", req.path
    assert_equal "", req.query
  end
end
