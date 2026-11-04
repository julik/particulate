# particulate

`application/http` multiplexing for Rack apps.

`particulate` is a two-piece library shipped as one gem:

- **Server side** (`Particulate::Middleware` / `Particulate::Server`) — accept a `multipart/mixed` POST, parse each embedded HTTP request, dispatch it into the rest of your Rack app, and re-multiplex the responses.
- **Client side** (`Particulate::Client`) — buffer N outbound HTTP requests, ship them as a single `multipart/mixed` POST, fan the multiplexed response back out to per-call callbacks as parts land.

Both sides speak the `application/http`-inside-`multipart/mixed` protocol Google's batch endpoints use. The protocol is the contract; client and server can be used independently against any conforming peer.

## Installation

```ruby
gem "particulate"
```

---

# Server

The server side of `particulate` is the piece that accepts a multipart batch POST and dispatches each embedded request into your application. Two ways to plug it in: as Rack middleware (recommended for Rails and most Rack apps), or as a mountable Rack app (for `config.ru`-style mounting or routes-based usage).

## Rails: mount as middleware

The middleware intercepts batch POSTs at a configurable path and dispatches each embedded sub-request back through the rest of the middleware chain — so embedded requests flow through `ActionDispatch::Executor`, session handling, CSRF, the Rails router, and land on the same controllers a direct request would hit. From the controllers' perspective, batch and direct requests are indistinguishable.

Three pieces of configuration; `routes.rb` doesn't need to know about batching at all.

### 1. `config/boot.rb` — set the isolation level before Rails loads

```ruby
ENV["BUNDLE_GEMFILE"] ||= File.expand_path("../Gemfile", __dir__)
require "bundler/setup"
require "bootsnap/setup" if File.exist?(File.expand_path("../Gemfile", __dir__))

# Must land BEFORE any Rails component allocates per-execution-context
# state. Switching the isolation level after state is allocated wipes
# it; config/application.rb is too late if anything in your require
# graph touches Current.* / AR pool during boot.
require "active_support/isolated_execution_state"
ActiveSupport::IsolatedExecutionState.isolation_level = :fiber
```

This is required for `FiberDispatcher` to give each fiber its own `Current.*` slot, AR connection lease, and Rails Executor wrap. (If you're on Falcon, this is on by default.) For `ThreadDispatcher` you can leave the default `:thread`.

### 2. `config/database.yml` — size the AR pool to absorb the worst-case fanout

For `FiberDispatcher` (per-request reactor — see [Dispatchers](#dispatchers) below):

```yaml
production:
  pool: <%= ENV.fetch("RAILS_MAX_THREADS", 5).to_i * ENV.fetch("PARTICULATE_FANOUT", 10).to_i %>
```

For `ThreadDispatcher` (shared pool):

```yaml
production:
  pool: <%= ENV.fetch("RAILS_MAX_THREADS", 5).to_i + ENV.fetch("PARTICULATE_FANOUT", 10).to_i %>
```

The two formulas differ because the dispatchers share resources differently. Details below.

### 3. `config/application.rb` — mount the middleware

```ruby
module YourApp
  class Application < Rails::Application
    config.load_defaults 8.0

    config.middleware.use Particulate::Middleware,
      prefix: "/app/batch",
      dispatcher: Particulate::FiberDispatcher.new(max_concurrency: 10),
      max_calls:      256,
      max_part_bytes: 32 * 1024 * 1024,   # 32 MiB
      max_body_bytes: 256 * 1024 * 1024   # 256 MiB
  end
end
```

That's it. `routes.rb` stays vanilla:

```ruby
Rails.application.routes.draw do
  scope "/app" do
    resources :users
    resources :orders
    resources :reports, only: [:show]
  end
end
```

A client can now POST a multipart batch to `/app/batch`, and each embedded `GET /app/users/1`, `POST /app/orders`, etc. lands on the matching controller. Per-call `Current.*` is reset between sub-requests because each one gets its own Rails Executor wrap. Per-call exceptions are reported as 500 parts in their own slot; the outer batch stays 200 unless the batch itself is malformed.

### Path matching

The middleware accepts one of `at:` (exact / regex / array) or `prefix:`:

| Form | Matches |
|---|---|
| `at: "/app/batch"` | `/app/batch` only |
| `at: %r{\A/app/v\d+/batch\z}` | `/app/v1/batch`, `/app/v2/batch`, … |
| `at: ["/a/batch", %r{/v\d/batch}]` | any item matches (item-by-item type) |
| `prefix: "/app/batch"` | `/app/batch` and `/app/batch/<anything>`, **not** `/app/batchcake` |

The prefix variant honors a slash boundary; both `"/app/batch"` and `"/app/batch/"` produce the same matcher.

## Mount as a Rack app

If you'd rather mount the batch endpoint inside `config.ru` (or `Rack::URLMap`, or via Rails `mount` in `routes.rb`) — for routing visibility, URL helpers, or because your stack isn't middleware-shaped — `Particulate::Server` works as a plain Rack app with the same configuration:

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
                dispatcher: Particulate::ThreadDispatcher.new(max_threads: 8),
                max_calls:  256,
                allow_methods: %w[GET POST PUT PATCH DELETE]),
)
```

The server yields the multipart body one chunk per inner part plus a final close delimiter, and sets no `Content-Length`, so Rack-compatible servers (Puma, Falcon, …) apply `Transfer-Encoding: chunked` automatically and flush each part to the wire as soon as it's produced. On Rack 3 the body is a streaming body (`call(stream)`); on Rack 2.2 it is an Enumerable (`each`). The shape matters under Falcon: it drains Enumerable bodies through an `Enumerator`, whose fiber is not an Async task, and `FiberDispatcher` then fails with "attempt to yield on a not resumed fiber" after the 200 has gone out. Pass `streaming: false` to the server (or the middleware) to force the Enumerable body on a Rack 3 server that does not implement streaming bodies.

## Dispatchers

Three dispatchers, three concurrency models. Pass whichever you want via `dispatcher:`.

| Dispatcher | Concurrency | Where the work runs |
|---|---|---|
| `Particulate::SequentialDispatcher` | none | calling thread, in submission order |
| `Particulate::ThreadDispatcher.new(max_threads: 5)` | preemptive | `Concurrent::FixedThreadPool` of N threads |
| `Particulate::FiberDispatcher.new(max_concurrency: 25)` | cooperative | fibers under an `Async::Reactor` |

The default — when you don't pass `dispatcher:` — is `SequentialDispatcher`. It imposes no thread- or fiber-safety contract on the inner app. Opt into concurrency explicitly.

The two concurrent dispatchers share resources very differently — and this matters when several outer batches are in flight simultaneously (i.e. a Puma worker pool serving multiple requests).

### `ThreadDispatcher` shares one pool across all requests

The `Concurrent::FixedThreadPool` is created once when you call `ThreadDispatcher.new(...)` and lives for the life of the dispatcher. Every Puma worker thread that calls `dispatch.dispatch(...)` pushes work into the same pool. So `max_threads: 10` means **at most 10 sub-requests in flight in this process at any moment**, regardless of how many Puma threads are batching simultaneously.

```
ar_pool >= max_threads + (other concurrent AR usage in the process)
```

You can also inject a pool to share across multiple `Particulate::Server` instances:

```ruby
shared = Concurrent::FixedThreadPool.new(20)
config.middleware.use Particulate::Middleware,
  prefix: "/v1/batch",
  dispatcher: Particulate::ThreadDispatcher.new(pool: shared)

config.middleware.use Particulate::Middleware,
  prefix: "/v2/batch",
  dispatcher: Particulate::ThreadDispatcher.new(pool: shared)
```

### `FiberDispatcher` gives every request its own reactor

The dispatcher instance holds nothing but a number — `max_concurrency`. The reactor, the result queue, and the concurrency-capping semaphore are **all created inside the `Sync { ... }` block on every single `#dispatch` call** and torn down when the call returns.

When you mount the middleware once at boot and Puma serves N concurrent requests through it, each request gets its own JIT `Async::Reactor`, its own `Async::Queue`, its own `Async::Semaphore`. Two simultaneous batches do not contend on `max_concurrency` — they each get the full budget. The number is a **per-batch cap**, not a process-wide one.

That means worst-case in-flight sub-requests under Puma is:

```
puma_max_threads * max_concurrency
```

…and the AR pool needs to absorb that. With Puma `threads 5, 16` and `max_concurrency: 10`, that's up to 160 connections leased simultaneously.

This is by design. The whole point of `Sync { ... }` is that it doesn't impose a process-wide commitment beyond `IsolatedExecutionState.isolation_level = :fiber`. If you want a process-wide cap on fiber fanout, run on Falcon (where `Sync` reuses the ambient process-wide scheduler) or use `ThreadDispatcher` instead.

## Backstops

The server enforces three configurable caps (defaults shown):

| Setting | Default | What it protects against |
|---|---|---|
| `max_calls` | 256 | Pathological batches with millions of small parts |
| `max_part_bytes` | 32 MiB | A single oversize part |
| `max_body_bytes` | 256 MiB | Unbounded outer-body reads (OOM via huge or slow-chunked POST) |

Any of them can be set to `nil` to disable. `max_part_bytes` and `max_body_bytes` are enforced *during streaming*: an oversize part is rejected at the cap mark, not the full-body mark. The decoder also rejects upfront if a declared `Content-Length` already exceeds the body cap, without reading any bytes off the socket.

Per-part decoding failures (size limit, malformed outer MIME headers) become 4xx response *parts* in that part's slot — sibling parts are unaffected. Whole-batch structural failures (no boundary, too many parts, missing/oversized declared `Content-Length`) return a non-200 outer response.

---

# Client

The client side of `particulate` lets you bundle several HTTP calls into one round trip and consume their responses as they arrive. Two API surfaces — block form and incremental form — both backed by the same streaming decoder.

## Block form

Each call gets its own callback. Callbacks fire **as parts land on the wire**, not after the full response is buffered:

```ruby
client = Particulate::Client.new("https://api.example.com/batch",
                                 default_headers: {"Authorization" => "Bearer ..."})

results = client.batch do |b|
  b.get("/users/1")                           { |r| puts r.json["name"] }
  b.post("/orders", json: {item_id: 42})      { |r| puts r.status }
  b.delete("/sessions/abc")                   { |r| raise "logout failed" unless r.ok? }
end
# results: Array<Particulate::Client::Result> in submission order.
```

`results` is an array indexed by submission order — `results[0]` is the user fetch, regardless of which call's callback fired first.

Each `Result` exposes:

```ruby
result.status           # Integer  (e.g. 200)
result.ok?              # true/false based on 2xx
result.body             # String   (the embedded HTTP body)
result.headers          # Particulate::HttpMessage::Headers
result.header("Etag")   # case-insensitive lookup
result.json             # parsed JSON, memoized; raises on non-JSON
result.call             # the originating Particulate::Client::Call
```

## Incremental form

Build the batch over multiple statements, attach callbacks after the fact, send it explicitly:

```ruby
batch = client.batch
user_call  = batch.get("/users/1")
order_call = batch.post("/orders", json: {item_id: 42})

# Attach a callback after construction:
user_call.on_response { |r| Rails.logger.info("user: #{r.json["name"]}") }

# Send when ready:
results = client.send!(batch)
```

This is the pattern to use when batch construction is conditional or scattered across several methods, or when you want to hold call references for later result correlation.

## Streaming behaviour

The client's multipart decoder is `Content-Length`-aware: each part fires its callback as soon as its declared bytes arrive on the wire, **without** waiting for the next part's leading boundary to delimit it. With a streaming server (the default) and a slow + fast call in the same batch, the fast callback fires when the fast call returns — not when the slow one finishes.

```
client sends 2-call batch with /fast (returns at 0 ms) + /slow (returns at 50 ms):

  37.4 ms   server: inner /fast returns
  37.5 ms   client: CALLBACK fast            ← fires immediately, doesn't wait for /slow
  91.0 ms   server: inner /slow returns
  91.3 ms   client: CALLBACK slow
```

## Transports

Two transports ship in the box:

- `Particulate::Client::Transports::NetHttp` — default; uses `Net::HTTP` with a worker thread that bridges Net::HTTP's push-based `read_body` into a pull-based chunk Enumerator for the streaming decoder.
- `Particulate::Client::Transports::Rack` — drives a Rack app directly (without an HTTP server), useful for in-process tests against your own `Particulate::Server`. Bypasses `Rack::MockRequest` so the wrapped Server's lazy Body is consumed lazily in step with client callbacks.

Pass a transport via the `transport:` kwarg if you want to override:

```ruby
client = Particulate::Client.new(
  "http://example.test/batch",
  transport: Particulate::Client::Transports::Rack.new(my_rack_app)
)
```

## Default headers and per-call overrides

Headers passed to `Client.new(default_headers:)` are sent on the **outer** batch request. They also propagate to each embedded call (so per-call calls inherit `Authorization`, `User-Agent`, etc.) — except for `Authorization` and `Content-Type`, which the embedded calls own per-call. Embedded calls can override anything via the `headers:` kwarg:

```ruby
client.batch do |b|
  b.get("/users/1")                                                  # uses outer Authorization
  b.get("/users/2", headers: {"Authorization" => "Bearer other"})    # override per call
end
```

---

# Protocol

The wire shape mirrors Google's batch endpoints:

- One outer `POST` to a single batch URL.
- Outer `Content-Type: multipart/mixed; boundary=…`.
- Each part has `Content-Type: application/http`, a `Content-ID` of the form `<base-uuid+index>` (request side) or `<response-base-uuid+index>` (response side), and a body that is a literal HTTP/1.1 request or response message.
- Strict CRLF inside embedded messages. No `Transfer-Encoding: chunked` inside parts; bodies are length-delimited via `Content-Length`.

`Content-ID` is the correlation key: response parts may arrive in any order, and the client matches each part to its originating call by index.

## License

MIT
