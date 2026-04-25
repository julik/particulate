# Supplement: Rails Executor & multi-app dispatch in `rack-batch`

**Status:** scratch supplement to [`2026-04-25-rack-batch-plan.md`](2026-04-25-rack-batch-plan.md)
**Date:** 2026-04-25

Question we're answering: **can we mount several Rails apps inside the batch endpoint, share a Rails Executor across the inner calls, or run the inner calls in fiber mode?**

Short answer: **share — no (Rails actively prevents it). Multi-app — yes, naturally. Fiber mode — yes, and it's the actually interesting design.** Below is the analysis and what it means for our API.

References (all from Rails 8.1.3, but stable since ~6.x):

- `activesupport/lib/active_support/execution_wrapper.rb`
- `activesupport/lib/active_support/isolated_execution_state.rb`
- `actionpack/lib/action_dispatch/middleware/executor.rb`

---

## 1. What the Executor actually does

`ActiveSupport::ExecutionWrapper` is a generic "I'm running application code now" bracket. Its job is to fire two sets of callbacks at the boundaries of every chunk of app code:

```ruby
# execution_wrapper.rb
def self.wrap(source: "application.active_support")
  return yield if active?
  instance = run!
  begin
    yield
  rescue Exception => error
    error_reporter&.report(error, handled: false, source: source)
    raise
  ensure
    instance.complete!
  end
end
```

Things that hook into it via `register_hook`:

| Hook source | What it does on `:run` | What it does on `:complete` |
|---|---|---|
| ActiveRecord | Mark the connection pool as "in a request" | Release any leased connections back to the pool |
| ActiveRecord query cache | Enable | Disable + clear |
| `ActiveSupport::CurrentAttributes` | (nothing) | `reset_all` |
| `ActiveSupport::Dependencies` (autoloader) | Take the load lock | Release |
| ActionableErrors / ErrorReporter | Set up reporter context | Unset |

So an Executor wrap is, concretely: *connection lent, query cache on, `Current.*` will be reset when this exits, autoload lock held, errors reported with the right source*. It's the "request scope" abstraction divorced from HTTP.

`ActiveSupport::Reloader` is a subclass that adds "reload code if files changed" before/after — it composes on top of the Executor.

### 1.1 Each Rails app gets its own subclass

In `Rails::Application` initialization:

```ruby
self.executor = Class.new(ActiveSupport::Executor)
self.reloader = Class.new(ActiveSupport::Reloader)
```

— literally different anonymous classes per app. This matters because the "am I active?" flag is keyed *per class*:

```ruby
# execution_wrapper.rb
def self.active_key
  @active_key ||= :"active_execution_wrapper_#{object_id}"
end

def self.active?
  IsolatedExecutionState.key?(active_key)
end
```

`object_id` of the class. So `AppA.executor` and `AppB.executor` have orthogonal active flags. Wrapping AppA's executor does not satisfy AppB's `active?` check, and vice versa. Nesting is genuinely independent.

### 1.2 IsolatedExecutionState is the storage

`IsolatedExecutionState` is the substrate everything (Executor active flags, `Current.*`, AR connection ownership) lives in:

```ruby
# isolated_execution_state.rb
Thread.attr_accessor :active_support_execution_state
Fiber.attr_accessor  :active_support_execution_state

def self.isolation_level=(level)
  # ...
  @scope = case level when :thread then Thread when :fiber then Fiber end
end
```

Default is `:thread`. Set `:fiber` and *every* Executor flag, `Current.user`, AR connection ownership, etc. immediately becomes fiber-scoped instead of thread-scoped. **This is a process-wide setting**, set once at boot, not per-request.

---

## 2. The critical finding: `ActionDispatch::Executor` middleware always resets

This is the bit that constrains the design. `actionpack/lib/action_dispatch/middleware/executor.rb`:

```ruby
def call(env)
  state = @executor.run!(reset: true)   # ← reset: true
  ...
end
```

And `run!(reset: true)`:

```ruby
def self.run!(reset: false)
  if reset
    lost_instance = IsolatedExecutionState.delete(active_key)
    lost_instance&.complete!                       # ← KILLS any outer wrap
  else
    return Null if active?
  end
  new.tap { |i| ... }
end
```

**Implication:** if we open an outer `executor.wrap { ... }` around the whole batch and then call `inner_rails_app.call(env)`, the very first thing the inner app's middleware stack does is **forcibly tear down our outer wrap**. The `lost_instance&.complete!` fires our outer-wrap's `:complete` callbacks early; our outer `ensure` block then tries to complete the same instance again.

So:

> **You cannot wrap-once around a batch of stock Rails app calls and expect state to persist across calls.** Rails' own request middleware actively prevents it.

This is a feature, not a bug — it's defensive against state leaking from spawned threads. But it forecloses the "amortize executor cost across the batch" optimization I floated in the main plan.

### 2.1 What this means

**Per-call wrap is the only correct mode.** Just call `inner_app.call(env)` for each part. The inner Rails app's own middleware will wrap each call cleanly, and each call sees fresh `Current.*`, fresh AR checkout, fresh query cache — exactly like a real HTTP request. No special handling on our side.

That's actually the right semantics anyway. Batched calls *should* be isolated from each other; sharing `Current.user` across them would be a footgun.

The cost is N executor wraps per batch instead of 1. Each wrap is cheap (a few callback runs, an AR pool checkout). For batches of ~100, this is microseconds, not milliseconds. **Not worth optimizing.**

---

## 3. Mounting multiple Rails apps

Each Rails app has its own executor class (per §1.1), its own AR connection handler, its own routes, its own autoloader. Mounting several inside our batch endpoint works as long as we route each inner part to the right app:

```mermaid
flowchart TD
    POST["POST /batch<br/>multipart/mixed"] --> SRV[RackBatch::Server]
    SRV --> SPLIT[split parts]
    SPLIT --> P1["part 1: GET /users/42"]
    SPLIT --> P2["part 2: POST /orders"]
    SPLIT --> P3["part 3: GET /reports/sales"]

    P1 --> ROUTE{URLMap}
    P2 --> ROUTE
    P3 --> ROUTE

    ROUTE -->|/users| APPA[AdminApp::Application<br/>own Executor<br/>own AR handler]
    ROUTE -->|/orders| APPA
    ROUTE -->|/reports| APPB[ReportingApp::Application<br/>own Executor<br/>own AR handler]

    APPA --> WRAPA[ActionDispatch::Executor<br/>wraps AdminApp.executor]
    APPB --> WRAPB[ActionDispatch::Executor<br/>wraps ReportingApp.executor]

    WRAPA --> RES[multipart/mixed response]
    WRAPB --> RES
```

The orthogonal-active-flag property (§1.1) means the apps don't interfere even if a single batch interleaves them. AppA's wrap doesn't see AppB as active; both wrap freshly per call.

### 3.1 The `Rails.application` singleton problem

The thing that *isn't* per-app: `Rails.application` is a global. There's exactly one — the last `Rails::Application` to call `inherited`/`initialize!` wins. Code anywhere in any of the apps that calls `Rails.application.config.something` will get whichever app boot ordering put there. Same for:

- `Rails.logger`
- `Rails.cache`
- `Rails.env`
- `ActiveSupport.error_reporter` (process-global, see §1)

In practice: if your "multiple Rails apps" are really one Rails app with multiple engines mounted on different paths, `Rails.application` is well-defined and everything works. If they're genuinely separate `Rails::Application` subclasses (rare but possible — think: a monolith and a satellite admin app sharing a process), then you need to be careful that neither of them leans on `Rails.application` for app-specific config.

For the v1 of `rack-batch`, document the supported topologies as:

1. **One Rails app, several mount points** (engines or just routes): fully supported, no caveats.
2. **Several Rails apps in one process**: supported with caveats — each app gets its own executor wrap; cross-cutting globals (`Rails.application`, `Rails.logger`, `ActiveSupport.error_reporter`) belong to whichever booted last; user is responsible for not relying on them inside batched code.

### 3.2 Cross-cutting concerns to call out

| Concern | Per-app or process-global? | Implication |
|---|---|---|
| Executor / Reloader | **Per app** | Wrap each call with the right one |
| AR connection handler | **Per app** (`ActiveRecord::Base.connection_handler` is per-class, but the *current* one is set per app) | `connected_to` / `connects_to` scopes properly inside each wrap |
| `Current.*` attributes | Per execution context (thread/fiber) | Reset by the inner wrap, no leak across calls |
| `Rails.application` | **Process-global** | Unreliable in multi-app setups |
| `Rails.logger` | **Process-global** | Pick one, or wrap-and-restore in EnvBuilder |
| `Rails.cache` | **Process-global** | Same |
| `ActiveSupport.error_reporter` | **Process-global** | Subscribers see errors from all apps |
| `ActiveSupport::Notifications` | **Process-global** | Subscribers see events from all apps |
| Zeitwerk autoloaders | **Per app**, but registered into one `Zeitwerk::Loader.all_loaders` | Root path collisions are a boot-time problem, not a runtime one |

The honest framing: "share a process" is what's really on offer. The Executor *isn't* shared; each app's runs independently per call. That's the right design.

---

## 4. Fiber mode: where this gets interesting

If `ActiveSupport::IsolatedExecutionState.isolation_level = :fiber`, every per-execution-context piece of state — Executor active flags, `Current.*`, AR connection ownership — becomes fiber-local instead of thread-local. With a fiber scheduler installed (Falcon's, or `async`'s), I/O calls cooperatively yield instead of blocking.

This unlocks **concurrent dispatch of inner calls within a single batch**.

```mermaid
flowchart TD
    SRV[RackBatch::Server<br/>receives batch] --> PARSE[parse N parts]
    PARSE --> SPAWN[spawn N fibers]

    SPAWN --> F1[Fiber 1<br/>own IsolatedExecutionState<br/>own Current.*<br/>own AR connection]
    SPAWN --> F2[Fiber 2<br/>own IsolatedExecutionState<br/>own Current.*<br/>own AR connection]
    SPAWN --> F3[Fiber 3<br/>own IsolatedExecutionState<br/>own Current.*<br/>own AR connection]

    F1 --> W1[AppA.executor.wrap<br/>via ActionDispatch::Executor]
    F2 --> W2[AppA.executor.wrap]
    F3 --> W3[AppB.executor.wrap]

    W1 --> IO1[AR query / HTTP call<br/>fiber yields on I/O]
    W2 --> IO2[AR query / HTTP call<br/>fiber yields on I/O]
    W3 --> IO3[AR query / HTTP call<br/>fiber yields on I/O]

    IO1 --> JOIN[scheduler waits for all]
    IO2 --> JOIN
    IO3 --> JOIN

    JOIN --> ENC[ResponseEncoder per fiber result]
    ENC --> OUT[multipart/mixed response]
```

### 4.1 Why this works cleanly with the Executor

Recall that `ActionDispatch::Executor` middleware does `run!(reset: true)` and that `run!` writes to `IsolatedExecutionState`. In fiber mode, `IsolatedExecutionState` is keyed on `Fiber.current`. So:

- Fiber 1 wraps AppA.executor → entry in *Fiber 1's* state.
- Fiber 2 wraps AppA.executor → entry in *Fiber 2's* state — completely independent. No reset-of-each-other, even though they're in the same thread.
- Each fiber's `Current.*`, AR connection lease, query cache, etc. is its own.
- AR pool checkouts are fiber-scoped: each fiber checks out its own connection from the same pool. **Pool size must be ≥ batch fanout** (or fibers will queue waiting for connections — still fine, just sequential).

This is *exactly* the model that `ActionController::Live`, Falcon, and AR async queries already use. We're not inventing a new concurrency model; we're piggy-backing on the one Rails already supports.

### 4.2 What you need to enable fiber mode

1. **`isolation_level = :fiber` set process-wide** at boot:
   ```ruby
   # config/application.rb of whichever app boots first, or our own initializer
   ActiveSupport::IsolatedExecutionState.isolation_level = :fiber
   ```
   Note `clear if @isolation_level` in the setter — switching modes wipes state, so this must happen before any work.

2. **A fiber scheduler installed** for actual concurrency:
   ```ruby
   require "async"
   Fiber.set_scheduler(Async::Scheduler.new)
   ```
   Without a scheduler, fibers exist but don't preempt on I/O — you'd get sequential execution with extra ceremony. **Required for there to be a point.**

3. **AR pool sized for the fanout.** If batches can have 50 parts and you fiber-fan-out, the pool needs ≥50 connections (or you serialize on checkout, which is OK but defeats the purpose).

4. **All inner I/O must be scheduler-aware.** Net::HTTP, AR's pg/mysql adapters under recent Rubies, etc. — these call out to the scheduler on blocking ops. Anything that uses raw blocking syscalls outside the scheduler's coverage stalls the whole thread.

### 4.3 What it buys you

For an I/O-bound batch (which most batches are — that's why batches exist), fiber-fan-out collapses the wall-clock to ~max(call durations) instead of sum(call durations). For a batch of 20 calls each doing a 30ms DB query, that's 30ms instead of 600ms.

For a CPU-bound batch, fibers don't help (one thread, cooperative scheduling). Same as Falcon.

### 4.4 What it costs

- A runtime dep on `async` (or Falcon, or any other scheduler).
- Process-wide `isolation_level = :fiber`. This affects **everything** in the process — every other Rails request handler, every job worker — not just our batch endpoint. If the host process isn't already fiber-mode-aware, opting in is a big lift, not a small one.
- Per-fiber stack memory (~4–32KB depending on platform). Fine for hundreds; not infinite.
- AR pool sizing.

For these reasons fiber mode is **opt-in per server instance**, not the default. Most users want sequential per-call dispatch and that's plenty fast.

---

## 5. What this means for `RackBatch::Server`

Updates / additions to the main plan's API:

```ruby
RackBatch::Server.build do |s|
  s.mount "/users",   UsersApp
  s.mount "/orders",  OrdersApp
  s.mount "/reports", ReportingApp

  # Dispatch mode:
  s.dispatch :sequential   # default — one inner call at a time, per-call executor wrap
  # OR:
  s.dispatch :fibers,      # one fiber per inner call, scheduler must be installed
             scheduler: Async::Scheduler.new,
             max_concurrency: 25

  # We do NOT offer a :shared_executor mode — see §2.
end
```

`:sequential` is the default and recommended mode. `:fibers` is the power-user knob for I/O-heavy batches when the host process is already fiber-mode-aware.

We **do not** need to do anything special re: the Executor in `:sequential` mode. We hand the env to the inner Rails app and its existing `ActionDispatch::Executor` middleware does the right thing. The plan's §3.3 server flow is unchanged.

For `:fibers` mode, the change is a fanout step:

```mermaid
flowchart LR
    P[parsed parts] --> SPAWN[spawn fiber per part]
    SPAWN --> F[fiber: env_builder + inner_app.call]
    F --> R[result captured]
    R --> AWAIT[await all fibers]
    AWAIT --> E[encode multipart response]
```

with explicit guards:

- Verify `IsolatedExecutionState.isolation_level == :fiber` at server boot; raise otherwise (don't silently degrade).
- Verify `Fiber.scheduler` is set when first request arrives; raise on the request, not at boot, since schedulers may attach late.
- Cap `max_concurrency` to bound pool pressure even if batch fanout is large.

---

## 6. The "share a Rails Executor across nested apps" question, answered

The user's literal question: *can we mount several Rails apps inside the batch endpoint and let them share the Rails executor?*

**No, and we shouldn't try.** Each Rails app's executor is a distinct anonymous subclass with its own active-flag (§1.1). They can coexist (each wraps cleanly when called), but they cannot share. Even if we forced them to share — say, by aliasing `AppB.executor = AppA.executor` — the hooks registered on each (AR connection callbacks, query cache callbacks) are tied to the app that registered them, and you'd get cross-talk between AR handlers.

**What we *can* do is share the substrate** — `IsolatedExecutionState`, `ActiveSupport::Notifications`, the error reporter — and let each app's executor wrap on top of that substrate independently. That's already how it works.

**Fiber mode** is the answer to the deeper question hiding under the literal one — *can the Executor be used to dispatch inner calls concurrently without state leaking?* Yes: per-fiber `IsolatedExecutionState` gives clean isolation, each fiber's executor wrap is its own, and AR pool checkouts behave correctly. This is a real, useful design.

---

## 7. Open questions

- [ ] Do we ship a default scheduler (`async` runtime dep) or require the user to install one? *Lean: require, document Falcon and `async`.*
- [ ] Does `:fibers` mode demand all mounted apps be fiber-safe, or do we let the user opt in per-mount and serialize the rest? *Lean: per-mount opt-in, default sequential, mixed fanout supported.*
- [ ] In multi-app setups, do we need to capture/restore `Rails.logger` etc. around each call (since they're process-global)? *Lean: no — out of scope; document that those are global.*
- [ ] Should we expose hooks for instrumentation (`ActiveSupport::Notifications.instrument "rack_batch.call"`) per inner call? *Lean: yes — small, useful, no downside.*
- [ ] Reloader: in dev, do we wrap with `app.reloader` instead of `app.executor`? `ActionDispatch::Reloader` middleware (separate from Executor middleware) handles this for the inner app — same pattern as Executor, also uses `reset: true` at the request boundary. We don't need to do anything; document.

---

## 8. Recommendation summary

1. **Default dispatch is sequential, per-call.** Stock Rails middleware handles wrapping. Don't try to amortize.
2. **Multi-app mounting works** with the caveat that process-globals (`Rails.application`, `Rails.logger`, `ActiveSupport.error_reporter`) belong to one app, not all. Document.
3. **Fiber mode is the legitimate "shared Executor" story.** Add a `:fibers` dispatch mode that fans calls out across fibers, requires `isolation_level = :fiber` and a `Fiber.scheduler`, and offers real concurrent I/O. Opt-in, not default.
4. **No `:shared_executor` mode.** The optimization isn't safely achievable against stock Rails apps and the savings would be microseconds anyway.
