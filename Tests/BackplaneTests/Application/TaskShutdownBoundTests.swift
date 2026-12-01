//
//  TaskShutdownBoundTests.swift
//  swift-backplane
//
//  A task command must not be able to hang at exit. When execute(with:)
//  has finished and a service's shutdown() never returns, the graph's
//  graceful-shutdown cap cancels the adapter, the adapter abandons the
//  call and names the service at .error, and run() throws so the process
//  exits non-zero — all within the bound. The stuck service here ignores
//  cancellation on purpose: it suspends on a continuation that is never
//  resumed, the shape of a wrapper that cancels its run task and then
//  awaits `task.value`.
//

import Configuration
import Foundation
import Logging
import ServiceLifecycle
import Synchronization
import Testing
@testable import Backplane

// MARK: - Services

/// `shutdown()` never returns and cannot be cancelled.
final class NeverReturningShutdownService: ManagedService, @unchecked Sendable {
    let shutdownCalled = Mutex(false)

    func start() async throws {}

    func shutdown() async {
        shutdownCalled.withLock { $0 = true }
        await withCheckedContinuation { (_: CheckedContinuation<Void, Never>) in }
    }
}

/// `shutdown()` takes a while but does finish.
final class SlowShutdownService: ManagedService, @unchecked Sendable {
    let duration: Duration
    let finished = Mutex(false)

    init(duration: Duration) { self.duration = duration }

    func start() async throws {}

    func shutdown() async {
        try? await Task.sleep(for: duration, clock: .continuous)
        finished.withLock { $0 = true }
    }
}

/// `shutdown()` would take a long time, but returns promptly when its task
/// is cancelled — the cooperative shape (`Task.sleep` /
/// `cancelOnGracefulShutdown`). It must wind down cleanly when the cap
/// cancels it, not be abandoned.
final class CooperativeShutdownService: ManagedService, @unchecked Sendable {
    let returnedAfterCancel = Mutex(false)

    func start() async throws {}

    func shutdown() async {
        do {
            try await Task.sleep(for: .seconds(60), clock: .continuous)
        } catch {
            // Cancelled: unwind and return, as a well-behaved teardown does.
            returnedAfterCancel.withLock { $0 = true }
        }
    }
}

/// A bootstrap lifecycle service that honours graceful shutdown, then
/// ignores cancellation forever.
struct NeverFinishingLifecycleService: Service, Sendable {
    func run() async throws {
        try? await gracefulShutdown()
        await withCheckedContinuation { (_: CheckedContinuation<Void, Never>) in }
    }
}

struct ExecuteFailed: Error {}

/// Shared flags for the interrupt tests: whether `execute(with:)` has
/// started, and whether it observed cancellation.
private final class InterruptProbe: Sendable {
    let started = Mutex(false)
    let interrupted = Mutex(false)
}

/// A `.task` lifecycle service that returns as soon as `execute(with:)`
/// has started. Its return makes the group gracefully shut the
/// still-running command down — the same path a SIGINT/SIGTERM takes
/// through the group, without needing to deliver a real signal to the
/// test process.
private struct StartThenFinishService: Service, Sendable {
    let probe: InterruptProbe
    func run() async throws {
        while !(probe.started.withLock { $0 }) {
            try await Task.sleep(for: .milliseconds(5), clock: .continuous)
        }
    }
}

/// Records whether its task was already cancelled when `shutdown()` began —
/// so a test can tell a patient graceful drain (not cancelled) from an
/// abrupt cancel-drain (cancelled on entry).
private final class CancellationObservingShutdownService: ManagedService, @unchecked Sendable {
    let cancelledAtShutdown = Mutex<Bool?>(nil)
    func start() async throws {}
    func shutdown() async {
        cancelledAtShutdown.withLock { $0 = Task.isCancelled }
    }
}

// MARK: - Capturing logger

private final class ErrorLog: Sendable {
    private let storage = Mutex<[String]>([])
    func append(_ message: String) { storage.withLock { $0.append(message) } }
    var all: [String] { storage.withLock { $0 } }
}

private struct ErrorCapturingLogHandler: LogHandler {
    let captured: ErrorLog
    var logLevel: Logger.Level = .trace
    var metadata: Logger.Metadata = [:]

    subscript(metadataKey key: String) -> Logger.Metadata.Value? {
        get { metadata[key] }
        set { metadata[key] = newValue }
    }

    func log(
        level: Logger.Level, message: Logger.Message, metadata: Logger.Metadata?,
        source: String, file: String, function: String, line: UInt
    ) {
        guard level >= .error else { return }
        captured.append("\(message) \(metadata ?? [:])")
    }
}

private func errorCapturingLogger() -> (logger: Logger, errors: ErrorLog) {
    let errors = ErrorLog()
    let logger = Logger(label: "task-shutdown-bound") { _ in ErrorCapturingLogHandler(captured: errors) }
    return (logger, errors)
}

// MARK: - Helpers

private func makeRunner(
    descriptors: [EntryDescriptor],
    gracefulShutdownTimeout: Duration?,
    shutdownTimeout: Duration = .seconds(30),
    logger: Logger
) throws -> (ApplicationRunner, ServiceGraph) {
    let graph = try ServiceGraph(
        descriptors: descriptors,
        logger: logger,
        config: nil,
        shutdownTimeout: shutdownTimeout,
        gracefulShutdownTimeout: gracefulShutdownTimeout
    )
    let runner = ApplicationRunner(
        identifier: "bound-test",
        graph: graph,
        config: ConfigReader(provider: InMemoryProvider(values: [:])),
        environment: .development,
        logger: logger
    )
    return (runner, graph)
}

/// Runs `body` and gives up after `limit`. A hung run() must fail one test,
/// not wedge the suite, so the wait goes through the same abandonable
/// primitive the runner uses.
private func finishesWithin(
    _ limit: Duration = .seconds(10),
    _ body: @escaping @Sendable () async -> Void
) async -> (finished: Bool, elapsed: Duration) {
    let start = ContinuousClock.now
    let outcome = await BoundedWait.run(timeout: limit, abandonOnCancellation: false, body)
    return (outcome == .completed, ContinuousClock.now - start)
}

// MARK: - Suite

@Suite("Task commands cannot hang at exit", .timeLimit(.minutes(1)))
struct TaskShutdownBoundTests {

    @Test("A shutdown() that never returns is abandoned at the graceful-shutdown cap; run() throws naming it")
    func stuckShutdownIsAbandonedWithinTheBound() async throws {
        let key = ServiceKey<NeverReturningShutdownService>(id: "stuck")
        let service = NeverReturningShutdownService()
        let (logger, errors) = errorCapturingLogger()
        let (runner, graph) = try makeRunner(
            descriptors: [EntryDescriptor(key) { _ in service }],
            gracefulShutdownTimeout: .milliseconds(300),
            shutdownTimeout: .milliseconds(300),
            logger: logger
        )

        let thrown = Mutex<(any Error)?>(nil)
        let (finished, elapsed) = await finishesWithin {
            do {
                try await runner.run(requiredServices: [], mode: .task, execute: { _ in })
            } catch {
                thrown.withLock { $0 = error }
            }
        }

        #expect(finished, "run() must return once the cap elapses")
        guard finished else { return }
        #expect(elapsed < .seconds(5), "exit should land near the 300 ms cap; took \(elapsed)")
        #expect(service.shutdownCalled.withLock { $0 }, "shutdown() must still have been called")

        let error = thrown.withLock { $0 }
        let timedOut = error as? ShutdownTimedOutError
        #expect(timedOut != nil, "expected ShutdownTimedOutError, got \(String(describing: error))")
        #expect(timedOut?.entryIDs == ["stuck"])
        #expect(timedOut?.timeout == .milliseconds(300))
        #expect(graph.state(of: "stuck") == .stopped,
                "abandoned entry is .stopped, not .failed — a .failed entry invites recovery mid-exit")
        #expect(errors.all.contains { $0.contains("stuck") },
                "an error log must name the service; got \(errors.all)")
    }

    @Test("A cooperative shutdown() cancelled by the cap winds down cleanly — not abandoned, no error, no throw")
    func cooperativeShutdownCancelledByCapStopsCleanly() async throws {
        let key = ServiceKey<CooperativeShutdownService>(id: "coop")
        let service = CooperativeShutdownService()
        let (logger, errors) = errorCapturingLogger()
        let (runner, graph) = try makeRunner(
            descriptors: [EntryDescriptor(key) { _ in service }],
            // Cap shorter than the service's 60 s sleep, so the cap cancels it.
            gracefulShutdownTimeout: .milliseconds(200),
            shutdownTimeout: .seconds(5),
            logger: logger
        )

        let thrown = Mutex<(any Error)?>(nil)
        let (finished, elapsed) = await finishesWithin {
            do {
                try await runner.run(requiredServices: [], mode: .task, execute: { _ in })
            } catch {
                thrown.withLock { $0 = error }
            }
        }

        #expect(finished)
        guard finished else { return }
        #expect(elapsed < .seconds(3), "cooperative teardown returns right after the cap cancels it; took \(elapsed)")
        #expect(service.returnedAfterCancel.withLock { $0 }, "shutdown() should have unwound on cancellation")
        #expect(graph.state(of: "coop") == .stopped)
        #expect(thrown.withLock { $0 } == nil, "a clean cooperative stop must not throw; got \(String(describing: thrown.withLock { $0 }))")
        #expect(errors.all.isEmpty, "a cooperative stop is not an abandonment; got \(errors.all)")
    }

    @Test("execute(with:) throwing still bounds a stuck shutdown and keeps the original error")
    func executeThrowingIsStillBounded() async throws {
        let key = ServiceKey<NeverReturningShutdownService>(id: "stuck")
        let (logger, errors) = errorCapturingLogger()
        let (runner, graph) = try makeRunner(
            descriptors: [EntryDescriptor(key) { _ in NeverReturningShutdownService() }],
            gracefulShutdownTimeout: .milliseconds(300),
            shutdownTimeout: .milliseconds(300),
            logger: logger
        )

        let thrown = Mutex<(any Error)?>(nil)
        let (finished, elapsed) = await finishesWithin {
            do {
                try await runner.run(requiredServices: [], mode: .task, execute: { _ in throw ExecuteFailed() })
            } catch {
                thrown.withLock { $0 = error }
            }
        }

        #expect(finished, "run() must return after a failed execute even with a stuck service")
        guard finished else { return }
        #expect(elapsed < .seconds(5), "took \(elapsed)")
        #expect(thrown.withLock { $0 } is ExecuteFailed,
                "the command's own error must win; got \(String(describing: thrown.withLock { $0 }))")
        #expect(graph.state(of: "stuck") == .stopped)
        #expect(errors.all.contains { $0.contains("stuck") }, "got \(errors.all)")
    }

    @Test("A shutdown() that completes inside the cap is neither abandoned nor logged")
    func cleanShutdownIsSilent() async throws {
        let key = ServiceKey<SlowShutdownService>(id: "slow")
        let service = SlowShutdownService(duration: .milliseconds(100))
        let (logger, errors) = errorCapturingLogger()
        let (runner, graph) = try makeRunner(
            descriptors: [EntryDescriptor(key) { _ in service }],
            gracefulShutdownTimeout: .seconds(5),
            logger: logger
        )

        try await runner.run(requiredServices: [], mode: .task, execute: { _ in })

        #expect(service.finished.withLock { $0 })
        #expect(graph.state(of: "slow") == .stopped)
        #expect(errors.all.isEmpty, "nothing to report; got \(errors.all)")
    }

    @Test("Hard deadline: a lifecycle service that ignores cancellation cannot hold the process either")
    func lifecycleServiceHangIsBoundedByTheRunner() async throws {
        let key = ServiceKey<SlowShutdownService>(id: "fine")
        let (logger, errors) = errorCapturingLogger()
        let (runner, _) = try makeRunner(
            descriptors: [EntryDescriptor(key) { _ in SlowShutdownService(duration: .zero) }],
            gracefulShutdownTimeout: .milliseconds(200),
            shutdownTimeout: .milliseconds(200),
            logger: logger
        )
        let hung = LifecycleService(label: "hung", mode: .persistent, service: NeverFinishingLifecycleService())

        let thrown = Mutex<(any Error)?>(nil)
        let (finished, elapsed) = await finishesWithin {
            do {
                try await runner.run(requiredServices: [], mode: .task, lifecycleServices: [hung], execute: { _ in })
            } catch {
                thrown.withLock { $0 = error }
            }
        }

        #expect(finished, "the runner's deadline must fire when the group never finishes")
        guard finished else { return }
        #expect(elapsed < .seconds(5), "took \(elapsed)")
        let timedOut = thrown.withLock { $0 } as? ShutdownTimedOutError
        #expect(timedOut != nil)
        #expect(timedOut?.entryIDs == [], "the graph's entries all stopped; the hang was outside it")
        #expect(timedOut?.timeout == .milliseconds(600), "deadline is cap + 2*shutdownTimeout")
        #expect(errors.all.contains { $0.contains("did not finish") }, "got \(errors.all)")
    }

    @Test("Persistent mode without a cap: a cancelled group still waits for a finite shutdown()")
    func cancelledPersistentRunWaitsForFiniteShutdown() async throws {
        let key = ServiceKey<SlowShutdownService>(id: "slow")
        let service = SlowShutdownService(duration: .milliseconds(300))
        let (logger, errors) = errorCapturingLogger()
        let (runner, graph) = try makeRunner(
            descriptors: [EntryDescriptor(key) { _ in service }],
            gracefulShutdownTimeout: nil,
            logger: logger
        )

        let runTask = Task { try? await runner.run(requiredServices: [], mode: .persistent) }
        let deadline = ContinuousClock.now + .seconds(2)
        while graph.state(of: "slow") != .running {
            if ContinuousClock.now > deadline { Issue.record("slow did not start"); runTask.cancel(); return }
            try await Task.sleep(for: .milliseconds(10))
        }
        runTask.cancel()
        await runTask.value

        #expect(service.finished.withLock { $0 }, "a 300 ms shutdown is well inside the 30 s cancelled budget")
        #expect(graph.state(of: "slow") == .stopped)
        #expect(errors.all.isEmpty, "got \(errors.all)")
    }

    @Test("Persistent mode: a cancelled group with a stuck shutdown() returns after shutdownTimeout instead of hanging")
    func cancelledPersistentRunAbandonsStuckShutdown() async throws {
        let key = ServiceKey<NeverReturningShutdownService>(id: "stuck")
        let (logger, errors) = errorCapturingLogger()
        let (runner, graph) = try makeRunner(
            descriptors: [EntryDescriptor(key) { _ in NeverReturningShutdownService() }],
            gracefulShutdownTimeout: nil,
            shutdownTimeout: .milliseconds(300),
            logger: logger
        )

        let runTask = Task { try? await runner.run(requiredServices: [], mode: .persistent) }
        let startDeadline = ContinuousClock.now + .seconds(2)
        while graph.state(of: "stuck") != .running {
            if ContinuousClock.now > startDeadline { Issue.record("stuck did not start"); runTask.cancel(); return }
            try await Task.sleep(for: .milliseconds(10))
        }

        let start = ContinuousClock.now
        runTask.cancel()
        let (finished, _) = await finishesWithin { await runTask.value }
        #expect(finished, "a cancelled persistent run must not hang on a stuck shutdown()")
        guard finished else { return }
        #expect(ContinuousClock.now - start < .seconds(5))
        #expect(graph.state(of: "stuck") == .stopped)
        #expect(errors.all.contains { $0.contains("stuck") }, "got \(errors.all)")
    }
}

// MARK: - Command-level defaults and end-to-end

extension Services {
    fileprivate var boundTestStuck: ServiceKey<NeverReturningShutdownService> { "bound-test-stuck" }
}

struct BoundTestApp: BackplaneApplication {
    typealias RootCommand = BoundTestStuckTask
    static let identifier = "bound-test-app"

    static func configReader(for environment: Environment) async throws -> ConfigReader {
        ConfigReader(provider: InMemoryProvider(values: [:]))
    }

    static func services() -> [EntryDescriptor] {
        [EntryDescriptor(Services().boundTestStuck) { _ in NeverReturningShutdownService() }]
    }
}

/// A real TaskCommand whose only service never finishes shutting down,
/// with the budget shortened for the test.
struct BoundTestStuckTask: TaskCommand {
    typealias App = BoundTestApp
    var requiredServices: ServiceList { [\.boundTestStuck] }
    var gracefulShutdownTimeout: Duration? { .milliseconds(300) }
    func execute(with context: BackplaneContext) async throws {}
}

struct BoundTestDefaultTask: TaskCommand {
    typealias App = BoundTestApp
    var requiredServices: ServiceList { [] }
    func execute(with context: BackplaneContext) async throws {}
}

struct BoundTestPersistent: PersistentCommand {
    typealias App = BoundTestApp
    var requiredServices: ServiceList { [] }
}

@Suite("BackplaneCommand graceful-shutdown budget", .timeLimit(.minutes(1)))
struct CommandShutdownBudgetTests {

    @Test("Task commands default to a 30 s budget; persistent commands to none")
    func defaults() {
        #expect(BoundTestDefaultTask().gracefulShutdownTimeout == .seconds(30))
        #expect(BoundTestPersistent().gracefulShutdownTimeout == nil)
    }

    @Test("End to end: a TaskCommand with a stuck service exits within its budget, throwing")
    func taskCommandRunThrowsWithinBudget() async {
        let thrown = Mutex<(any Error)?>(nil)
        let (finished, elapsed) = await finishesWithin {
            do {
                try await BoundTestStuckTask().run()
            } catch {
                thrown.withLock { $0 = error }
            }
        }

        #expect(finished, "BackplaneCommand.run() must return")
        guard finished else { return }
        #expect(elapsed < .seconds(5), "took \(elapsed)")
        let timedOut = thrown.withLock { $0 } as? ShutdownTimedOutError
        #expect(timedOut?.entryIDs == ["bound-test-stuck"],
                "got \(String(describing: thrown.withLock { $0 }))")
        #expect("\(timedOut.map { "\($0)" } ?? "")".contains("bound-test-stuck"),
                "the description ArgumentParser prints names the service")
    }
}

// MARK: - Signal / graceful-shutdown forwarding to a running command

@Suite("A running task command stops when the group shuts down", .timeLimit(.minutes(1)))
struct CommandInterruptTests {

    @Test("A graceful shutdown cancels a still-running execute(with:); run() throws CommandInterruptedError and the graph still drains")
    func runningExecuteIsCancelledOnShutdown() async throws {
        let probe = InterruptProbe()
        let key = ServiceKey<SlowShutdownService>(id: "benign")
        let benign = SlowShutdownService(duration: .zero)
        let (logger, errors) = errorCapturingLogger()
        let (runner, graph) = try makeRunner(
            descriptors: [EntryDescriptor(key) { _ in benign }],
            gracefulShutdownTimeout: .seconds(5),
            logger: logger
        )
        let trigger = LifecycleService(
            label: "trigger", mode: .task, service: StartThenFinishService(probe: probe)
        )

        let thrown = Mutex<(any Error)?>(nil)
        let (finished, elapsed) = await finishesWithin {
            do {
                try await runner.run(
                    requiredServices: [],
                    mode: .task,
                    lifecycleServices: [trigger],
                    execute: { _ in
                        probe.started.withLock { $0 = true }
                        do {
                            try await Task.sleep(for: .seconds(2), clock: .continuous)
                        } catch {
                            probe.interrupted.withLock { $0 = true }
                            throw error
                        }
                    }
                )
            } catch {
                thrown.withLock { $0 = error }
            }
        }

        #expect(finished, "run() must return once the shutdown cancels execute")
        guard finished else { return }
        #expect(elapsed < .seconds(1), "cancellation is prompt, not the full 2 s sleep; took \(elapsed)")
        #expect(probe.interrupted.withLock { $0 }, "execute(with:) must have observed cancellation")
        #expect(thrown.withLock { $0 } is CommandInterruptedError,
                "expected CommandInterruptedError, got \(String(describing: thrown.withLock { $0 }))")
        #expect(graph.state(of: "benign") == .stopped, "the graph still drains during an interrupt")
        #expect(errors.all.isEmpty, "an interrupt is a clean stop, not a hang; got \(errors.all)")
    }

    @Test("On interrupt the graph drains gracefully — its shutdown() is not already cancelled")
    func graphDrainsGracefullyOnInterrupt() async throws {
        let probe = InterruptProbe()
        let key = ServiceKey<CancellationObservingShutdownService>(id: "observer")
        let observer = CancellationObservingShutdownService()
        let (logger, errors) = errorCapturingLogger()
        let (runner, graph) = try makeRunner(
            descriptors: [EntryDescriptor(key) { _ in observer }],
            gracefulShutdownTimeout: .seconds(5),
            logger: logger
        )
        let trigger = LifecycleService(
            label: "trigger", mode: .task, service: StartThenFinishService(probe: probe)
        )

        let thrown = Mutex<(any Error)?>(nil)
        let (finished, _) = await finishesWithin {
            do {
                try await runner.run(
                    requiredServices: [],
                    mode: .task,
                    lifecycleServices: [trigger],
                    execute: { _ in
                        probe.started.withLock { $0 = true }
                        try await Task.sleep(for: .seconds(2), clock: .continuous)
                    }
                )
            } catch {
                thrown.withLock { $0 = error }
            }
        }

        #expect(finished)
        guard finished else { return }
        #expect(thrown.withLock { $0 } is CommandInterruptedError,
                "got \(String(describing: thrown.withLock { $0 }))")
        #expect(graph.state(of: "observer") == .stopped)
        #expect(observer.cancelledAtShutdown.withLock { $0 } == false,
                "the graph must drain gracefully on interrupt, not be cancelled; shutdown() saw isCancelled=\(String(describing: observer.cancelledAtShutdown.withLock { $0 }))")
        #expect(errors.all.isEmpty, "got \(errors.all)")
    }

    @Test("A CancellationError execute throws for its own reasons — no shutdown — is not relabelled")
    func spontaneousCancellationErrorIsNotRelabelled() async throws {
        let key = ServiceKey<SlowShutdownService>(id: "benign")
        let (logger, _) = errorCapturingLogger()
        let (runner, _) = try makeRunner(
            descriptors: [EntryDescriptor(key) { _ in SlowShutdownService(duration: .zero) }],
            gracefulShutdownTimeout: .seconds(5),
            logger: logger
        )

        let thrown = Mutex<(any Error)?>(nil)
        let (finished, _) = await finishesWithin {
            do {
                try await runner.run(
                    requiredServices: [], mode: .task, execute: { _ in throw CancellationError() }
                )
            } catch {
                thrown.withLock { $0 = error }
            }
        }

        #expect(finished)
        guard finished else { return }
        let error = thrown.withLock { $0 }
        #expect(error is CancellationError,
                "a self-thrown CancellationError must propagate as-is; got \(String(describing: error))")
        #expect(!(error is CommandInterruptedError),
                "it must not be relabelled when no graceful shutdown is in progress")
    }
}
