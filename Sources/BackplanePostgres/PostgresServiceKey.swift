//
//  PostgresServiceKey.swift
//  swift-backplane
//

#if BACKPLANE_POSTGRES

import Backplane
import Configuration
import Logging
import PostgresNIO
import Synchronization

// MARK: - BackplanePostgresService

/// `BackplaneService` wrapper around `PostgresClient`.
///
/// The underlying `PostgresClient` is a `ServiceLifecycle.Service`
/// whose `run()` opens connections and stays running for the lifetime
/// of the service. This wrapper adapts it to the
/// `ManagedService` two-phase contract used by `ServiceGraph`:
/// `start()` spawns the client's run loop in a detached task and
/// returns immediately; `shutdown()` cancels the task and awaits it,
/// for at most ``shutdownTimeout``.
///
/// Because the type conforms to `BackplaneService`, declaring
/// `\.postgres` in a command's `requiredServices` is all it takes — no
/// `services()` entry needed. ``make(context:)`` reads connection
/// parameters from the entry's config scope (the entry id, `postgres.*`
/// for the stock key). Required keys (depending on connection mode):
///
/// - `postgres.host` (default `"localhost"`)
/// - `postgres.port` (default `5432`)
/// - `postgres.username` (default `"postgres"`)
/// - `postgres.password`
/// - `postgres.database`
/// - `postgres.unixSocketPath` (optional, mutually exclusive with host/port)
/// - `postgres.shutdownTimeoutSeconds` (default `10`) — see ``shutdownTimeout``
///
/// TLS options are read under the `tls.` sub-scope (`postgres.tls.mode`,
/// `postgres.tls.minimumVersion`, `postgres.tls.maximumVersion`,
/// `postgres.tls.cipherSuites`). See `Postgres+Config.swift` for the
/// full set.
///
/// **Multi-instance:** register a second key with a different id and
/// the same type — its entry reads its own config scope:
///
/// ```swift
/// extension Services {
///     public var analyticsDB: ServiceKey<BackplanePostgresService> {
///         ServiceKey(id: "analytics")     // reads analytics.host, …
///     }
/// }
/// ```
///
/// **Readiness:** `PostgresClient.run()` has no "client is ready"
/// signal. `start()` returns once the run task has been scheduled, not
/// once a connection has been established. Code resolving the client
/// immediately after `start()` may see queries fail until the pool's
/// first connection is established. For production wiring, a thin
/// supervisor task can verify readiness (e.g. `SELECT 1`) and gate
/// dependent services with `HotReloadable`.
public final class BackplanePostgresService: BackplaneService, @unchecked Sendable {
    /// The wrapped `PostgresClient`. Resolve the service via
    /// ``Backplane/Services/postgres`` and access this property to drive queries.
    ///
    /// Aliased to ``inner`` for consumers that prefer the Backplane-wide
    /// `.inner` convention used by `LifecycleAdapter` and
    /// `PassiveService`.
    public let client: PostgresClient

    /// Backplane-wide alias for ``client``. Use whichever reads better
    /// at the call site — `pg.client.query(...)` is more semantic in
    /// Postgres context; `pg.inner` is consistent across all Backplane
    /// `ManagedService` wrappers.
    public var inner: PostgresClient { client }

    /// How long ``shutdown()`` waits for `PostgresClient.run()` to return
    /// after cancelling it before giving up on it. See ``shutdown()``.
    public let shutdownTimeout: Duration

    /// ``shutdownTimeout`` when neither the initialiser nor the entry's
    /// config says otherwise: 10 seconds. Closing a pool's connections
    /// takes milliseconds, so this is generous, and it sits well inside
    /// the graph's own 30-second cap so the pool-specific error is logged
    /// first.
    public static let defaultShutdownTimeout: Duration = .seconds(10)

    /// Config key, in the entry's scope, that sets ``shutdownTimeout`` in
    /// whole seconds (`postgres.shutdownTimeoutSeconds` for the stock key).
    public static let shutdownTimeoutSecondsKey: ConfigKey = "shutdownTimeoutSeconds"

    private let logger: Logger
    private let runTask: Mutex<Task<Void, Never>?> = Mutex(nil)

    /// - Parameters:
    ///   - client: the client whose run loop this service owns.
    ///   - shutdownTimeout: bound on ``shutdown()``'s wait for the run
    ///     loop to return; see there.
    ///   - logger: where an abandoned run loop is reported.
    public init(
        client: PostgresClient,
        shutdownTimeout: Duration = BackplanePostgresService.defaultShutdownTimeout,
        logger: Logger = Logger(label: "backplane.postgres")
    ) {
        self.client = client
        self.shutdownTimeout = shutdownTimeout
        self.logger = logger
    }

    /// Build a client from the entry's config scope. The reader in
    /// `context.config` is already scoped to the entry id, so the same
    /// type serves any number of keys, each with its own scope.
    public static func make(context: BackplaneContext) async throws -> BackplanePostgresService {
        let config = try context.requireConfig()
        let pgConfig = PostgresClient.Configuration(config: config)
        let client = PostgresClient(configuration: pgConfig, backgroundLogger: context.logger)
        let shutdownTimeout = config.int(forKey: shutdownTimeoutSecondsKey)
            .map { Duration.seconds($0) } ?? defaultShutdownTimeout
        return BackplanePostgresService(
            client: client,
            shutdownTimeout: shutdownTimeout,
            logger: context.logger
        )
    }

    /// Spawn the underlying client's run loop. Returns immediately.
    public func start() async throws {
        let task = Task<Void, Never> { [client] in
            await client.run()
        }
        runTask.withLock { $0 = task }
    }

    /// Cancel the run task and wait for it — but not past ``shutdownTimeout``.
    ///
    /// Cancelling the task makes `PostgresClient.run()` force the pool to
    /// shut down. In postgres-nio 1.33.3 that closes every connection and
    /// finishes the pool's event stream when the last connection reports
    /// itself closed, after which `run()` returns — normally within
    /// milliseconds. The wait is bounded because that return is only as
    /// certain as the last close notification: a connection that never
    /// reports closing, or a pool task that never finishes, leaves `run()`
    /// pending forever, and `await task.value` cannot be interrupted by
    /// cancelling this call. Without a bound the graph's adapter, the
    /// service group and the process would wait with it.
    ///
    /// When the bound elapses the run loop is abandoned — it keeps running
    /// in its task — an error naming this service's logger is recorded,
    /// and this method returns so the rest of the graph can stop. The
    /// entry then counts as stopped and the process exit status is
    /// unaffected: the work was done and the hang was handled here. A hang
    /// that outlives this bound is caught by the graph's
    /// ``Backplane/ServiceGraph/gracefulShutdownTimeout``, which does fail
    /// the process with ``Backplane/ShutdownTimedOutError``.
    public func shutdown() async {
        let task = runTask.withLock { (state: inout Task<Void, Never>?) -> Task<Void, Never>? in
            let captured = state
            state = nil
            return captured
        }
        guard let task else { return }
        task.cancel()
        let outcome = await BoundedWait.run(timeout: shutdownTimeout, abandonOnCancellation: false) {
            await task.value
        }
        if outcome != .completed {
            logger.error(
                "PostgresClient.run() did not return within \(shutdownTimeout) of being cancelled; abandoning the pool's run loop so shutdown can proceed",
                metadata: ["shutdownTimeout": "\(shutdownTimeout)"]
            )
        }
    }
}

// MARK: - postgres key

extension Services {
    /// Service key for ``BackplanePostgresService``.
    ///
    /// The type conforms to `BackplaneService`, so naming this key in a
    /// command's `requiredServices` is the entire registration:
    ///
    /// ```swift
    /// var requiredServices: ServiceList { [\.postgres] }
    ///
    /// // …
    /// let pg = try await context.requireService(\.postgres)
    /// let result = try await pg.client.query("SELECT 1")
    /// ```
    ///
    /// To override the default subgroup or replacement strategy, add an
    /// explicit descriptor to `services()`:
    ///
    /// ```swift
    /// EntryDescriptor(\.postgres, subgroup: .integrations)
    /// ```
    public var postgres: ServiceKey<BackplanePostgresService> {
        ServiceKey(id: "postgres")
    }
}

#endif
