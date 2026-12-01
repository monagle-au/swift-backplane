//
//  ShutdownTimedOutError.swift
//  swift-backplane
//

/// Thrown when the process is exiting without having waited for every
/// service to finish shutting down.
///
/// ``ServiceGraph/run()`` throws it, once its inner `ServiceGroup` has
/// finished, when at least one entry's `shutdown()` was abandoned: the
/// graph stopped waiting on it because ``ServiceGraph/gracefulShutdownTimeout``
/// elapsed or the group was cancelled. The runner behind a ``TaskCommand``
/// also throws it when the whole service group has not finished within
/// its deadline after `execute(with:)` returned. Either way the error
/// reaches ArgumentParser, which prints ``description`` and exits with
/// status 1 — so a task command whose service cannot stop still
/// terminates, non-zero, with the service named, instead of sleeping on
/// an `await` that will never return.
public struct ShutdownTimedOutError: Error, Sendable, Hashable, CustomStringConvertible {
    /// Ids of the entries whose `shutdown()` had not returned when the
    /// wait was given up, in the order they were abandoned. Empty when
    /// nothing in the graph was still stopping — the hang was outside it,
    /// in a bootstrap lifecycle service, say.
    public let entryIDs: [String]

    /// The budget that ran out, when the wait had one. `nil` when the
    /// wait ended because the service group was cancelled instead.
    public let timeout: Duration?

    public init(entryIDs: [String], timeout: Duration?) {
        self.entryIDs = entryIDs
        self.timeout = timeout
    }

    public var description: String {
        let subject: String
        if entryIDs.isEmpty {
            subject = "graceful shutdown"
        } else {
            let names = entryIDs.map { "'\($0)'" }.joined(separator: ", ")
            subject = "shutdown() of \(names)"
        }
        let limit = timeout.map { "within \($0)" } ?? "before the service group was cancelled"
        return "\(subject) did not complete \(limit); the process is exiting without waiting for it"
    }
}
