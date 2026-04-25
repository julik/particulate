# Supplement: dispatching the fanout inside a Puma worker

**Status:** scratch supplement to [`2026-04-25-rack-batch-plan.md`](2026-04-25-rack-batch-plan.md), [`-rails-executor.md`](2026-04-25-rack-batch-supplement-rails-executor.md), [`-streaming-results.md`](2026-04-25-rack-batch-supplement-streaming-results.md)
**Date:** 2026-04-25

The previous supplements treat Falcon as the natural home for the streaming-fanout dispatch and treat Puma as a conditional second-class citizen. That framing is too pessimistic. **Inside a Puma worker thread we have two perfectly viable options:** spin up a small short-lived thread pool for the batch, or spin up a just-in-time `Async::Reactor`. Both work as long as the AR pool can absorb the fanout. This supplement walks through the tradeoffs and updates the dispatch matrix.

---

## 1. The Puma reality

Puma's request handler runs each request in one of N worker threads from its own pool (`threads min, max`). We're handed a Ruby thread, the GVL, and a Rack env. Whatever concurrency we want *inside* this single request handler we have to set up ourselves.

The two primitives available:

- **More threads.** Plain `Thread.new`, or a thread pool we own.
- **Fibers under a scheduler.** `Sync do ... end` (from `async`) sets up a fresh `Async::Reactor`, installs it as `Fiber.scheduler` for the duration of the block, and tears it down on exit:
  ```ruby
  # async-2.39.0/lib/kernel/sync.rb
  reactor = Async::Reactor.new
  begin
    task = reactor.async(...) { ... }
    reactor.run
    return task.wait
  ensure
    Fiber.set_scheduler(nil)
  end
  ```
  Crucially: scoped to the block. The Puma thread before and after has no scheduler. That's the JIT regime the user is asking about.

Both options work. They differ in overhead profile, in how they interact with `IsolatedExecutionState`, and in how much per-process commitment they require.

---

## 2. Approach A — short-lived thread pool

The simplest answer. Inside the Puma handler:

```ruby
def drive_fanout_threaded(stream)
  queue = Thread::Queue.new
  pool  = Concurrent::FixedThreadPool.new(@max_concurrency)

  @parts.each_with_index do |(env, call_id), index|
    pool.post do
      result = dispatch(env)
      queue << [call_id, index, result]
    rescue => e
      queue << [call_id, index, error_response(e)]
    end
  end

  @parts.size.times do
    call_id, index, result = queue.pop
    stream.write(serialize_part(call_id, index, result))
    stream.flush
  end

  pool.shutdown
  pool.wait_for_termination
  stream.write("--#{@boundary}--\r\n")
end
```

**What we get:**

- True concurrency on I/O-bound work — threads release the GVL during AR queries, HTTP calls, file I/O.
- Default `IsolatedExecutionState.isolation_level = :thread` is exactly what we need — each spawned thread is its own isolation context. `Current.*` is per-thread, AR connections check out per-thread, executor active flags are per-thread. **Zero configuration** beyond pool sizing.
- Stock Rails apps Just Work. The inner app's `ActionDispatch::Executor` middleware does its `run!(reset: true)` on its own thread; nothing collides.
- No new runtime dep beyond `concurrent-ruby` (which Rails already loads).

**What we pay:**

- Thread stack memory. MRI default is ~1 MB per thread; with `RUBY_THREAD_VM_STACK_SIZE` you can tune it down. Worst case 25-thread fanout × 16 Puma workers × ~1 MB = ~400 MB transient. Real but manageable.
- Thread startup latency. ~100µs–1ms per thread on Linux, which adds a fixed floor to the smallest possible call duration. For batches doing real work (network/DB calls of 10ms+) this is invisible. For trivial calls it's measurable.
- GVL contention if the inner work is CPU-bound (it almost never is for batch use cases — batches exist to amortize I/O).

**The DB pool sizing rule:**

> `pool_size ≥ puma_max_threads × max_concurrency_per_batch`

If Puma is `threads 5, 16` and our batch fans out up to 25, we need ≥ 400 AR connections in the worst case. Practically, you set `max_concurrency` per the *expected* fanout, not the worst case, and accept that pathological pile-ups will queue on the AR pool semaphore. Document the formula and let users calibrate.

---

## 3. Approach B — JIT `Async::Reactor`

The fiber-scheduler-on-demand variant:

```ruby
def drive_fanout_async(stream)
  Sync do |task|
    queue = Async::LimitedQueue.new(@buffer_depth)
    semaphore = Async::Semaphore.new(@max_concurrency, parent: task)

    @parts.each_with_index do |(env, call_id), index|
      semaphore.async do
        result = dispatch(env)
        queue.enqueue([call_id, index, result])
      rescue => e
        queue.enqueue([call_id, index, error_response(e)])
      end
    end

    @parts.size.times do
      call_id, index, result = queue.dequeue
      stream.write(serialize_part(call_id, index, result))
      stream.flush
    end
  end
  stream.write("--#{@boundary}--\r\n")
end
```

The `Sync { ... }` block sets up a fresh reactor, installs it as `Fiber.scheduler`, runs the block (during which `task.async`-spawned fibers run cooperatively and yield on I/O), and tears down on exit. The Puma thread leaves the block with no scheduler installed, exactly as it found it.

**What we get:**

- Lighter per-call memory — fiber stacks are ~8–32 KB vs ~1 MB for threads. 25-fanout × 16 workers × 32 KB ≈ 12 MB. An order of magnitude cheaper.
- No thread startup cost; fiber creation is microseconds.
- Cooperative I/O via the scheduler — same model Falcon uses for production.
- Ergonomic cancellation: `task.stop` on the parent halts all children; `task.with_timeout` for per-call deadlines.

**The catch — and it's a real one:**

`ActiveSupport::IsolatedExecutionState.isolation_level` is **process-global**, not block-scoped. With the default `:thread`:

- The `Async::Reactor` runs all its fibers on the same Puma thread.
- All those fibers share `Thread.current` → share `IsolatedExecutionState` storage.
- All those fibers therefore share: `Current.user`, AR connection leases, executor active flags, query-cache state.

Concrete consequences:

1. **AR connections collide.** Fiber A asks for a connection — pool sees Thread X has no lease, gives connection C, records lease for Thread X. Fiber B asks for a connection — pool sees Thread X *already has* a lease, gives... the same connection (or queues, depending on AR version and implicit-checkout behavior). Either way, Fiber A and B can't run two AR queries concurrently. The whole point of fanout is defeated.
2. **`Current.*` leaks across fibers.** Fiber A sets `Current.account = a`, yields on I/O; Fiber B runs, sees `Current.account = a` (wrong account!).
3. **Executor reentrance breaks.** Fiber A's `ActionDispatch::Executor` middleware runs `run!(reset: true)`, sets the active flag in `IsolatedExecutionState[Thread X]`. Fiber B's middleware runs `run!(reset: true)` next — **deletes Fiber A's active record and completes its instance early**, while Fiber A is still inside its `executor.wrap`. AR connections get released, `Current.*` reset, all the wrong things happen.

So in default-mode Rails, the JIT reactor approach gives us *I/O concurrency for non-Rails-state-touching work* but breaks anything that uses `Current.*` or AR. That's not viable for batch dispatch into a Rails app.

**The fix:** set `ActiveSupport::IsolatedExecutionState.isolation_level = :fiber` at boot, process-wide. Now all the per-execution-context state keys on `Fiber.current`, the JIT-reactor fibers each have their own state, and everything works.

But that's a process-wide commitment with implications well beyond our batch endpoint:

- Every other Rails request handler in the same process now keys its state per-fiber. If any of them spawns a fiber and expects state to be inherited from the spawning fiber, that breaks. (`ActionController::Live` does interesting things; check.)
- Every job worker, every framework callback, every gem that touches `Thread.current`-based state — all running in fiber-mode now.
- Switching an existing Rails app from `:thread` to `:fiber` is a non-trivial migration, not a config change.

**Therefore:** Approach B is viable only when the host Rails process is *already* configured for `:fiber` isolation. For a fresh app or one that's already adopted Falcon-style fiber mode, this is fine. For a typical Puma+Rails app on default settings, it isn't — and trying to flip the switch just for batch endpoints is out of scope.

---

## 4. Comparison

```mermaid
flowchart TB
    subgraph "Approach A — threads"
        PA[Puma worker thread]
        PA --> TA1[Thread A1<br/>own AR conn<br/>own Current.*]
        PA --> TA2[Thread A2<br/>own AR conn<br/>own Current.*]
        PA --> TA3[Thread A3<br/>own AR conn<br/>own Current.*]
        TA1 --> WA[writer loop<br/>thread-safe queue]
        TA2 --> WA
        TA3 --> WA
        WA --> SA[stream.write + flush]
    end

    subgraph "Approach B — JIT reactor (needs isolation_level: :fiber)"
        PB[Puma worker thread]
        PB --> SY["Sync do (JIT scheduler)"]
        SY --> FB1[Fiber B1<br/>own AR conn<br/>own Current.*]
        SY --> FB2[Fiber B2<br/>own AR conn<br/>own Current.*]
        SY --> FB3[Fiber B3<br/>own AR conn<br/>own Current.*]
        FB1 --> WB[writer loop<br/>Async::Queue]
        FB2 --> WB
        FB3 --> WB
        WB --> SB[stream.write + flush]
    end
```

| Dimension | Approach A (threads) | Approach B (JIT reactor) |
|---|---|---|
| Per-call memory | ~1 MB stack | ~32 KB stack |
| Per-call startup | ~ms | ~µs |
| I/O concurrency | Yes (GVL released) | Yes (cooperative yield) |
| `Current.*` isolation | Free (default `:thread`) | Requires `isolation_level = :fiber` |
| AR pool keying | Free (default `:thread`) | Requires `isolation_level = :fiber` |
| Executor reentrance | Free | Requires `isolation_level = :fiber` |
| Process-wide commitment | None | `isolation_level = :fiber` at boot |
| Stock Rails app compat | Yes, no config | Only if app is already fiber-mode |
| AR pool size needed | `puma_threads × fanout` | `puma_threads × fanout` |
| Cancellation primitives | Manual (Thread#kill is unsafe) | First-class (`task.stop`, `with_timeout`) |
| Runtime deps | `concurrent-ruby` (already in Rails) | `async` |

---

## 5. The DB pool — the single hard constraint, either way

Both approaches converge on the same operational truth: **the AR connection pool must accommodate the worst-case in-flight fanout across all concurrently-served batches**.

```
required_pool_size  ≈  (puma threads serving batches) × (max_concurrency per batch)
```

You don't need to size for your worst nightmare; queueing on the pool semaphore is a graceful degradation. Fibers/threads waiting for a connection block on the pool's `ConditionVariable`, which is harmless. But you *do* want to size such that the common case isn't queueing.

Practical defaults to suggest:

| Setting | Value |
|---|---|
| `RackBatch::Server` `max_concurrency` | 10 (modest fanout, doesn't blow up pool) |
| `puma threads` | 5, 16 (Puma's default-ish) |
| AR `pool` size | ≥ 16 × 10 = 160, or `RAILS_MAX_THREADS × 10` |

Document the formula prominently; it's the only operational gotcha that actually bites in production.

---

## 6. Updated dispatch mode matrix

The previous supplement listed three server modes and pinned `:fibers` to Falcon. Replacing with:

| Mode | Concurrency primitive | Server compat | `isolation_level` requirement |
|---|---|---|---|
| `:sequential` | none | any | `:thread` (default) |
| `:threads` | thread pool, JIT | Puma, Falcon, any | `:thread` (default) |
| `:fibers_jit` | `Sync { ... }` reactor, JIT | Puma, Falcon, any | **`:fiber` required** |
| `:fibers_native` | inherits ambient `Fiber.scheduler` | Falcon | `:fiber` (Falcon sets at boot) |

`:threads` is the **new recommended default for concurrent dispatch on Puma**. It's the lowest-friction option: works with stock Rails, no isolation-level surgery, no new deps. The memory cost is the price of admission, and it's bounded by `max_concurrency`.

`:fibers_jit` exists for users who've already gone fiber-mode process-wide and want the lower per-call overhead.

`:fibers_native` is the Falcon path — same code path as `:fibers_jit`, but `Sync` detects the ambient scheduler and just uses it instead of spinning up a JIT reactor (per `Sync`'s implementation, lines 21–28: it checks `Async::Task.current?` and `Fiber.scheduler` first).

```ruby
# Configuration:
RackBatch::Server.build do |s|
  s.mount "/users", UsersApp
  s.mount "/orders", OrdersApp

  # Pick one — these are the four supported modes:
  s.dispatch :sequential
  s.dispatch :threads,        max_concurrency: 10
  s.dispatch :fibers_jit,     max_concurrency: 25  # raises if isolation_level != :fiber
  s.dispatch :fibers_native,  max_concurrency: 25  # raises if Fiber.scheduler not set
end
```

---

## 7. Streaming output works identically across modes

Crucially, the **streaming response logic from the previous supplement is the same in all four modes**. The writer loop pulls completed results from a queue (thread-safe `Thread::Queue` for `:threads`, `Async::Queue` for the fiber modes) and `stream.write + stream.flush`es each part. Puma's chunked-TE handling at the wire level is identical. The client doesn't know or care which mode the server chose.

So progressive delivery is orthogonal to dispatch concurrency. We can offer:

- `:sequential` + streaming: each part flushed as it completes, but only one in flight at a time. Useful for time-to-first-byte without changing pool sizing.
- `:threads` + streaming: the **canonical Puma sweet spot**. Real concurrency, real progressive delivery, no new deps, no isolation-level changes.
- `:fibers_jit` + streaming: lighter overhead if process is already fiber-mode.
- `:fibers_native` + streaming: production Falcon.

And **non-streaming** variants (buffer the whole multipart response, return as a single body with `Content-Length`) for environments that can't do chunked TE — middleware, certain CDNs, etc. Same matrix, just the writer loop accumulates instead of flushing.

---

## 8. Cancellation, timeouts, errors per mode

| Concern | `:threads` | `:fibers_jit` / `:fibers_native` |
|---|---|---|
| Per-call timeout | `Timeout.timeout(N)` (with caveats) or app-level | `task.with_timeout(N)` — clean |
| Cancel pending on EPIPE | Thread-safe flag checked in workers; can't safely kill threads mid-AR-query | `parent_task.stop` cascades cleanly |
| Per-call exception | Worker rescues, enqueues 5xx part | Same |
| Fiber/thread leak on bug | Thread pool shutdown handles | `Sync` block's `ensure` handles |

**`:threads` has weaker cancellation.** Killing a thread mid-AR-query is unsafe (connection state, leaked locks). On client disconnect, the writer loop will fail to write and we set a "cancelled" flag; in-flight workers check the flag at safe points (or just ignore it and finish their work — wasted CPU but not unsafe). Document this honestly.

The fiber modes have first-class cancellation via the `async` task tree. Cleaner, but only available when you've adopted fiber-mode anyway.

---

## 9. Recommendation summary

1. **`:threads` is the default for concurrent dispatch.** Drop the prior framing of Puma as second-class. Threads + Puma + streaming chunked output is a complete, production-grade story with no new deps and no process-wide config changes.

2. **Pool sizing is the operational gotcha.** Document the formula `pool ≥ puma_threads × max_concurrency` prominently. A conservative `max_concurrency: 10` default keeps this manageable.

3. **`:fibers_jit` is offered for users who've adopted fiber-mode process-wide.** It uses `Sync { ... }` to get a JIT reactor inside the Puma worker thread. Refuse to start (or warn loudly) if `IsolatedExecutionState.isolation_level != :fiber`.

4. **`:fibers_native` is the Falcon path.** Same code as `:fibers_jit`; `Sync` detects the ambient scheduler.

5. **Streaming is orthogonal to all of the above.** All four dispatch modes can be paired with streaming or buffered output. The writer loop differs only in queue type; the wire format is identical.

6. **The DB pool is the universal constraint.** Whatever mode you pick, the pool has to absorb `puma_threads × max_concurrency`. Everything else is policy.
