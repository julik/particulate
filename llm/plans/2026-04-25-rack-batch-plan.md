# `rack-batch`: `application/http` multiplexing for Rack apps

**Status:** scratch architecture / plan
**Date:** 2026-04-25
**Target repo:** TBD (new repo, not cora)

A two-piece library shipped as one gem:

- **`RackBatch::Client`** — buffers N outbound HTTP requests, ships them as a single `multipart/mixed` POST, fans the multiplexed response back out to per-call callbacks.
- **`RackBatch::Server`** — a mountable Rack app that accepts the batch POST, parses each embedded request, dispatches it into a nested Rack app (or a `Rack::URLMap` of nested apps), and re-multiplexes the responses.

Both sides speak the same `application/http`-inside-`multipart/mixed` protocol that Google's batch endpoints use. The protocol is the contract; client and server can be used independently against any conforming peer.

---

## 1. Background: Google's multiplexing, formalized

Pulled from `google-apis-core` 0.15.1 (`lib/google/apis/core/{batch,multipart}.rb`). This is the protocol we're adopting wholesale.

### 1.1 Wire shape

The whole batch is **one** outer HTTP request to a single `/batch` endpoint. The body is `multipart/mixed`. Each part is `Content-Type: application/http`, and the part body is a serialized HTTP/1.1 request (request-line + headers + CRLF + body). The server replies with `multipart/mixed` whose parts each contain a serialized HTTP/1.1 response.

```mermaid
sequenceDiagram
    participant C as Client
    participant N as Network (1 TLS, 1 RTT)
    participant S as Server

    Note over C: collect N calls<br/>assign content-ids<br/>"<uuid+0>", "<uuid+1>", ...
    C->>N: POST /batch<br/>Content-Type: multipart/mixed; boundary=BND
    N->>S: same request
    Note over S: split parts on boundary<br/>parse each application/http<br/>dispatch to inner app(s)<br/>collect [status, headers, body]
    S->>N: 200 OK<br/>Content-Type: multipart/mixed; boundary=BND2
    N->>C: same response
    Note over C: split parts on BND2<br/>parse each embedded HTTP response<br/>match Content-ID "<response-uuid+i>"<br/>fire per-call callback
```

### 1.2 Boundary

Generated client-side as `Digest::SHA1.hexdigest(SecureRandom.random_bytes(8))` — 40 hex chars, collision-safe and trivially escape-free. Server picks its own boundary for the response.

### 1.3 Per-part headers (request side)

```
Content-Type: application/http
Content-Id: <BASE_UUID+INDEX>
Content-Length: N
Content-Transfer-Encoding: binary
```

`Content-Id` is the correlation key. Format: `<base_uuid+index>`, e.g. `<f47ac10b-…+3>`.

### 1.4 Per-part headers (response side)

Same shape, but `Content-ID` is `<response-<base_uuid>+<index>>`. Google's parser regex-extracts the trailing integer — that's how it pairs each response part with the originating call. Falls back to positional index if the header is missing.

### 1.5 Embedded HTTP message

A literal HTTP/1.1 message — request-URI is **absolute path** (not full URL), version is `HTTP/1.1`, line terminator is strict CRLF, headers include a `Host:` line, blank line separates headers from body. Per-call `Authorization` headers are emitted independently of the outer request's auth.

### 1.6 Parsing approach in `google-apis-core`

Splits on `/\r?\n?--<boundary>/`, drops the empty preamble and `--`-terminated epilogue, then for each part splits on the first blank line to separate the outer MIME headers from the inner HTTP message. The inner message is parsed by hand: split on `\n` for the status line, split on the next blank line for inner headers vs. body. No streaming, no MIME library, ~230 LOC total.

### 1.7 What's load-bearing

- **`application/http`** as the part type (RFC 2616 §19.1) — this is the convention that says "part body is itself an HTTP message."
- **`Content-Id` round-trip** for correlation — order is preserved in practice but not contractually relied upon.
- **Strict CRLF** in the embedded message — Google is permissive on the outer multipart split (`\r?\n?`) but strict in what it emits.
- **One outer auth, optional per-call auth** — the outer request authenticates the connection; inner `Authorization` headers re-authenticate each inner call as if it were standalone.

### 1.8 Why this exists at all

It's an HTTP/1.1-era latency workaround: one TLS handshake, one TCP RTT, instead of N. With HTTP/2 multiplexing the per-connection wins are mostly absorbed by the protocol — but `application/http` batching survives because (a) it's a clean per-resource API still, (b) it amortizes routing/middleware cost on the server, and (c) it's a stable documented interface decoupled from transport.

---

## 2. Public API sketch

### 2.1 Client

```ruby
client = RackBatch::Client.new(
  "https://api.example.com/batch",
  adapter: :net_http,                # or :faraday, :http
  default_headers: { "Authorization" => "Bearer …" },
)

results = client.batch do |b|
  b.get("/users/1")           { |res| puts res.json["name"] }
  b.post("/orders",
    json: { item_id: 42 })    { |res| order = res.json }
  b.delete("/sessions/abc")   { |res| raise "logout failed" unless res.ok? }
end
# `results` is an Array<RackBatch::Result> in submission order.
# Per-call callbacks fire as parts are decoded.
```

`b.<verb>` returns a `RackBatch::Call` (so the caller can attach a callback later, or hold a `Future` for promise-style usage). Block form is sugar.

A second mode for promise lovers:

```ruby
batch = client.batch
fut1 = batch.get("/users/1")          # Concurrent::Promise or similar
fut2 = batch.post("/orders", json: …)
batch.send!                            # one network round-trip
user = fut1.value!
```

### 2.2 Server

Mountable as a plain Rack app:

```ruby
# config.ru
require "rack-batch"

api = Rack::URLMap.new(
  "/users"  => UsersApp,
  "/orders" => OrdersApp,
)

run Rack::URLMap.new(
  "/"      => HostApp,
  "/batch" => RackBatch::Server.new(api,
                max_calls: 100,
                allow_methods: %w[GET POST PUT PATCH DELETE],
                parallel: false),
)
```

Convenience builder for common case:

```ruby
batch = RackBatch::Server.build do |s|
  s.mount "/users",  UsersApp
  s.mount "/orders", OrdersApp
  s.fallback HostApp        # for paths not matching a mount
end
```

(Internally just constructs a `Rack::URLMap`. The "nested apps" feature is essentially "compose with `URLMap`, plus a config DSL for ergonomics.")

### 2.3 Result / Response objects

Symmetric on both sides:

```ruby
class RackBatch::Result
  attr_reader :status, :headers, :body, :call
  def ok?; (200..299).include?(status); end
  def json; @json ||= JSON.parse(body); end
end
```

---

## 3. Architecture

### 3.1 Module layout

```
lib/rack-batch.rb
lib/rack_batch/
  ├── version.rb
  ├── protocol.rb           # boundary gen, content-id formatting/parsing, constants
  ├── multipart_encoder.rb  # builds multipart/mixed bodies (composite IO)
  ├── multipart_decoder.rb  # splits multipart/mixed into raw parts
  ├── http_message.rb       # serialize/parse embedded HTTP/1.1 messages
  ├── client.rb
  ├── client/
  │     ├── batch.rb        # the builder yielded to .batch { … }
  │     ├── call.rb         # method, url, headers, body, callback, content_id
  │     ├── result.rb
  │     └── adapters/
  │            ├── net_http.rb
  │            ├── faraday.rb
  │            └── http_rb.rb
  └── server.rb
       ├── env_builder.rb   # outer env + parsed sub-request → inner env
       ├── response_encoder.rb
       └── errors.rb
```

### 3.2 Client flow

```mermaid
flowchart TD
    A["client.batch do |b|<br/>  b.get('/x')<br/>  b.post('/y', …)<br/>end"] --> B[Batch<br/>collects Calls + callbacks<br/>assigns content_id 'uuid+i']
    B --> C[MultipartEncoder<br/>per Call: '--BND' + part headers<br/>+ blank line + embedded HTTP request<br/>close with '--BND--']
    C --> D[Adapter<br/>Net::HTTP / Faraday / http.rb<br/>POST batch URL with<br/>Content-Type: multipart/mixed]
    D --> E[MultipartDecoder<br/>split on /\\r?\\n?--BND/<br/>drop preamble and epilogue]
    E --> F[HttpMessage.parse<br/>response mode<br/>outer MIME headers<br/>then inner status + headers + body]
    F --> G[Correlate via Content-ID<br/>fire per-Call callback<br/>or fulfill Future]
```

### 3.3 Server flow

```mermaid
flowchart TD
    A["POST /batch<br/>Content-Type: multipart/mixed; boundary=…"] --> B[Server#call env<br/>guards and limits<br/>reject if not POST<br/>reject if wrong CT<br/>reject if calls exceed max]
    B --> C[MultipartDecoder<br/>shared with client]
    C --> D{For each part}
    D --> E[HttpMessage.parse<br/>request mode<br/>request-line + headers + body]
    E --> F[EnvBuilder<br/>inherit server.* and rack.* from outer env<br/>override REQUEST_METHOD PATH_INFO QUERY_STRING<br/>set HTTP_* from inner headers<br/>rack.input = StringIO of inner body]
    F --> G[inner_app.call env<br/>rescued per call<br/>exception becomes 500 part<br/>batch continues]
    G --> H[ResponseEncoder<br/>status headers body<br/>becomes application/http part]
    H --> D
    D -->|all parts done| I[MultipartEncoder<br/>wrap all parts in multipart/mixed]
    I --> J["200 OK<br/>Content-Type: multipart/mixed; boundary=…"]
```

---

## 4. Parser strategy: what to reuse

### 4.1 Multipart split (both sides)

**Don't use `Rack::Multipart::Parser`.** It's a state-machine geared to form fields — its `Handler` builds `params` keyed by `Content-Disposition: form-data; name=…`. Our parts have no `Content-Disposition`; the relevant header is `Content-Type: application/http`.

We do, however, want the **boundary parsing** Rack already does correctly — extracting the boundary from a `Content-Type` value with quoted strings, parameters in any order, etc.:

```ruby
# Rack ships this; reuse:
Rack::Multipart::Parser.parse_boundary(content_type)
```

The body split itself is ~10 LOC of regex (we'll match Google's permissive `/\r?\n?--<boundary>/`).

### 4.2 Embedded HTTP **request** parsing (server side)

This is where we lean hardest on existing parsers. Two solid options:

**Option A: `puma-http11` (Puma's bundled C parser).**

```ruby
require "puma/puma_http11"
parser = Puma::HttpParser.new
fake_env = {}
nread = parser.execute(fake_env, buffer, 0)
raise "incomplete" unless parser.finished?
body = buffer.byteslice(nread, buffer.bytesize - nread)
# fake_env now has REQUEST_METHOD, REQUEST_URI, REQUEST_PATH,
# QUERY_STRING, HTTP_VERSION, and HTTP_<header> keys — Rack-shaped already.
```

Pros: battle-tested ragel-generated parser; output is *already* in Rack env shape, which dovetails with `EnvBuilder`. Cons: pulls in Puma as a runtime dep (or vendor the C extension).

**Option B: `http_parser.rb` (joyent http-parser bindings).**

Pros: lighter dep, supports both request and response modes (which would let us share code with the client side). Cons: less common in Rack-land; output needs translation to Rack env.

**Recommendation:** start with **Option A** for the server, since the env shape match is almost free and Puma is ubiquitous. Treat the parser as injectable behind a `RackBatch::HttpMessage::RequestParser` interface so we can swap.

### 4.3 Embedded HTTP **response** parsing (client side)

Puma's parser is request-only. Three options:

1. **`http_parser.rb` in response mode** — clean, one dependency.
2. **`Net::HTTPResponse.read_new(Net::BufferedIO.new(StringIO.new(part)))`** — Ruby stdlib, no dep, but uses Net::HTTP private API. Stable across Ruby versions in practice but not officially.
3. **Hand-rolled with `StringScanner`** — ~50 LOC: status-line regex, then header lines until blank, then rest is body. The format is constrained enough (no chunked encoding, no transfer-encoding tricks — Google never emits them) that this is genuinely simple.

**Recommendation:** **(3) hand-rolled** for v1. The embedded responses are pre-buffered strings produced by a cooperating server; we don't need a streaming parser, and avoiding deps keeps the client lean. Document the constraint that embedded responses MUST NOT use `Transfer-Encoding: chunked` (Google's don't either).

### 4.4 Content-Type / Content-Id parsing

Reuse Rack's header value parsing for `Content-Type` parameters. Roll our own for `Content-Id` since the format is fixed (`<uuid+index>` and `<response-<uuid>+index>`) — single regex.

---

## 5. Env construction

The trickiest bit on the server. The inner Rack env must:

**Inherit from outer env (so the inner app sees the right "connection"):**

- `SERVER_NAME`, `SERVER_PORT`, `SERVER_PROTOCOL`
- `HTTPS`, `rack.url_scheme`
- `REMOTE_ADDR`
- `rack.logger`, `rack.errors`
- `rack.session` *if* outer middleware put one there (debatable — see §7)
- `rack.hijack?` → set to `false` (hijacking inside a batched call doesn't make sense)

**Override from parsed sub-request:**

- `REQUEST_METHOD`
- `PATH_INFO`, `QUERY_STRING` (split from the request-URI)
- `SCRIPT_NAME` → `""` (the inner app is mounted fresh at root, regardless of where `/batch` lives)
- `REQUEST_URI`, `REQUEST_PATH` (Rails compatibility)
- `CONTENT_TYPE`, `CONTENT_LENGTH` (from inner headers, not outer)
- `HTTP_*` keys for every other inner header
- `rack.input` → `StringIO.new(inner_body)`

**Strip:**

- The outer `rack.input` (already consumed by us)
- The outer `CONTENT_TYPE` of `multipart/mixed` (would otherwise leak to inner app)
- Outer `Content-Length`

**Authentication:** by default, inner `Authorization` headers override the outer. If the inner request omits `Authorization`, we copy the outer one in — this matches Google's behavior. Configurable via `auth_inheritance: :inherit | :strict | :ignore`.

If we use Puma's parser the env keys it produces line up with Rack already — we just merge/override.

```mermaid
flowchart LR
    O[Outer env<br/>POST /batch] -->|inherit<br/>SERVER_*<br/>rack.url_scheme<br/>rack.logger<br/>REMOTE_ADDR| M[EnvBuilder]
    P[Parsed inner request<br/>method path headers body] -->|override<br/>REQUEST_METHOD<br/>PATH_INFO QUERY_STRING<br/>HTTP_*<br/>CONTENT_TYPE CONTENT_LENGTH<br/>rack.input| M
    M --> I[Inner Rack env<br/>SCRIPT_NAME = ''<br/>rack.hijack? = false]
    I --> APP[inner_app.call]
```

---

## 6. Wire-format grammar (formal-ish)

```abnf
batch-message    = outer-http-msg
outer-http-msg   = ( request-line / status-line ) CRLF
                   *(header-field CRLF) CRLF
                   multipart-body

multipart-body   = preamble *part close-delim epilogue
preamble         = *OCTET            ; ignored, may be empty
part             = dash-boundary CRLF
                   *(part-header CRLF) CRLF
                   embedded-http CRLF
close-delim      = dash-boundary "--" CRLF [ CRLF ]
dash-boundary    = "--" boundary

part-header      = "Content-Type" ":" SP "application/http"
                 / "Content-Id"   ":" SP content-id
                 / "Content-Length" ":" SP 1*DIGIT
                 / "Content-Transfer-Encoding" ":" SP "binary"

content-id       = "<" id-token ">"
id-token         = uuid "+" 1*DIGIT                  ; client → server
                 / "response-" uuid "+" 1*DIGIT       ; server → client

embedded-http    = embedded-request / embedded-response

embedded-request = method SP request-target SP "HTTP/1.1" CRLF
                   *(header-field CRLF) CRLF
                   [ message-body ]

embedded-response = "HTTP/1.1" SP status-code SP reason-phrase CRLF
                   *(header-field CRLF) CRLF
                   [ message-body ]
```

Constraints:

- **Embedded messages must use CRLF**, must not use `Transfer-Encoding: chunked`, and must include a `Content-Length` if they have a body.
- **`request-target`** is path+query (origin-form), not absolute-URI.
- **Outer split tolerates** LF or CRLF before the dash-boundary.

---

## 7. Edge cases & open questions

1. **Concurrency on the server.** v1: serial dispatch. Easier reasoning about middleware state (DB connections, `Current.*`, RequestStore). Add `parallel: true` later only if we have a concrete reason — and only over thread-safe inner apps. Cap at `max_calls`.

2. **Per-call middleware state.** If the host runs middleware *outside* the `RackBatch::Server` mount (auth, request logging, etc.), each batched call won't pass through it. Document this explicitly: middleware that needs to run per-call must be mounted *inside* the inner app. Mirrors how Google routes inner calls through their per-API stacks but only authenticates the outer once.

3. **Error semantics.** Per Google: per-call exceptions yield a 5xx part; the batch outer status stays 200 unless the batch itself is malformed. Adopt this. Provide `RackBatch::Server.new(app, on_error: ->(call, exception) { … })` for instrumentation.

4. **Body size.** Outer `Content-Length` can be huge. Stream the multipart split if possible (chunked reader over `rack.input`) — but a v1 buffered implementation is acceptable. Add a `max_body_bytes` guard.

5. **Sessions / cookies.** Per-call `Cookie` headers should override outer; `Set-Cookie` from each inner call should be re-emitted in that part's response, **not** merged into the outer response (which would be a security/correctness hazard). Document.

6. **HTTP/2.** Note in README: if you're already on H2 end-to-end, batching gives you middleware-amortization benefits but no transport latency win. Useful in HTTP/1.1 contexts and through HTTP/2 proxies that don't preserve multiplexing.

7. **Compression.** Outer request can be `Content-Encoding: gzip` — handled at the adapter / Rack layer, transparent to us. Inner messages should not be individually compressed in v1.

8. **Streaming responses.** If an inner Rack response is streaming (Enumerable body, hijacked socket), we'd need to either fully buffer it (simple, v1) or reject hijacking. Reject hijacking; buffer Enumerable bodies into a string before encoding the part. Document the tradeoff.

9. **Naming / packaging.** Single gem `rack-batch` exposing `RackBatch::Client` and `RackBatch::Server`, or split into `rack-batch-client` / `rack-batch-server`? Lean single gem with optional adapter requires (`require "rack-batch/client/adapters/faraday"`) so the client doesn't pull Faraday by default.

10. **Compatibility target.** Rack 2.x vs 3.x — env conventions differ slightly (`rack.url_scheme` vs `rack.hijack` semantics, response array vs streaming body). Target Rack 3 first, backport to 2 if asked.

---

## 8. Phasing

```mermaid
flowchart LR
    M1[M1 protocol core<br/>Protocol MultipartEncoder<br/>MultipartDecoder HttpMessage<br/>fixture round-trip vs Google] --> M2
    M2[M2 server<br/>Server EnvBuilder ResponseEncoder<br/>Puma parser integration<br/>error isolation tests] --> M3
    M3[M3 client<br/>Client Batch Net::HTTP adapter<br/>block-style callbacks<br/>e2e via Rack::MockRequest] --> M4
    M4[M4 adapters and ergonomics<br/>Faraday http.rb<br/>Future/Promise mode<br/>server build DSL] --> M5
    M5[M5 hardening<br/>streaming bodies size limits<br/>parallel inner dispatch<br/>instrumentation hooks]
```

**Out of scope for v1:** batch upload (`multipart/related` for media uploads — Google's `BatchUploadCommand`); request-response pipelining inside a single call; HTTP/2 frame-level multiplexing; sub-batches.

---

## 9. Decisions to lock in before coding

- [ ] Single gem vs split? *(lean: single)*
- [ ] Puma vs http_parser.rb for embedded request parsing? *(lean: Puma, behind interface)*
- [ ] Hand-rolled vs http_parser.rb for embedded response parsing? *(lean: hand-rolled)*
- [ ] Rack 3 only, or both 2 and 3? *(lean: 3 only for v1)*
- [ ] Do we expose `RackBatch::Server.build` DSL or just hand users `Rack::URLMap`? *(lean: both — DSL is 30 LOC of sugar)*
- [ ] Default `auth_inheritance` mode? *(lean: `:inherit`, matching Google)*
