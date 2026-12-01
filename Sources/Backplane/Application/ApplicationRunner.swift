//
//  ApplicationRunner.swift
//  swift-backplane
//

import Configuration
import Logging
import ServiceLifecycle
import UnixSignals

/// Internal orchestrator that boots a ``ServiceGraph`` and drives the
/// outer `ServiceGroup`.
///
/// You do not normally interact with `ApplicationRunner` directly. It is
/// created and used by the default ``BackplaneCommand/run()``
/// implementation.
struct ApplicationRunner: Sendable {
    /// The application identifier (used in logging and tracing).
    let identifier: String

    /// The pre-constructed service graph.
    let graph: ServiceGraph

    /// Application configuration reader.
    let config: ConfigReader

    /// The active deployment environment.
    let environment: Environment

    /// Root logger for the application.
    let logger: Logger

    /// Boot the required subset of the graph and run the outer
    /// `ServiceGroup` containing the graph plus any bootstrap lifecycle
    /// services.
    ///
    /// - Parameters:
    ///   - requiredServices: The keys whose transitive dependencies
    ///     should be booted. Pass the keys declared by the active
    ///     command. An empty array boots every registered entry.
    ///   - mode: Whether the invocation is a persistent or task run.
    ///   - lifecycleServices: Pre-built services from the active
    ///     ``BootstrapPlan`` (e.g. an OTel exporter). They start
    ///     alongside the graph so telemetry is flowing as entries come
    ///     up.
    ///   - execute: An optional async closure to wrap in a
    ///     ``CommandExecutionService`` (task mode only). Pass `nil` for
    ///     persistent commands.
    func run(
        requiredServices: [AnyServiceKey],
        mode: ServiceLifecycleMode = .persistent,
        lifecycleServices: [LifecycleService] = [],
        execute: (@Sendable (BackplaneContext) async throws -> Void)? = nil
    ) async throws {
        // Configure the graph's boot roots so its `run()` boots only
        // the transitive closure of `requiredServices`. Don't drive
        // `graph.boot(roots:)` explicitly here — graph.run() (invoked
        // as a member of the outer ServiceGroup below) does the boot,
        // and double-booting is undefined.
        let roots: [AnyServiceKey]? = requiredServices.isEmpty ? nil : requiredServices
        await graph.setBootRoots(roots)

        var serviceConfigs: [ServiceGroupConfiguration.ServiceConfiguration] = []

        // Bootstrap lifecycle services first so exporters/shippers are
        // active before the graph's entries come up under the inner group.
        for ls in lifecycleServices {
            var cfg = ServiceGroupConfiguration.ServiceConfiguration(service: ls.service)
            if ls.mode == .task {
                cfg.successTerminationBehavior = .gracefullyShutdownGroup
            }
            serviceConfigs.append(cfg)
        }

        // The graph itself is a `ServiceLifecycle.Service`. Its `run()`
        // supervises the per-entry adapters inside an inner group.
        serviceConfigs.append(
            ServiceGroupConfiguration.ServiceConfiguration(service: graph)
        )

        // If a task execute closure was provided, wrap it in a
        // `CommandExecutionService` and append. Its success termination
        // gracefully shuts the outer group down. The gate records the
        // moment the command's work is over — returned or thrown — which
        // is when the shutdown clock starts.
        let phase = OneShotGate<ShutdownPhase>()
        if let execute {
            let context = makeCommandContext()
            let executionService = CommandExecutionService {
                defer { phase.resume(.executeFinished) }
                try await execute(context)
            }
            var cfg = ServiceGroupConfiguration.ServiceConfiguration(service: executionService)
            cfg.successTerminationBehavior = .gracefullyShutdownGroup
            // A thrown error — a failed `execute`, or the `CommandInterruptedError`
            // an interrupted one raises — must drain the graph and bootstrap
            // services *gracefully* (patiently, bounded by the cap), the same
            // clean teardown a successful command gets, so exporters flush and
            // entries stop in order. The library default (`.cancelGroup`) would
            // instead cancel the whole group, starting every `shutdown()`
            // already-cancelled; the error is still recorded and rethrown, so
            // the process still exits non-zero.
            cfg.failureTerminationBehavior = .gracefullyShutdownGroup
            serviceConfigs.append(cfg)
        }

        let groupConfig = ServiceGroupConfiguration(
            services: serviceConfigs,
            gracefulShutdownSignals: Self.gracefulShutdownSignals,
            logger: logger
        )
        let group = ServiceGroup(configuration: groupConfig)

        guard execute != nil, let gracefulShutdownTimeout = graph.gracefulShutdownTimeout else {
            // Persistent commands, and task commands that opted out of a
            // bound, run the group structurally: it lives exactly as long
            // as this call.
            try await group.run()
            return
        }
        // The graph bounds its own shutdown at `gracefulShutdownTimeout`
        // (cap) plus `shutdownTimeout` (the grace an adapter gives a
        // cancelled shutdown before abandoning it), then throws naming the
        // stuck entries. The runner's deadline sits a further
        // `shutdownTimeout` past that, so the graph's precise, entry-naming
        // error wins; the runner's own, coarser deadline is the backstop for
        // a hang *outside* the graph (a bootstrap lifecycle service that
        // ignores cancellation), which the graph cannot see.
        try await runBounded(
            group,
            phase: phase,
            deadline: gracefulShutdownTimeout + graph.shutdownTimeout + graph.shutdownTimeout
        )
    }

    /// Run the outer group in task mode with a hard deadline on its
    /// shutdown.
    ///
    /// The graph's own cap (``ServiceGraph/gracefulShutdownTimeout``) is
    /// the first, cooperative stage: it cancels the inner group's
    /// adapters, which abandon a `shutdown()` that has not returned and
    /// let the rest stop in order, and the graph then throws
    /// ``ShutdownTimedOutError`` naming them. This is the backstop behind
    /// it. The group runs in its own task, and once `execute` has finished
    /// the runner waits for the group only until `deadline` — the graph's
    /// cap plus its per-call `shutdownTimeout`, which is how long a
    /// straggler cancelled by the cap may still take. A group that has not
    /// finished by then is left to itself (the process is about to exit),
    /// the entries still not stopped are logged at `.error`, and
    /// ``ShutdownTimedOutError`` is thrown so the exit status is non-zero.
    /// The deadline is set a `shutdownTimeout` past the graph's own bound,
    /// so for a hang *inside* the graph the graph's entry-naming throw wins
    /// this race; this deadline is the backstop for a hang the graph cannot
    /// see, a bootstrap lifecycle service that ignores cancellation being
    /// the usual one.
    ///
    /// Until `execute` finishes there is no bound: a boot that never
    /// completes is the command's problem to notice, and a group that ends
    /// early — a boot failure, a signal — just returns its result.
    private func runBounded(
        _ group: ServiceGroup,
        phase: OneShotGate<ShutdownPhase>,
        deadline: Duration
    ) async throws {
        let groupTask = Task<Result<Void, any Error>, Never> {
            let result: Result<Void, any Error>
            do {
                try await group.run()
                result = .success(())
            } catch {
                result = .failure(error)
            }
            phase.resume(.groupFinished)
            return result
        }

        // Cancelling the runner (a parent task may; tests do) must still
        // reach the group, which is no longer a structured child.
        let first = await withTaskCancellationHandler {
            await phase.wait()
        } onCancel: {
            groupTask.cancel()
        }

        switch first {
        case .groupFinished:
            try await groupTask.value.get()

        case .executeFinished:
            let outcome = await withTaskCancellationHandler {
                await BoundedWait.run(timeout: deadline, abandonOnCancellation: false) {
                    _ = await groupTask.value
                }
            } onCancel: {
                groupTask.cancel()
            }
            switch outcome {
            case .completed:
                try await groupTask.value.get()
            case .timedOut, .cancelled:
                let unstopped = graph.unstoppedEntryIDs()
                logger.error(
                    "Graceful shutdown did not finish within \(deadline) of the command completing; exiting without it",
                    metadata: ["unstoppedServices": "\(unstopped)"]
                )
                throw ShutdownTimedOutError(entryIDs: unstopped, timeout: deadline)
            }
        }
    }

    /// Signals that gracefully drain the outer group — and with it the
    /// graph's entries, in dependency order. Registered here, on the
    /// top-level group, because signal handling belongs to the process
    /// owner: a service library that installs its own handlers (e.g. an
    /// HTTP server's `runService()` convenience) captures the signal at
    /// the wrong layer and the rest of the graph never drains.
    static let gracefulShutdownSignals: [UnixSignal] = [.sigterm, .sigint]

    /// Construct a command-scoped ``BackplaneContext`` for passing to a
    /// task command's `execute(with:)`. The lifecycle/health surfaces
    /// are no-ops — a command is not an entry in the graph; the only
    /// meaningful operations are `service(_:)` / `requireService(_:)`
    /// forwarded to the graph.
    private func makeCommandContext() -> BackplaneContext {
        BackplaneContext(
            entryID: "command:\(identifier)",
            logger: logger,
            lifecycle: CommandLifecycleHandle(),
            health: CommandHealthReporter(),
            config: config,
            graph: graph
        )
    }
}

// MARK: - Shutdown phase

/// What ``ApplicationRunner`` is waiting on in task mode: the command's
/// `execute` finishing starts the shutdown clock; the group finishing ends
/// the run.
private enum ShutdownPhase: Sendable {
    case executeFinished
    case groupFinished
}

// MARK: - Command-scoped no-op handles

/// Lifecycle handle used for the command-scoped ``BackplaneContext``. The
/// command isn't an entry in the graph; this handle reports `.running`
/// and ignores restart requests.
private struct CommandLifecycleHandle: ServiceLifecycleHandle {
    var state: ServiceState { .running }

    func stateStream() -> AsyncStream<ServiceState> {
        AsyncStream { continuation in
            continuation.yield(.running)
            continuation.finish()
        }
    }

    func requestRestart() async {
        // No-op: commands have no replacement strategy.
    }
}

/// Health reporter used for the command-scoped ``BackplaneContext``. The
/// command isn't an entry in the graph; nothing observes its health.
private struct CommandHealthReporter: ServiceHealthReporter {
    nonisolated func markDegraded(fault: ServiceFault) {
        // No-op: nothing observes command-scoped degradation.
    }

    nonisolated func markHealthy() {
        // No-op.
    }
}
