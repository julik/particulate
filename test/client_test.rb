# frozen_string_literal: true

require_relative "test_helper"
require "json"

class ClientTest < Minitest::Test
  # Tiny demo app: routes a couple of paths, echoes others.
  class DemoApp
    def call(env)
      case env["PATH_INFO"]
      when "/users/1"
        body = JSON.generate(id: 1, name: "alice")
        [200, {"content-type" => "application/json", "content-length" => body.bytesize.to_s}, [body]]
      when "/orders"
        payload = env["rack.input"].read
        body = JSON.generate(received: JSON.parse(payload))
        [201, {"content-type" => "application/json"}, [body]]
      when "/boom"
        raise "kaboom"
      when "/sessions/abc"
        [204, {}, []]
      when "/auth-only"
        if env["HTTP_AUTHORIZATION"]
          [200, {"content-type" => "text/plain"}, ["auth=#{env["HTTP_AUTHORIZATION"]}"]]
        else
          [401, {"content-type" => "text/plain"}, ["no auth"]]
        end
      else
        [404, {"content-type" => "text/plain"}, ["not found: #{env["PATH_INFO"]}"]]
      end
    end
  end

  def setup
    @inner = DemoApp.new
    @server = Particulate::Server.new(@inner)
    @transport = Particulate::Client::Transports::Rack.new(@server)
    @client = Particulate::Client.new("http://example.test/batch", transport: @transport)
  end

  def test_block_form_dispatches_and_fires_callbacks
    seen = []
    results = @client.batch do |b|
      b.get("/users/1") { |r| seen << [:user, r.json["name"]] }
      b.post("/orders", json: {item_id: 42}) { |r| seen << [:order, r.json["received"]["item_id"]] }
      b.delete("/sessions/abc") { |r| seen << [:session, r.status] }
    end

    assert_equal 3, results.size
    assert_equal [200, 201, 204], results.map(&:status)
    assert results.all?(&:ok?)
    assert_equal({"id" => 1, "name" => "alice"}, results[0].json)
    assert_equal 42, results[1].json["received"]["item_id"]

    # Callbacks fired in submission order.
    assert_equal [[:user, "alice"], [:order, 42], [:session, 204]], seen
  end

  def test_explicit_form_returns_batch_then_send
    batch = @client.batch
    user_call = batch.get("/users/1")
    order_call = batch.post("/orders", json: {item_id: 7})
    results = @client.send!(batch)

    assert_equal 200, results[0].status
    assert_equal 201, results[1].status
    assert_equal "alice", results[0].json["name"]
    assert_equal user_call, results[0].call
    assert_equal order_call, results[1].call
  end

  def test_callback_attached_after_construction
    seen = nil
    batch = @client.batch
    batch.get("/users/1").on_response { |r| seen = r.json["name"] }
    @client.send!(batch)
    assert_equal "alice", seen
  end

  def test_inner_500_surfaces_as_non_ok_result
    results = @client.batch do |b|
      b.get("/boom")
    end
    assert_equal 500, results[0].status
    refute results[0].ok?
    assert_includes results[0].body, "kaboom"
  end

  def test_each_result_is_correlated_to_its_call_via_content_id
    batch = @client.batch
    a = batch.get("/users/1")
    b = batch.get("/sessions/abc")
    results = @client.send!(batch)
    assert_equal a, results[0].call
    assert_equal b, results[1].call
    # Content-IDs were assigned at send time and end with the index.
    assert_match(/\+0>\z/, a.content_id)
    assert_match(/\+1>\z/, b.content_id)
  end

  def test_default_headers_propagate_to_inner_calls
    client = Particulate::Client.new("http://example.test/batch",
      default_headers: {"X-Tenant" => "acme", "Authorization" => "Bearer outer"},
      transport: @transport)
    results = client.batch do |b|
      b.get("/auth-only")
    end
    # Outer Authorization is inherited by the server-side EnvBuilder
    # (default :inherit mode), so the inner call sees it.
    assert_equal 200, results[0].status
    assert_includes results[0].body, "Bearer outer"
  end

  def test_per_call_headers_override_outer
    client = Particulate::Client.new("http://example.test/batch",
      default_headers: {"Authorization" => "Bearer outer"},
      transport: @transport)
    results = client.batch do |b|
      b.get("/auth-only", headers: {"Authorization" => "Bearer per-call"})
    end
    assert_includes results[0].body, "Bearer per-call"
  end

  def test_empty_batch_raises
    batch = @client.batch
    assert_raises(ArgumentError) { @client.send!(batch) }
  end

  def test_batch_size
    batch = @client.batch
    batch.get("/x")
    batch.get("/y")
    assert_equal 2, batch.size
  end

  def test_post_with_json_sets_content_type_and_length
    batch = @client.batch
    batch.post("/orders", json: {item_id: 1})
    call = batch.calls.first
    assert_equal "application/json", call.headers["Content-Type"]
    refute_nil call.headers["Content-Length"]
    assert_equal "1", JSON.parse(call.body)["item_id"].to_s
  end

  def test_explicit_content_type_not_overridden_by_json
    batch = @client.batch
    batch.post("/orders", json: {x: 1}, headers: {"Content-Type" => "application/vnd.custom+json"})
    assert_equal "application/vnd.custom+json", batch.calls.first.headers["Content-Type"]
  end

  def test_works_against_url_mapped_inner
    inner = ::Rack::URLMap.new(
      "/a" => ->(env) { [200, {"content-type" => "text/plain"}, ["a:#{env["PATH_INFO"]}"]] },
      "/b" => ->(env) { [200, {"content-type" => "text/plain"}, ["b:#{env["PATH_INFO"]}"]] }
    )
    server = Particulate::Server.new(inner)
    client = Particulate::Client.new("http://example.test/batch",
      transport: Particulate::Client::Transports::Rack.new(server))
    results = client.batch do |b|
      b.get("/a/x")
      b.get("/b/y")
    end
    assert_equal "a:/x", results[0].body
    assert_equal "b:/y", results[1].body
  end
end
