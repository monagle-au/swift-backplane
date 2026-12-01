//
//  ServiceGraphEntryAdapter.swift
//  swift-backplane
//

import Logging
import ServiceLifecycle
import Synchronization

/// Per-entry `ServiceLifecycle.Service` adapter.
///
/// Drives the **phase-2 lifecycle** of one entry inside the graph's
/// inner ``ServiceGroup``: calls `start()` on the live instance,
/// waits for graceful shutdown, then calls `shutdown()`. The entry's
/// lifecycle state is transitioned accordingly.
///
/// Phase 1 — factory + active-generation swap — runs in
/// ``ServiceGraph/bootPhase1Entry(_:)`` before this adapter is
/// constructed, so by the time `run()` is called the entry is already
/// in ``ServiceState/starting`` with a live handle observable via
/// ``ServiceGraph/resolve(_:)``.
///
/// The adapter is `Sendable` because all of its stored properties are:
/// ``ServiceEntry`` is a `Sendable` final class, ``Logger`` is
/// `Sendable`, and the ledger is a `Sendable` final class.
package struct ServiceGraphEntryAdapter: ServiceLifecycle.Service {
    package let entry: ServiceEntry
    package let logger: Logger?

    /// Receives the id of an entry whose `shutdown()` was abandoned, so
    /// ``ServiceGraph/run()`` can report it after the inner group ends.
    package let abandonedShutdowns: AbandonedShutdownLedger?

    /// Grace a cancelled `shutdown()` gets to unwind before it is abandoned
    /// — after the inner group's graceful-shutdown cap elapses, or the outer
    /// group is cancelled. The graph passes `min(gracefulShutdownTimeout,
    /// shutdownTimeout)`: never longer than the graceful budget itself,
    /// since a well-behaved teardown needs only a moment to respond to
    /// cancellation once the budget is spent.
    package let cancelledShutdownTimeout: Duration

    package init(
        entry: ServiceEntry,
        logger: Logger?,
        abandonedShutdowns: AbandonedShutdownLedger? = nil,
        cancelledShutdownTimeout: Duration = .seconds(30)
    ) {
        self.entry = entry
        self.logger = logger
        self.abandonedShutdowns = abandonedShutdowns
        self.cancelledShutdownTimeout = cancelledShutdownTimeout
    }

    package func run() async throws {
        // Phase 1 must already have stashed the instance and swapped
        // the active generation. If the handle is nil here, the graph
        // has a bug. Fail open — the inner group treats this slot as
        // immediately complete.
        guard let instance = entry.currentManagedService() else {
            logger?.warning(
                "Adapter run() for '\(entry.descriptor.id)' has no live instance; phase 1 must not have completed."
            )
            return
        }

        // Phase 2a: start().
        do {
            try await instance.start()
        } catch is CancellationError {
            // Shutdown arrived mid-start. This is a stop, not a fault: the
            // group is draining and this entry simply never opened. Marking
            // it `.failed` would be actively harmful, because a recovery
            // supervisor watching for `.failed` would schedule a fresh
            // factory + start() *while the process is shutting down* — an
            // instance nobody supervises, built to be abandoned. Fall
            // through to the same shutdown sequence a started service gets,
            // so a half-open connection is still closed.
            logger?.debug(
                "Adapter: '\(entry.descriptor.id)' cancelled during start() — stopping"
            )
            await shutDown(instance)
            return
        } catch {
            entry.transition(to: .failed(fault: ServiceFault(from: error)))
            logger?.error(
                "Adapter start() failed for '\(entry.descriptor.id)': \(error)"
            )
            throw error
        }
        entry.transition(to: .running)
        logger?.debug("Adapter: '\(entry.descriptor.id)' is .running")

        // Phase 2b: block until the surrounding ``ServiceGroup`` signals
        // graceful shutdown OR the task is cancelled. Both paths exit
        // through the same shutdown sequence — cancellation does not
        // skip cleanup. We swallow the cancellation here and proceed
        // to ``ManagedService/shutdown()``; the adapter's contract is
        // "run() returns ⇒ shutdown() has been called" — called, and
        // either returned or been given up on, see ``shutDown(_:)``.
        try? await gracefulShutdown()

        // Phase 2c: shutdown(). Async, non-throwing, expected to be
        // idempotent and bounded.
        //
        // Re-read the live instance rather than shutting down the one
        // captured at phase 2a. `restart(at:)` and `recover(at:)` build a
        // new generation and start it inline, without an adapter, so by the
        // time we get here the entry may be serving something this task has
        // never seen. Shutting down the captured value would close an
        // already-drained generation while the live one keeps its
        // connection open for the life of the process — and for an entry
        // whose shutdown releases shared claims, it would release them out
        // from under the generation still using them. Fall back to the
        // captured instance only if the entry no longer resolves.
        let live = entry.currentManagedService() ?? instance
        logger?.debug("Adapter: '\(entry.descriptor.id)' shutdown signalled — calling shutdown()")
        await shutDown(live)
    }

    private enum ShutdownResult {
        /// `shutdown()` returned — on its own, or promptly after being
        /// cancelled (a cooperative teardown winding down).
        case completed
        /// `shutdown()` did not return within the grace that followed
        /// cancellation; it is still running in a task nobody awaits.
        case abandoned
    }

    /// Call `shutdown()` and wait for it — but never forever.
    ///
    /// While the adapter is not cancelled, this waits for `shutdown()` as
    /// long as the service needs: a graceful stop is not rushed. The inner
    /// `ServiceGroup` ends that patience by cancelling this task — when the
    /// graph's `gracefulShutdownTimeout` elapses, or the whole run is
    /// cancelled (the task-command runner's hard deadline, or a cancelled
    /// `run()`). A signal, a failed `execute(with:)`, or an interrupted one
    /// instead drains the graph *gracefully*, so those reach this patient
    /// path, not the cancelled one. On cancellation `shutdown()` is
    /// cancelled too, so a *cooperative*
    /// teardown — one that returns when its `Task.sleep` or
    /// `cancelOnGracefulShutdown` throws — unwinds and the entry stops
    /// cleanly. It is then given a bounded grace (``cancelledShutdownTimeout``)
    /// to actually return.
    ///
    /// A `shutdown()` that *ignores* cancellation — the dangerous shape,
    /// such as one awaiting another task's value, which `await` cannot
    /// interrupt — would pin the group and the process. When the grace
    /// elapses it is abandoned: the call keeps running in a task nobody
    /// awaits, the entry is logged at `.error` by id, recorded in
    /// ``abandonedShutdowns`` so ``ServiceGraph/run()`` can throw once the
    /// group has finished, and transitioned to ``ServiceState/stopped`` —
    /// *not* `.failed`, which would invite a recovery supervisor to rebuild
    /// it mid-exit (the same reasoning as the cancelled-during-start path
    /// above). Returning here — rather than hanging — is what lets the
    /// group, and the process, exit.
    private func shutDown(_ live: any ManagedService) async {
        let gate = OneShotGate<ShutdownResult>()
        let work = Task {
            await live.shutdown()
            gate.resume(.completed)
        }

        // Started the first time we stop waiting gracefully: cancel
        // `shutdown()` (so a cooperative one unwinds) and, if it still has
        // not returned when the grace elapses, give up on it.
        let graceTimer = Mutex<Task<Void, Never>?>(nil)
        @Sendable func beginGrace() {
            work.cancel()
            graceTimer.withLock { existing in
                guard existing == nil else { return }
                existing = Task {
                    try? await Task.sleep(for: cancelledShutdownTimeout, clock: .continuous)
                    gate.resume(.abandoned)
                }
            }
        }

        let result = await withTaskCancellationHandler {
            // Already cancelled on entry (the group was cancelled before
            // this entry's turn, e.g. the task-command runner's hard
            // deadline fired): start the grace at once rather than waiting
            // for a cancellation that has passed.
            if Task.isCancelled { beginGrace() }
            return await gate.wait()
        } onCancel: {
            beginGrace()
        }

        graceTimer.withLock { $0?.cancel() }

        switch result {
        case .completed:
            entry.transition(to: .stopped)
            logger?.debug("Adapter: '\(entry.descriptor.id)' is .stopped")

        case .abandoned:
            logger?.error(
                "Service '\(entry.descriptor.id)' did not return from shutdown() within \(cancelledShutdownTimeout) of cancellation; abandoning it so the group can finish",
                metadata: ["service": "\(entry.descriptor.id)"]
            )
            abandonedShutdowns?.record(entry.descriptor.id)
            // Stopped, not failed: the fault travels in the log and the
            // ShutdownTimedOutError that ServiceGraph.run() throws from the
            // ledger. Marking it .failed would invite a recovery supervisor
            // to rebuild it while the process is exiting (the same reasoning
            // as the cancelled-during-start path).
            entry.transition(to: .stopped)
        }
    }
}

/// Collects the ids of entries whose `shutdown()` was abandoned during one
/// ``ServiceGraph/run()``, in the order it happened.
package final class AbandonedShutdownLedger: Sendable {
    private let ids = Mutex<[String]>([])

    package init() {}

    package func record(_ id: String) {
        ids.withLock { $0.append(id) }
    }

    package var entryIDs: [String] {
        ids.withLock { $0 }
    }
}
