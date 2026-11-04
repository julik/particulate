# frozen_string_literal: true

require_relative "test_helper"
require "rack/mock"

class MiddlewareTest < Minitest::Test
  H = Particulate::HttpMessage

  # The "downstream" app — what would be next in the middleware
  # chain after Particulate::Middleware. Echoes what it received so
  # we can verify both that pass-through hits it untouched and that
  # batched embedded requests are dispatched into it.
  class DownstreamApp
    def initialize
      @hits = []
    end

    attr_reader :hits

    def call(env)
      @hits << [env["REQUEST_METHOD"], env["PATH_INFO"]]
      [200, {"content-type" => "text/plain"}, ["seen:#{env["REQUEST_METHOD"]}:#{env["PATH_INFO"]}"]]
    end
  end

  def setup
    @downstream = DownstreamApp.new
  end

  def make_batch_body(requests)
    encoder = Particulate::MultipartEncoder.new
    base = Particulate::Protocol.generate_base_uuid
    parts = requests.each_with_index.map do |(method, target), i|
      req = H::Request.new(method: method, request_target: target, headers: [["Host", "ex"]])
      {
        content_id: Particulate::Protocol.format_request_content_id(base, i),
        embedded_message: H.serialize_request(req)
      }
    end
    [encoder.encode(parts), encoder.boundary]
  end

  def post(stack, path, body: "", content_type: "application/json")
    # A streaming body runs when MockResponse#body is read; read it so the
    # downstream hits the assertions look at have happened.
    Rack::MockRequest.new(stack).post(path, input: body, "CONTENT_TYPE" => content_type).tap(&:body)
  end

  def get(stack, path)
    Rack::MockRequest.new(stack).get(path)
  end

  # ===== Construction guards =====

  def test_requires_at_or_prefix
    assert_raises(ArgumentError) { Particulate::Middleware.new(@downstream) }
  end

  def test_rejects_both_at_and_prefix
    assert_raises(ArgumentError) do
      Particulate::Middleware.new(@downstream, at: "/x", prefix: "/y")
    end
  end

  def test_rejects_unknown_at_type
    assert_raises(ArgumentError) do
      Particulate::Middleware.new(@downstream, at: 42)
    end
  end

  # ===== Pass-through =====

  def test_get_passes_through_even_at_matching_path
    stack = Particulate::Middleware.new(@downstream, at: "/app/batch")
    res = get(stack, "/app/batch")
    assert_equal 200, res.status
    assert_equal [["GET", "/app/batch"]], @downstream.hits
  end

  def test_post_to_non_matching_path_passes_through
    stack = Particulate::Middleware.new(@downstream, at: "/app/batch")
    res = post(stack, "/something/else")
    assert_equal 200, res.status
    assert_equal [["POST", "/something/else"]], @downstream.hits
  end

  # ===== Exact path match =====

  def test_exact_string_match_intercepts_post_on_exact_path
    stack = Particulate::Middleware.new(@downstream, at: "/app/batch")
    body, boundary = make_batch_body([["GET", "/app/users/1"]])
    res = post(stack, "/app/batch", body: body, content_type: "multipart/mixed; boundary=#{boundary}")
    assert_equal 200, res.status
    # The downstream app received the embedded request, not the
    # outer batch.
    assert_equal [["GET", "/app/users/1"]], @downstream.hits
  end

  def test_exact_string_does_not_match_subpath
    stack = Particulate::Middleware.new(@downstream, at: "/app/batch")
    body, boundary = make_batch_body([["GET", "/app/users/1"]])
    res = post(stack, "/app/batch/v2", body: body, content_type: "multipart/mixed; boundary=#{boundary}")
    # Pass through — downstream sees the outer POST as-is.
    assert_equal 200, res.status
    assert_equal [["POST", "/app/batch/v2"]], @downstream.hits
  end

  # ===== Prefix match =====

  def test_prefix_match_matches_bare_path
    stack = Particulate::Middleware.new(@downstream, prefix: "/app/batch")
    body, boundary = make_batch_body([["GET", "/app/users/1"]])
    res = post(stack, "/app/batch", body: body, content_type: "multipart/mixed; boundary=#{boundary}")
    assert_equal 200, res.status
    assert_equal [["GET", "/app/users/1"]], @downstream.hits
  end

  def test_prefix_match_matches_subpath_under_slash
    stack = Particulate::Middleware.new(@downstream, prefix: "/app/batch")
    body, boundary = make_batch_body([["GET", "/app/users/1"]])
    res = post(stack, "/app/batch/v2", body: body, content_type: "multipart/mixed; boundary=#{boundary}")
    assert_equal 200, res.status
    assert_equal [["GET", "/app/users/1"]], @downstream.hits
  end

  def test_prefix_match_respects_slash_boundary
    # /app/batchcake should NOT match prefix /app/batch — that would
    # be a surprising matcher. We require either an exact match on
    # the prefix itself or a slash separator.
    stack = Particulate::Middleware.new(@downstream, prefix: "/app/batch")
    res = post(stack, "/app/batchcake")
    assert_equal 200, res.status
    assert_equal [["POST", "/app/batchcake"]], @downstream.hits
  end

  def test_prefix_match_handles_trailing_slash_in_config
    stack = Particulate::Middleware.new(@downstream, prefix: "/app/batch/")
    body, boundary = make_batch_body([["GET", "/x"]])
    [
      "/app/batch",
      "/app/batch/",
      "/app/batch/v2"
    ].each do |path|
      res = post(stack, path, body: body, content_type: "multipart/mixed; boundary=#{boundary}")
      assert_equal 200, res.status, "expected 200 for #{path}"
    end
  end

  # ===== Regex / Array =====

  def test_regex_match
    stack = Particulate::Middleware.new(@downstream, at: %r{\A/app/v\d+/batch\z})
    body, boundary = make_batch_body([["GET", "/app/v2/users/1"]])
    res = post(stack, "/app/v3/batch", body: body, content_type: "multipart/mixed; boundary=#{boundary}")
    assert_equal 200, res.status
    assert_equal [["GET", "/app/v2/users/1"]], @downstream.hits
  end

  def test_array_match_with_mixed_string_and_regex
    stack = Particulate::Middleware.new(@downstream, at: ["/admin/batch", %r{\A/v2/.+/batch\z}])
    body, boundary = make_batch_body([["GET", "/x"]])

    [
      "/admin/batch",
      "/v2/something/batch"
    ].each do |path|
      res = post(stack, path, body: body, content_type: "multipart/mixed; boundary=#{boundary}")
      assert_equal 200, res.status, "expected 200 for #{path}"
    end
  end

  # ===== End-to-end through chain =====

  def test_embedded_requests_flow_through_downstream_in_dispatch_order
    stack = Particulate::Middleware.new(@downstream, prefix: "/app/batch")
    body, boundary = make_batch_body([
      ["GET", "/app/users/1"],
      ["POST", "/app/orders"],
      ["DELETE", "/app/sessions/abc"]
    ])
    res = post(stack, "/app/batch", body: body, content_type: "multipart/mixed; boundary=#{boundary}")
    assert_equal 200, res.status

    # All three embedded requests landed on the downstream app, and
    # only those — the outer POST never reached it.
    assert_equal(
      [
        ["GET", "/app/users/1"],
        ["POST", "/app/orders"],
        ["DELETE", "/app/sessions/abc"]
      ],
      @downstream.hits
    )
  end

  def test_outer_response_has_multipart_content_type
    stack = Particulate::Middleware.new(@downstream, at: "/app/batch")
    body, boundary = make_batch_body([["GET", "/x"]])
    res = post(stack, "/app/batch", body: body, content_type: "multipart/mixed; boundary=#{boundary}")
    assert_match(%r{\Amultipart/mixed; boundary=}, res.headers["content-type"])
  end

  # ===== Server options propagate =====

  def test_server_options_passed_through
    stack = Particulate::Middleware.new(@downstream, prefix: "/app/batch", max_calls: 2)
    body, boundary = make_batch_body([["GET", "/a"], ["GET", "/b"], ["GET", "/c"]])
    res = post(stack, "/app/batch", body: body, content_type: "multipart/mixed; boundary=#{boundary}")
    assert_equal 400, res.status
    assert_includes res.body, "max_calls"
  end
end
