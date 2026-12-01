//
//  CommandInterruptedError.swift
//  swift-backplane
//

/// Thrown when a ``TaskCommand``'s `execute(with:)` was cancelled by a
/// graceful shutdown before it finished.
///
/// A task command runs its `execute(with:)` as a service inside the
/// application's `ServiceGroup`. When the group begins a graceful
/// shutdown — a `SIGINT`/`SIGTERM`, or another `.task` service finishing —
/// that running command is cancelled. A cancellation-aware `execute(with:)`
/// then unwinds and throws `CancellationError`, which the framework reports
/// as this error so the process exits non-zero: the command did not
/// complete its work, and the exit status says so. It reaches
/// ArgumentParser, which prints ``description`` and exits with status 1.
///
/// Only a `CancellationError` raised while the command is shutting down
/// (or its task is cancelled) is reported this way. Before any shutdown, a
/// `CancellationError` an `execute(with:)` throws for its own reasons — an
/// inner deadline, a client giving up — propagates unchanged, and a client
/// that aborts with its own error type (not `CancellationError`) keeps that
/// error even during shutdown.
public struct CommandInterruptedError: Error, Sendable, Hashable, CustomStringConvertible {
    public init() {}

    public var description: String {
        "the command was cancelled by shutdown before it finished; "
            + "the process is exiting without completing its work"
    }
}
