# frozen_string_literal: true

require_relative "test_helper"
require "rack/mock"
require "rack/urlmap"

class ServerTest < Minitest::Test
  H = Particulate::HttpMessage

  # An echoing inner app: returns a JSON-ish description of what it saw,
  # plus optional behavior triggered by special PATH_INFO values.
  class EchoApp
    def initialize
      @last_env = nil
    end

    attr_reader :last_env

    def call(env)
      @last_env = env
      case env["PATH_INFO"]
      when "/boom"
        raise "kaboom"
      when "/redirect"
        ["302", {"location" => "/elsewhere", "set-cookie" => "session=abc"}, []]
      when "/cookies-multi"
        # Rack 3 multi-value cookies via Hash with Array value.
        [200, {"content-type" => "text/plain", "set-cookie" => ["a=1", "b=2"]}, ["multi-cookie"]]
      else
        body = "method=#{env["REQUEST_METHOD"]} path=#{env["PATH_INFO"]} qs=#{env["QUERY_STRING"]} body=#{env["rack.input"].read}"
        [200, {"content-type" => "text/plain"}, [body]]
      end
    end
  end

  def setup
    @inner = EchoApp.new
    @server = Particulate::Server.new(@inner)
  end

  def make_batch_body(requests, boundary: nil)
    encoder = Particulate::MultipartEncoder.new(boundary: boundary)
    base = Particulate::Protocol.generate_base_uuid
    parts = requests.each_with_index.map do |req, i|
      {
        content_id: Particulate::Protocol.format_request_content_id(base, i),
        embedded_message: H.serialize_request(req)
      }
    end
    [encoder.encode(parts), encoder.boundary]
  end

  def post(body, content_type: nil, method: "POST")
    Rack::MockRequest.new(@server).request(method, "/batch",
      input: body,
      "CONTENT_TYPE" => content_type).tap(&:body)
  end

  def decode_response(res)
    boundary = Particulate::Protocol.extract_boundary(res.headers["content-type"])
    Particulate::MultipartDecoder.decode(res.body, boundary: boundary)
  end

  def test_dispatches_each_part_to_inner_app
    requests = [
      H::Request.new(method: "GET", request_target: "/users/1", headers: [["Host", "ex"]]),
      H::Request.new(method: "GET", request_target: "/orders?dry_run=1", headers: [["Host", "ex"]])
    ]
    body, boundary = make_batch_body(requests)
    res = post(body, content_type: "multipart/mixed; boundary=#{boundary}")

    assert_equal 200, res.status
    parts = decode_response(res)
    assert_equal 2, parts.size

    inner = parts.map { |p| H.parse_response(p.body) }
    assert_equal [200, 200], inner.map(&:status)
    assert_includes inner[0].body, "method=GET"
    assert_includes inner[0].body, "path=/users/1"
    assert_includes inner[1].body, "qs=dry_run=1"
  end

  def test_per_call_exception_becomes_500_part_outer_stays_200
    requests = [
      H::Request.new(method: "GET", request_target: "/ok", headers: [["Host", "ex"]]),
      H::Request.new(method: "GET", request_target: "/boom", headers: [["Host", "ex"]]),
      H::Request.new(method: "GET", request_target: "/also-ok", headers: [["Host", "ex"]])
    ]
    body, boundary = make_batch_body(requests)

    err_seen = []
    server = Particulate::Server.new(@inner, on_error: ->(_req, e) { err_seen << e.message })
    res = mock_post("/batch", server: server, input: body, "CONTENT_TYPE" => "multipart/mixed; boundary=#{boundary}")

    assert_equal 200, res.status
    parts = decode_response(res).map { |p| H.parse_response(p.body) }
    assert_equal [200, 500, 200], parts.map(&:status)
    assert_includes parts[1].body, "kaboom"
    assert_equal ["kaboom"], err_seen
  end

  def test_rejects_non_post
    res = Rack::MockRequest.new(@server).get("/batch")
    assert_equal 405, res.status
  end

  def test_rejects_wrong_content_type
    res = mock_post("/batch", input: "x", "CONTENT_TYPE" => "application/json")
    assert_equal 415, res.status
  end

  def test_rejects_missing_boundary
    res = mock_post("/batch", input: "x", "CONTENT_TYPE" => "multipart/mixed")
    assert_equal 400, res.status
  end

  def test_rejects_too_many_parts
    server = Particulate::Server.new(@inner, max_calls: 2)
    requests = 3.times.map { |i| H::Request.new(method: "GET", request_target: "/x#{i}", headers: [["Host", "ex"]]) }
    body, boundary = make_batch_body(requests)
    res = mock_post("/batch", server: server, input: body, "CONTENT_TYPE" => "multipart/mixed; boundary=#{boundary}")
    assert_equal 400, res.status
    assert_includes res.body, "max_calls"
  end

  def test_disallowed_method_in_part_yields_405_part
    server = Particulate::Server.new(@inner, allow_methods: %w[GET])
    requests = [H::Request.new(method: "DELETE", request_target: "/x", headers: [["Host", "ex"]])]
    body, boundary = make_batch_body(requests)
    res = mock_post("/batch", server: server, input: body, "CONTENT_TYPE" => "multipart/mixed; boundary=#{boundary}")
    assert_equal 200, res.status
    parts = decode_response(res).map { |p| H.parse_response(p.body) }
    assert_equal [405], parts.map(&:status)
  end

  def test_inner_set_cookie_preserved_per_part
    requests = [H::Request.new(method: "GET", request_target: "/redirect", headers: [["Host", "ex"]])]
    body, boundary = make_batch_body(requests)
    res = post(body, content_type: "multipart/mixed; boundary=#{boundary}")
    parts = decode_response(res).map { |p| H.parse_response(p.body) }
    assert_equal 302, parts[0].status
    assert_equal "session=abc", parts[0].headers["set-cookie"]
    assert_equal "/elsewhere", parts[0].headers["location"]
    # Outer response must NOT carry inner cookies.
    refute(res.headers["set-cookie"])
  end

  def test_multi_value_set_cookie_preserved
    requests = [H::Request.new(method: "GET", request_target: "/cookies-multi", headers: [["Host", "ex"]])]
    body, boundary = make_batch_body(requests)
    res = post(body, content_type: "multipart/mixed; boundary=#{boundary}")
    parts = decode_response(res).map { |p| H.parse_response(p.body) }
    cookies = parts[0].headers.get_all("set-cookie")
    assert_equal ["a=1", "b=2"], cookies
  end

  def test_inner_env_has_blank_script_name_and_no_hijack
    requests = [H::Request.new(method: "GET", request_target: "/probe", headers: [["Host", "ex"]])]
    body, boundary = make_batch_body(requests)
    post(body, content_type: "multipart/mixed; boundary=#{boundary}")
    assert_equal "", @inner.last_env["SCRIPT_NAME"]
    assert_equal false, @inner.last_env["rack.hijack?"]
    refute @inner.last_env.key?("HTTP_HOST_LIST") # sanity: no garbage keys
  end

  def test_inherits_outer_server_metadata
    requests = [H::Request.new(method: "GET", request_target: "/probe", headers: [["Host", "ex"]])]
    body, boundary = make_batch_body(requests)
    mock_post("/batch",
      input: body,
      "CONTENT_TYPE" => "multipart/mixed; boundary=#{boundary}",
      "SERVER_NAME" => "api.example.com",
      "SERVER_PORT" => "443",
      "rack.url_scheme" => "https",
      "REMOTE_ADDR" => "10.0.0.1")
    env = @inner.last_env
    assert_equal "api.example.com", env["SERVER_NAME"]
    assert_equal "443", env["SERVER_PORT"]
    assert_equal "https", env["rack.url_scheme"]
    assert_equal "10.0.0.1", env["REMOTE_ADDR"]
  end

  def test_auth_inheritance_inherit_default
    inner = nil
    capture = ->(env) { inner = env; [200, {}, [""]] }
    server = Particulate::Server.new(capture)
    requests = [H::Request.new(method: "GET", request_target: "/probe", headers: [["Host", "ex"]])]
    body, boundary = make_batch_body(requests)
    mock_post("/batch", server: server,
      input: body,
      "CONTENT_TYPE" => "multipart/mixed; boundary=#{boundary}",
      "HTTP_AUTHORIZATION" => "Bearer outer-token")
    assert_equal "Bearer outer-token", inner["HTTP_AUTHORIZATION"]
  end

  def test_auth_inheritance_strict_does_not_inherit
    inner = nil
    capture = ->(env) { inner = env; [200, {}, [""]] }
    server = Particulate::Server.new(capture, auth_inheritance: :strict)
    requests = [H::Request.new(method: "GET", request_target: "/probe", headers: [["Host", "ex"]])]
    body, boundary = make_batch_body(requests)
    mock_post("/batch", server: server,
      input: body,
      "CONTENT_TYPE" => "multipart/mixed; boundary=#{boundary}",
      "HTTP_AUTHORIZATION" => "Bearer outer-token")
    refute inner.key?("HTTP_AUTHORIZATION")
  end

  def test_inner_authorization_overrides_outer
    inner = nil
    capture = ->(env) { inner = env; [200, {}, [""]] }
    server = Particulate::Server.new(capture)
    requests = [H::Request.new(method: "GET", request_target: "/probe",
      headers: [["Host", "ex"], ["Authorization", "Bearer inner-token"]])]
    body, boundary = make_batch_body(requests)
    mock_post("/batch", server: server,
      input: body,
      "CONTENT_TYPE" => "multipart/mixed; boundary=#{boundary}",
      "HTTP_AUTHORIZATION" => "Bearer outer-token")
    assert_equal "Bearer inner-token", inner["HTTP_AUTHORIZATION"]
  end

  def test_multi_app_via_url_map
    users_app = ->(env) { [200, {"content-type" => "text/plain"}, ["users:#{env["PATH_INFO"]}"]] }
    orders_app = ->(env) { [200, {"content-type" => "text/plain"}, ["orders:#{env["PATH_INFO"]}"]] }
    api = Rack::URLMap.new("/users" => users_app, "/orders" => orders_app)
    server = Particulate::Server.new(api)

    requests = [
      H::Request.new(method: "GET", request_target: "/users/42", headers: [["Host", "ex"]]),
      H::Request.new(method: "POST", request_target: "/orders", headers: [["Host", "ex"]])
    ]
    body, boundary = make_batch_body(requests)
    res = mock_post("/batch", server: server, input: body, "CONTENT_TYPE" => "multipart/mixed; boundary=#{boundary}")

    parts = decode_response(res).map { |p| H.parse_response(p.body) }
    assert_equal "users:/42", parts[0].body
    assert_equal "orders:", parts[1].body
  end

  def test_inner_request_body_round_trips
    payload = %({"item":42,"qty":3})
    requests = [H::Request.new(
      method: "POST",
      request_target: "/orders",
      headers: [["Host", "ex"], ["Content-Type", "application/json"], ["Content-Length", payload.bytesize.to_s]],
      body: payload
    )]
    body, boundary = make_batch_body(requests)
    res = post(body, content_type: "multipart/mixed; boundary=#{boundary}")
    parts = decode_response(res).map { |p| H.parse_response(p.body) }
    assert_includes parts[0].body, "body=#{payload}"
  end

  def test_response_content_id_format
    requests = [H::Request.new(method: "GET", request_target: "/ok", headers: [["Host", "ex"]])]
    body, boundary = make_batch_body(requests)
    res = post(body, content_type: "multipart/mixed; boundary=#{boundary}")
    parts = decode_response(res)
    assert_match(/<response-[0-9a-f-]+\+0>/, parts[0].headers["content-id"])
  end

  # MockResponse runs a streaming body only when #body is read; read it so
  # the inner app has seen the request by the time a test looks.
  def mock_post(path, server: @server, **options)
    Rack::MockRequest.new(server).post(path, **options).tap(&:body)
  end
end
