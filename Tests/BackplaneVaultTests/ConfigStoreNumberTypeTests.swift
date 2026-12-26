//
//  ConfigStoreNumberTypeTests.swift
//  swift-backplane
//

import Testing
import Foundation
import Configuration
@testable import BackplaneVault

/// A number and a boolean keep their own types through the file-backed
/// store's JSON file (#23).
///
/// The file is read back with `JSONSerialization`, whose numbers cast to
/// `Bool` whenever they hold 0 or 1. Each value is therefore read with both
/// the accessor of its own type and the accessor of the type it could be
/// mistaken for, so a value of the wrong type cannot pass.
@Suite("ConfigStore number and boolean types through the file")
struct ConfigStoreNumberTypeTests {
    let encryption = MockEncryption()

    private func makeTempDir() -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("backplane-number-type-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeStore(path: String) throws -> ConfigStore {
        try ConfigStore(filePath: path, scope: "test", encryption: encryption, environmentProvider: nil)
    }

    /// Writes every value under its own key. Each write after the first
    /// re-syncs the earlier keys from the merged file.
    private func writeAll(to store: ConfigStore) async throws {
        try await store.set(0, forKey: "int.zero")
        try await store.set(1, forKey: "int.one")
        try await store.set(2, forKey: "int.two")
        try await store.set(-1, forKey: "int.minusOne")
        try await store.set(true, forKey: "bool.yes")
        try await store.set(false, forKey: "bool.no")
        try await store.set(1.5, forKey: "double.fractional")
        // Written last, so that the keys above have all been re-synced from
        // the file by a later write (a write re-asserts its own key with the
        // caller's type, which would hide the file's view of it).
        try await store.set("end", forKey: "marker")
    }

    private func expectOriginalTypes(
        in store: ConfigStore,
        sourceLocation: SourceLocation = #_sourceLocation
    ) {
        let reader = store.reader

        #expect(reader.int(forKey: "int.zero") == 0, sourceLocation: sourceLocation)
        #expect(reader.bool(forKey: "int.zero") == nil, sourceLocation: sourceLocation)
        #expect(reader.int(forKey: "int.one") == 1, sourceLocation: sourceLocation)
        #expect(reader.bool(forKey: "int.one") == nil, sourceLocation: sourceLocation)
        #expect(reader.int(forKey: "int.two") == 2, sourceLocation: sourceLocation)
        #expect(reader.bool(forKey: "int.two") == nil, sourceLocation: sourceLocation)
        #expect(reader.int(forKey: "int.minusOne") == -1, sourceLocation: sourceLocation)
        #expect(reader.bool(forKey: "int.minusOne") == nil, sourceLocation: sourceLocation)

        #expect(reader.bool(forKey: "bool.yes") == true, sourceLocation: sourceLocation)
        #expect(reader.int(forKey: "bool.yes") == nil, sourceLocation: sourceLocation)
        #expect(reader.bool(forKey: "bool.no") == false, sourceLocation: sourceLocation)
        #expect(reader.int(forKey: "bool.no") == nil, sourceLocation: sourceLocation)

        #expect(reader.double(forKey: "double.fractional") == 1.5, sourceLocation: sourceLocation)
        #expect(reader.int(forKey: "double.fractional") == nil, sourceLocation: sourceLocation)
        #expect(reader.bool(forKey: "double.fractional") == nil, sourceLocation: sourceLocation)
    }

    @Test("Types survive the re-sync a later write causes")
    func typesSurviveResyncAfterLaterWrite() async throws {
        let tmpDir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let store = try makeStore(path: tmpDir.appendingPathComponent("config.json").path)

        try await writeAll(to: store)

        expectOriginalTypes(in: store)
    }

    @Test("Types survive reopening the store")
    func typesSurviveReopen() async throws {
        let tmpDir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let path = tmpDir.appendingPathComponent("config.json").path

        try await writeAll(to: try makeStore(path: path))

        expectOriginalTypes(in: try makeStore(path: path))
    }

    @Test("Types survive reload()")
    func typesSurviveReload() async throws {
        let tmpDir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let store = try makeStore(path: tmpDir.appendingPathComponent("config.json").path)

        try await writeAll(to: store)
        try await store.reload()

        expectOriginalTypes(in: store)
    }

    @Test("A JSON true or false in the file is a Bool, a JSON 0 or 1 is an Int")
    func fileLiteralsKeepTheirTypes() async throws {
        let tmpDir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let path = tmpDir.appendingPathComponent("config.json").path
        try Data(#"{"yes": true, "no": false, "one": 1, "zero": 0}"#.utf8)
            .write(to: URL(fileURLWithPath: path))

        let reader = try makeStore(path: path).reader

        #expect(reader.bool(forKey: "yes") == true)
        #expect(reader.bool(forKey: "no") == false)
        #expect(reader.int(forKey: "yes") == nil)
        #expect(reader.int(forKey: "no") == nil)
        #expect(reader.int(forKey: "one") == 1)
        #expect(reader.int(forKey: "zero") == 0)
        #expect(reader.bool(forKey: "one") == nil)
        #expect(reader.bool(forKey: "zero") == nil)
    }

    /// A `Double` with no fractional part is a different defect from #23 and
    /// is not fixed by it: `JSONSerialization` writes `1.0` as `1`, so the
    /// file no longer says it was a `Double` and it is read back as an `Int`.
    /// Recorded here so the gap is visible; remove `withKnownIssue` when the
    /// writer keeps the type.
    @Test("A whole-number Double does not yet survive reopening")
    func wholeNumberDoubleAfterReopen() async throws {
        let tmpDir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let path = tmpDir.appendingPathComponent("config.json").path

        let store = try makeStore(path: path)
        try await store.set(1.0, forKey: "double.whole")
        #expect(store.reader.double(forKey: "double.whole") == 1.0)

        let reopened = try makeStore(path: path)
        withKnownIssue("The file holds 1, which is read back as an Int") {
            #expect(reopened.reader.double(forKey: "double.whole") == 1.0)
        }
        #expect(reopened.reader.bool(forKey: "double.whole") == nil)
    }
}
