# frozen_string_literal: true

require_relative "test_helper"
require "rack/mock"
require "concurrent-ruby"

# Pin down where embedded-HTTP parsing actually runs. The Puma worker
# thread should only do the cheap upfront work (boundary split,
# per-part outer MIME header parse). All per-subrequest work — most
# importantly the embedded HTTP request parse — must happen inside
# the dispatcher's worker. Under ThreadDispatcher, that means we
# never see HttpMessage.parse_request on the calling thread, and we
# do see it on multiple distinct worker threads when calls run
# concurrently.
class ServerParseLocalityTest < Minitest::Test
  H = Particulate::HttpMessage

  class TimedApp
    def call(env)
      sleep 0.01 # encourage workers to genuinely parallelize
      [200, {"content-type" => "text/plain"}, ["ok:#{env["PATH_INFO"]}"]]
    end
  end

  def setup
    @inner = TimedApp.new
    @dispatcher = Particulate::ThreadDispatcher.new(max_threads: 4)
    @server = Particulate::Server.new(@inner, dispatcher: @dispatcher)
  end

  def teardown
    @dispatcher&.shutdown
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

  def trace_parse_request_threads
    threads = Concurrent::Array.new
    trace = TracePoint.new(:call) do |tp|
      next unless tp.method_id == :parse_request
      next unless tp.path&.end_with?("http_message.rb")
      threads << Thread.current
    end
    trace.enable
    yield
    threads
  ensure
    trace&.disable
  end

  def test_parse_request_runs_on_dispatcher_workers_not_caller_thread
    body, boundary = make_batch_body(%w[/a /b /c /d])
    caller_thread = Thread.current

    threads_seen = trace_parse_request_threads do
      env = ::Rack::MockRequest.env_for(
        "/batch",
        method: "POST",
        input: body,
        "CONTENT_TYPE" => "multipart/mixed; boundary=#{boundary}"
      )
      _status, _headers, response_body = @server.call(env)
      Particulate.each_chunk(response_body) { |_| } # drain so all jobs run
    end

    # Sanity: parsing did happen.
    assert_equal 4, threads_seen.size,
      "expected 4 parse_request invocations, got #{threads_seen.size}"

    # The whole point: parsing did NOT happen on the caller thread.
    refute_includes threads_seen, caller_thread,
      "embedded HTTP parsing should be deferred into the dispatcher's worker, " \
      "but it ran on the calling thread"

    # Concurrent dispatch should observably land on multiple workers.
    assert_operator threads_seen.uniq.size, :>=, 2,
      "expected parse_request to land on multiple worker threads, got #{threads_seen.map(&:object_id).inspect}"
  end

  def test_sequential_dispatcher_parses_on_caller_thread
    # Inverse property — under SequentialDispatcher there are no
    # workers, so parsing happens on the caller. This pins the
    # contrast: locality is determined by the dispatcher choice.
    body, boundary = make_batch_body(%w[/a /b])
    server = Particulate::Server.new(@inner, dispatcher: Particulate::SequentialDispatcher.new)
    caller_thread = Thread.current

    threads_seen = trace_parse_request_threads do
      env = ::Rack::MockRequest.env_for(
        "/batch",
        method: "POST",
        input: body,
        "CONTENT_TYPE" => "multipart/mixed; boundary=#{boundary}"
      )
      _status, _headers, response_body = server.call(env)
      Particulate.each_chunk(response_body) { |_| }
    end

    assert_equal 2, threads_seen.size
    assert threads_seen.all? { |t| t == caller_thread },
      "SequentialDispatcher should parse on the caller thread; got #{threads_seen.map(&:object_id).inspect}"
  end
end
