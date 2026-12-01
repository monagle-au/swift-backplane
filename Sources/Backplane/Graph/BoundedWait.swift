//
//  BoundedWait.swift
//  swift-backplane
//

import Synchronization

/// How ``BoundedWait/run(timeout:abandonOnCancellation:_:)`` ended.
package enum BoundedWaitOutcome: Sendable, Hashable {
    /// The operation returned before any limit was reached.
    case completed

    /// The timeout elapsed first. The operation is still running in its
    /// own task.
    case timedOut

    /// The waiting task was cancelled first. The operation is still
    /// running in its own task.
    case cancelled
}

/// Waits on an `async` operation without ever being pinned by it.
///
/// Cancelling a task does not interrupt every `await` inside it. Awaiting
/// another task's `value` is the common case: it returns only when that
/// task finishes, however many times the awaiting task is cancelled. A
/// `shutdown()` built on that pattern — cancel the run task, await it —
/// can therefore never be unblocked from outside, and a `ServiceGroup`
/// that cancels its children at a deadline still waits for every child
/// to return. `BoundedWait` runs the operation in an unstructured task
/// and waits on a one-shot gate instead, so the wait ends at the first
/// of: the operation returning, the timeout elapsing, or — when asked
/// for — the waiting task's cancellation.
///
/// The operation itself is never cancelled and keeps running after the
/// wait gives up. A caller that sees anything other than
/// ``BoundedWaitOutcome/completed`` has abandoned it and should say so.
package enum BoundedWait {
    /// Run `operation` in its own task and wait for it, within limits.
    ///
    /// - Parameters:
    ///   - timeout: the longest the wait may take; `nil` for no time limit.
    ///   - abandonOnCancellation: whether cancellation of the calling task
    ///     ends the wait. A task that is already cancelled when this is
    ///     called ends the wait at once, so a caller that must still give
    ///     the operation a chance after cancellation passes `false` with a
    ///     `timeout` instead.
    ///   - operation: the work to wait on. It runs in an unstructured task
    ///     that inherits the caller's task-local values and priority.
    package static func run(
        timeout: Duration?,
        abandonOnCancellation: Bool,
        _ operation: @escaping @Sendable () async -> Void
    ) async -> BoundedWaitOutcome {
        let gate = OneShotGate<BoundedWaitOutcome>()
        let work = Task {
            await operation()
            gate.resume(.completed)
        }
        let timer: Task<Void, Never>? = timeout.map { timeout in
            Task {
                do {
                    try await Task.sleep(for: timeout, clock: .continuous)
                } catch {
                    return  // the operation finished first
                }
                gate.resume(.timedOut)
            }
        }

        let outcome: BoundedWaitOutcome
        if abandonOnCancellation {
            outcome = await withTaskCancellationHandler {
                await gate.wait()
            } onCancel: {
                gate.resume(.cancelled)
            }
        } else {
            outcome = await gate.wait()
        }

        timer?.cancel()
        if outcome != .completed {
            // Nothing awaits `work` again: the operation is now unowned.
            _ = work
        }
        return outcome
    }
}

/// A continuation that resumes exactly once, with the first value offered,
/// whether that value arrives before or after the waiter registers.
package final class OneShotGate<Value: Sendable>: Sendable {
    private struct State {
        var waiter: CheckedContinuation<Value, Never>?
        var value: Value?
    }

    private let state = Mutex(State())

    package init() {}

    /// Offer a value. The first call wins; later calls are ignored.
    package func resume(_ value: Value) {
        let waiter: CheckedContinuation<Value, Never>? = state.withLock { s in
            guard s.value == nil else { return nil }
            s.value = value
            let w = s.waiter
            s.waiter = nil
            return w
        }
        waiter?.resume(returning: value)
    }

    /// Wait for the value. At most one waiter may be registered at a time.
    package func wait() async -> Value {
        await withCheckedContinuation { continuation in
            let ready: Value? = state.withLock { s in
                if let v = s.value { return v }
                precondition(s.waiter == nil, "OneShotGate supports a single waiter")
                s.waiter = continuation
                return nil
            }
            if let ready { continuation.resume(returning: ready) }
        }
    }
}
