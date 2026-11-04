# frozen_string_literal: true

require_relative "test_helper"
require "rack/mock"

# These tests focus on the body shape — verifying that the Server returns
# an iterable body that emits one chunk per part plus the close delimiter,
# without setting Content-Length. This is the foundation Rack/Puma needs
# to apply Transfer-Encoding: chunked automatically and flush each part
# to the wire as soon as it's produced.
class ServerStreamingTest < Minitest::Test
  H = Particulate::HttpMessage

  class TraceApp
    def initialize
      @ordering = []
    end

    attr_reader :ordering

    def call(env)
      @ordering << env["PATH_INFO"]
      [200, {"content-type" => "text/plain"}, ["seen:#{env["PATH_INFO"]}"]]
    end
  end

  def setup
    @inner = TraceApp.new
    @server = Particulate::Server.new(@inner)
  end

  def make_batch_body(targets)
    encoder = Particulate::MultipartEncoder.new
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

  def call_server(body, boundary)
    env = ::Rack::MockRequest.env_for(
      "/batch",
      method: "POST",
      input: body,
      "CONTENT_TYPE" => "multipart/mixed; boundary=#{boundary}"
    )
    @server.call(env)
  end

  def test_response_body_is_enumerable_not_array_of_one_string
    body, boundary = make_batch_body(%w[/a /b /c])
    status, _headers, response_body = call_server(body, boundary)
    assert_equal 200, status

    # The body is streamed (#call on Rack 3, #each on Rack 2.2); it must NOT
    # be a single-element array containing the whole multipart body, which
    # would defeat progressive delivery.
    refute response_body.is_a?(Array), "body should stream, not be a buffered Array"
    assert response_body.respond_to?(:call) || response_body.respond_to?(:each)
    assert_respond_to response_body, :close
  end

  def test_body_yields_one_chunk_per_part_plus_close_delimiter
    body, boundary = make_batch_body(%w[/a /b /c])
    _status, _headers, response_body = call_server(body, boundary)

    chunks = []
    Particulate.each_chunk(response_body) { |chunk| chunks << chunk }

    # 3 parts + 1 close delimiter = 4 chunks
    assert_equal 4, chunks.size

    # First three chunks each contain exactly one inner response.
    chunks[0..2].each_with_index do |chunk, i|
      assert chunk.start_with?("--#{boundary_from_chunk(chunk)}\r\n") ||
        chunk.start_with?("--"), "chunk should begin with boundary: #{chunk[0, 20].inspect}"
      assert_includes chunk, "Content-Type: application/http"
      assert_includes chunk, "+#{i}>"
    end

    # Final chunk is the close delimiter.
    assert_match(/\A--[^-]+--\r\n\z/, chunks.last)
  end

  def test_outer_response_has_no_content_length
    body, boundary = make_batch_body(%w[/a])
    _status, headers, _body = call_server(body, boundary)
    refute headers.key?("content-length"), "Server must not set Content-Length so Rack can apply chunked TE"
    refute headers.key?("Content-Length")
  end

  def test_chunks_are_emitted_lazily_in_dispatch_order
    body, boundary = make_batch_body(%w[/x /y /z])
    _status, _headers, response_body = call_server(body, boundary)

    seen_inner_paths_when_chunk_yielded = []
    Particulate.each_chunk(response_body) do |_chunk|
      # Snapshot the inner app's accumulated trace at the moment this
      # chunk landed. If the body is truly streaming, the trace grows
      # by one entry per chunk we receive (until the close delimiter).
      seen_inner_paths_when_chunk_yielded << @inner.ordering.dup
    end

    # When we got the first chunk, only the first inner call had run.
    assert_equal ["/x"], seen_inner_paths_when_chunk_yielded[0]
    assert_equal %w[/x /y], seen_inner_paths_when_chunk_yielded[1]
    assert_equal %w[/x /y /z], seen_inner_paths_when_chunk_yielded[2]
    # The close-delimiter chunk shows the same final state.
    assert_equal %w[/x /y /z], seen_inner_paths_when_chunk_yielded[3]
  end

  def test_concatenated_chunks_form_a_valid_multipart_response
    body, boundary = make_batch_body(%w[/a /b])
    _status, headers, response_body = call_server(body, boundary)
    full = Particulate.each_chunk(response_body).to_a.join
    response_boundary = Particulate::Protocol.extract_boundary(headers["content-type"])

    parts = Particulate::MultipartDecoder.decode(full, boundary: response_boundary)
    assert_equal 2, parts.size
    parts.each do |raw|
      res = H.parse_response(raw.body)
      assert_equal 200, res.status
    end
  end

  def test_body_close_is_idempotent_and_safe
    body, boundary = make_batch_body(%w[/a])
    _status, _headers, response_body = call_server(body, boundary)
    response_body.close
    response_body.close # must not raise on repeated close
  end

  private

  def boundary_from_chunk(chunk)
    m = /\A--(\S+?)\r\n/.match(chunk)
    m && m[1]
  end
end
