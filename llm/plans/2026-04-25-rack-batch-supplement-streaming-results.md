# Supplement: progressive result delivery for `rack-batch`

**Status:** scratch supplement to [`2026-04-25-rack-batch-plan.md`](2026-04-25-rack-batch-plan.md) and [`2026-04-25-rack-batch-supplement-rails-executor.md`](2026-04-25-rack-batch-supplement-rails-executor.md)
**Date:** 2026-04-25

Question: with `:fibers` dispatch on the server, **how does the client receive each inner response as soon as that fiber finishes** — instead of waiting for the slowest call in the batch?

This is the value-prop multiplier. Without it, fiber-mode on the server collapses wall-clock to `max(call_durations)` but the client still sees one big response at the end. With progressive delivery, the client sees results landing as `t = call_1_done, call_3_done, call_2_done, …` and can act on each immediately.

The protocol already supports this — `multipart/mixed` is a streaming format and the `Content-ID` header carries the correlation key. We just need to wire both sides for streaming.

---

## 1. Why this works (and works cleanly)

Three properties of the `application/http`-in-`multipart/mixed` design make progressive delivery straightforward:

1. **The outer response uses `Transfer-Encoding: chunked`** (no `Content-Length` on the wrapper). The server flushes chunks as they're produced; the client reads chunks as they arrive. Standard HTTP/1.1.

2. **Each inner part is fully self-describing.** It has its own `Content-Length`, its own headers, its own status line. The reader doesn't need to know anything about the *next* part to consume the *current* one. There's no length-prefixed frame at the multipart level — only the boundary delimits parts, and the part itself is bounded by the `Content-Length` *inside* its embedded HTTP message.

3. **`Content-ID` correlation means out-of-order delivery is fine.** Each part carries `<response-<uuid>+<index>>`. The client matches each landing part back to the originating call by index. Submission order ≠ delivery order.

So progressive delivery is "just" a matter of:

- **Server:** flush each part to the socket as soon as its fiber completes; do not buffer the whole response.
- **Client:** parse the multipart stream incrementally; fire per-call callbacks as parts arrive.

```mermaid
sequenceDiagram
    participant C as Client
    participant S as Server
    participant F1 as Fiber 1 (60ms)
    participant F2 as Fiber 2 (200ms)
    participant F3 as Fiber 3 (15ms)

    C->>S: POST /batch (3 parts)
    S->>F1: dispatch
    S->>F2: dispatch
    S->>F3: dispatch
    Note over S: 200 OK, Transfer-Encoding: chunked<br/>multipart/mixed; boundary=…
    S->>C: chunk: --BND headers
    F3-->>S: done @ 15ms
    S->>C: part 3 (response-uuid+2)
    Note over C: callback for call #2 fires
    F1-->>S: done @ 60ms
    S->>C: part 1 (response-uuid+0)
    Note over C: callback for call #0 fires
    F2-->>S: done @ 200ms
    S->>C: part 2 (response-uuid+1)
    Note over C: callback for call #1 fires
    S->>C: --BND-- final
    Note over C: batch complete
```

The wall-clock to first useful result is now `min(call_durations)` instead of `max`. For batches that mix fast and slow calls, this changes the perceived UX entirely.

---

## 2. Server side: streaming the multipart body

### 2.1 Rack 3 streaming response

Rack 3 added a streaming-callable response body. Our batch server returns:

```ruby
[
  200,
  { "Content-Type" => "multipart/mixed; boundary=#{boundary}" },
  ->(stream) { drive_fanout(stream) }
]
```

(or, equivalently, an Enumerable body whose `#each` yields chunks). No `Content-Length` is emitted, so the server (Puma, Falcon) automatically applies `Transfer-Encoding: chunked`.

`drive_fanout` is the heart of it: spawn fibers, push results into a queue as they complete, write each as a multipart part, close.

### 2.2 The fanout loop, with `async`

Using the `async` gem (already a transitive dep if Falcon is involved):

```ruby
require "async"
require "async/queue"

def drive_fanout(stream)
  queue = Async::Queue.new

  Sync do |task|
    # 1. Spawn one task per inner call.
    @parts.each_with_index do |(env, call_id), index|
      task.async do
        result = dispatch_with_executor(env)         # status, headers, body
        queue.enqueue([call_id, index, result])
      rescue => e
        queue.enqueue([call_id, index, error_response(e)])
      end
    end

    # 2. As each task completes, write its part to the stream.
    @parts.size.times do
      call_id, index, result = queue.dequeue
      stream.write(serialize_part(call_id, index, result))
      stream.flush                                    # critical
    end
  end

  stream.write("--#{@boundary}--\r\n")
ensure
  stream.close
end
```

Two pieces matter here:

- **`stream.flush` after each part.** Without it, the server may buffer until some watermark and the chunked-encoding wins evaporate. Both Puma and Falcon honor `flush` on streaming bodies.
- **The order of `queue.enqueue` calls is completion order**, not submission order. That's the whole point. Each part carries its `Content-ID` so the client can correlate.

### 2.3 Server compatibility

| Server | Streaming bodies | Fiber scheduler | Flush per chunk |
|---|---|---|---|
| **Falcon** | Native | Always on | Native |
| **Puma** | Yes (Rack 3) | Optional (off by default) | Yes |
| **Webrick / Thin** | Limited | No | Effectively no |

Recommendation: officially support **Falcon and Puma**. Falcon is the natural home (fiber-native). Puma works fine for `:sequential` mode and for `:fibers` mode if the user opts into fiber isolation, but the I/O concurrency you actually get on Puma depends on whether the fiber scheduler intercepts your I/O calls — Puma itself won't drive the scheduler.

### 2.4 Cancellation and disconnects

Two failure modes to handle:

1. **Client disconnects mid-stream.** The Rack stream's `write` raises (broken pipe). We need to cancel outstanding fibers — otherwise they keep doing work whose result will be discarded. With `async`, cancel via `task.stop` on the parent task; `Sync do |task|` exits its block, child tasks are stopped automatically. Wire it up by rescuing `Errno::EPIPE` / `IOError` around the write loop.

2. **One fiber takes forever / hangs.** Apply a per-call timeout (`task.with_timeout(seconds)` in `async`). On timeout, enqueue a 504 part for that call and let the rest continue.

```ruby
task.async do
  task.with_timeout(@call_timeout) do
    queue.enqueue([call_id, index, dispatch(env)])
  end
rescue Async::TimeoutError
  queue.enqueue([call_id, index, timeout_response])
end
```

3. **A fiber raises.** Already handled in the snippet above: catch → enqueue an error response part. Other fibers proceed; the batch outer response stays 200.

### 2.5 Backpressure

If the client reads slowly, the stream's `write` blocks (in fiber mode, yields). Fibers that complete keep enqueueing into the unbounded `Async::Queue`. To bound memory:

- Use `Async::LimitedQueue.new(buffer_size)` — `enqueue` yields when the queue is full, naturally backpressuring fast fibers.
- Or bound `max_concurrency` so we never spawn more than N fibers concurrently (a `Async::Semaphore`).

For v1, document a `max_concurrency` knob. For v2, also expose `result_buffer` (LimitedQueue depth).

---

## 3. Client side: streaming the multipart parse

The buffered decoder from the main plan reads the entire response body, then splits on the boundary. For progressive delivery, we need an **incremental** decoder that consumes a stream of chunks and yields complete parts as soon as they're recognized.

### 3.1 Streaming HTTP read

Each adapter exposes streaming reads differently:

| Adapter | API |
|---|---|
| `Net::HTTP` | `http.request(req) { \|res\| res.read_body { \|chunk\| ... } }` |
| `http.rb` | `HTTP.persistent(...).get(url)` returns a streamable response; iterate `response.body` |
| `async-http` | First-class streaming: `response.body.each { \|chunk\| ... }` |
| `Faraday` | `on_data` callback in `request.options.on_data = ->(chunk, total) { ... }` |

In `:streaming` mode the client wires the chunk callback directly into the streaming decoder.

### 3.2 The streaming decoder — state machine

```ruby
module RackBatch
  class StreamingMultipartDecoder
    PREAMBLE, IN_PART, DONE = :preamble, :in_part, :done

    def initialize(boundary, &on_part)
      @dash_boundary = "--#{boundary}".b
      @on_part       = on_part
      @buffer        = String.new(encoding: Encoding::BINARY)
      @state         = PREAMBLE
    end

    # Feed one chunk from the HTTP body. Fires &on_part for every complete
    # part discovered. Safe to call with arbitrarily small/large chunks.
    def feed(chunk)
      @buffer << chunk
      loop do
        case @state
        when PREAMBLE
          # Discard everything up to (and including) the first dash-boundary.
          idx = @buffer.index(@dash_boundary)
          return unless idx
          @buffer = @buffer.byteslice(idx + @dash_boundary.bytesize..)
          @state  = IN_PART

        when IN_PART
          # Find the *next* dash-boundary; the bytes before it are this part.
          idx = @buffer.index(@dash_boundary)
          return unless idx                         # need more bytes

          part_bytes = @buffer.byteslice(0, idx)
          # Strip leading CRLF that follows the previous boundary.
          part_bytes = part_bytes.sub(/\A\r?\n/, "")
          # Strip trailing CRLF before the next boundary.
          part_bytes = part_bytes.sub(/\r?\n\z/, "")

          @on_part.call(part_bytes) unless part_bytes.empty?

          # Advance past the boundary; check whether it's the closer.
          tail = @buffer.byteslice(idx + @dash_boundary.bytesize, 2)
          @buffer = @buffer.byteslice(idx + @dash_boundary.bytesize..)

          if tail == "--"
            @state = DONE
            return
          end

        when DONE
          return
        end
      end
    end

    def finish!
      raise "incomplete batch response" unless @state == DONE
    end
  end
end
```

Edge case to watch: the boundary may straddle a chunk boundary. `String#index` won't find a partial match, so we just wait for more bytes — the buffer accumulates until the full boundary lands. The loop terminates in that iteration via `return unless idx` and resumes on the next `feed`.

### 3.3 Per-part dispatch

For each yielded raw part, parse it with the (already-designed) hand-rolled embedded-HTTP-response parser and the outer-MIME-header parser:

```ruby
@decoder = StreamingMultipartDecoder.new(boundary) do |raw_part|
  outer_headers, body_offset = parse_mime_headers(raw_part)
  inner_response             = HttpMessage.parse_response(raw_part.byteslice(body_offset..))
  call_id                    = Protocol.parse_response_content_id(outer_headers["Content-ID"])
  call                       = @calls.fetch(call_id)
  call.fulfill(inner_response)
end
```

The `call.fulfill` step is the user-visible event:

- If the call was registered with a block callback → invoke it now.
- If a Future was returned → resolve it with the result.
- If the user is consuming via an `Enumerator` (see §4) → push to that.

### 3.4 Fiber-mode on the client

The decoder's callback fires synchronously inside the read loop. Two implications:

- A heavy callback blocks subsequent part delivery on this connection.
- If the user wants concurrent callback execution they should opt into client-side fiber mode and dispatch each callback into a fresh fiber.

For v1: callbacks are synchronous, document "keep them quick or hand work off to a queue."

---

## 4. Client API additions

### 4.1 Block callbacks (already designed) — now fire progressively

No syntactic change. Same code, but with `streaming: true` (or `mode: :streaming`) the callbacks fire as parts land instead of after the whole response:

```ruby
client.batch(streaming: true) do |b|
  b.get("/fast")  { |r| puts "fast done @ #{Time.now}" }
  b.get("/slow")  { |r| puts "slow done @ #{Time.now}" }
end
# fast done @ … (15ms after request start)
# slow done @ … (200ms after request start)
```

### 4.2 Result stream — `Enumerator` in completion order

```ruby
results = client.batch_stream do |b|
  b.get("/fast")
  b.get("/slow")
  b.get("/medium")
end

results.each do |result|
  puts "#{result.call.path} -> #{result.status}"
end
# /fast -> 200
# /medium -> 200
# /slow -> 200
```

Implementation: the streaming decoder pushes into an `Enumerator::Lazy` (or a thread-safe queue exposed as an Enumerator). The user iterates; each `next` blocks until the next part lands.

### 4.3 Promise per call — fulfilled progressively

```ruby
batch = client.batch_stream
fast   = batch.get("/fast")     # returns a Promise/Future
slow   = batch.get("/slow")
batch.send!                      # non-blocking; returns immediately

fast.value!                      # blocks until fast lands (~15ms)
slow.value!                      # blocks until slow lands (~200ms)
```

Underlying primitive: `Concurrent::Promise` or a hand-rolled `Future` (we don't need cancellation, just resolve/reject).

### 4.4 Out-of-order vs in-order semantics — the user picks

```ruby
client.batch_stream(order: :completion)  # default — yield as parts land
client.batch_stream(order: :submission)  # buffer until each in-order index is ready
```

`:submission` is useful when the consumer wants ordered results (e.g., zipping with the original calls) but doesn't want to manually sort. It buffers eagerly: as parts arrive, hold any that are out-of-order, release as soon as the next-expected index lands. For pathological cases where call 0 is the slow one, this degenerates back to "wait for the slowest" — the user has been warned.

---

## 5. Server flow (updated)

```mermaid
flowchart TD
    POST["POST /batch<br/>multipart/mixed body"] --> PARSE[parse N parts<br/>build N envs]
    PARSE --> RESP[return Rack streaming response<br/>200, multipart/mixed, callable body]
    RESP --> SCHED["body callable runs under Sync do"]
    SCHED --> SPAWN[Async.async × N<br/>respect max_concurrency semaphore]

    SPAWN --> F1[Fiber 1: dispatch + enqueue]
    SPAWN --> F2[Fiber 2: dispatch + enqueue]
    SPAWN --> FN[Fiber N: dispatch + enqueue]

    F1 -.->|completes @ t1| Q[(Async::LimitedQueue)]
    F2 -.->|completes @ t2| Q
    FN -.->|completes @ tN| Q

    Q --> WRITER[writer loop]
    WRITER -->|stream.write part<br/>stream.flush| WIRE[chunk on wire]
    WRITER -->|repeat N times| Q

    WRITER --> CLOSE[stream.write close-delim<br/>stream.close]

    EPIPE[client disconnect] -.->|raises EPIPE| WRITER
    WRITER -.->|cancel parent task| SPAWN
```

### 5.1 What's new vs the original §3.3 server flow

- The response is constructed **before** any inner call runs. Headers go out immediately.
- Inner dispatch happens inside the body callable, driven by `async`.
- The writer loop and the dispatcher fibers are decoupled via a queue — completion order, not submission order.
- Cancellation and EPIPE both propagate up to the parent task and stop pending fibers.

---

## 6. Where this falls down

A handful of caveats to surface in the README:

1. **Proxies and middleware that buffer responses defeat streaming.** Nginx with default `proxy_buffering on`, CDN edges, some API gateways. Document the need for `proxy_buffering off` or equivalent. (The same caveat applies to SSE / chunked JSON streams — well-trodden territory.)

2. **HTTP client libraries that buffer the response defeat streaming on the receive side.** Net::HTTP's `read_body` *does* stream; `response.body` (no block) buffers. Faraday's default also buffers. The client needs to be wired in streaming mode explicitly.

3. **Chunked TE is HTTP/1.1.** Over HTTP/2 there's no chunked encoding (frames are inherent), but the streaming-body semantics are preserved by the H2 layer — Falcon handles this transparently. On Puma + H1.1 → chunked. Either way, no application-level change.

4. **Each part must still have a `Content-Length`.** The streaming is at the *outer* level only. Inner responses are buffered fully on the server before their part is emitted. Per the main plan: no chunked TE inside parts. Don't be tempted to relax this — the gain isn't worth the parser complexity.

5. **Trailing headers / trailers** in the outer response — not used. Some clients/proxies strip them anyway. Stick with the close-delim `--BND--` as the only end-of-stream marker.

6. **Synchronous user callbacks block the read loop** (§3.4). Documented limitation. If users complain, add an opt-in worker-fiber mode.

---

## 7. Updated dispatch modes

The full matrix on the server side:

| Mode | Concurrency | Response shape | Use when |
|---|---|---|---|
| `:sequential` | one call at a time | buffered (Content-Length) | Default. Simple. Works everywhere. |
| `:fibers` | N fibers, await all | buffered | Want concurrent dispatch, OK with last-call-wait |
| `:fibers, streaming: true` | N fibers, flush as ready | chunked TE | Want first-result-fast UX. Requires Falcon or streaming-capable Puma + scheduler. |

On the client side, **streaming receive is independent** of the server's dispatch mode — it's purely about how we read and parse. A `:sequential` server still produces a valid multipart response that a streaming client can consume incrementally; you just won't see early flushes. So:

- `RackBatch::Client#batch` — buffered receive, callbacks fire at end. Works against any conforming server.
- `RackBatch::Client#batch_stream` — streaming receive, callbacks fire as parts land. Works against any conforming server, but only delivers the latency benefit when the server is also streaming.

Both modes share the protocol; the difference is purely in the I/O code paths.

---

## 8. Open questions

- [ ] Do we depend on `async` directly, or abstract over fiber scheduler? *Lean: depend on `async` for v1; the abstraction can come later if anyone uses something else.*
- [ ] Default `max_concurrency` for `:fibers, streaming:`? *Lean: 25. Same as the AR default pool size; lets us issue a moderate fanout without exhausting connections.*
- [ ] Default per-call `timeout`? *Lean: none in v1. Document the knob, leave default unbounded — matches Rails' own defaults.*
- [ ] Should `batch_stream` accept a `:complete_within` deadline that 504s any unfinished parts at the wall-clock deadline? *Lean: yes, post-v1 — useful for SLO-bounded endpoints.*
- [ ] Promise library: `Concurrent::Promise` (proven, `concurrent-ruby` is already everywhere) vs hand-rolled? *Lean: `Concurrent::Promise`.*
- [ ] Order semantics default for `batch_stream`? *Lean: `:completion`. Users wanting order can pass `:submission` or sort by `result.call.id`.*

---

## 9. Recommendation summary

1. **Add `streaming: true` to the `:fibers` server dispatch mode.** It's the multiplier on the value prop and the protocol already supports it.
2. **Build a streaming multipart decoder on the client** — small state machine, ~80 LOC. Wire each adapter's chunk-callback into it.
3. **Three client surface-level modes:** block callbacks (progressive), `Enumerator` of results in completion order, and per-call Futures. All share one underlying decoder.
4. **Backpressure** via `LimitedQueue` + a `max_concurrency` semaphore. Cancellation propagates from EPIPE up through the parent `async` task.
5. **Document the proxy-buffering and client-buffering footguns** prominently — this is where streaming breaks in practice, not in protocol design.
