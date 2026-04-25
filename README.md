# particulate

`application/http` multiplexing for Rack apps.

`particulate` is a two-piece library shipped as one gem:

- `Particulate::Client` — buffers N outbound HTTP requests, ships them as a single `multipart/mixed` POST, fans the multiplexed response back out to per-call callbacks.
- `Particulate::Server` — a mountable Rack app that accepts the batch POST, parses each embedded request, dispatches it into a nested Rack app (or a `Rack::URLMap` of nested apps), and re-multiplexes the responses.

Both sides speak the `application/http`-inside-`multipart/mixed` protocol that Google's batch endpoints use. The protocol is the contract; client and server can be used independently against any conforming peer.

## Installation

Add to your Gemfile:

```ruby
gem "particulate"
```

## Server

```ruby
# config.ru
require "particulate"

api = Rack::URLMap.new(
  "/users"  => UsersApp,
  "/orders" => OrdersApp,
)

run Rack::URLMap.new(
  "/"      => HostApp,
  "/batch" => Particulate::Server.new(api,
                max_calls: 100,
                allow_methods: %w[GET POST PUT PATCH DELETE]),
)
```

A per-call exception is reported as a 500 response part; the outer batch stays 200 unless the batch itself is malformed.

The server returns the multipart body as a Rack-Enumerable, yielding one chunk per inner part plus a final close delimiter. Because no `Content-Length` is set, Rack-compatible servers (Puma, Falcon, …) apply `Transfer-Encoding: chunked` automatically and flush each part to the wire as soon as it's produced. This works on both Rack 2.2+ and Rack 3 — no streaming-callable bodies required.

## Client

```ruby
client = Particulate::Client.new(
  "https://api.example.com/batch",
  default_headers: {"Authorization" => "Bearer ..."},
)

results = client.batch do |b|
  b.get("/users/1")          { |r| puts r.json["name"] }
  b.post("/orders", json: {item_id: 42}) { |r| puts r.status }
  b.delete("/sessions/abc")  { |r| raise "logout failed" unless r.ok? }
end
# results is Array<Particulate::Client::Result> in submission order.
```

Or build the batch incrementally:

```ruby
batch = client.batch
user_call  = batch.get("/users/1")
order_call = batch.post("/orders", json: {item_id: 42})
results = client.send!(batch)
```

## Protocol

The wire shape mirrors Google's batch endpoints:

- One outer `POST` to a single `/batch` URL.
- Outer `Content-Type: multipart/mixed; boundary=…`.
- Each part has `Content-Type: application/http`, a `Content-ID` of the form `<base-uuid+index>` (request side) or `<response-base-uuid+index>` (response side), and a body that is a literal HTTP/1.1 request or response message.
- Strict CRLF inside embedded messages. No `Transfer-Encoding: chunked` inside parts; bodies are length-delimited via `Content-Length`.

`Content-ID` is the correlation key: response parts may arrive in any order, and the client matches each part to its originating call by index.

## Status

This gem is at v0.1 — milestones M1-M3 of the [implementation plan](llm/plans/2026-04-25-rack-batch-plan.md) are done:

- Protocol core (boundary, content-id, encoder/decoder, embedded HTTP serialise/parse).
- Sequential server dispatch with per-call error isolation.
- Client with block- and explicit-form batches.

Streaming (chunked outer response with progressive part flush), threaded fanout, and additional client transports (Faraday, http.rb) are planned per the supplementary plans.

## License

MIT
