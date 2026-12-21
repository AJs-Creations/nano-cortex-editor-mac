// Tests for the shared local preset library store (item 332, Phase A):
// - Layout creation and default shared Documents folder resolution
// - Round-trip save / get / list (pagination & sort) / search / filter / metadata / trash
// - Sidecar-only metadata (never mutates .nano-preset.json)
// - Opaque p_<8hex> IDs and no-overwrite guarantee
// - Exact index.json v1 format & cross-compatibility with Electron's example
// - Missing & corrupt index.json rebuild + metadata preservation on explicit rebuild
// - Security guards: capture files, raw weight arrays, serial numbers, oversize,
//   symlinks, dot-segments, non-regular files (FIFO), invalid preset IDs, backup rejection

import Foundation
import XCTest
@testable import NanoCore
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

final class LibraryStoreTests: XCTestCase {
    private static let repoRoot: URL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()

    private static let formatDir: URL = repoRoot.appending(path: "format")

    private var tempRoot: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("NanoCortexLibraryTests-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDownWithError() throws {
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
        try super.tearDownWithError()
    }

    private func fixtureData(_ relative: String) throws -> Data {
        try Data(contentsOf: Self.formatDir.appending(path: relative))
    }

    private func makeClock(start: TimeInterval = 1_766_289_600) -> (@Sendable () -> Date) {
        final class Counter: @unchecked Sendable {
            let lock = NSLock()
            var value: TimeInterval
            init(_ v: TimeInterval) { value = v }
            func next() -> Date {
                lock.lock()
                defer { lock.unlock() }
                let d = Date(timeIntervalSince1970: value)
                value += 60
                return d
            }
        }
        let c = Counter(start)
        return { c.next() }
    }

    private func makeStore(clock: (@Sendable () -> Date)? = nil) -> LibraryStore {
        LibraryStore(rootURL: tempRoot, clock: clock ?? makeClock())
    }

    // MARK: - Default location & layout

    func testDefaultRootURLAndLayout() throws {
        let def = LibraryStore.defaultRootURL()
        #if os(macOS)
        XCTAssertTrue(def.path.hasSuffix("/Documents/Nano Cortex Library"), "Got: \(def.path)")
        #else
        XCTAssertEqual(def.lastPathComponent, "Nano Cortex Library")
        #endif

        let store = makeStore()
        try store.ensureLayout()

        let fm = FileManager.default
        for sub in ["presets", "backups", "irs", ".trash"] {
            var isDir: ObjCBool = false
            XCTAssertTrue(fm.fileExists(atPath: tempRoot.appendingPathComponent(sub).path, isDirectory: &isDir))
            XCTAssertTrue(isDir.boolValue, "\(sub) must be a directory")
        }
    }

    // MARK: - Round-trip save / get / list / search / metadata / trash

    func testSaveGetListMetadataAndTrashRoundTrip() throws {
        let store = makeStore()
        let bluesData = try fixtureData("examples/blues-club.nano-preset.json")
        let handData = try fixtureData("examples/hand-written.nano-preset.json")

        let savedBlues = try store.savePreset(
            data: bluesData,
            sourceFileName: "blues-club.nano-preset.json",
            metadata: LibraryPresetMetadata(
                tags: ["Blues", "blues", "Live", "edge"],
                folder: "Live Set",
                notes: "Bridge pickup",
                favorite: true
            )
        )
        XCTAssertTrue(savedBlues.id.range(of: "^p_[0-9a-f]{8}$", options: .regularExpression) != nil, "Unexpected ID: \(savedBlues.id)")
        XCTAssertEqual(savedBlues.entry.tags, ["Blues", "Live", "edge"]) // deduplicated case-insensitively
        XCTAssertEqual(savedBlues.entry.folder, "Live Set")
        XCTAssertTrue(savedBlues.entry.favorite)
        XCTAssertEqual(savedBlues.entry.notes, "Bridge pickup")
        XCTAssertNil(savedBlues.entry.irMd5)
        XCTAssertEqual(savedBlues.entry.summary.formatVersion, NanoPresetChecker.version)
        XCTAssertEqual(savedBlues.entry.summary.captureName, "Brit 2555 Rhy 12")
        XCTAssertEqual(savedBlues.entry.summary.cabName, "412 Brit TV GB75Hz '69")
        XCTAssertEqual(savedBlues.entry.summary.cabSource, "factory")
        XCTAssertEqual(savedBlues.entry.summary.cabMic, "Dynamic 57")
        XCTAssertEqual(savedBlues.entry.summary.effects, ["Green 808", "Analog Delay", "Hall"])

        let savedHand = try store.savePreset(
            data: handData,
            metadata: LibraryPresetMetadata(tags: ["rock"], folder: "Studio", favorite: false)
        )
        XCTAssertNotEqual(savedBlues.id, savedHand.id)

        // Exact raw bytes of .nano-preset.json must match input verbatim
        let fetchedBlues = try store.getPreset(id: savedBlues.id)
        XCTAssertEqual(fetchedBlues.rawData, bluesData)
        XCTAssertEqual(fetchedBlues.preset["preset"]?["name"]?.stringValue, "Blues Club")
        XCTAssertEqual(fetchedBlues.entry.tags, ["Blues", "Live", "edge"])

        // Pagination & sort orders
        let pageUpdated = try store.listPresets(limit: 1, offset: 0, sort: .updated)
        XCTAssertEqual(pageUpdated.total, 2)
        XCTAssertEqual(pageUpdated.limit, 1)
        XCTAssertEqual(pageUpdated.offset, 0)
        XCTAssertEqual(pageUpdated.presets.first?.id, savedHand.id)

        let pageSecond = try store.listPresets(limit: 1, offset: 1, sort: .updated)
        XCTAssertEqual(pageSecond.presets.first?.id, savedBlues.id)

        let pageByName = try store.listPresets(sort: .name)
        XCTAssertEqual(pageByName.presets.map(\.name), ["Blues Club", "Hand Written"])

        let pageByAdded = try store.listPresets(sort: .added)
        XCTAssertEqual(pageByAdded.presets.first?.id, savedHand.id)

        // Sidecar metadata update must NOT mutate .nano-preset.json bytes
        let updated = try store.updateMetadata(
            id: savedBlues.id,
            name: "Blues Club (Gig)",
            tags: ["blues", "gig"],
            folder: .some(nil),
            notes: .some("Updated note"),
            favorite: false
        )
        XCTAssertEqual(updated.name, "Blues Club (Gig)")
        XCTAssertEqual(updated.tags, ["blues", "gig"])
        XCTAssertNil(updated.folder)
        XCTAssertEqual(updated.notes, "Updated note")
        XCTAssertFalse(updated.favorite)

        let fetchedAfterUpdate = try store.getPreset(id: savedBlues.id)
        XCTAssertEqual(fetchedAfterUpdate.rawData, bluesData, "Updating sidecar metadata must never mutate .nano-preset.json")

        // Verify explicit nulls are written in index.json v1
        let indexRaw = try String(contentsOf: tempRoot.appendingPathComponent("index.json"), encoding: .utf8)
        XCTAssertTrue(indexRaw.contains("\"irMd5\" : null"))
        XCTAssertTrue(indexRaw.contains("\"pre2\" : null"))
        XCTAssertTrue(indexRaw.contains("\"post1\" : null"))
        XCTAssertTrue(indexRaw.contains("\"schemaVersion\" : 1"))

        // Trash moves file into .trash/ and removes entry from index.json
        let trashed = try store.trashPreset(id: savedBlues.id)
        XCTAssertTrue(trashed.trashedFile.hasPrefix(".trash/"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: tempRoot.appendingPathComponent(trashed.trashedFile).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: tempRoot.appendingPathComponent(savedBlues.entry.file).path))

        XCTAssertThrowsError(try store.getPreset(id: savedBlues.id)) { error in
            XCTAssertEqual(error as? LibraryStoreError, .entryNotFound(savedBlues.id))
        }
        let afterTrash = try store.listPresets()
        XCTAssertEqual(afterTrash.total, 1)
        XCTAssertEqual(afterTrash.presets.first?.id, savedHand.id)
    }

    func testSearchAndFilters() throws {
        let store = makeStore()
        let blues = try store.savePreset(
            data: fixtureData("examples/blues-club.nano-preset.json"),
            metadata: LibraryPresetMetadata(tags: ["blues", "edge"], folder: "Live Set", notes: "Strat neck", favorite: true)
        )
        let hand = try store.savePreset(
            data: fixtureData("examples/hand-written.nano-preset.json"),
            metadata: LibraryPresetMetadata(tags: ["rock", "crunch"], folder: "Studio", notes: "Les Paul bridge", favorite: false)
        )
        let cloud = try store.savePreset(
            data: fixtureData("examples/cloud-references.nano-preset.json"),
            metadata: LibraryPresetMetadata(tags: ["ambient"], folder: "Studio", favorite: true)
        )

        XCTAssertEqual(try store.searchPresets(.init(query: "strat")).presets.map(\.id), [blues.id])
        XCTAssertEqual(try store.searchPresets(.init(query: "analog delay")).presets.map(\.id), [blues.id])
        XCTAssertEqual(try store.searchPresets(.init(tag: "ROCK")).presets.map(\.id), [hand.id])
        XCTAssertEqual(Set(try store.searchPresets(.init(folder: "studio")).presets.map(\.id)), Set([hand.id, cloud.id]))
        XCTAssertEqual(try store.searchPresets(.init(capture: "2555")).presets.map(\.id), [blues.id])
        XCTAssertEqual(try store.searchPresets(.init(cab: "v30")).presets.map(\.id), [hand.id])
        XCTAssertEqual(try store.searchPresets(.init(effect: "hall")).presets.map(\.id), [blues.id])
        XCTAssertEqual(Set(try store.searchPresets(.init(source: "factory")).presets.map(\.id)), Set([blues.id, hand.id]))
        XCTAssertEqual(try store.searchPresets(.init(source: "cloud")).presets.map(\.id), [cloud.id])
        XCTAssertEqual(Set(try store.searchPresets(.init(favorite: true)).presets.map(\.id)), Set([blues.id, cloud.id]))

        // Combined filter
        XCTAssertEqual(try store.searchPresets(.init(folder: "Studio", favorite: true)).presets.map(\.id), [cloud.id])
        XCTAssertEqual(try store.searchPresets(.init(folder: "Live Set", favorite: false)).total, 0)
    }

    func testSaveNeverOverwritesExistingEntry() throws {
        let store = makeStore()
        let data = try fixtureData("examples/blues-club.nano-preset.json")
        let first = try store.savePreset(data: data)
        let second = try store.savePreset(data: data)

        XCTAssertNotEqual(first.id, second.id)
        XCTAssertNotEqual(first.entry.file, second.entry.file)
        XCTAssertEqual(try store.listPresets().total, 2)
        XCTAssertEqual(try store.getPreset(id: first.id).rawData, data)
        XCTAssertEqual(try store.getPreset(id: second.id).rawData, data)
    }

    // MARK: - Cross-compatibility with Electron's index.json v1 example

    func testElectronIndexV1ExampleCrossCompatibility() throws {
        let store = makeStore()
        try store.ensureLayout()

        // Copy blues-club.nano-preset.json to the exact path referenced in Electron's plan §2.1 example
        let bluesData = try fixtureData("examples/blues-club.nano-preset.json")
        let destRel = "presets/blues-club-9f2c1a7b.nano-preset.json"
        try bluesData.write(to: tempRoot.appendingPathComponent(destRel))

        let electronIndex = """
        {
          "schemaVersion": 1,
          "updatedAt": "2026-12-20T22:00:00Z",
          "folders": ["Live Set", "Studio", "Worship"],
          "entries": {
            "p_9f2c1a7b": {
              "file": "presets/blues-club-9f2c1a7b.nano-preset.json",
              "sha256": "deadbeef",
              "mtimeMs": 1766289600000,
              "name": "Blues Club",
              "tags": ["blues", "edge", "live"],
              "folder": "Live Set",
              "favorite": true,
              "notes": "Bridge pickup, roll tone back slightly",
              "irMd5": null,
              "addedAt": "2026-12-20T22:00:00Z",
              "updatedAt": "2026-12-20T22:00:00Z",
              "summary": {
                "formatVersion": "1.0-draft.1",
                "tempoBpm": 96,
                "captureName": "Brit 2555 Rhy 12",
                "captureSource": "unknown",
                "captureHash": null,
                "cabName": "412 Brit TV GB75Hz '69",
                "cabSource": "factory",
                "cabMic": "Dynamic 57",
                "effects": ["Green 808", "Studio Delay", "Hall Reverb"],
                "effectSlots": {
                  "pre1": "Green 808",
                  "pre2": null,
                  "post1": null,
                  "post2": "Studio Delay",
                  "post3": "Hall Reverb"
                }
              }
            }
          }
        }
        """
        try Data(electronIndex.utf8).write(to: tempRoot.appendingPathComponent("index.json"))

        let index = try store.loadIndex()
        XCTAssertEqual(index.schemaVersion, 1)
        XCTAssertEqual(index.folders, ["Live Set", "Studio", "Worship"])
        let entry = try XCTUnwrap(index.entries["p_9f2c1a7b"])
        XCTAssertEqual(entry.name, "Blues Club")
        XCTAssertEqual(entry.tags, ["blues", "edge", "live"])
        XCTAssertEqual(entry.folder, "Live Set")
        XCTAssertTrue(entry.favorite)
        XCTAssertNil(entry.irMd5)
        XCTAssertNil(entry.summary.effectSlots.pre2)

        let record = try store.getPreset(id: "p_9f2c1a7b")
        XCTAssertEqual(record.rawData, bluesData)
        XCTAssertEqual(try store.searchPresets(.init(tag: "edge")).presets.map(\.id), ["p_9f2c1a7b"])
    }

    // MARK: - Corrupt & missing index.json rebuild

    func testCorruptIndexRebuildsAndExplicitRebuildPreservesMetadata() throws {
        let store = makeStore()
        let saved = try store.savePreset(
            data: fixtureData("examples/blues-club.nano-preset.json"),
            metadata: LibraryPresetMetadata(tags: ["keepme"], folder: "Gig", notes: "important", favorite: true)
        )

        // Add invalid/junk files in presets/ that rebuild must skip safely
        let presetsDir = tempRoot.appendingPathComponent("presets")
        try Data("not valid json".utf8).write(to: presetsDir.appendingPathComponent("broken.nano-preset.json"))
        try Data(repeating: 0x20, count: 300_000).write(to: presetsDir.appendingPathComponent("huge.nano-preset.json"))
        try Data([0x01, 0x02]).write(to: presetsDir.appendingPathComponent("amp.cns"))
        try Data("hidden".utf8).write(to: presetsDir.appendingPathComponent(".dot.nano-preset.json"))
        let targetOutside = tempRoot.appendingPathComponent("outside.nano-preset.json")
        try fixtureData("examples/hand-written.nano-preset.json").write(to: targetOutside)
        XCTAssertEqual(symlink(targetOutside.path, presetsDir.appendingPathComponent("sym.nano-preset.json").path), 0)

        // 1. Explicit rebuild preserves metadata for unchanged sha256 and skips junk
        let (_, report) = try store.rebuildIndex()
        XCTAssertEqual(report.indexedCount, 1)
        XCTAssertEqual(report.preservedMetadataCount, 1)
        XCTAssertTrue(report.skippedFiles.contains("broken.nano-preset.json"))
        XCTAssertTrue(report.skippedFiles.contains("huge.nano-preset.json"))
        XCTAssertTrue(report.skippedFiles.contains("amp.cns"))
        XCTAssertTrue(report.skippedFiles.contains(".dot.nano-preset.json"))
        XCTAssertTrue(report.skippedFiles.contains("sym.nano-preset.json"))

        let preserved = try XCTUnwrap(try store.loadIndex().entries[saved.id])
        XCTAssertEqual(preserved.tags, ["keepme"])
        XCTAssertEqual(preserved.folder, "Gig")
        XCTAssertEqual(preserved.notes, "important")
        XCTAssertTrue(preserved.favorite)

        // 2. Corrupt index.json triggers automatic safe rebuild
        try Data("{corrupt json".utf8).write(to: tempRoot.appendingPathComponent("index.json"))
        let rebuilt = try store.loadIndex()
        XCTAssertEqual(rebuilt.schemaVersion, 1)
        XCTAssertEqual(rebuilt.entries.count, 1)
        XCTAssertNotNil(rebuilt.entries[saved.id], "ID derived from -<short8>.nano-preset.json should stay stable")
    }

    // MARK: - Capture, privacy, oversize, backup rejections

    func testRejectsCaptureFilesWeightArraysSerialsOversizeAndBackups() throws {
        let store = makeStore()
        let baseData = try fixtureData("examples/hand-written.nano-preset.json")
        var baseJSON = try JSONValue.parse(baseData)

        // Capture extensions
        for badName in ["amp.cns", "model.nam", "weights.bin", "capture.aidata", "UPPER.CNS"] {
            XCTAssertThrowsError(try store.savePreset(data: baseData, sourceFileName: badName)) { err in
                if case .captureFileRejected? = err as? LibraryStoreError { return }
                XCTFail("Expected captureFileRejected for \(badName), got \(err)")
            }
        }

        // Capture key in JSON extension field
        if case .object(var root) = baseJSON {
            root["weights"] = .array([.number(0.1), .number(0.2)])
            XCTAssertThrowsError(try store.savePreset(json: .object(root))) { err in
                if case .captureFileRejected? = err as? LibraryStoreError { return }
                XCTFail("Expected captureFileRejected for weights key, got \(err)")
            }
        }

        // Raw numeric weight array (> 64 numbers)
        if case .object(var root) = baseJSON {
            root["x-blob"] = .array((0..<128).map { .number(Double($0) * 0.001) })
            XCTAssertThrowsError(try store.savePreset(json: .object(root))) { err in
                if case .captureFileRejected? = err as? LibraryStoreError { return }
                XCTFail("Expected captureFileRejected for raw weight array, got \(err)")
            }
        }

        // Serial number key & value
        if case .object(var root) = baseJSON {
            root["serialNumber"] = .string("12345")
            XCTAssertThrowsError(try store.savePreset(json: .object(root))) { err in
                if case .privacyViolation? = err as? LibraryStoreError { return }
                XCTFail("Expected privacyViolation for serialNumber key, got \(err)")
            }
        }
        if case .object(var root) = baseJSON,
           case .object(var preset) = root["preset"] {
            preset["name"] = .string("NP00AM279 Test")
            root["preset"] = .object(preset)
            XCTAssertThrowsError(try store.savePreset(json: .object(root))) { err in
                if case .privacyViolation? = err as? LibraryStoreError { return }
                XCTFail("Expected privacyViolation for serial number value, got \(err)")
            }
        }

        // Oversize (> 256 KB)
        var padded = baseData
        padded.append(Data(repeating: 0x20, count: LibraryStore.maxPresetBytes + 1 - padded.count))
        XCTAssertThrowsError(try store.savePreset(data: padded)) { err in
            XCTAssertEqual(err as? LibraryStoreError, .oversizeFile(bytes: LibraryStore.maxPresetBytes + 1, limit: LibraryStore.maxPresetBytes))
        }

        // Backup rejected on savePreset
        let backupData = try fixtureData("examples/whole-pedal.nano-backup.json")
        XCTAssertThrowsError(try store.savePreset(data: backupData)) { err in
            XCTAssertEqual(err as? LibraryStoreError, .notAPreset(.backup))
        }

        // Dot-segment wav path rejected
        if case .object(var root) = baseJSON,
           case .object(var preset) = root["preset"],
           case .object(var cab) = preset["cab"] {
            cab["source"] = .string("cloud")
            cab["cloudId"] = .string("11111111-2222-3333-4444-555555555555")
            cab["mic"] = nil
            cab["position"] = nil
            cab["wav"] = .object(["file": .string("irs/../escape.wav"), "md5": .string("d41d8cd98f00b204e9800998ecf8427e")])
            preset["cab"] = .object(cab)
            root["preset"] = .object(preset)
            baseJSON = .object(root)
            XCTAssertThrowsError(try store.savePreset(json: baseJSON)) { err in
                switch err as? LibraryStoreError {
                case .invalidPath?:
                    return
                case .invalidPreset(let findings)? where findings.contains(where: { $0.code == "wav.path" }):
                    return
                default:
                    XCTFail("Expected invalidPath or wav.path rejection for dot-segment wav path, got \(err)")
                }
            }
        }

        // Library must remain empty after all rejected writes
        XCTAssertEqual(try store.listPresets().total, 0)
    }

    // MARK: - Path confinement: symlinks, dot-segments, non-regular files, bad IDs

    func testRejectsSymlinksDotSegmentsNonRegularFilesAndBadIDs() throws {
        let store = makeStore()
        try store.ensureLayout()
        let saved = try store.savePreset(data: fixtureData("examples/hand-written.nano-preset.json"))

        // Bad source filenames with dot-segments
        XCTAssertThrowsError(try store.savePreset(data: fixtureData("examples/hand-written.nano-preset.json"), sourceFileName: "../escape.nano-preset.json")) { err in
            if case .invalidPath? = err as? LibraryStoreError { return }
            XCTFail("Expected invalidPath, got \(err)")
        }
        XCTAssertThrowsError(try store.savePreset(data: fixtureData("examples/hand-written.nano-preset.json"), sourceFileName: "./foo.nano-preset.json")) { err in
            if case .invalidPath? = err as? LibraryStoreError { return }
            XCTFail("Expected invalidPath, got \(err)")
        }

        // Invalid preset IDs
        for badID in ["../etc/passwd", "p_12", "not_p_prefix", "p_abc/def", "p_abc.def"] {
            XCTAssertFalse(LibraryStore.isValidPresetID(badID))
            XCTAssertThrowsError(try store.getPreset(id: badID)) { err in
                XCTAssertEqual(err as? LibraryStoreError, .invalidPresetID(badID))
            }
        }

        // Helper to rewrite index entry's `file` field directly
        func mutateIndexFilePath(to path: String) throws {
            var idx = try store.loadIndex()
            var entry = try XCTUnwrap(idx.entries[saved.id])
            entry.file = path
            idx.entries[saved.id] = entry
            let data = try JSONEncoder().encode(idx)
            try data.write(to: tempRoot.appendingPathComponent("index.json"))
        }

        // Dot-segments / escapes in index.json
        for badPath in ["presets/../index.json", "presets/./x.nano-preset.json", "/etc/passwd", "other/x.nano-preset.json", "presets/.hidden.nano-preset.json"] {
            try mutateIndexFilePath(to: badPath)
            XCTAssertThrowsError(try store.getPreset(id: saved.id), "Should reject \(badPath)") { err in
                if case .invalidPath? = err as? LibraryStoreError { return }
                XCTFail("Expected invalidPath for \(badPath), got \(err)")
            }
        }

        // Symlink preset file rejected on getPreset
        let realOutside = tempRoot.appendingPathComponent("outside.nano-preset.json")
        try fixtureData("examples/blues-club.nano-preset.json").write(to: realOutside)
        let symPath = tempRoot.appendingPathComponent("presets/sym-12345678.nano-preset.json").path
        XCTAssertEqual(symlink(realOutside.path, symPath), 0)
        try mutateIndexFilePath(to: "presets/sym-12345678.nano-preset.json")
        XCTAssertThrowsError(try store.getPreset(id: saved.id)) { err in
            if case .symlinkRejected? = err as? LibraryStoreError { return }
            XCTFail("Expected symlinkRejected, got \(err)")
        }

        // Non-regular file (FIFO named pipe) rejected immediately without blocking
        let fifoPath = tempRoot.appendingPathComponent("presets/pipe-12345678.nano-preset.json").path
        XCTAssertEqual(mkfifo(fifoPath, 0o600), 0)
        try mutateIndexFilePath(to: "presets/pipe-12345678.nano-preset.json")
        XCTAssertThrowsError(try store.getPreset(id: saved.id)) { err in
            if case .nonRegularFile? = err as? LibraryStoreError { return }
            XCTFail("Expected nonRegularFile for FIFO, got \(err)")
        }

        // Oversize preset file referenced by index.json rejected on getPreset
        let bigPath = tempRoot.appendingPathComponent("presets/big-12345678.nano-preset.json")
        try Data(repeating: 0x20, count: LibraryStore.maxPresetBytes + 1).write(to: bigPath)
        try mutateIndexFilePath(to: "presets/big-12345678.nano-preset.json")
        XCTAssertThrowsError(try store.getPreset(id: saved.id)) { err in
            XCTAssertEqual(err as? LibraryStoreError, .oversizeFile(bytes: LibraryStore.maxPresetBytes + 1, limit: LibraryStore.maxPresetBytes))
        }

        // Symlinked index.json rejected
        let fakeIndex = tempRoot.appendingPathComponent("real-index.json")
        try FileManager.default.moveItem(at: tempRoot.appendingPathComponent("index.json"), to: fakeIndex)
        XCTAssertEqual(symlink(fakeIndex.path, tempRoot.appendingPathComponent("index.json").path), 0)
        XCTAssertThrowsError(try store.loadIndex()) { err in
            if case .symlinkRejected? = err as? LibraryStoreError { return }
            XCTFail("Expected symlinkRejected for index.json symlink, got \(err)")
        }
    }

    func testMetadataValidationLimits() throws {
        let store = makeStore()
        let data = try fixtureData("examples/hand-written.nano-preset.json")

        let tooManyTags = (0...20).map { "tag\($0)" }
        XCTAssertThrowsError(try store.savePreset(data: data, metadata: .init(tags: tooManyTags))) { err in
            if case .invalidMetadata? = err as? LibraryStoreError { return }
            XCTFail("Expected invalidMetadata for >20 tags, got \(err)")
        }
        XCTAssertThrowsError(try store.savePreset(data: data, metadata: .init(tags: [String(repeating: "a", count: 41)]))) { err in
            if case .invalidMetadata? = err as? LibraryStoreError { return }
            XCTFail("Expected invalidMetadata for long tag, got \(err)")
        }
        XCTAssertThrowsError(try store.savePreset(data: data, metadata: .init(folder: String(repeating: "f", count: 65)))) { err in
            if case .invalidMetadata? = err as? LibraryStoreError { return }
            XCTFail("Expected invalidMetadata for long folder, got \(err)")
        }
        XCTAssertThrowsError(try store.savePreset(data: data, metadata: .init(notes: String(repeating: "n", count: 2001)))) { err in
            if case .invalidMetadata? = err as? LibraryStoreError { return }
            XCTFail("Expected invalidMetadata for long notes, got \(err)")
        }
    }
}
