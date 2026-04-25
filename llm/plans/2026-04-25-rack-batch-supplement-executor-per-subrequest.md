# Supplement: one Rails Executor per sub-request — the threaded-fanout isolation story

**Status:** scratch supplement to [`2026-04-25-rack-batch-plan.md`](2026-04-25-rack-batch-plan.md), [`-rails-executor.md`](2026-04-25-rack-batch-supplement-rails-executor.md), [`-streaming-results.md`](2026-04-25-rack-batch-supplement-streaming-results.md), [`-puma-dispatch.md`](2026-04-25-rack-batch-supplement-puma-dispatch.md)
**Date:** 2026-04-25

The question: with `:threads` mode dispatching N inner Rails calls into N pool worker threads, **does each sub-request get its own complete Rails executor lifecycle?** Yes — and that property is the load-bearing one for correctness. This supplement walks through it in meticulous detail because if we get this wrong, batched dispatch silently corrupts request state in production.

---

## 1. The exact mechanism: how isolation actually happens

Three pieces of Rails machinery interlock. None of them is doing anything special for us; they're doing what they always do. The point is *that we get the right behavior for free* by relying on them.

### 1.1 Storage substrate: `IsolatedExecutionState`

`activesupport/lib/active_support/isolated_execution_state.rb`:

```ruby
module ActiveSupport
  module IsolatedExecutionState
    Thread.attr_accessor :active_support_execution_state    # ← line 7
    Fiber.attr_accessor  :active_support_execution_state    # ← line 8

    def isolation_level=(level)
      @scope = case level
               when :thread; Thread
               when :fiber;  Fiber
               end
    end

    def [](key)
      if state = @scope.current.active_support_execution_state
        state[key]
      end
    end
  end
end
```

`Thread.attr_accessor` defines a getter/setter on every Thread instance, backed by per-thread storage at the C level. Same for `Fiber`. The storage **does not propagate** between threads or between fibers — it's intrinsic to the object itself.

With `isolation_level = :thread` (the default), `IsolatedExecutionState[key]` reads `Thread.current.active_support_execution_state[key]`. Spawning a new thread gives that thread an empty `active_support_execution_state` (initially `nil` — see line 38 lazy initialization). **There is no inheritance from the parent thread.**

This is the substrate everything else builds on. Every executor active flag, every `Current.*` attribute, every AR connection lease lives here.

### 1.2 Per-executor active flag

`activesupport/lib/active_support/execution_wrapper.rb`:

```ruby
def self.active_key
  @active_key ||= :"active_execution_wrapper_#{object_id}"      # ← line 115
end

def self.active?
  IsolatedExecutionState.key?(active_key)                       # ← line 119
end

def run!                                                        # ← instance method, line 122
  IsolatedExecutionState[self.class.active_key] = self
  run
end

def complete!                                                   # ← line 135
  complete
ensure
  IsolatedExecutionState.delete(self.class.active_key)
end
```

The `active_key` is `:"active_execution_wrapper_#{Class.object_id}"` — unique per executor *class*. Each Rails app has its own anonymous Executor subclass, so each app has its own active_key. Different apps' executors never collide on this flag.

The active flag itself lives in `IsolatedExecutionState` — i.e., on `Thread.current` (default mode). Thread A setting the flag does not make Thread B see it as active.

### 1.3 The middleware that forces freshness per request

`actionpack/lib/action_dispatch/middleware/executor.rb`:

```ruby
def call(env)
  state = @executor.run!(reset: true)        # ← reset: true
  ...
end
```

And `run!` with `reset: true`:

```ruby
def self.run!(reset: false)
  if reset
    lost_instance = IsolatedExecutionState.delete(active_key)
    lost_instance&.complete!
  else
    return Null if active?
  end
  new.tap { |instance| ... }
end
```

The `reset: true` semantics: *"I don't trust whatever might be in `IsolatedExecutionState[active_key]` right now — delete it, complete it (firing its `:complete` callbacks), and start fresh."*

This is defensive against state leaking from spawned threads or buggy middleware. For us, it's the property that guarantees: **whatever happened on this thread before, when an inner Rails request begins, the executor wrap starts clean.**

### 1.4 Putting it together

For a single sub-request running in pool worker thread `T_n`:

1. `T_n.active_support_execution_state` is whatever's there (possibly nil for a brand-new thread, possibly leftovers from a previous sub-request on a reused worker — see §6).
2. `inner_app.call(env)` enters `ActionDispatch::Executor` middleware.
3. Middleware calls `executor.run!(reset: true)`:
   - Deletes any previous `active_key` entry from `T_n`'s state.
   - Calls `complete!` on any deleted instance (idempotent: re-running `:complete` callbacks).
   - Constructs a fresh wrapper instance.
   - Calls `run!` on that instance, which writes itself to `T_n`'s state under `active_key` and runs `:run` callbacks.
4. The rest of the inner middleware stack and the application handler run with this wrap active.
5. On exit, `state.complete!` runs `:complete` callbacks and deletes the entry from `T_n`'s state.

Every `T_n` does this independently. They share nothing.

---

## 2. What the `:run` and `:complete` callbacks actually do

The executor's value comes from the hooks registered against it. Let's enumerate them concretely so we know exactly what "one executor per sub-request" buys us per call.

Hooks registered by Rails 8.1.3 (verified by grepping `register_hook` in the gem sources):

### 2.1 ActiveRecord connection pool

`activerecord/lib/active_record/connection_adapters/abstract/connection_pool.rb:211-228`:

```ruby
module ExecutorHooks
  def self.run
    # noop
  end

  def self.complete(_)
    ActiveRecord::Base.connection_handler.each_connection_pool do |pool|
      if (connection = pool.active_connection?)
        transaction = connection.current_transaction
        if transaction.closed? || !transaction.joinable?
          pool.release_connection
        end
      end
    end
  end
end
```

Translation: *on `:complete`, release any AR connection this execution context has leased, unless we're inside a still-open transaction.*

Since `pool.active_connection?` and `pool.release_connection` key on the current execution context (Thread or Fiber), and our spawned thread is its own context, **each sub-request's thread checks out its own connection on demand and returns it on completion**. No leaks, no sharing.

### 2.2 ActiveRecord query cache

`activerecord/lib/active_record/query_cache.rb:59`:

```ruby
executor.register_hook(ExecutorHooks)
```

The hook enables the query cache on `:run` and disables-and-clears it on `:complete`. Per sub-request: clean cache, populated as that sub-request runs, discarded at the end. No cross-sub-request cache pollution.

### 2.3 ActiveRecord asynchronous queries tracker

`activerecord/lib/active_record/asynchronous_queries_tracker.rb:33`:

```ruby
executor.register_hook(self)
```

Tracks pending async queries so they can be drained at request boundaries. Per-sub-request scope.

### 2.4 ActiveSupport ExecutionContext + CurrentAttributes

`activesupport/lib/active_support/railtie.rb:49-64`:

```ruby
initializer "active_support.reset_execution_context" do |app|
  app.reloader.before_class_unload do
    ActiveSupport::CurrentAttributes.clear_all
    ActiveSupport::ExecutionContext.flush
    ActiveSupport.event_reporter.clear_context
  end

  app.executor.to_run do
    ActiveSupport::ExecutionContext.push
  end

  app.executor.to_complete do
    ActiveSupport::CurrentAttributes.clear_all
    ActiveSupport::ExecutionContext.pop
    ActiveSupport.event_reporter.clear_context
  end
end
```

Translation:
- On `:run`: push a fresh ExecutionContext frame.
- On `:complete`: clear all CurrentAttributes, pop the ExecutionContext frame, clear the event reporter context.

The critical line for our story: `ActiveSupport::CurrentAttributes.clear_all` at `:complete`. This is **what guarantees `Current.user`, `Current.account`, etc. don't leak from one sub-request to the next on the same worker thread**.

### 2.5 The full per-sub-request lifecycle, enumerated

For a sub-request running on pool worker `T_n`, `inner_app.call(env)` triggers (in this order):

| Phase | Action | Source |
|---|---|---|
| Middleware enter | `ActionDispatch::Executor#call` invoked | actionpack/.../executor.rb |
| Reset | `IsolatedExecutionState.delete(active_key)` on `T_n` | execution_wrapper.rb:68 |
| Reset complete | If anything was there, fire its `:complete` callbacks | execution_wrapper.rb:69 |
| Construct | `instance = new` | execution_wrapper.rb:74 |
| Mark active | `IsolatedExecutionState[active_key] = instance` on `T_n` | execution_wrapper.rb:123 |
| `:run` hooks | ExecutionContext.push; AR query cache enable; … | railtie.rb:56-58 |
| Inner stack | Rest of middleware → controller → view | (app code) |
| `:complete` hooks | CurrentAttributes.clear_all; ExecutionContext.pop; event_reporter.clear_context; AR connection release; query cache clear/disable | railtie.rb:60-64; connection_pool.rb:217 |
| Cleanup | `IsolatedExecutionState.delete(active_key)` on `T_n` | execution_wrapper.rb:138 |

At every step, the storage involved is `T_n.active_support_execution_state`. Sibling threads `T_m` are doing this same dance in parallel, in their own per-thread storage, with zero shared state.

---

## 3. A worked example

To make this concrete, picture a batch of 3 sub-requests dispatched into a `FixedThreadPool(size: 3)`:

```mermaid
sequenceDiagram
    participant P as Puma worker (main batch thread)
    participant Q as Thread::Queue
    participant T1 as Pool thread T1
    participant T2 as Pool thread T2
    participant T3 as Pool thread T3
    participant Pool as AR Pool
    participant W as Stream writer

    P->>T1: pool.post(env_0, call_id=0)
    P->>T2: pool.post(env_1, call_id=1)
    P->>T3: pool.post(env_2, call_id=2)

    Note over T1: AD::Executor middleware<br/>run!(reset: true)<br/>writes to T1 state
    T1->>Pool: lease conn → T1
    Note over T1: app.call → SELECT...<br/>Current.user = U1
    T1->>Pool: release conn (on :complete)
    Note over T1: CurrentAttributes.clear_all<br/>cache discarded
    T1->>Q: enqueue [0, result]

    Note over T2: AD::Executor middleware<br/>run!(reset: true)<br/>writes to T2 state<br/>(does NOT see T1's state)
    T2->>Pool: lease conn → T2 (different conn!)
    Note over T2: app.call → SELECT...<br/>Current.user = U2 (independent of T1)
    T2->>Pool: release conn
    T2->>Q: enqueue [1, result]

    Note over T3: similarly independent
    T3->>Pool: lease conn → T3
    T3->>Q: enqueue [2, result]

    P->>W: dequeue, write part, flush ×3
```

The orange-flag observations:

- **Three different connections** are leased simultaneously. This is why AR pool size is the operational constraint.
- **`Current.user` is set independently** in each thread. T1 setting `Current.user = U1` does not affect T2's view, and vice versa.
- **No coordination** is needed in our code. The `Thread::Queue` is the only shared object, and it's only used for delivering results out — never for sharing Rails state.

---

## 4. Why this is the correct design

It's tempting, when watching N executor instances spin up for one batch, to think "that's wasteful, can't they share?" The answer is no — and not for performance reasons, for correctness reasons.

**Each sub-request is semantically a real Rails request.** It deserves its own request scope. The Rails Executor *is* the request-scope abstraction:

- "I have a fresh `Current.user` to set."
- "I want a database connection, just for the duration of this work."
- "I want errors that happen during this work attributed to this request."
- "I want my query cache populated for this request, then discarded."

If two sub-requests share an executor wrap, all of these break:

- Sub-request A sets `Current.user = U1`, sub-request B (still running concurrently) sees `Current.user = U1` instead of its own user.
- Both compete for the same connection lease — one of them deadlocks or gets the wrong connection.
- An error in A is attributed to whatever request the error reporter thinks is current, which is now ambiguous.
- Query cache results from A leak into B, or get cleared mid-A by B's completion.

Sharing-an-executor isn't a viable optimization. It's a correctness bug waiting to happen.

The right framing: **the batched request is not a single request — it's a multiplexer for N requests sharing a TLS connection.** Each multiplexed request is independently scoped. The executor's job is to scope them. One executor per sub-request is the *minimum* number that produces correct behavior; fewer would corrupt state.

---

## 5. Cost analysis with concrete numbers

What does "one executor per sub-request" cost us in absolute terms? Let's break it down per call:

| Operation | Time | Notes |
|---|---|---|
| `IsolatedExecutionState.delete(active_key)` | ~50 ns | Hash delete on a small Hash |
| `instance = new` | ~200 ns | Object allocation + ivar init |
| `IsolatedExecutionState[active_key] = instance` | ~50 ns | Hash set |
| `:run` callback chain | ~10 µs | A few hooks: ExecutionContext.push, query cache enable, AsyncQueriesTracker.run |
| AR pool checkout | ~5 µs | Pop from pool's available list (uncontended); more if contended |
| `:complete` callback chain | ~30 µs | CurrentAttributes.clear_all (touches all defined Current classes), ExecutionContext.pop, event_reporter clear, query cache clear+disable, AR release |
| AR pool checkin | ~3 µs | Push back to pool |
| `IsolatedExecutionState.delete(active_key)` | ~50 ns | |

**Total per sub-request: ~50 µs of pure executor mechanics.** Numbers are order-of-magnitude estimates from typical Rails 7/8 benchmarks; exact figures depend on how many `CurrentAttributes` subclasses are loaded (each one's `clear_all` touches its own thread-local), how many Engines are mounted (each Engine has its own executor with its own hooks), etc.

For a 50-call batch: **~2.5 ms of executor overhead total.** For typical I/O-bound batch workloads where each call does 10–100 ms of work, this is 0.05–0.5% overhead. Invisible.

The cost that *does* matter is thread spawn. Without a pool, `Thread.new` is ~ms-scale (varies wildly by platform — macOS is slow, Linux is fast). With `Concurrent::FixedThreadPool`, the OS-level threads exist for the life of the pool and we just hand them work via a job queue:

| Operation | Without pool | With FixedThreadPool |
|---|---|---|
| Hand work to a worker | ~1 ms (thread creation) | ~10 µs (queue push + worker wakeup) |
| Memory per worker | ~1 MB (allocated then freed) | ~1 MB (allocated once, reused) |

So **always use a pool**. The pool's worker count caps `max_concurrency`; the pool persists for the life of the `RackBatch::Server` instance. One pool per server instance, sized at construction.

### 5.1 Memory overhead at steady state

For `max_concurrency = 10`:
- 10 pool workers × ~1 MB stack = ~10 MB resident per `RackBatch::Server` instance.

For Puma with `threads 5, 16`, each Puma worker thread that's serving a batch can have its own pool — or all batches can share one process-wide pool.

**Recommendation: one shared pool per `RackBatch::Server` instance, not per Puma thread.** This caps total in-flight inner calls at `max_concurrency` regardless of how many Puma threads happen to be batching simultaneously — which is what we want, because the binding constraint downstream is the AR connection pool, and that's also process-wide.

So:
- Puma threads = bound on concurrent *batches* in flight
- `max_concurrency` (shared pool) = bound on concurrent *sub-requests* in flight
- AR pool size ≥ `max_concurrency` + (other concurrent AR usage in the process)

This is the right shape. If you instead spun up a per-Puma-thread pool of size N, your AR pool would need `puma_threads × N` connections — much harder to size.

---

## 6. The thread-pool-reuse caveat

The one place this story gets subtle: when `FixedThreadPool` reuses a worker thread for sequential sub-requests, that worker's `Thread.current.active_support_execution_state` Hash *persists between jobs*.

For everything Rails-managed (executor active flag, `Current.*`, AR leases, query cache state), the executor's `:complete` hooks clean up on the way out. The hash will be empty (or near-empty) when the next sub-request starts.

For *non-executor-managed* thread-local state — anything an application or gem stores in `Thread.current` directly without going through the executor's hook system — there's no automatic cleanup. Examples:

- Code that does `Thread.current[:my_app_request_id] = ...` and forgets to delete it.
- Gems that cache lookup results in `Thread.current` for the duration of a request but rely on per-request thread freshness.
- `Thread.current.thread_variable_set(...)` for any reason.

In a normal Puma app, this is fine because each Puma request gets a fresh-from-the-pool worker which *might* have stale state from a previous request — and the responsibility is on the gem/app to either use `IsolatedExecutionState`-backed storage (which the executor cleans) or its own request-bound scoping.

In our threaded-fanout, we hand jobs to *our own* pool's workers, which similarly might have stale state from previous sub-requests. **Same risk profile as Puma itself.** Anything that's broken in our context is also broken in vanilla Puma between requests on the same worker.

Two options for hardening:

**Option 1 — document and ignore.** State the contract: "Thread-local state not managed by Rails Executor hooks is not cleaned up between batched sub-requests on the same worker, just as it is not cleaned up between Puma requests on the same worker. Use `IsolatedExecutionState` or `CurrentAttributes` for per-request state."

**Option 2 — paranoid sweep.** After each sub-request completes (in our writer loop, before dequeuing the next):

```ruby
ActiveSupport::IsolatedExecutionState.clear   # nuke any leftover keys in this thread's state
Thread.current.thread_variables.each do |v|
  Thread.current.thread_variable_set(v, nil) unless preserved?(v)
end
```

This is heavy-handed and risks breaking gems that legitimately expect their state to persist on a thread (rare but possible). I'd recommend **Option 1 — document and ignore — for v1**, with `IsolatedExecutionState.clear` between dequeues as an opt-in `paranoid: true` knob if anyone reports an issue.

```ruby
RackBatch::Server.build do |s|
  s.dispatch :threads, max_concurrency: 10, paranoid_state_reset: false  # default
end
```

---

## 7. The fiber-mode parallel: same story, different key

Switching to `:fibers_jit` or `:fibers_native` (with `isolation_level = :fiber` set process-wide) changes only the storage key:

- Default: `IsolatedExecutionState` keys on `Thread.current`.
- Fiber mode: `IsolatedExecutionState` keys on `Fiber.current`.

Each spawned fiber is its own `Fiber.current`. Each fiber gets its own slot in `IsolatedExecutionState`. The executor `run!(reset: true)` writes to that slot. The active flag, AR leases, `Current.*` — all per-fiber.

**One executor per sub-request, just keyed on Fiber instead of Thread.** Identical semantics, identical correctness story, identical hook lifecycle. Only the per-call memory differs (~32 KB fiber stack vs ~1 MB thread stack).

The thread-pool-reuse caveat from §6 has a fiber-mode equivalent: if you reuse fibers (e.g., a fiber pool — `async`'s task allocator does some recycling), the same risk applies to non-`IsolatedExecutionState`-managed Fiber-local storage. Same mitigation: documentation + opt-in paranoid clear.

```mermaid
flowchart LR
    subgraph "Default (:threads + isolation_level = :thread)"
        T1[Thread T1] -->|attr_accessor backing| S1[T1.active_support_execution_state]
        T2[Thread T2] -->|attr_accessor backing| S2[T2.active_support_execution_state]
        T3[Thread T3] -->|attr_accessor backing| S3[T3.active_support_execution_state]
        S1 -.->|isolated| S2
        S2 -.->|isolated| S3
    end

    subgraph "Fiber (:fibers_jit + isolation_level = :fiber)"
        F1[Fiber F1] -->|attr_accessor backing| SF1[F1.active_support_execution_state]
        F2[Fiber F2] -->|attr_accessor backing| SF2[F2.active_support_execution_state]
        F3[Fiber F3] -->|attr_accessor backing| SF3[F3.active_support_execution_state]
        SF1 -.->|isolated| SF2
        SF2 -.->|isolated| SF3
    end
```

Both diagrams encode the same property: **per-context storage, no inheritance, no cross-talk**. The choice of context (Thread vs Fiber) is what `isolation_level` selects.

---

## 8. Why "share one executor across sub-requests" is foreclosed

For completeness, the negative result. Could we get a 50-call batch's executor overhead from ~2.5 ms down to ~50 µs by wrapping once at the batch level? No. Three barriers:

### 8.1 Middleware actively prevents it

`ActionDispatch::Executor#call` does `run!(reset: true)`. *Reset deletes any active wrapper from `IsolatedExecutionState` and completes it before constructing a fresh one.* If we open `executor.wrap` around the whole batch and then call `inner_app.call(env)` for the first sub-request:

1. Our outer `wrap` sets `IsolatedExecutionState[active_key] = outer_instance` on the current thread.
2. Inner middleware's `run!(reset: true)` deletes that entry, calls `outer_instance.complete!` (firing our outer hooks early), constructs `inner_instance`, sets it as active.
3. Inner request finishes; inner middleware's `state.complete!` runs `inner_instance`'s `:complete` hooks and deletes the entry.
4. Sub-request 2 begins; inner middleware does `run!(reset: true)` again — but `IsolatedExecutionState[active_key]` is now empty, so nothing to reset. It constructs and runs `inner_instance_2` normally.
5. Our outer `wrap`'s `ensure` block runs `outer_instance.complete!` — but `outer_instance` was already completed in step 2. `complete!` runs callbacks again (likely double-free of resources) and deletes from `IsolatedExecutionState` (no-op now).

Net result: outer-wrap callbacks fired twice, inner-wrap callbacks fired N times anyway. We saved nothing and broke things.

### 8.2 Even if middleware didn't reset, sharing breaks `Current.*`

Suppose we strip `ActionDispatch::Executor` middleware from the inner app (override the middleware stack at mount time). Now sub-requests don't reset, our outer wrap stays active, and we save the ~50 µs per call.

But the executor hooks register `to_complete { Current.clear_all }`. Those hooks only fire when our *outer* wrap completes — at the end of the whole batch. So:

- Sub-request 1 sets `Current.user = U1`.
- Sub-request 2 begins (no executor wrap, no reset). `Current.user` is still `U1`.
- Sub-request 2 sets `Current.account = A2`. Now `Current.user = U1, Current.account = A2`.
- Sub-request 2's controller queries `Current.user.posts` → wrong user's posts.

To fix, we'd manually `Current.reset_all` between sub-requests. And manually clear the query cache. And manually checkout/checkin AR connections. At which point we've reimplemented the executor by hand, badly, and the savings are gone.

### 8.3 The savings aren't worth chasing

Even if we did all this correctly: ~2.5 ms saved on a 50-call batch where the calls themselves take 500 ms+. **0.5%.** Not worth the implementation complexity, not worth the maintenance burden, not worth the risk of state-leak bugs.

The threaded fanout's per-call executor cost is the price of correctness, and the price is small.

---

## 9. Recommendations for implementation and documentation

1. **Use `Concurrent::FixedThreadPool` per `RackBatch::Server` instance**, sized to `max_concurrency`. One pool process-wide, not per Puma thread. This caps in-flight sub-requests and makes AR pool sizing tractable.

2. **Trust the inner middleware.** Our dispatch code does `inner_app.call(env)` for each part. We do *not* wrap with `executor`, do *not* manage `Current.*`, do *not* checkout connections ourselves. Let the inner Rails app's middleware do its thing on each pool worker thread.

3. **Document the AR pool sizing rule prominently:**
   ```
   pool_size ≥ max_concurrency + (other concurrent AR usage in this process)
   ```

4. **Document the thread-pool-reuse caveat** alongside the same caveat that already exists for Puma: thread-local state not managed by Rails executor hooks may persist between sub-requests on the same pool worker. Use `IsolatedExecutionState` or `CurrentAttributes`.

5. **Provide an opt-in `paranoid_state_reset: true` flag** that calls `IsolatedExecutionState.clear` after each sub-request returns to the pool. Off by default; document when to flip it on.

6. **Don't try to share executor wraps across sub-requests.** Document that this is intentional and explain why (linking to this supplement or §8).

7. **In tests, exercise:**
   - Per-sub-request `Current.*` isolation: set `Current.user = U1` in sub-request A; assert sub-request B running concurrently sees no `Current.user`.
   - Per-sub-request AR connection: assert N concurrent sub-requests use N distinct connections.
   - Per-sub-request error attribution: raise in sub-request A; assert error reporter context for B is unaffected.
   - Pool worker reuse: run a batch, then a second batch on the same pool; assert no state leaks from batch 1 to batch 2.

---

## 10. The bottom-line answer

**Yes, with `:threads` mode using `Thread::Queue`, each sub-request gets its own complete Rails Executor lifecycle.** This is by design and by necessity.

The mechanism is indirect: we don't *create* the executors — we just spawn N threads and call `inner_app.call(env)` in each. The thread isolation property of `Thread.attr_accessor :active_support_execution_state` plus the `run!(reset: true)` behavior of `ActionDispatch::Executor` middleware combine to give each sub-request a fresh, properly-scoped, properly-cleaned-up executor wrap.

The cost is ~50 µs per sub-request — invisible against I/O-bound workloads. The benefit is correctness: each sub-request behaves *exactly* as it would if it were an independent HTTP request to the same Rails app, because from the executor's perspective, that's literally what it is. The TLS connection is shared; the executor scopes are not.

That's the property worth defending. Don't optimize it away.
