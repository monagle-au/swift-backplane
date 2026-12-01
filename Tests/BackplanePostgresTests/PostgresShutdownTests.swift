//
//  PostgresShutdownTests.swift
//  swift-backplane
//
//  BackplanePostgresService.shutdown() cancels PostgresClient.run() and
//  waits for it, but only up to its shutdownTimeout. These tests cover the
//  budget's sources (initialiser, config key, default) and the ordinary
//  path against a server that is not there; a run loop that never returns
//  is exercised through BoundedWait in the core suite, since PostgresClient
//  offers no way to inject one.
//

#if BACKPLANE_POSTGRES

import Configuration
import Backplane
import BackplanePostgres
import Logging
import PostgresNIO
import Testing

@Suite("BackplanePostgres — bounded shutdown", .timeLimit(.minutes(1)))
struct PostgresShutdownTests {

    private func unreachableClient() -> PostgresClient {
        PostgresClient(configuration: .init(
            host: "127.0.0.1",
            port: 1,
            username: "nobody",
            password: nil,
            database: nil,
            tls: .disable
        ))
    }

    @Test("The default budget is 10 seconds")
    func defaultBudget() {
        let service = BackplanePostgresService(client: unreachableClient())
        #expect(service.shutdownTimeout == .seconds(10))
        #expect(BackplanePostgresService.defaultShutdownTimeout == .seconds(10))
    }

    @Test("make(context:) reads shutdownTimeoutSeconds from the entry's scope")
    func makeReadsConfigKey() async throws {
        let config = ConfigReader(provider: InMemoryProvider(values: [
            "postgres.host": .init(.string("127.0.0.1"), isSecret: false),
            "postgres.port": .init(.int(1), isSecret: false),
            "postgres.database": .init(.string("x"), isSecret: false),
            "postgres.shutdownTimeoutSeconds": .init(.int(3), isSecret: false),
        ]))
        let graph = try ServiceGraph(
            descriptors: try ServiceGraph.materializedDescriptors(explicit: [], roots: [\.postgres]),
            logger: Logger(label: "PostgresShutdownTests"),
            config: config
        )

        // Factories only: the client is built, its run loop is not started.
        try await graph.bootFactories(roots: [AnyServiceKey(Services().postgres)])

        #expect(graph.resolve(Services().postgres)?.shutdownTimeout == .seconds(3))
    }

    @Test("make(context:) falls back to the default without the key")
    func makeDefaultsWithoutKey() async throws {
        let config = ConfigReader(provider: InMemoryProvider(values: [
            "postgres.host": .init(.string("127.0.0.1"), isSecret: false),
            "postgres.port": .init(.int(1), isSecret: false),
            "postgres.database": .init(.string("x"), isSecret: false),
        ]))
        let graph = try ServiceGraph(
            descriptors: try ServiceGraph.materializedDescriptors(explicit: [], roots: [\.postgres]),
            logger: Logger(label: "PostgresShutdownTests"),
            config: config
        )
        try await graph.bootFactories(roots: [AnyServiceKey(Services().postgres)])

        #expect(graph.resolve(Services().postgres)?.shutdownTimeout == .seconds(10))
    }

    @Test("shutdown() returns promptly when the run loop stops on cancellation")
    func shutdownReturnsWhenRunLoopStops() async throws {
        let service = BackplanePostgresService(
            client: unreachableClient(),
            shutdownTimeout: .seconds(5),
            logger: Logger(label: "PostgresShutdownTests")
        )
        try await service.start()
        try await Task.sleep(for: .milliseconds(50))

        let start = ContinuousClock.now
        await service.shutdown()
        #expect(ContinuousClock.now - start < .seconds(3),
                "with no connections open the pool's run loop ends as soon as it is cancelled")
    }

    @Test("shutdown() before start() is a no-op")
    func shutdownWithoutStart() async {
        let service = BackplanePostgresService(client: unreachableClient())
        await service.shutdown()
    }
}

#endif
