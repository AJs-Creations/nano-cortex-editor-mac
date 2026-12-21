// Tests for the shared local preset library store (item 332, Phase A):
// - Layout creation and default shared Documents folder resolution
// - Round-trip save / get / list (pagination & sort) / search / filter / metadata / trash
// - Sidecar-only metadata (never mutates .nano-preset.json)
// - Opaque p_<8hex> IDs and no-overwrite guarantee
// - Exact index.json v1 format & cross-compatibility with Electron's example
// - Missing & corrupt index.json rebuild + metadata preservation on explicit rebuild
// - Security guards: capture files, raw weight arrays, serial numbers, oversize,
//   symlinks, dot-segments, non-regular files (FIFO), invalid preset IDs, backup rejection

import CryptoKit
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
        let bluesSha = SHA256.hash(data: bluesData).map { String(format: "%02x", $0) }.joined()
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
              "sha256": "\(bluesSha)",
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

    func testGetPresetDetectsChangedFileAfterIndex() throws {
        let store = makeStore()
        let bluesData = try fixtureData("examples/blues-club.nano-preset.json")
        let handData = try fixtureData("examples/hand-written.nano-preset.json")
        let saved = try store.savePreset(data: bluesData)

        // Mutate the stored preset file on disk after indexing (still valid preset JSON, different sha256).
        try handData.write(to: tempRoot.appendingPathComponent(saved.entry.file))

        XCTAssertThrowsError(try store.getPreset(id: saved.id)) { error in
            XCTAssertEqual(error as? LibraryStoreError, .integrityMismatch(saved.id))
        }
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

        // 2. Corrupt index.json triggers automatic safe rebuild AND preserves original corrupt sidecar
        let corruptBytes = Data("{corrupt json".utf8)
        try corruptBytes.write(to: tempRoot.appendingPathComponent("index.json"))
        let rebuilt = try store.loadIndex()
        XCTAssertEqual(rebuilt.schemaVersion, 1)
        XCTAssertEqual(rebuilt.entries.count, 1)
        XCTAssertNotNil(rebuilt.entries[saved.id], "ID derived from -<short8>.nano-preset.json should stay stable")

        let rootContents = try FileManager.default.contentsOfDirectory(atPath: tempRoot.path)
        let corruptSidecar = try XCTUnwrap(rootContents.first { $0.hasPrefix("index.json.corrupt-") }, "Corrupt index.json must be preserved")
        XCTAssertEqual(try Data(contentsOf: tempRoot.appendingPathComponent(corruptSidecar)), corruptBytes)
    }

    // MARK: - Review regressions (PR #52)

    func testNewerSchemaVersionRefusedWithoutModifyingIndex() throws {
        let store = makeStore()
        try store.ensureLayout()
        let futureIndex = Data("""
        {
          "schemaVersion": 2,
          "updatedAt": "2027-01-01T00:00:00Z",
          "folders": [],
          "entries": {},
          "futureField": true
        }
        """.utf8)
        let indexURL = tempRoot.appendingPathComponent("index.json")
        try futureIndex.write(to: indexURL)

        let data = try fixtureData("examples/blues-club.nano-preset.json")

        XCTAssertThrowsError(try store.loadIndex()) { err in
            XCTAssertEqual(err as? LibraryStoreError, .unsupportedIndexVersion(2))
        }
        XCTAssertThrowsError(try store.rebuildIndex()) { err in
            XCTAssertEqual(err as? LibraryStoreError, .unsupportedIndexVersion(2))
        }
        XCTAssertThrowsError(try store.savePreset(data: data)) { err in
            XCTAssertEqual(err as? LibraryStoreError, .unsupportedIndexVersion(2))
        }
        XCTAssertThrowsError(try store.updateMetadata(id: "p_9f2c1a7b", favorite: true)) { err in
            XCTAssertEqual(err as? LibraryStoreError, .unsupportedIndexVersion(2))
        }
        XCTAssertThrowsError(try store.trashPreset(id: "p_9f2c1a7b")) { err in
            XCTAssertEqual(err as? LibraryStoreError, .unsupportedIndexVersion(2))
        }

        // Original index.json must remain byte-for-byte intact with no corrupt sidecar created
        XCTAssertEqual(try Data(contentsOf: indexURL), futureIndex)
        let rootContents = try FileManager.default.contentsOfDirectory(atPath: tempRoot.path)
        XCTAssertFalse(rootContents.contains { $0.hasPrefix("index.json.corrupt-") })
    }

    func testCorruptIndexPreservedOnExplicitRebuild() throws {
        let store = makeStore()
        _ = try store.savePreset(data: fixtureData("examples/blues-club.nano-preset.json"))

        let badIndex = Data("{\"schemaVersion\":1,\"entries\":\"not-an-object\"}".utf8)
        try badIndex.write(to: tempRoot.appendingPathComponent("index.json"))

        let (rebuilt, report) = try store.rebuildIndex()
        XCTAssertEqual(rebuilt.entries.count, 1)
        let sidecarName = try XCTUnwrap(report.preservedCorruptIndex)
        XCTAssertTrue(sidecarName.hasPrefix("index.json.corrupt-"))
        XCTAssertEqual(try Data(contentsOf: tempRoot.appendingPathComponent(sidecarName)), badIndex)
    }

    func testRebuildFailsSafelyOnScanPermissionError() throws {
        guard geteuid() != 0 else { return } // root bypasses chmod 0000
        let store = makeStore()
        let saved = try store.savePreset(
            data: fixtureData("examples/blues-club.nano-preset.json"),
            metadata: LibraryPresetMetadata(tags: ["keepme"], favorite: true)
        )
        let indexURL = tempRoot.appendingPathComponent("index.json")
        let beforeIndex = try Data(contentsOf: indexURL)

        let presetURL = tempRoot.appendingPathComponent(saved.entry.file)
        XCTAssertEqual(chmod(presetURL.path, 0o000), 0)
        defer { _ = chmod(presetURL.path, 0o644) }

        XCTAssertThrowsError(try store.rebuildIndex()) { err in
            if case .ioError? = err as? LibraryStoreError { return }
            XCTFail("Expected ioError on unreadable preset file, got \(err)")
        }
        // Existing index.json must remain untouched
        XCTAssertEqual(try Data(contentsOf: indexURL), beforeIndex)
    }

    func testRebuildPrefersExactPathMatchOverSortedEarlierDuplicate() throws {
        let store = makeStore()
        let data = try fixtureData("examples/blues-club.nano-preset.json")
        try store.ensureLayout()

        // Plant an existing entry at `z-original-9f2c1a7b.nano-preset.json`
        let origFile = "presets/z-original-9f2c1a7b.nano-preset.json"
        try data.write(to: tempRoot.appendingPathComponent(origFile))
        let dupFile = "presets/a-duplicate-00000001.nano-preset.json"
        try data.write(to: tempRoot.appendingPathComponent(dupFile))

        let saved = try store.savePreset(data: data, metadata: LibraryPresetMetadata(tags: ["dummy"]))
        // Remove the extra file created by savePreset and point index entry directly at z-original
        try? FileManager.default.removeItem(at: tempRoot.appendingPathComponent(saved.entry.file))
        let now = "2026-12-20T22:00:00Z"
        let customEntry = LibraryIndexEntry(
            file: origFile,
            sha256: saved.entry.sha256,
            mtimeMs: saved.entry.mtimeMs,
            name: "My Original",
            tags: ["original", "live"],
            folder: "Live Set",
            favorite: true,
            notes: "Keep this note on z-original",
            irMd5: nil,
            addedAt: now,
            updatedAt: now,
            summary: saved.entry.summary
        )
        let customIndex = LibraryIndex(updatedAt: now, folders: ["Live Set"], entries: ["p_9f2c1a7b": customEntry])
        let enc = JSONEncoder()
        try enc.encode(customIndex).write(to: tempRoot.appendingPathComponent("index.json"))

        let (rebuilt, report) = try store.rebuildIndex()
        XCTAssertEqual(report.indexedCount, 2)
        XCTAssertEqual(report.preservedMetadataCount, 1)

        // Exact path `z-original-9f2c1a7b.nano-preset.json` MUST keep p_9f2c1a7b and all its metadata
        let kept = try XCTUnwrap(rebuilt.entries["p_9f2c1a7b"])
        XCTAssertEqual(kept.file, origFile)
        XCTAssertEqual(kept.name, "My Original")
        XCTAssertEqual(kept.tags, ["original", "live"])
        XCTAssertEqual(kept.folder, "Live Set")
        XCTAssertTrue(kept.favorite)
        XCTAssertEqual(kept.notes, "Keep this note on z-original")

        // Sorted-earlier duplicate MUST receive a different ID and fresh empty metadata
        let dupEntry = try XCTUnwrap(rebuilt.entries.first { $0.value.file == dupFile })
        XCTAssertNotEqual(dupEntry.key, "p_9f2c1a7b")
        XCTAssertTrue(dupEntry.value.tags.isEmpty)
        XCTAssertNil(dupEntry.value.notes)
        XCTAssertFalse(dupEntry.value.favorite)
    }

    func testConcurrentTwoStoreUpdatesDoNotLoseUpdates() throws {
        let storeA = makeStore()
        let storeB = makeStore()
        let data = try fixtureData("examples/hand-written.nano-preset.json")

        let iterations = 16
        final class IDCollector: @unchecked Sendable {
            let lock = NSLock()
            var ids: [String] = []
            func append(_ id: String) {
                lock.lock()
                ids.append(id)
                lock.unlock()
            }
        }
        let collector = IDCollector()
        let group = DispatchGroup()
        let queue = DispatchQueue(label: "test.concurrent.stores", attributes: .concurrent)

        for i in 0..<iterations {
            group.enter()
            queue.async {
                defer { group.leave() }
                let store = (i % 2 == 0) ? storeA : storeB
                do {
                    let res = try store.savePreset(
                        data: data,
                        metadata: LibraryPresetMetadata(tags: ["t\(i)"], folder: "F\(i % 4)")
                    )
                    collector.append(res.id)
                } catch {
                    XCTFail("Concurrent save \(i) failed: \(error)")
                }
            }
        }
        group.wait()

        XCTAssertEqual(collector.ids.count, iterations)
        let finalIndex = try storeA.loadIndex()
        XCTAssertEqual(finalIndex.entries.count, iterations, "No concurrent save may be lost")
        for id in collector.ids {
            XCTAssertNotNil(finalIndex.entries[id], "Missing ID \(id) after concurrent updates")
        }

        // Also hammer concurrent metadata updates on one shared entry across both stores
        let targetID = collector.ids[0]
        group.enter()
        queue.async {
            defer { group.leave() }
            for _ in 0..<10 {
                _ = try? storeA.updateMetadata(id: targetID, favorite: true)
            }
        }
        group.enter()
        queue.async {
            defer { group.leave() }
            for _ in 0..<10 {
                _ = try? storeB.updateMetadata(id: targetID, notes: .some("from-B"))
            }
        }
        group.wait()

        let merged = try XCTUnwrap(try storeA.loadIndex().entries[targetID])
        XCTAssertTrue(merged.favorite, "storeA favorite update must survive storeB metadata updates")
        XCTAssertEqual(merged.notes, "from-B", "storeB notes update must survive storeA metadata updates")
    }

    func testIndexWriteRefusedWhenExceedingLimit() throws {
        let smallLimit = 2048
        let store = LibraryStore(rootURL: tempRoot, clock: makeClock(), maxIndexBytes: smallLimit)
        let data = try fixtureData("examples/hand-written.nano-preset.json")

        // First preset fits under 2048 bytes
        let saved = try store.savePreset(data: data, metadata: LibraryPresetMetadata(notes: "short"))
        let indexURL = tempRoot.appendingPathComponent("index.json")
        let beforeData = try Data(contentsOf: indexURL)
        XCTAssertLessThanOrEqual(beforeData.count, smallLimit)

        // Updating notes past limit must refuse BEFORE modifying index.json on disk
        let longNotes = String(repeating: "x", count: 1800)
        XCTAssertThrowsError(try store.updateMetadata(id: saved.id, notes: .some(longNotes))) { err in
            if case .oversizeFile(_, let limit)? = err as? LibraryStoreError {
                XCTAssertEqual(limit, smallLimit)
                return
            }
            XCTFail("Expected oversizeFile on index write, got \(err)")
        }
        XCTAssertEqual(try Data(contentsOf: indexURL), beforeData, "Existing index.json must stay intact after refused oversize write")

        // Saving a second preset that pushes index past limit must also refuse without leaving an orphan file
        let presetsBefore = try FileManager.default.contentsOfDirectory(atPath: tempRoot.appendingPathComponent("presets").path)
        XCTAssertThrowsError(try store.savePreset(data: data)) { err in
            if case .oversizeFile(_, let limit)? = err as? LibraryStoreError {
                XCTAssertEqual(limit, smallLimit)
                return
            }
            XCTFail("Expected oversizeFile on savePreset, got \(err)")
        }
        let presetsAfter = try FileManager.default.contentsOfDirectory(atPath: tempRoot.appendingPathComponent("presets").path)
        XCTAssertEqual(presetsAfter.sorted(), presetsBefore.sorted(), "Refused oversize save must not leave an orphan preset file")
        XCTAssertEqual(try Data(contentsOf: indexURL), beforeData)
    }

    func testForcedIDCollisionRetriesWithoutOverwrite() throws {
        final class SeqGen: @unchecked Sendable {
            let lock = NSLock()
            var values = ["deadbeef", "deadbeef", "cafebabe"]
            func next() -> String {
                lock.lock()
                defer { lock.unlock() }
                return values.isEmpty ? "12345678" : values.removeFirst()
            }
        }
        let gen = SeqGen()
        let store = LibraryStore(rootURL: tempRoot, clock: makeClock(), idHexGenerator: { gen.next() })
        let blues = try fixtureData("examples/blues-club.nano-preset.json")
        let hand = try fixtureData("examples/hand-written.nano-preset.json")

        let first = try store.savePreset(data: blues)
        let second = try store.savePreset(data: hand)

        XCTAssertEqual(first.id, "p_deadbeef")
        XCTAssertEqual(second.id, "p_cafebabe")
        XCTAssertEqual(try store.getPreset(id: "p_deadbeef").rawData, blues)
        XCTAssertEqual(try store.getPreset(id: "p_cafebabe").rawData, hand)
    }

    func testStrictOpaqueIDRegex() throws {
        XCTAssertTrue(LibraryStore.isValidPresetID("p_0123abcd"))
        XCTAssertTrue(LibraryStore.isValidPresetID("p_9f2c1a7b"))
        for bad in [
            "p_9F2C1A7B",
            "p_123456",
            "p_1234567890",
            "p_abcd_efg",
            "p_abcd-efg",
            "p_1234567g",
            "p_0123abcd\n",
            "\np_0123abcd",
            "../etc/passwd",
        ] {
            XCTAssertFalse(LibraryStore.isValidPresetID(bad), "Should reject non-strict ID: \(bad.debugDescription)")
        }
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
        for badID in ["../etc/passwd", "p_12", "p_9F2C1A7B", "p_123456", "p_1234567890", "p_abcd_efg", "not_p_prefix", "p_abc/def", "p_abc.def"] {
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
