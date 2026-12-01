//
//  BoundedWaitTests.swift
//  swift-backplane
//
//  The primitive every bounded shutdown wait goes through. It must end on
//  the first of: the operation returning, the timeout, or (when asked)
//  cancellation — even when the operation itself can never be cancelled.
//

import Testing
@testable import Backplane

private func neverReturns() async {
    await withCheckedContinuation { (_: CheckedContinuation<Void, Never>) in }
}

@Suite("BoundedWait", .timeLimit(.minutes(1)))
struct BoundedWaitTests {

    @Test("An operation that returns yields .completed and cancels the timer")
    func completes() async {
        let outcome = await BoundedWait.run(timeout: .seconds(5), abandonOnCancellation: true) {
            try? await Task.sleep(for: .milliseconds(20))
        }
        #expect(outcome == .completed)
    }

    @Test("A non-cancellable operation is given up on at the timeout")
    func timesOut() async {
        let start = ContinuousClock.now
        let outcome = await BoundedWait.run(timeout: .milliseconds(100), abandonOnCancellation: false) {
            await neverReturns()
        }
        #expect(outcome == .timedOut)
        #expect(ContinuousClock.now - start < .seconds(3))
    }

    @Test("Cancellation of the waiting task ends the wait when asked for")
    func abandonsOnCancellation() async {
        let waiter = Task {
            await BoundedWait.run(timeout: nil, abandonOnCancellation: true) {
                await neverReturns()
            }
        }
        try? await Task.sleep(for: .milliseconds(50))
        waiter.cancel()
        let outcome = await waiter.value
        #expect(outcome == .cancelled)
    }

    @Test("An already-cancelled waiter that asked for it ends at once")
    func alreadyCancelledEndsImmediately() async {
        let waiter = Task {
            // Spin until this task is cancelled, then start the wait.
            while !Task.isCancelled { await Task.yield() }
            return await BoundedWait.run(timeout: nil, abandonOnCancellation: true) {
                await neverReturns()
            }
        }
        waiter.cancel()
        #expect(await waiter.value == .cancelled)
    }

    @Test("A waiter that declined to abandon on cancellation still gets its timeout")
    func ignoresCancellationWhenAsked() async {
        let waiter = Task {
            while !Task.isCancelled { await Task.yield() }
            return await BoundedWait.run(timeout: .milliseconds(100), abandonOnCancellation: false) {
                await neverReturns()
            }
        }
        waiter.cancel()
        #expect(await waiter.value == .timedOut)
    }

    @Test("OneShotGate delivers the first value, before or after the waiter arrives")
    func gateFirstValueWins() async {
        let late = OneShotGate<Int>()
        late.resume(1)
        late.resume(2)
        #expect(await late.wait() == 1)

        let early = OneShotGate<Int>()
        let waiter = Task { await early.wait() }
        try? await Task.sleep(for: .milliseconds(20))
        early.resume(7)
        early.resume(8)
        #expect(await waiter.value == 7)
    }
}
