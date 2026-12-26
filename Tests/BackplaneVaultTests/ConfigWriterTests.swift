//
//  ConfigWriterTests.swift
//  swift-backplane
//

import Testing
import Foundation
import BackplaneVault

@Suite("ConfigWriter")
struct ConfigWriterTests {
    /// Create a temporary directory for test files. Caller must clean up.
    private func makeTempDir() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("backplane-vault-config-writer-test-\(UUID().uuidString)")
    }

    @Test("Read missing file returns empty dictionary")
    func readMissingFile() throws {
        let result = try ConfigWriter.read(filePath: "/tmp/nonexistent-\(UUID()).json")
        #expect(result.isEmpty)
    }

    @Test("Write and read flat keys roundtrip")
    func writeReadFlat() throws {
        let tmpDir = makeTempDir()
        let path = tmpDir.appendingPathComponent("config.json").path
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let values: [String: Any] = ["name": "test", "count": 42, "enabled": true]
        try ConfigWriter.write(values, to: path)

        let loaded = try ConfigWriter.read(filePath: path)
        #expect(loaded["name"] as? String == "test")
        #expect(loaded["count"] as? Int == 42)
        #expect(loaded["enabled"] as? Bool == true)
    }

    @Test("Write and read nested keys via dot notation")
    func writeReadNested() throws {
        let tmpDir = makeTempDir()
        let path = tmpDir.appendingPathComponent("config.json").path
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let values: [String: Any] = ["bridge.ip": "192.168.1.10", "bridge.port": 443]
        try ConfigWriter.write(values, to: path)

        let loaded = try ConfigWriter.read(filePath: path)
        #expect(loaded["bridge.ip"] as? String == "192.168.1.10")
        #expect(loaded["bridge.port"] as? Int == 443)
    }

    @Test("Merge adds a key to existing file")
    func mergeKey() throws {
        let tmpDir = makeTempDir()
        let path = tmpDir.appendingPathComponent("config.json").path
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        try ConfigWriter.write(["existing": "value"], to: path)
        try ConfigWriter.merge(key: "new", value: "added", filePath: path)

        let loaded = try ConfigWriter.read(filePath: path)
        #expect(loaded["existing"] as? String == "value")
        #expect(loaded["new"] as? String == "added")
    }

    @Test("Merge with nil removes a key")
    func mergeRemove() throws {
        let tmpDir = makeTempDir()
        let path = tmpDir.appendingPathComponent("config.json").path
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        try ConfigWriter.write(["keep": "yes", "remove": "me"], to: path)
        try ConfigWriter.merge(key: "remove", value: nil, filePath: path)

        let loaded = try ConfigWriter.read(filePath: path)
        #expect(loaded["keep"] as? String == "yes")
        #expect(loaded["remove"] == nil)
    }

    @Test("Read rejects non-object JSON root")
    func rejectNonObjectRoot() throws {
        let tmpDir = makeTempDir()
        let path = tmpDir.appendingPathComponent("config.json").path
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        try? FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        try Data("[1,2,3]".utf8).write(to: URL(fileURLWithPath: path))

        #expect(throws: ConfigWriterError.self) {
            try ConfigWriter.read(filePath: path)
        }
    }

    @Test("Write creates parent directories")
    func createsParentDirs() throws {
        let tmpDir = makeTempDir()
        let nested = tmpDir.appendingPathComponent("a/b/c").path
        let path = "\(nested)/config.json"
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        try ConfigWriter.write(["key": "value"], to: path)

        let loaded = try ConfigWriter.read(filePath: path)
        #expect(loaded["key"] as? String == "value")
    }

    @Test("Written file has 0o600 permissions")
    func writePermissions() throws {
        let tmpDir = makeTempDir()
        let path = tmpDir.appendingPathComponent("config.json").path
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        try ConfigWriter.write(["key": "value"], to: path)

        let attrs = try FileManager.default.attributesOfItem(atPath: path)
        let perms = attrs[.posixPermissions] as? NSNumber
        #expect(perms?.intValue == 0o600,
                "config file should be 0o600; got \(String(describing: perms?.intValue))")
    }

    // MARK: - Doubles (#25)

    @Test("A whole-number Double is written with its fractional part")
    func wholeDoubleKeepsFraction() throws {
        let tmpDir = makeTempDir()
        let path = tmpDir.appendingPathComponent("config.json").path
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        try ConfigWriter.write(["ratio": 1.0, "count": 1, "on": true] as [String: Any], to: path)

        let text = try String(contentsOfFile: path, encoding: .utf8)
        #expect(text.contains("\"ratio\" : 1.0"))
        #expect(text.contains("\"count\" : 1,"))
        #expect(text.contains("\"on\" : true"))
    }

    @Test("A document with every JSON type and awkward numbers round-trips")
    func everyTypeRoundTrips() throws {
        let tmpDir = makeTempDir()
        let path = tmpDir.appendingPathComponent("config.json").path
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let doubles: [String: Double] = [
            "d.zero": 0.0, "d.negativeZero": -0.0, "d.one": 1.0, "d.tenth": 0.1,
            "d.tiny": 1e-7, "d.large": 1e16, "d.huge": 1e20, "d.negative": -2.5,
            "d.max": .greatestFiniteMagnitude,
        ]
        var values: [String: Any] = [
            "string": "a \"quoted\" / slashed\nline é",
            "lookalike": "backplane-double-0",
            "i.zero": 0, "i.one": 1, "i.max": Int.max, "i.min": Int.min,
            // swift-corelibs-foundation decodes an integer of 19 digits or
            // more below zero as a decimal number that reports itself as
            // floating point; it must still be written back as an integer.
            "i.bigNegative": -1_000_000_000_000_000_000,
            "yes": true, "no": false,
            "null": NSNull(),
            "array": [1, 1.0, "two", true, ["nested": 2.0, "n": 2] as [String: Any]] as [Any],
            "emptyArray": [Any](),
        ]
        for (key, value) in doubles { values[key] = value }

        try ConfigWriter.write(values, to: path)
        // A second pass writes what was read, as every merge does.
        try ConfigWriter.write(try ConfigWriter.read(filePath: path), to: path)

        let loaded = try ConfigWriter.read(filePath: path)
        #expect(loaded.count == values.count)
        #expect(loaded["string"] as? String == "a \"quoted\" / slashed\nline é")
        #expect(loaded["lookalike"] as? String == "backplane-double-0")
        #expect(loaded["i.max"] as? Int == Int.max)
        #expect(loaded["i.min"] as? Int == Int.min)
        #expect(loaded["i.bigNegative"] as? Int == -1_000_000_000_000_000_000)
        #expect(loaded["null"] is NSNull)
        #expect((loaded["emptyArray"] as? [Any])?.isEmpty == true)
        // Integers are still integers in the file's text.
        let text = try String(contentsOfFile: path, encoding: .utf8)
        #expect(text.contains("\"max\" : \(Int.max),"))
        #expect(text.contains("\"min\" : \(Int.min),"))
        #expect(text.contains("\"bigNegative\" : -1000000000000000000,"))
        #expect(text.contains("\"one\" : 1,"))
        #expect(text.contains("\"zero\" : 0\n"))
        for (key, value) in doubles {
            let number = try #require(loaded[key] as? NSNumber, "\(key)")
            #expect(String(cString: number.objCType) == "d", "\(key) must stay a Double")
            #expect(number.doubleValue == value, "\(key)")
        }
        #expect((loaded["d.negativeZero"] as? NSNumber)?.doubleValue.sign == .minus)

        let array = try #require(loaded["array"] as? [Any])
        #expect(array.count == 5)
        #expect((array[0] as? NSNumber).map { String(cString: $0.objCType) } != "d")
        #expect((array[1] as? NSNumber).map { String(cString: $0.objCType) } == "d")
        #expect(array[2] as? String == "two")
        let nested = try #require(array[4] as? [String: Any])
        #expect((nested["nested"] as? NSNumber).map { String(cString: $0.objCType) } == "d")
        #expect((nested["n"] as? NSNumber).map { String(cString: $0.objCType) } != "d")
    }

    @Test("A document without whole-number doubles is written exactly as before")
    func layoutUnchangedWithoutWholeDoubles() throws {
        let tmpDir = makeTempDir()
        let path = tmpDir.appendingPathComponent("config.json").path
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let nested: [String: Any] = [
            "a10": 1, "a2": "two", "B": true,
            "group": ["x": 0.5, "list": [1, 2], "s": "v"] as [String: Any],
        ]
        let flat: [String: Any] = [
            "a10": 1, "a2": "two", "B": true,
            "group.x": 0.5, "group.list": [1, 2], "group.s": "v",
        ]
        try ConfigWriter.write(flat, to: path)

        let expected = try JSONSerialization.data(withJSONObject: nested, options: [.prettyPrinted, .sortedKeys])
        #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == expected)
    }

    @Test("A NaN or an infinity is refused, and the file is left alone")
    func nonFiniteIsRefused() throws {
        let tmpDir = makeTempDir()
        let path = tmpDir.appendingPathComponent("config.json").path
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        try ConfigWriter.write(["key": "value"], to: path)
        for bad in [Double.nan, .infinity, -.infinity] {
            #expect(throws: ConfigWriterError.self) {
                try ConfigWriter.write(["key": "value", "bad": bad] as [String: Any], to: path)
            }
        }

        let loaded = try ConfigWriter.read(filePath: path)
        #expect(loaded.count == 1)
        #expect(loaded["key"] as? String == "value")
    }
}
