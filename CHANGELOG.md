# Changelog

All notable changes to this project are documented here.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html)
from `1.0.0` onwards.

## [Unreleased]

## [2.6.1] — 2026-12-28

### Fixed

- **An `Int` stored as 0 or 1 stays an `Int` in the file-backed
  `ConfigStore`** (#23). Once the store had read its JSON file back (on
  reopen, on `reload()`, and for every other key after a later write), an
  integer 0 or 1 became a `Bool`, so `reader.int(forKey:)` returned `nil`
  for it. A value read from the file is now a `Bool` only when the file
  holds a JSON `true` or `false`. Booleans the store wrote are stored as
  `true`/`false` and read as before. A file edited by hand to hold `1` or
  `0` where a `Bool` is read no longer reads as one: write `true` or
  `false`. Stores over a `ConfigPersistence` and in-memory stores were not
  affected.

- **A whole-number `Double` stays a `Double` in the file-backed
  `ConfigStore`** (#25). `1.0` was written to the JSON file as `1`, so
  once the store had read the file back it was an `Int` and
  `reader.double(forKey:)` returned `nil` for it. `ConfigWriter` now writes
  such a value with its fractional part (`1.0`, `1e+16`), and keeps it so
  when a later write to another key rewrites the file; a number the file
  holds with a fraction or an exponent is read as a `Double`. Three things
  follow. A whole-number `Double` an older version already wrote as `1`
  stays an `Int` until it is written again. A file edited by hand to hold
  `20.0` or `1e3` where an `Int` is read no longer reads as one: write
  `20`. And `ConfigWriter.write` throws `ConfigWriterError.invalidFormat`
  for a NaN or an infinity instead of handing it to `JSONSerialization`.
  The rest of the file's layout is unchanged.

## [2.6.0] — 2026-12-02

### Added

- **`BackplaneCommand.gracefulShutdownTimeout`** — how long the framework
  waits for the service graph to shut down once the command is done before
  it stops waiting on whatever has not finished. Defaults to 30 seconds for
  `TaskCommand`s and to `nil` (no bound) for `PersistentCommand`s. Override
  the property to change the budget, or return `nil` to wait without
  limit. The value becomes the graph's `gracefulShutdownTimeout`.

- **`ShutdownTimedOutError`** — thrown by `ServiceGraph.run()`, once its
  inner group has finished, when at least one entry's `shutdown()` was
  abandoned, and by the task-mode runner when the whole service group has
  not finished within its deadline after `execute(with:)` returned. Carries
  the abandoned entry ids and the budget that ran out; its description
  names them, and is what ArgumentParser prints before exiting with
  status 1.

- **`BackplanePostgresService.shutdownTimeout`** — `shutdown()` now waits
  for `PostgresClient.run()` to return for at most this long: 10 seconds by
  default, settable through `init(client:shutdownTimeout:logger:)` or the
  entry-scoped `shutdownTimeoutSeconds` config key
  (`postgres.shutdownTimeoutSeconds` for the stock key). When it elapses
  the pool's run loop is abandoned and an error is logged through the
  entry's logger; the entry still counts as stopped. postgres-nio's
  `ConnectionPool.run()` returns only once its event stream is finished by
  the last connection reporting closed, and `await task.value` cannot be
  interrupted by cancelling the caller, so without the bound a run loop
  that never finishes held the adapter, the group and the process.

- `ServiceGraph.gracefulShutdownTimeout` and `ServiceGraph.shutdownTimeout`
  are now public read-only properties.

- **`CommandInterruptedError`** — thrown when a `TaskCommand`'s
  `execute(with:)` is cancelled by a graceful shutdown before it finishes.
  ArgumentParser prints its description and exits with status 1.

### Changed

- **A task command can no longer hang at exit.** Once `execute(with:)` has
  returned or thrown, the graph's inner `ServiceGroup` is capped by the
  command's `gracefulShutdownTimeout` (30 seconds by default). When the cap
  elapses the group cancels its adapters, and an adapter whose `shutdown()`
  has not returned stops waiting for it — the call keeps running in a task
  nobody awaits, the entry is logged at `.error` by id and marked `.stopped`
  (not `.failed`, which would invite a recovery supervisor to rebuild it
  mid-exit) — while the remaining entries are still shut down in order. The graph
  then throws `ShutdownTimedOutError` naming the abandoned entries, so the
  process exits with status 1 instead of sleeping at 0 % CPU until it is
  killed. Behind that, the runner holds a hard deadline of the cap plus the
  graph's `shutdownTimeout` on the whole group, for a hang outside the
  graph such as a bootstrap lifecycle service that ignores cancellation.
  Persistent commands are unchanged by default — a SIGTERM drain is already
  bounded by the platform's grace period — and opt in by overriding the
  property. Previously a `shutdown()` that never returned, such as a
  wrapper awaiting a run task that never finished, left a finished task
  command's process alive indefinitely, ignoring SIGTERM, until SIGKILL.

- **A running task command now stops on graceful shutdown.**
  `execute(with:)` runs under `cancelWhenGracefulShutdown`, so a
  `SIGINT`/`SIGTERM` — or any other graceful shutdown of the group, such as
  another `.task` service finishing — now cancels it instead of being
  ignored while it keeps running. A cancellation-aware body unwinds and the
  framework reports `CommandInterruptedError`, so the process exits
  non-zero. This is a behaviour change: `execute(with:)` already ran with
  the group's graceful-shutdown task-local, so a command that used
  `withGracefulShutdownHandler` / `gracefulShutdown()` to finish its current
  unit and return normally (exit 0) worked before and is now cancelled
  mid-unit; if it lets the cancellation propagate it exits non-zero. A body
  that ignores cancellation keeps running until it finishes on its own — the
  framework does not abandon work in progress. No opt-out is provided.

- **A task command's end always drains the graph gracefully.** However an
  `execute(with:)` ends — returns, throws, or is interrupted — the graph and
  bootstrap services are now shut down *gracefully* (patiently, bounded by
  `gracefulShutdownTimeout`), so exporters flush and entries stop in order.
  Previously only a clean return drained gracefully; a *failed*
  `execute(with:)` cancelled the group, starting every `shutdown()`
  already-cancelled. The thrown error is still rethrown, so the exit stays
  non-zero.

### Fixed

- `ServiceGraphEntryAdapter` no longer waits unboundedly on a `shutdown()`
  that ignores cancellation. Awaiting another task's value is not
  interrupted by cancelling the awaiting task, so cancelling the adapter —
  which is all a `ServiceGroup` deadline does — could not unblock it. The
  adapter now forwards cancellation into `shutdown()`: a cooperative
  teardown (one that returns when its `Task.sleep` or
  `cancelOnGracefulShutdown` throws) unwinds and the entry stops cleanly, as
  before. One that ignores cancellation is given a bounded grace —
  `min(gracefulShutdownTimeout, shutdownTimeout)` — and then abandoned
  rather than awaited forever. This applies on both the cap path and when
  the outer group is cancelled (a signal, a failed `execute(with:)`), so a
  cancelled group with a stuck service no longer never-returns.

- **`SIGINT`/`SIGTERM` now interrupt a running task command.** Previously
  `CommandExecutionService.run()` only awaited `execute(with:)`, so a
  termination signal triggered the group's graceful shutdown but nothing
  forwarded it to the command: a long-running task ran on through repeated
  Ctrl-C until `SIGKILL`. It is now cancelled promptly, exits non-zero, and
  names the interruption. See the behaviour-change note under *Changed*.

## [2.5.0] — 2026-11-16

### Added

- **`ConfigStore` over an injectable `ConfigPersistence`.**
  `ConfigStore(persistence:scope:encryption:environmentProvider:)` keeps
  its document somewhere other than a local JSON file: a database, a
  secrets manager, or a remote owner. A persistence loads and saves the
  whole document as flat dotted keys of `ConfigEntry` (a `ConfigScalar`
  plus an explicit `isSecret` flag). Secrets are still encrypted with the
  store's `ConfigEncryption` before they reach the persistence; pass
  `.passthrough` when the persistence encrypts at rest itself. Every
  write saves before memory changes, so a failed save changes nothing a
  reader can see, and a store's saves are serialised. `reload()` loads
  the document again. The file-backed and in-memory stores are
  unchanged.

### Documentation

- **When `ServiceGraph.run()` can return.** Once every adapted entry is
  `.running`, `run()` returns only after graceful shutdown or
  cancellation; an adapter can return on its own only before its entry
  reaches `.running`. This is now documented on `run()`, marked in the
  adapter, and pinned by a test, so consumers can check `.running`
  instead of waiting to see whether `run()` returns.

## [2.4.0] — 2026-10-25

### Fixed

- **OTel logs go through the level table** (#14). With
  `BackplaneOTel.makeBootstrap(logsEnabled: true)`, swift-otel's log
  handler is the plan's `logHandlerFactory`, so `BootstrapCoordinator`
  wraps it in `LevelTableLogHandler`: `--log-rule`, `logging.rules` and
  runtime `LogLevelTable.set(_:)` apply to OTLP records, and
  `isConsulted` is `true`.
- **Logging cannot be bootstrapped twice through BackplaneOTel** (#14).
  `makeBootstrap` no longer calls `OTel.bootstrap` and touches no global.
  It builds the backends (`OTel.makeTracingBackend`, `makeMetricsBackend`,
  `makeLoggingBackend`) and returns them as `plan.instrument`,
  `plan.metricsFactory` and `plan.logHandlerFactory`, with their export
  loops in one `LifecycleService` labelled `otel`. The coordinator installs
  each at most once, so `bootstrapLogging` followed by an OTel-logs plan
  installs tracing and metrics and skips logging instead of crashing.
- **Concurrent logging no longer crashes on Linux.** `StructuredLogHandler`
  (and so `GCPLogHandler`) and `CloudTraceExporter` shared one
  `ISO8601DateFormatter`, which swift-corelibs-foundation does not make safe
  across threads (signal 11 in CI). Both use the `Sendable`
  `Date.ISO8601FormatStyle`; timestamps are unchanged (UTC, milliseconds, `Z`).

### Added

- `makeBootstrap(…, configure:, localLogs:)`: a factory multiplexed beside the OTLP
  handler, behind the same level table, for example console output.
- OTLP log records carry their swift-log label as the attribute `logger`
  (`BackplaneOTel.loggerLabelKey`); a message's own `logger` key wins.
- With logs and traces on, the plan's `loggerMetadataProvider` is
  `OTel.makeLoggingMetadataProvider()`. It reaches the local handlers;
  the OTLP handler ignores providers and takes its ids from the span
  context.

### Changed

- **Behaviour change for direct callers: `makeBootstrap` installs
  nothing until the plan is applied.** In 2.3.0 it bootstrapped the
  enabled globals itself, before returning. Now nothing is installed
  until the plan goes through `BackplaneCommand.run()` or
  `BootstrapCoordinator.shared.apply(_:)`, and nothing exports until
  its `lifecycleServices` run. A caller that used the returned plan only
  for its services must now apply it. A caller that copies only
  `lifecycleServices` into another plan loses tracing and metrics: copy
  the whole plan. `makeBootstrap` no longer calls
  `markTracingBootstrapped()` / `markMetricsBootstrapped()` /
  `markLoggingBootstrapped()`; those stay public.
- `localLogs:` is the last parameter, after `configure:`, so an existing
  trailing closure still binds to `configure`.
- swift-otel `from: "1.6.0"` and swift-distributed-tracing
  `from: "1.7.2"`.
- swift-otel's `logs.level` / `OTEL_SWIFT_LOG_LEVEL` no longer filter OTLP
  records; the level table does, so `--log-rule` and `logging.rules` now
  apply to OTel logs.
- The outer `otel` `ServiceGroup` is now logged by Backplane's stderr
  export logger, not swift-otel's diagnostic logger, so a
  `config.diagnosticLogger = .custom(...)` no longer sees that group's
  lifecycle lines. (The plan's service order is unchanged: traces,
  metrics, logs; swift-otel's own order is logs, metrics, traces.)
- `OTEL_SDK_DISABLED=true` returns an empty plan (no installs, no
  services).

### Docs

- `isConsulted` is `false` until the first logger is built; a plan's
  metadata provider reaches every multiplexed child that supports one
  (from #16).

## [2.3.0] — 2026-10-19

### Added

- **Runtime log levels.** `LogLevelTable` holds a base level plus
  `LogLevelRule(labelPrefix:subsystem:level:expiresAt:)` rules. The
  longest matching label prefix wins, and at equal prefixes a rule for
  the message's subsystem beats an any-subsystem rule (`nil` or `"*"`;
  `LogLevelRule` decodes `*` to `nil`). Expired rules are ignored and
  pruned. Expiry is converted to milliseconds with saturation, so a
  far-future `expiresAt` cannot trap. A NaN `expiresAt` is treated as
  already expired (normalised to `Date.distantPast`, also when decoded),
  so `set(_:)` drops it instead of keeping a permanent rule; `+infinity`
  never expires. The expiry check compares `timeIntervalSinceReferenceDate`,
  which agrees exactly with `Date` ordering. `BackplaneLogging.levelTable` is
  the process's table. `set(_:)`, `remove(labelPrefix:subsystem:)`,
  `reset()` (back to the configured rules), `rules()` and `snapshot()` let
  an admin flow change verbosity without a restart. `isConsulted` is
  `true` once a `LevelTableLogHandler` has been built over the table, so
  an admin flow can tell that rules will take effect; it is `false` when
  logging was bootstrapped directly or through OTel logs.
- `LevelTableLogHandler` wraps any `LogHandler`. Its `logLevel` getter
  prunes expired rules and returns the lowest level any live rule allows
  for the label, cached per handler against the table's generation. In
  the steady state a check is a few atomic loads and no lock; it also
  reads the clock while any live rule has an `expiresAt`, and takes the
  lock once when a rule actually expires. `log(event:)` then applies the
  exact rule, using the subsystem from the message's or logger's metadata
  (`LogLevelTable.subsystemKeys`, default `["subsystem", "matter.subsystem"]`);
  for a label whose level depends on subsystem, that takes the lock for
  every message that passed the check.
  It must be the outermost handler: never place it inside a
  `MultiplexLogHandler`, which records its level once.
- `BootstrapPlan.logRules`, `BootstrapPlan.levelTable` and
  `BootstrapPlan.rejectedLogRules` (`[String]`, default `[]`). On the
  `apply` that installs logging, `BootstrapCoordinator` logs one warning
  per rejected entry: `Ignoring malformed logging rule '<text>'`. The
  warning is logged under label `backplane.logging` through the table,
  so that label's level applies: normally the base level, so
  `--log-level error` hides it, though a `backplane=…` rule can surface
  it. If logging was already bootstrapped, the
  whole plan's logging configuration is skipped, rules and warnings
  included. Two cases follow. With OTel logs enabled, swift-otel
  bootstraps `LoggingSystem` itself, so no `LevelTableLogHandler` is in
  use: the table is not consulted, and rules and runtime `set` do
  nothing. If `main()` calls `bootstrapLogging` first, that call goes
  through `apply`, so the table is installed with that call's base level
  and no rules; the command's later plan is skipped, so its `--log-rule`
  / `logging.rules` (and rejected-rule warnings) are dropped, while
  runtime `set(_:)`, `remove` and `reset()` still work.
- `LoggingOptions`: repeatable `--log-rule label[:subsystem]=level` (a
  malformed rule is a `validate()` error), the `logging.rules` config key
  (string array, lenient: malformed entries are skipped), and
  `resolvedLogRules` and `rejectedLogRules`. Config rules come before CLI
  rules, and later rules win for the same label and subsystem. Merge,
  then set both fields on the plan: `plan.logRules = merged.resolvedLogRules` and
  `plan.rejectedLogRules = merged.rejectedLogRules`.

### Changed

- `BootstrapCoordinator` now wraps every handler factory it installs in
  `LevelTableLogHandler`. The resolved level becomes the table's base
  level instead of being assigned to each handler, so the default
  `installLogging` hook no longer sets `handler.logLevel`. A custom
  `installLogging` hook receives the already-wrapped factory, and its
  level argument is informational only. A custom hook must not set
  `handler.logLevel = level`: that creates a per-instance floor which
  stops rules lowering the level. With no rules, every logger
  reports and applies the same level as before.
- Setting `logLevel` on a `Logger` built from the bootstrap is now a
  per-instance floor: it can make that logger quieter than the table,
  never louder. Use a rule to make a label more verbose.
- The swift-log requirement is now `from: "1.11.0"` (for `LogEvent` and
  `LogHandler.log(event:)`).

### Fixed

- The default `installLogging` hook now hands `BootstrapPlan.loggerMetadataProvider`
  to the handlers it builds. It bootstrapped `LoggingSystem` with the
  provider but built each handler with `factory(label)`, discarding the
  provider swift-log passes to the factory. Handlers that default their
  provider to `nil`, such as `StructuredLogHandler` and `GCPLogHandler`,
  never emitted the provider's metadata.

## [2.2.1] — 2026-10-03

### Fixed

- Entry state streams (`ServiceGraph.stateStream(of:)`, the lifecycle
  handle's stream) now deliver states in the order they were applied.
  Both the subscriber's replay and every transition were yielded *after*
  releasing the entry lock, so a concurrent transition could overtake
  either one, leaving a stale state as the stream's latest element while
  `state(of:)` reported the correct state. Health reports
  (`markDegraded` / `markHealthy`) had the same gap. States are now
  queued in the critical section that applies them (or registers the
  subscriber) and yielded in order by a single drainer, still outside
  the lock: yielding under it would deadlock against a subscriber being
  cancelled. Anything that reacts to stream edges rather than polling
  `state(of:)`, such as re-dispatching on `.running`, could previously
  act on a stale final state.

## [2.2.0] — 2026-09-21

### Added

- `ServiceGraph(gracefulShutdownTimeout:)` — caps how long `run()`'s inner
  `ServiceGroup` waits for every adapter's graceful shutdown before
  cancelling them. Defaults to `nil` (no cap), matching `ServiceLifecycle`'s
  own default, so existing behaviour is unchanged. Worth setting whenever
  entries do real I/O in `shutdown()` — closing a socket, sending a
  protocol-level disconnect — because a teardown that waits on something far
  away otherwise stalls the inner group with only the *outer* group's hard
  cancellation as a backstop, which defeats shutting down gracefully at all.
  Set it below the outer group's own cap: whichever fires first wins.

- `ServiceGraph.bootFactories(roots:)` — runs every entry's factory but not
  its `start()`, leaving each in `.starting` with a live instance already
  resolvable. The eager half of the composed mode: a caller that needs to
  enumerate or resolve instances before the outer `ServiceGroup` starts can
  now do so without waiting on `start()`. `boot(roots:)` awaits `start()`
  before an entry reaches `.running`, which makes the caller wait on
  whatever that service does to reach its dependency — for an integration
  talking to hardware over a network, an unbounded wait on something that
  may simply be unplugged. Records its `roots` as the pending boot set so a
  later `run()` cannot disagree about which entries participate.

### Fixed

- `ServiceGraphEntryAdapter` no longer reports a start cancelled by shutdown
  as a fault. Cancellation arriving mid-`start()` means the group is
  draining, not that the service failed; transitioning to `.failed` invites
  a recovery supervisor to build a fresh instance *while the process is
  shutting down*, unsupervised and built to be abandoned. The entry now
  stops — and still gets `shutdown()`, so a half-open connection is closed.

- `ServiceGraphEntryAdapter` now shuts down the generation that is actually
  serving, rather than the one it captured when `start()` ran. `restart(at:)`
  and `recover(at:)` build a new generation and start it inline without an
  adapter, so after any hot restart the entry serves an instance the adapter
  task has never seen. It was closing an already-drained generation while
  the live one kept its connection for the life of the process — and for an
  entry whose `shutdown()` releases shared claims, releasing them out from
  under the generation still using them.

- `restart(at:)` no longer discards a request that arrives while an entry is
  `.starting`. That window is precisely when a restart is most likely to be
  needed: a service that cannot reach its dependency takes a long time to
  start, and "fix the address and restart" is the operator's response to
  exactly that. The request is now applied once the entry is running, and
  dropped only if it settles somewhere a restart cannot act on.

### Documentation

- `run()`'s "mixing the two modes is undefined" note now distinguishes
  pre-booting factories (part of the composed mode) from single-phase
  `boot()` followed by `run()` (genuinely unsupported — `bootEntry` drives
  entries past `.starting`, phase 2 then matches nothing, no adapter is
  built, and **`shutdown()` is consequently never called on any of them**).

## [2.1.0] — 2026-09-19

Back-filled: this release was tagged without a changelog entry.

### Added

- `ConfigStore.keys(withPrefix:)` — lists the keys a store holds, so callers
  that need to know *which* records exist no longer have to maintain a
  second index alongside the records. Both Acumen integrations that did so
  wrote the record's fields first and the index entry last, meaning a throw
  or a crash in between left data on disk that nothing could enumerate.
  Prefixed rather than a bare `keys()`: a store holds an agent's whole
  configuration, not just its records, and enumerating records should not
  sweep up a bridge IP or an app key. Keys come back in the calling store's
  own namespace, so a returned key can be passed straight back to `set` or
  `remove`.

## [2.0.1] — 2026-09-01

### Fixed

- `ApplicationRunner` now registers `SIGTERM`/`SIGINT` as graceful-shutdown
  signals on the outer `ServiceGroup`. Previously no signals were registered
  anywhere, so a Backplane application never drained on `SIGTERM` — container
  platforms would wait out their grace period and `SIGKILL` the process — and
  any service library that installed its own handlers (e.g. an HTTP server's
  `runService()` convenience) captured the signal at the wrong layer, leaving
  the graph running. Signals now drain the graph top-down in dependency order.

- `ServiceGraph.drain` no longer logs "Shutdown timed out" when
  `shutdown()` completed inside its budget. The timeout task slept with
  `try?`, which swallowed its own cancellation, so cancelling it on the
  happy path fell through to cancel an already-finished task and emit the
  warning — on **every** successful drain, immediately under
  `.coldRestart` and about one grace period later under blue-green. The
  warning is the only signal a genuinely leaked generation gives, so
  emitting it on the happy path trained readers to ignore the real one.

## [2.0.0] — 2026-08-05

Environment-model registration. Services describe themselves — a type
conforming to the new `BackplaneService` protocol carries its own
construction, dependencies, subgroup, and replacement strategy, and a
`ServiceKey` whose `Value` conforms needs **no** `services()` entry:
naming the key in a command's `requiredServices` materialises the
entry and its transitive static dependencies. `services()` (now
defaulted to `[]`) becomes the override surface — protocol-key
bindings, third-party closures, test doubles, and per-app overrides,
with explicit descriptors always beating defaults.

The audit behind this release found ~88% of registration factory
closures ignored their context entirely; the closure is now optional
exactly where it was ceremony, and remains the escape hatch where it
carries real work.

### ⚠️ Migration notes

- **Silent config double-scoping trap.** `BackplaneContext.config` is
  now scoped to the entry id. A factory that hand-scoped —
  `requireConfig().scoped(to: "postgres")` on the entry `"postgres"` —
  now reads `postgres.postgres.*` and finds nothing, **without an
  error**. Delete the hand-scoping; for keys outside the entry's scope
  use the new `context.rootConfig`.
- `ServiceContext` → **`BackplaneContext`** (mechanical rename in
  `execute(with:)` and factory signatures). The type was renamed to
  end the collision with `ServiceContextModule.ServiceContext`
  (swift-service-context's tracing-baggage type), which keeps its name.
- `requiredServices` is now `ServiceList` (was
  `[PartialKeyPath<Services>]`). Array-literal bodies are unchanged —
  only the declared type changes.
- `replacementStrategy` moved off the service instance: declare it per
  entry (`EntryDescriptor(…, replacement: …)`) or per type
  (`BackplaneService.replacementStrategy`). Delete the instance
  property from `ManagedService` conformances.
- `HotReloadable.reload()` → `reload(config:)` — the graph passes the
  entry-scoped reader (an empty reader when the graph has no config).
- `postgresEntryDescriptor()` is gone: requiring `\.postgres` is the
  whole registration; override defaults with
  `EntryDescriptor(\.postgres, subgroup: …)`.
- **Postgres TLS config keys moved under `tls.`** and were renamed:
  `postgres.base` → `postgres.tls.mode`, `postgres.minimumTLSVersion`
  → `postgres.tls.minimumVersion`, `postgres.maximumTLSVersion` →
  `postgres.tls.maximumVersion`, `postgres.cipherSuites` →
  `postgres.tls.cipherSuites` (env vars `POSTGRES_TLS_MODE`,
  `POSTGRES_TLS_MINIMUM_VERSION`, …). The old flat keys are silently
  ignored — a deployment that set `POSTGRES_BASE=require` comes up
  with TLS **disabled** until the vars are renamed.

### Added

- **`BackplaneService`** — self-describing service protocol refining
  `ManagedService`: `static make(context:)`,
  `static dependencies: ServiceList`, `static subgroup`,
  `static replacementStrategy`, each with sensible defaults. The same
  type may back multiple keys; each entry reads its own config scope
  (two Postgres keys = two databases, one type).
- **`ServiceGraph.materializedDescriptors(explicit:roots:)`** — the
  materialisation walk: explicit descriptors + defaults for
  conforming keys reachable from `roots` (transitively, through
  explicit entries' keypath-declared dependencies too). Unknown,
  non-conforming keys throw the new
  `ServiceGraphError.unresolvableService(id:valueType:)`.
- **`ServiceList`** — the keypath-list currency for
  `requiredServices`, `BackplaneService.dependencies`, and
  `EntryDescriptor`'s keypath-flavoured `dependencies:`. Array-literal
  (`[\.postgres]`) and variadic (`ServiceList(\.postgres, \.http)`)
  forms; keeps the `PartialKeyPath<Services> & Sendable` composition
  out of every signature.
- **Closure-free `EntryDescriptor` initialisers** for conforming
  `Value` types — `EntryDescriptor(\.database, subgroup: …,
  dependencies: …, replacement: …)`; nil parameters fall back to the
  type's statics (a supplied `dependencies:` replaces, not merges).
- **`BackplaneContext.rootConfig`** — the unscoped reader, for
  cross-cutting keys outside the entry's scope.
- **`ReplacementStrategy.standard`** — the package-wide default
  (`.blueGreen(grace: .seconds(30))`), written once.
- **`.coldRestart` is implemented** (it previously fell back to
  blue-green with a logged notice): the old generation is taken out of
  service and shut down (zero grace, bounded by the graph's
  `shutdownTimeout`) *before* the new instance is built — for
  listeners and other exclusive-resource services that can never
  blue-green (the port is held until the old generation dies).
  `resolve()` returns nil in the intentional gap; `requireService`
  waiters park through it. Failures land `.failed` — nothing is
  serving, so `.degraded`'s contract would be a lie — and
  `recover(at:)` remains the exit.

### Changed

- **`BackplaneContext.config` is scoped to the entry id** (see
  migration notes). Command-level contexts stay root-scoped.
  `BackplanePostgres` reads its connection parameters from the entry
  scope — the stock `\.postgres` key still reads `postgres.*`.
- **Replacement strategy is declarative.** `restart(at:)` reads the
  descriptor's `replacement:` *before* constructing the replacement —
  previously the strategy was read off the new instance after it was
  already built.
- **`HotReloadable.reload(config:)`** — and the non-conforming
  fallback now escalates through the descriptor's declared strategy,
  including `.coldRestart`.
- `BackplanePostgresService` conforms to `BackplaneService`;
  `Services.postgres` is unchanged.
- **Postgres TLS keys nest under `tls.`** (`postgres.tls.mode`,
  `postgres.tls.minimumVersion`, `postgres.tls.maximumVersion`,
  `postgres.tls.cipherSuites`), matching the `pool.*` pattern. `mode`
  replaces the old `base` key — a name that had leaked from
  postgres-nio's internal `TLS.base` property. See migration notes.
- `BackplaneApplication.services()` has a default implementation
  returning `[]`.

### Removed

- `ConfigurationRequirement` and `EntryDescriptor`'s `configuration:`
  parameter — stored since 1.0, never read by any code path.
- `ServiceState.configuring` — never entered by any transition.
- `ReplacementStrategy.hotReload` — redundant: `reload(at:)` has
  always dispatched on `HotReloadable` conformance, not the enum.
- `ManagedService.replacementStrategy` (instance property) — see
  Changed.
- `postgresEntryDescriptor(subgroup:dependencies:)` — superseded by
  default materialisation and the closure-free override form.
- `Services.postgresKey` — deprecated since 1.1.0, removed as
  scheduled.

## [1.3.1] — 2026-07-23

A documentation-only release: no code changes (every source diff is
doc-comment text). Cut so the corrected DocC catalogs — including the
new `BackplaneVault` catalog — ship with the package and publish from
the tag.

### Documentation

- Rewrote the `Backplane` and `BackplanePostgres` DocC catalogs for the
  current API — they still documented the pre-refactor
  `ServiceRegistry` / `ServiceValues` / `ConcreteServiceEntry` model and
  the pre-1.1 `postgresKey` / `postgresServiceEntry()` names.
- Added a DocC catalog for `BackplaneVault`: core model, reading &
  writing (including the 1.3.0 no-lost-keys concurrency guarantee),
  scoping, encryption backends with a KMS sketch, and `FileLock` usage
  for consumer-owned files.
- All six `generate-documentation` targets now build warning-clean;
  fixed broken symbol links in source doc comments across every target.
- Backfilled the missing `1.1.1` entry below; corrected stale examples
  in README and CLAUDE.md; aligned `docs/design/backplane.md` with the
  as-built API and marked the unshipped §7 vault/Backplane integration
  as planned in `docs/design/backplane-vault.md`.

## [1.3.0] — 2026-07-21

A backward-compatible release: `BackplaneVault`'s `ConfigStore` is now
safe for concurrent stores on one file — across processes and within one
process. Fixes a cross-process lost-update bug where a store rewrote the
whole file from its in-memory snapshot, erasing every key another store
wrote after that snapshot was taken.

### Fixed

- **`ConfigStore` lost updates across concurrent stores** — `set`,
  `setSecret`, and `remove(key:)` no longer rewrite the file from the
  store's in-memory snapshot. Each write acquires an advisory
  cross-process file lock, re-reads the file fresh, applies the single
  key change, and writes back atomically — a stale store can no longer
  erase keys written by another process (or by another store instance in
  the same process; actor isolation never covered those) after its
  snapshot was taken. The guarantee is *no lost keys*, per-key
  last-writer-wins — not snapshot isolation; deterministic read
  visibility of external writes still requires `reload()` (a local
  write refreshes opportunistically from the merged result). `reload()`
  runs under the same lock. Atomic temp+rename writes, `0o600`
  permissions, secret detection on load, and dotted-scope write-through
  are all preserved.

### Added

- **`FileLock`** — the advisory cross-process lock primitive behind the
  fix, public for consumers guarding their own whole-document files:
  `flock(2)` on a sidecar `<file>.lock` (never the data file itself —
  atomic replace swaps inodes, which would defeat a lock on the data
  file's descriptor), bounded-wait acquisition with a descriptive
  timeout error, async (`acquire`) and thread-blocking
  (`acquireBlocking`) variants. The sidecar is created `0o600` and
  intentionally never unlinked.
- `ConfigWriter.merge(key:value:filePath:lockTimeout:)` now performs its
  read-merge-write while holding the file's lock. The added
  `lockTimeout` parameter is defaulted, so existing call sites compile
  unchanged.

## [1.2.0] — 2026-07-19

A backward-compatible release: adds the missing exit edge from
`ServiceState.failed`, enabling consumer-side startup-retry supervisors.
Existing code continues to compile unchanged; `restart(at:)`'s contract
is untouched.

### Added

- **`ServiceGraph.recover(at:)`** — re-runs a `.failed` entry's factory and
  `start()` as a fresh generation. `.failed` was previously terminal:
  `restart(at:)` only acts on `.running`/`.degraded`, so an entry whose
  boot-time `start()` threw could never be revived. `recover(at:)` is the
  missing edge: gated on the same subgroup restartability as
  `restart(at:)`, `.failed`-only, with failure paths that land back in
  `.failed` (never `.degraded` — a resolution-ready state always means a
  live serving instance). The swapped-out failed generation is drained
  with zero grace so a `start()` that acquired resources before throwing
  still gets its `shutdown()`. Consumers can now build retry-with-backoff
  supervisors for boot failures entirely on the public API
  (`stateStream(of:)` + `recover(at:)`), as the design note intends.

## [1.1.1] — 2026-07-09

A patch release: fixes `ConfigStore` write-through for dotted scopes.

### Fixed

- **`ConfigStore` write-through for dotted scopes** —
  `ConfigStoreBackend` built in-memory keys inconsistently: the
  file-load path and the scoped reader split the scope on `.` (a scope
  may itself be a dotted identifier, e.g. `"service.database"`), but
  `setValue`, `removeValue`, and `reload`'s clear-removed-keys loop
  kept the scope as a single key component. Any store with a dotted
  scope wrote values at keys the scoped reader could never match — the
  JSON file was always written correctly, so writes were invisible to
  same-process readers until the file was re-read at the next startup.
  All key construction now goes through a single
  `absoluteKey(scope:key:)` helper with the load path's semantics.

### CI

- The release workflow is now idempotent on re-tagged versions —
  re-pushing a tag updates the existing GitHub Release instead of
  failing on the duplicate create.

## [1.1.0] — 2026-06-06

A backward-compatible release: decouples a key's resolved value from the
lifecycle-managed unit, and adds an opt-in declaration macro. Existing
code continues to compile unchanged.

### Added

- **Projection-decoupled keys** — a key's `Value` (what `requireService`
  returns) is now independent of the `ManagedService` the graph
  lifecycles, via a projection captured at registration. Two new
  `EntryDescriptor` initialisers:
  - `passive:` — the factory returns the key's `Value` directly (any
    `Sendable`, including a protocol existential); the graph wraps it in
    a `PassiveService` and unwraps on resolution, so the wrapper no
    longer surfaces and `.inner` is gone at the call site.
  - `factory:as:` — a concrete `ManagedService` is lifecycled while the
    key resolves as a (typically protocol) `Value`; `as:` projects the
    concrete onto the abstraction.
  This lets a `ServiceKey<any Protocol>` be backed by a concrete
  registration — the case type-keyed registries can't express. The
  identity form is unchanged.
- **`#service` macro** (`Macros` trait, off by default) — shorthand for
  declaring a key on `Services`:
  `#service(PostgresClient.self, name: "database")` expands to the
  hand-written computed property. Pulls `swift-syntax` only when the
  trait is enabled; consumers who don't opt in build none of it.
- **`ServiceKey: ExpressibleByStringLiteral`** — a declaration body can
  be just the `id` literal:
  `var database: ServiceKey<PostgresClient> { "database" }`. Equivalent
  to `ServiceKey(id: "database")`; trims the per-key boilerplate without
  a macro or dependency.

### Changed

- Service-key declarations no longer use a `Key` suffix by convention —
  e.g. `Services.postgres` (was `Services.postgresKey`). The suffix
  carried no meaning and read poorly at keypath call sites.

### Deprecated

- **`Services.postgresKey`** — renamed to `Services.postgres`. The old
  name remains as a deprecated alias resolving the same entry, and is
  scheduled for removal in 2.0.0.

## [1.0.0] — 2026-05-31

The first stable release. From this point on, public-API changes
follow strict SemVer.

### Added

#### Core service-management substrate

- **`ServiceGraph`** — actor managing the live set of entries.
  Coordinates boot (factory + start), blue-green replacement
  (`restart(at:)`), hot reload (`reload(at:)`), and shutdown. Boots
  pruned to the transitive closure of the boot roots; failure
  policies partition per-subgroup.
- **`EntryDescriptor`** — value-type declaration of one service
  entry. Carries the `id`, factory closure, `ConfigurationRequirement`,
  `SubgroupTag`, and dependency list. Factory receives a
  `ServiceContext`.
- **`ServiceContext`** — per-entry context object passed into
  factories. Exposes the entry's logger, the application
  `ConfigReader` (factories scope it by hand; automatic entry-scoping
  arrived in 2.0.0), environment, and `requireService(_:timeout:)` /
  `service(_:)` for cross-entry resolution.
- **`ServiceKey<Value>`** — typed key value identifying an entry.
  `AnyServiceKey` is the type-erased form used in dependency lists.
  Keys are exposed as computed properties on the ``Services``
  namespace and referenced via keypath (`\.databaseKey`) at every
  consumer call site — `requireService`, dependency lists on
  `EntryDescriptor`, `requiredServices` on a command. The keypath
  carries the typed `Value`, so `requireService(\.databaseKey)`
  infers the returned type without a call-site cast.
- **`ManagedService`** — the protocol entries implement.
  `start()` / `shutdown()` plus a `replacementStrategy` that
  controls blue-green grace timing.
- **`HotReloadable`** — opt-in protocol for services that can
  apply a new `ConfigReader` in-place without restart.
- **`ServiceHealthReporter`** — entries can self-report
  degradation (`.running → .degraded`) without leaving the
  resolution-ready set.
- **`LifecycleAdapter<S: Service>`** — wraps a
  `ServiceLifecycle.Service`-conforming inner type as a
  `ManagedService`. `start()` spawns a detached task running
  `inner.run()`; `shutdown()` cancels and awaits it.
- **`PassiveService<T>`** — `ManagedService` wrapper for a
  passive value (an actor or value with no run loop). `start()` and
  `shutdown()` are no-ops; the graph holds the wrapper for the
  surrounding `ServiceGroup`'s lifetime.
- **Subgroups** — `SubgroupTag` partitions entries; per-subgroup
  `SubgroupPolicy` carries failure mode (`.failFast` / `.degraded`)
  and restartability. Stock policies for `.core` and `.integrations`.
- **`ServiceContext.requireConfig()`** — returns the entry's
  `ConfigReader` or throws `ServiceGraphError.missingConfigReader`.
- **Blue-green replacement** — `ServiceGraph.restart(at:)` starts a
  new generation alongside the old one; the active-pointer swap is
  atomic; `resolve(_:)` never returns nil during a restart.

#### Application & command harness

- **`BackplaneApplication`** — marks the `@main` entry point.
  `services()` returns `[EntryDescriptor]` declaratively; the
  framework wires `RootCommand` (an `AsyncParsableCommand`) and
  drives the `ServiceGroup`.
- **`BackplaneCommand`** — protocol over `AsyncParsableCommand`
  carrying `requiredServices: [PartialKeyPath<Services>]` and
  `bootstrap(config:environment:)` returning a `BootstrapPlan`.
  `PersistentCommand` and `TaskCommand` capture the two common
  shapes (services run until signal vs. services run alongside a
  one-shot `execute(with:)`).
- **`ApplicationRunner`** — drives boot, runs the graph inside a
  `ServiceGroup`, executes the command's `execute(with:)` (if any),
  and handles graceful shutdown.
- **`AnchorService`** — bootstrap-only lifecycle service that
  starts and runs until cancellation; used to anchor a `ServiceGroup`
  with no other services.

#### Bootstrap pipeline

- **`BootstrapPlan`** — value-type description of what the global
  logging/metrics/tracing systems should install.
- **`BootstrapCoordinator`** — applies plans per-subsystem-idempotently,
  in tracing → metrics → logging order, after CLI parsing and
  before any `Logger` is built.
- **Static escape hatches**
  (`BackplaneApplication.bootstrapLogging`, `bootstrapTracing`,
  `bootstrapMetrics`) route through the same coordinator.
- **`LifecycleService`** — bootstrap-related services (e.g. an
  OTel exporter) start alongside user services without being keyed
  in the registry.

#### Observability

- **`StructuredLogHandler`** — vendor-neutral structured logging
  emitting JSON-per-line, shaped by an extensible
  `StructuredLogProfile`. The `.plain` profile is the vendor-neutral
  default; vendor dialects extend the profile via `static let`
  factories.
- **CLI option groups** — `LoggingOptions`, `TracingOptions`,
  `MetricsOptions` are reusable `ParsableArguments` types that
  compose via `@OptionGroup`. Each carries a
  `merging(from: ConfigReader)` method. Precedence is
  CLI > config > built-in default.

#### Trait-gated satellite libraries

- **`BackplanePostgres`** (`Postgres` trait) — `postgresKey:
  ServiceKey<BackplanePostgresService>` and the helper
  `postgresEntryDescriptor()` returning an `EntryDescriptor`.
  Configuration builder mapping a `ConfigReader` scope onto
  pool/timeout/TLS knobs. `PostgresMigrator` for transactional,
  idempotent migrations. Optional-binding helpers and a
  multi-row INSERT helper. DEBUG-only `PGReflectableError`
  reflection.
- **`BackplaneOTel`** (`OTel` trait) —
  `BackplaneOTel.makeBootstrap(...)` wraps swift-otel's
  `OTel.bootstrap(...)` and returns a `BootstrapPlan`. Opinionated
  `OTelTracingOptions` and `OTelMetricsOptions` carry the most-used
  OTel knobs as CLI flags + ConfigReader merging.
- **`BackplaneGCP`** (`GCP` trait) — `GCPLogHandler` (Cloud
  Logging-shaped JSON, a thin wrapper over `StructuredLogHandler`
  with the `.gcp(projectID:)` profile). `GCPTracer` / `GCPSpan` /
  `CloudTraceExporter` for Cloud Trace export with W3C Trace
  Context propagation.
  `BackplaneApplication.bootstrapGCPTracing(projectID:)` static
  helper. `BackplaneGCP.cloudRunOrStream` selector.
- **`BackplaneVault`** (`KeyfileEncryption` trait) — augments
  swift-configuration's read-only `ConfigReader` with a write path,
  secret-aware fields, and persistence. The `ConfigEncryption`
  protocol and `PassthroughEncryption` no-op are always available;
  the `KeyfileEncryption` trait additionally enables
  `LocalKeyfileEncryption` (AES-256-GCM, machine-local keyfile
  reference implementation), pulling `swift-crypto` only when
  enabled.
  Declare a key in one line:

  ```swift
  extension Services {
      public var databaseKey: ServiceKey<PostgresClient> {
          ServiceKey(id: "database")
      }
  }
  ```

#### Documentation

- **DocC catalogs** — one per library product (Backplane,
  BackplaneGCP, BackplaneOTel, BackplanePostgres). The `Backplane`
  catalog contains *Getting Started*, *Key Concepts*,
  *Local Deployment*, and *Cloud Deployment* articles. Each
  satellite ships a walkthrough article. `swift-docc-plugin` is
  added so consumers can build docs locally with
  `swift package generate-documentation`.

### Requirements

- Swift 6.2+
- macOS 15+

[Unreleased]: https://github.com/monagle-au/swift-backplane/compare/v2.6.1...HEAD
[2.6.1]: https://github.com/monagle-au/swift-backplane/compare/v2.6.0...v2.6.1
[2.6.0]: https://github.com/monagle-au/swift-backplane/compare/v2.5.0...v2.6.0
[2.5.0]: https://github.com/monagle-au/swift-backplane/compare/v2.4.0...v2.5.0
[2.4.0]: https://github.com/monagle-au/swift-backplane/compare/v2.3.0...v2.4.0
[2.3.0]: https://github.com/monagle-au/swift-backplane/compare/v2.2.1...v2.3.0
[2.2.1]: https://github.com/monagle-au/swift-backplane/compare/v2.2.0...v2.2.1
[2.2.0]: https://github.com/monagle-au/swift-backplane/compare/v2.1.0...v2.2.0
[2.1.0]: https://github.com/monagle-au/swift-backplane/compare/v2.0.1...v2.1.0
[2.0.1]: https://github.com/monagle-au/swift-backplane/compare/v2.0.0...v2.0.1
[2.0.0]: https://github.com/monagle-au/swift-backplane/compare/v1.3.1...v2.0.0
[1.3.1]: https://github.com/monagle-au/swift-backplane/compare/v1.3.0...v1.3.1
[1.3.0]: https://github.com/monagle-au/swift-backplane/compare/v1.2.0...v1.3.0
[1.2.0]: https://github.com/monagle-au/swift-backplane/compare/v1.1.1...v1.2.0
[1.1.1]: https://github.com/monagle-au/swift-backplane/compare/v1.1.0...v1.1.1
[1.1.0]: https://github.com/monagle-au/swift-backplane/compare/v1.0.0...v1.1.0
[1.0.0]: https://github.com/monagle-au/swift-backplane/releases/tag/v1.0.0
