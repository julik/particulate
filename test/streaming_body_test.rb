# frozen_string_literal: true

require_relative "test_helper"
require "rack/mock"
require "async"

# The shape of the batch response body: streaming on Rack 3, Enumerable on
# Rack 2.2, and why the shape matters once the FiberDispatcher is involved.
class StreamingBodyTest < Minitest::Test
  H = Particulate::HttpMessage

  ECHO = ->(env) { [200, {"content-type" => "text/plain"}, ["seen:#{env["PATH_INFO"]}"]] }

  class FakeStream
    attr_reader :chunks

    def initialize
      @chunks = []
      @closed = false
    end

    def write(chunk) = @chunks << chunk

    def close = @closed = true

    def closed? = @closed
  end

  def batch_env(paths)
    encoder = Particulate::MultipartEncoder.new
    base = Particulate::Protocol.generate_base_uuid
    parts = paths.each_with_index.map do |path, i|
      req = H::Request.new(method: "GET", request_target: path, headers: [["Host", "ex"]])
      {content_id: Particulate::Protocol.format_request_content_id(base, i), embedded_message: H.serialize_request(req)}
    end
    Rack::MockRequest.env_for("/batch", method: "POST", input: encoder.encode(parts),
      "CONTENT_TYPE" => "multipart/mixed; boundary=#{encoder.boundary}")
  end

  def test_rack_3_answers_with_a_streaming_body_by_default
    skip "Rack 2 keeps the Enumerable body" unless Particulate::Server.rack3?
    status, headers, body = Particulate::Server.new(ECHO).call(batch_env(%w[/a /b]))

    assert_equal 200, status
    assert_match(%r{multipart/mixed}, headers["content-type"])
    assert_kind_of Particulate::Server::StreamingBody, body
    refute_respond_to body, :each, "a body answering both each and call is Enumerable to a Rack 3 server"

    stream = FakeStream.new
    body.call(stream)
    assert stream.closed?
    joined = stream.chunks.join
    assert_includes joined, "seen:/a"
    assert_includes joined, "seen:/b"
    assert_equal 3, stream.chunks.size, "one chunk per part plus the close delimiter"
  end

  def test_streaming_false_keeps_the_enumerable_body
    _, _, body = Particulate::Server.new(ECHO, streaming: false).call(batch_env(%w[/a]))

    assert_kind_of Particulate::Server::Body, body
    assert_includes body.to_a.join, "seen:/a"
  end

  def test_the_stream_is_closed_when_the_dispatch_raises
    dispatcher = Object.new
    def dispatcher.dispatch(_jobs) = raise("kaboom")
    _, _, body = Particulate::Server.new(ECHO, dispatcher: dispatcher, streaming: true).call(batch_env(%w[/a]))
    stream = FakeStream.new

    error = assert_raises(RuntimeError) { body.call(stream) }

    assert_equal "kaboom", error.message
    assert stream.closed?
  end

  # What Falcon does: Protocol::Rack drains an Enumerable body with
  # to_enum(:each).next, so the dispatch runs in an Enumerator fiber that is
  # no Async task. The streaming body runs in the task that called it.
  def test_fiber_dispatch_fails_through_an_enumerator_and_works_when_streamed
    dispatcher = Particulate::FiberDispatcher.new(max_concurrency: 2)
    enumerable = Particulate::Server.new(ECHO, dispatcher: dispatcher, streaming: false)
    streaming = Particulate::Server.new(ECHO, dispatcher: dispatcher, streaming: true)

    Sync do
      _, _, body = enumerable.call(batch_env(%w[/a /b]))
      assert_raises(FiberError) { body.to_enum(:each).next }

      _, _, body = streaming.call(batch_env(%w[/a /b]))
      stream = FakeStream.new
      body.call(stream)
      joined = stream.chunks.join
      assert_includes joined, "seen:/a"
      assert_includes joined, "seen:/b"
      assert stream.closed?
    end
  end
end
