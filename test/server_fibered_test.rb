# frozen_string_literal: true

require_relative "test_helper"
require "rack/mock"

# End-to-end: drive the Server with a FiberDispatcher and verify that
# (a) inner calls run cooperatively, (b) per-call exceptions still
# produce 500 multipart parts, and (c) part chunks land in completion
# order while still correlating back to original call indices via
# Content-ID.
class ServerFiberedTest < Minitest::Test
  H = Particulate::HttpMessage

  class TimedApp
    def call(env)
      case env["PATH_INFO"]
      when "/slow"
        sleep 0.05
        [200, {"content-type" => "text/plain"}, ["slow"]]
      when "/fast"
        [200, {"content-type" => "text/plain"}, ["fast"]]
      when "/medium"
        sleep 0.02
        [200, {"content-type" => "text/plain"}, ["medium"]]
      when "/boom"
        raise "kaboom"
      else
        [200, {"content-type" => "text/plain"}, ["seen:#{env["PATH_INFO"]}"]]
      end
    end
  end

  def setup
    @inner = TimedApp.new
    @dispatcher = Particulate::FiberDispatcher.new(max_concurrency: 4)
    @server = Particulate::Server.new(@inner, dispatcher: @dispatcher)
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

  def call_server(body, request_boundary)
    env = ::Rack::MockRequest.env_for(
      "/batch",
      method: "POST",
      input: body,
      "CONTENT_TYPE" => "multipart/mixed; boundary=#{request_boundary}"
    )
    @server.call(env)
  end

  def test_parts_arrive_in_completion_order_with_correct_correlation
    body, boundary = make_batch_body(%w[/slow /fast /medium])
    status, headers, response_body = call_server(body, boundary)
    assert_equal 200, status

    chunks = Particulate.each_chunk(response_body).to_a
    response_boundary = Particulate::Protocol.extract_boundary(headers["content-type"])

    assert_equal 4, chunks.size, "3 part chunks plus a close delimiter"

    parts_in_arrival_order = chunks[0..-2].map do |chunk|
      Particulate::MultipartDecoder.decode(chunk + chunks.last, boundary: response_boundary).first
    end

    assert_equal [1, 2, 0], parts_in_arrival_order.map(&:call_index),
      "fast (1) → medium (2) → slow (0)"

    bodies = parts_in_arrival_order.map { |raw| H.parse_response(raw.body).body }
    assert_equal %w[fast medium slow], bodies
  end

  def test_per_call_exceptions_become_500_parts_outer_stays_200
    body, boundary = make_batch_body(%w[/fast /boom /fast])
    status, headers, response_body = call_server(body, boundary)
    assert_equal 200, status

    full = Particulate.each_chunk(response_body).to_a.join
    response_boundary = Particulate::Protocol.extract_boundary(headers["content-type"])
    raw_parts = Particulate::MultipartDecoder.decode(full, boundary: response_boundary)
    by_index = raw_parts.each_with_object({}) { |raw, h| h[raw.call_index] = H.parse_response(raw.body) }

    assert_equal 200, by_index[0].status
    assert_equal 500, by_index[1].status
    assert_includes by_index[1].body, "kaboom"
    assert_equal 200, by_index[2].status
  end

  def test_concurrent_dispatch_finishes_faster_than_sequential
    body, boundary = make_batch_body(%w[/slow /slow /slow])
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    _status, _headers, rack_body = call_server(body, boundary)
    Particulate.each_chunk(rack_body) { |_| }
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

    assert elapsed < 0.12,
      "expected cooperative dispatch to finish under 120 ms, took #{(elapsed * 1000).round} ms"
  end
end
