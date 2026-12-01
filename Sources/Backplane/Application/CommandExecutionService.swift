//
//  CommandExecutionService.swift
//  swift-backplane
//

import ServiceLifecycle

/// An internal ``Service`` adapter that wraps an async closure so it can
/// participate in a ``ServiceGroup``.
///
/// `CommandExecutionService` is created by ``ApplicationRunner`` when a
/// ``TaskCommand`` provides an `execute(with:)` implementation. The closure
/// is run as a service inside the group; when it completes (or throws), the
/// group responds according to the configured termination behaviour
/// (`.gracefullyShutdownGroup` for successful task commands).
struct CommandExecutionService: Service, Sendable {
    /// The async closure to execute.
    let execute: @Sendable () async throws -> Void

    /// Runs the wrapped closure, cancelling it if the group begins a
    /// graceful shutdown before it finishes.
    ///
    /// The closure runs inside `cancelWhenGracefulShutdown`, so a
    /// `SIGINT`/`SIGTERM` (or any other trigger that gracefully shuts the
    /// group down) cancels the command's task rather than being ignored
    /// while it keeps running. A cancellation-aware `execute(with:)` then
    /// unwinds and throws `CancellationError`; this method reports that as
    /// ``CommandInterruptedError`` so the group shuts down and the process
    /// exits non-zero — the command did not finish its work.
    ///
    /// Only a `CancellationError` is relabelled, and only while this task is
    /// shutting down (`Task.isShuttingDownGracefully`, which latches true
    /// once a graceful shutdown begins) or cancelled (`Task.isCancelled`).
    /// Before any shutdown, a `CancellationError` `execute(with:)` throws for
    /// its own reasons — an inner deadline, a client giving up — propagates
    /// unchanged, as does every other error (including, during shutdown, an
    /// error type other than `CancellationError`).
    func run() async throws {
        do {
            try await cancelWhenGracefulShutdown {
                try await execute()
            }
        } catch let error as CancellationError {
            guard Task.isShuttingDownGracefully || Task.isCancelled else { throw error }
            throw CommandInterruptedError()
        }
    }
}
