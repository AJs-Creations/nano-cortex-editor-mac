// Headless unit tests for Phase B: BackupPlan state machine, manifest/recovery validation,
// and LibraryStore backup folder storage / SHA-256 verification / persistent .index.lock.

import CryptoKit
import Foundation
import XCTest
@testable import NanoCore

final class BackupPlanTests: XCTestCase {

    // MARK: - Helpers

    private func makeTempDir() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("nano-backup-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func samplePresetJSON(name: String, includeBypassedUnread: Bool = true, includeExpression: Bool = true) throws -> JSONValue {
        let modelPre1 = try XCTUnwrap(Models.pre1.first { $0.name == "Green 808" })
        let modelPost1 = try XCTUnwrap(Models.post1.first { $0.name == "Chorus 229T" })
        var state = StateDump.parse(StateEncoder.dump(DemoState.demo(), withLists: false))
        state.presetIndex = 0
        state.gateOn = true
        state.gate = GateReduction(percent: 40)
        state.captureName = "Silver Jubilee Ch1"
        state.captureId = String(repeating: "a", count: 64)

        var bPre1 = FXSlotState(model: modelPre1, on: true, preset: 0)
        bPre1.applyRead(modelPre1.defaultWireFloats, preset: 0)
        let bPost1 = FXSlotState(model: modelPost1, on: false, preset: 0) // bypassed, values not read!
        var blocks: [Slot: FXSlotState] = [.pre1: bPre1]
        if includeBypassedUnread { blocks[.post1] = bPost1 }

        let cab = PresetExportSnapshot.CabSnapshot(
            on: true, slot: 1, fromLibrary: false, name: "412 V30",
            mic: "Dynamic 57", position: 3, levelDb: 0, highPassHz: 80, lowPassHz: 9000, toneKnown: true
        )
        let exp: ExpressionAssignments? = includeExpression ? ExpressionAssignments(ranges: [.gain: .init(min: 20, max: 200)]) : nil
        let snap = PresetExportSnapshot(
            presetName: name,
            state: state,
            blocks: blocks,
            cab: cab,
            tempo: 112,
            expression: exp,
            library: Library(
                factoryCaptures: [LibraryCapture(index: 0, hash: String(repeating: "a", count: 64), name: "Silver Jubilee Ch1", type: "amp_head", tags: [], instrument: "guitar", author: "Neural DSP", description: "", corrupted: false)],
                userCaptures: [],
                factoryIRs: [LibraryItem(index: 0, name: "412 V30")],
                userIRs: []
            ),
            backupMode: true
        )
        let out = try PresetExporter.export(snap).get()
        let parsed = try JSONValue.parse(out.data)
        return try XCTUnwrap(parsed["preset"])
    }

    private func sampleValidBackupData(usedPresets: [Int] = [1, 2]) throws -> Data {
        var entries: [Int: BackupPresetEntry] = [:]
        for n in 1...64 {
            if usedPresets.contains(n) {
                let p = try samplePresetJSON(name: "Preset \(n)")
                entries[n] = BackupPresetEntry(number: n, status: .ok, preset: p)
            } else {
                entries[n] = BackupPresetEntry(number: n, status: .empty, preset: nil)
            }
        }
        let doc = BackupPlan.buildDocument(
            appVersion: "1.3.1",
            firmware: "2.3.0",
            exportedAt: Date(timeIntervalSince1970: 1_766_312_130),
            pedal: BackupPedalData(
                footswitches: ["IA": 1, "IB": 2, "IIA": nil, "IIB": nil],
                captureNames: [1: "Silver Jubilee Ch1"],
                irNames: [1: "412 V30"]
            ),
            entries: entries
        )
        XCTAssertTrue(doc.complete)
        XCTAssertTrue(NanoPresetChecker.shared.check(doc.data).ok)
        return doc.data
    }

    // MARK: - 1. Authoritative emptyPresetEntry bytes & pre-flight checks

    func testEmptyPresetEntryBytesIsAuthoritative() {
        XCTAssertTrue(Metadata.isEmptyPresetEntryBytes([0x0A, 0x00, 0x22, 0x04, 0x0A, 0x00, 0x12, 0x00]))
        // Literal preset named "Empty" is NOT emptyPresetEntry!
        XCTAssertFalse(Metadata.isEmptyPresetEntryBytes([0x0A, 0x05, 0x45, 0x6D, 0x70, 0x74, 0x79]))
        XCTAssertFalse(Metadata.isEmptyPresetEntryBytes([]))
    }

    func testPreflightBlocksEveryUnsafeCondition() {
        let base = BackupPreflightInput(
            connected: true,
            busyReason: nil,
            listReady: true,
            dirty: false,
            muteOutput: false,
            originPreset: 2,
            emptyPresets: Set(4...64)
        )

        var disc = base; disc.connected = false
        XCTAssertEqual(BackupPlan.checkPreflight(disc).code, .disconnected)

        var busy = base; busy.busyReason = "Transfer running"
        XCTAssertEqual(BackupPlan.checkPreflight(busy).code, .busy)

        var list = base; list.listReady = false
        XCTAssertEqual(BackupPlan.checkPreflight(list).code, .listUnknown)

        var dirty = base; dirty.dirty = true
        let dirtyRes = BackupPlan.checkPreflight(dirty)
        XCTAssertFalse(dirtyRes.ok)
        XCTAssertEqual(dirtyRes.code, .dirty)
        XCTAssertTrue(dirtyRes.message?.lowercased().contains("save or discard") == true)

        var muteNil = base; muteNil.muteOutput = nil
        XCTAssertEqual(BackupPlan.checkPreflight(muteNil).code, .muteUnreadable)

        var badOrigin = base; badOrigin.originPreset = 0
        XCTAssertEqual(BackupPlan.checkPreflight(badOrigin).code, .listUnknown)

        let ok = BackupPlan.checkPreflight(base)
        XCTAssertTrue(ok.ok)
        XCTAssertEqual(ok.originPreset, 2)
        XCTAssertEqual(ok.originalMuteOutput, false)
        XCTAssertEqual(ok.usedCount, 3)
        XCTAssertEqual(ok.emptyCount, 61)
    }

    func testScanPlanReusesNonEmptyOriginFirstAndSkipsEmpty() {
        let plan = BackupPlan.makeScanPlan(originPreset: 3, emptyPresets: Set([2, 4, 5]).union(6...64))
        XCTAssertFalse(plan.originIsEmpty)
        XCTAssertEqual(plan.usedSlots, [1, 3])
        XCTAssertEqual(plan.scanOrder, [3, 1])

        let emptyOrigin = BackupPlan.makeScanPlan(originPreset: 5, emptyPresets: Set([2, 4, 5]).union(6...64))
        XCTAssertTrue(emptyOrigin.originIsEmpty)
        XCTAssertEqual(emptyOrigin.scanOrder, [1, 3])
    }

    func testIsFreshExactMuteRejectsNonOneAndStale() {
        XCTAssertTrue(BackupPlan.isFreshExactMute(BackupMuteReadResult(ok: true, fresh: true, confirmed: true, reportedRaw: 1, reportedBool: true), wantOn: true))
        XCTAssertTrue(BackupPlan.isFreshExactMute(BackupMuteReadResult(ok: true, fresh: true, confirmed: true, reportedRaw: 0, reportedBool: false), wantOn: false))
        // Nonzero != 1 MUST be rejected!
        XCTAssertFalse(BackupPlan.isFreshExactMute(BackupMuteReadResult(ok: true, fresh: true, confirmed: true, reportedRaw: 2, reportedBool: true), wantOn: true))
        XCTAssertFalse(BackupPlan.isFreshExactMute(BackupMuteReadResult(ok: true, fresh: true, confirmed: true, reportedRaw: 255, reportedBool: true), wantOn: true))
        // Stale / cached replies MUST be rejected!
        XCTAssertFalse(BackupPlan.isFreshExactMute(BackupMuteReadResult(ok: true, fresh: false, confirmed: true, reportedRaw: 1, reportedBool: true), wantOn: true))
        XCTAssertFalse(BackupPlan.isFreshConfirmedOff(BackupMuteReadResult(ok: false, fresh: false, confirmed: false, reportedRaw: 0, reportedBool: false)))
        XCTAssertTrue(BackupPlan.isFreshConfirmedOff(BackupMuteReadResult(ok: false, fresh: true, confirmed: false, reportedRaw: 0, reportedBool: false)))
    }

    // MARK: - 2. LibraryStore backup storage, shape validation, SHA-256, and flock

    func testBackupIDValidationAndConfinement() throws {
        XCTAssertTrue(BackupManifestValidator.isValidBackupID("2026-12-21-101530"))
        XCTAssertTrue(BackupManifestValidator.isValidBackupID("2026-12-21-101530-01"))
        XCTAssertFalse(BackupManifestValidator.isValidBackupID("../2026-12-21-101530"))
        XCTAssertFalse(BackupManifestValidator.isValidBackupID("2026-12-21-101530/.."))
        XCTAssertFalse(BackupManifestValidator.isValidBackupID("2026-12-21-101530\n"))
        XCTAssertFalse(BackupManifestValidator.isValidBackupID("arbitrary"))

        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = LibraryStore(rootURL: dir)

        XCTAssertThrowsError(try store.getBackup(backupId: "../escape")) { err in
            XCTAssertEqual(err as? LibraryStoreError, .invalidBackupID("../escape"))
        }
        XCTAssertThrowsError(try store.saveBackup(backupId: "../../evil", backupData: Data())) { err in
            XCTAssertEqual(err as? LibraryStoreError, .invalidBackupID("../../evil"))
        }
    }

    func testManifestShapeValidationRejectsEmptyObjectAndCorruptJSONBeforeOverwrite() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = LibraryStore(rootURL: dir)
        let backupData = try sampleValidBackupData()

        let created = try store.createBackup(startedAt: Date(timeIntervalSince1970: 1_766_312_130))
        let manifestURL = dir.appendingPathComponent("backups/\(created.backupId)/manifest.json")

        // 1. Overwrite manifest.json with `{}` — MUST NOT default to inProgress: true or allow overwrite!
        try Data("{}".utf8).write(to: manifestURL)
        XCTAssertThrowsError(try store.saveBackup(backupId: created.backupId, backupData: backupData)) { err in
            guard case .invalidManifest = err as? LibraryStoreError else {
                return XCTFail("Expected invalidManifest, got \(err)")
            }
        }
        // `backup.nano-backup.json` must NOT have been written!
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("backups/\(created.backupId)/backup.nano-backup.json").path))

        // 2. Overwrite manifest.json with malformed JSON — MUST refuse overwrite!
        try Data("{bad json".utf8).write(to: manifestURL)
        XCTAssertThrowsError(try store.saveBackup(backupId: created.backupId, backupData: backupData)) { err in
            guard case .invalidManifest = err as? LibraryStoreError else {
                return XCTFail("Expected invalidManifest, got \(err)")
            }
        }

        // 3. Mismatched state/inProgress (state: "complete", inProgress: true) — MUST refuse!
        let badShape = #"{"schemaVersion":1,"backupId":"\#(created.backupId)","state":"complete","inProgress":true}"#
        try Data(badShape.utf8).write(to: manifestURL)
        XCTAssertThrowsError(try store.saveBackup(backupId: created.backupId, backupData: backupData)) { err in
            guard case .invalidManifest = err as? LibraryStoreError else {
                return XCTFail("Expected invalidManifest, got \(err)")
            }
        }
    }

    func testBackupStorageSHA256ConsistencyVerificationAndFinalizedGuard() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = LibraryStore(rootURL: dir)
        let backupData = try sampleValidBackupData()

        let c1 = try store.createBackup(startedAt: Date(timeIntervalSince1970: 1_766_312_130))
        let c2 = try store.createBackup(startedAt: Date(timeIntervalSince1970: 1_766_312_130))
        XCTAssertNotEqual(c1.backupId, c2.backupId)

        // Backup-only save MUST keep manifest.backupSha256 strictly consistent!
        let saved1 = try store.saveBackup(backupId: c1.backupId, backupData: backupData)
        XCTAssertNotNil(saved1.sha256)
        XCTAssertEqual(saved1.manifest?.backupSha256, saved1.sha256)

        // Reading backup succeeds and verifies SHA-256
        let rec = try store.getBackup(backupId: c1.backupId)
        XCTAssertEqual(rec.backupId, c1.backupId)
        XCTAssertEqual(rec.manifest.backupSha256, saved1.sha256)

        // Finalize c1
        var fin = try XCTUnwrap(saved1.manifest)
        fin.state = .complete
        fin.inProgress = false
        fin.incomplete = false
        fin.finishedAt = "2026-12-21T10:16:00Z"
        _ = try store.saveBackup(backupId: c1.backupId, backupData: backupData, manifest: fin, interruptedMarker: .clear)

        // Finalized folder MUST refuse overwrite!
        XCTAssertThrowsError(try store.saveBackup(backupId: c1.backupId, backupData: backupData)) { err in
            XCTAssertEqual(err as? LibraryStoreError, .backupFinalized(c1.backupId))
        }

        // Tampering backup.nano-backup.json MUST fail SHA-256 integrity check!
        let backupURL = dir.appendingPathComponent("backups/\(c1.backupId)/backup.nano-backup.json")
        var tampered = try Data(contentsOf: backupURL)
        tampered.append(contentsOf: " \n".utf8)
        try tampered.write(to: backupURL)
        XCTAssertThrowsError(try store.getBackup(backupId: c1.backupId)) { err in
            XCTAssertEqual(err as? LibraryStoreError, .integrityMismatch(c1.backupId))
        }

        // Corrupting manifest.json MUST flag invalidManifest cleanly instead of skipping SHA-256 check!
        let manifestURL = dir.appendingPathComponent("backups/\(c1.backupId)/manifest.json")
        try Data("{\"broken\":true}".utf8).write(to: manifestURL)
        XCTAssertThrowsError(try store.getBackup(backupId: c1.backupId)) { err in
            guard case .invalidManifest = err as? LibraryStoreError else {
                return XCTFail("Expected invalidManifest, got \(err)")
            }
        }
        // listBackups also flags manifestValid == false cleanly
        let list = try store.listBackups()
        let c1Item = try XCTUnwrap(list.first { $0.backupId == c1.backupId })
        XCTAssertFalse(c1Item.manifestValid)
        XCTAssertNotNil(c1Item.manifestError)
    }

    func testBackupStorageRejectsPrivacyAndCaptureViolations() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = LibraryStore(rootURL: dir)
        let created = try store.createBackup(startedAt: Date(timeIntervalSince1970: 1_766_312_130))

        // Serial number leak inside backup JSON
        var str = String(decoding: try sampleValidBackupData(), as: UTF8.self)
        str = str.replacingOccurrences(of: "Preset 1", with: "NP00AM279 Rig")
        XCTAssertThrowsError(try store.saveBackup(backupId: created.backupId, backupData: Data(str.utf8))) { err in
            guard case .privacyViolation = err as? LibraryStoreError else {
                return XCTFail("Expected privacyViolation, got \(err)")
            }
        }

        // Capture extension reference inside backup JSON
        var cnsStr = String(decoding: try sampleValidBackupData(), as: UTF8.self)
        cnsStr = cnsStr.replacingOccurrences(of: "Preset 1", with: "amp.cns")
        XCTAssertThrowsError(try store.saveBackup(backupId: created.backupId, backupData: Data(cnsStr.utf8))) { err in
            guard case .captureFileRejected = err as? LibraryStoreError else {
                return XCTFail("Expected captureFileRejected, got \(err)")
            }
        }
    }

    func testInterruptedMarkerPreservesNilOriginalMuteOutput() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = LibraryStore(rootURL: dir)
        let created = try store.createBackup(startedAt: Date(timeIntervalSince1970: 1_766_312_130))

        let markerURL = dir.appendingPathComponent("backups/interrupted-backup.json")
        let unknownMuteJSON = """
        {
          "schemaVersion": 1,
          "backupId": "\(created.backupId)",
          "state": "interrupted",
          "startedAt": "2026-12-21T10:15:30Z",
          "updatedAt": "2026-12-21T10:15:35Z",
          "originPreset": 2,
          "originalMuteOutput": null,
          "muteWasForcedOn": true,
          "muteRestored": false
        }
        """
        try Data(unknownMuteJSON.utf8).write(to: markerURL)

        let marker = try XCTUnwrap(store.interruptedBackup())
        XCTAssertEqual(marker.backupId, created.backupId)
        XCTAssertNil(marker.originalMuteOutput, "Unknown originalMuteOutput MUST stay nil, never default to false!")
    }

    // MARK: - 3. Headless BackupRunner state machine invariants

    private final class MockEnv: BackupEnvironment, @unchecked Sendable {
        let store: LibraryStore
        var usedPresets: [Int]
        var names: [Int: String]
        var originPreset: Int
        var currentPreset: Int
        var connected = true
        var muteOutput: Bool
        var freshMuteResult: BackupMuteReadResult?
        var setMuteOnResult: BackupMuteReadResult?
        var setMuteOffResult: BackupMuteReadResult?
        var failOriginRestore = false
        var failCheckpointOnSaveCall: Int? = nil
        var disconnectAfterScans: Int? = nil
        var hiddenLeftoverSlots: Set<Int> = []
        var samplePresetBuilder: (Int, String) throws -> JSONValue

        var trace: [String] = []
        var switchedPresets: [Int] = []
        var completedScans = 0
        var backupSaveCalls = 0
        var cancelAfterScanCount: Int? = nil
        var cancelFlag = false

        init(
            store: LibraryStore,
            usedPresets: [Int] = [1, 2, 3],
            names: [Int: String] = [1: "Clean One", 2: "Lead Two", 3: "Empty"],
            originPreset: Int = 2,
            initialMute: Bool = false,
            samplePresetBuilder: @escaping (Int, String) throws -> JSONValue
        ) {
            self.store = store
            self.usedPresets = usedPresets
            self.names = names
            self.originPreset = originPreset
            self.currentPreset = originPreset
            self.muteOutput = initialMute
            self.samplePresetBuilder = samplePresetBuilder
        }

        private var emptySet: Set<Int> {
            Set((1...64).filter { !usedPresets.contains($0) })
        }

        func preflightInput() async -> BackupPreflightInput {
            BackupPreflightInput(
                connected: connected,
                busyReason: nil,
                listReady: true,
                dirty: false,
                muteOutput: muteOutput,
                originPreset: originPreset,
                emptyPresets: emptySet
            )
        }
        func isStillConnected() async -> Bool { connected }
        func isListStillValid(token: Int) async -> Bool { connected && token == 1 }
        func isMuteConfirmedOn() async -> Bool { connected && (muteOutput || (freshMuteResult?.reportedRaw == 1)) }
        var dirty = false
        func isDirty() async -> Bool { dirty }
        func preSwitchSafetyCheck(expectedOrigin: Int, timeout: TimeInterval) async -> BackupPreSwitchCheckResult {
            BackupPreSwitchCheckResult(ok: connected && !dirty && currentPreset == expectedOrigin)
        }
        func currentPresetNumber() async -> Int { currentPreset }
        func appVersion() async -> String? { "1.3.1" }
        func stopAudition() async -> Bool { true }

        func readFreshListAndLibrary(timeout: TimeInterval) async -> BackupListAndLibraryResult {
            trace.append("read-list-and-library")
            return BackupListAndLibraryResult(
                ok: true,
                presetCount: 64,
                captureSlotCount: 25,
                cabSlotCount: 5,
                emptyPresets: emptySet,
                presetNames: names,
                pedal: BackupPedalData(
                    footswitches: ["IA": 1, "IB": 2, "IIA": 3, "IIB": nil],
                    captureNames: [1: "Silver Jubilee Ch1"],
                    irNames: [1: "412 V30"]
                ),
                firmware: "2.3.0",
                listToken: 1
            )
        }

        func readFreshMuteOutput(timeout: TimeInterval, retries: Int) async -> BackupMuteReadResult {
            trace.append("mute:read-fresh")
            if let override = freshMuteResult { return override }
            return BackupMuteReadResult(
                ok: true, fresh: true, confirmed: true,
                reportedRaw: muteOutput ? 1 : 0, reportedBool: muteOutput
            )
        }

        func setAndConfirmMuteOutput(_ on: Bool, timeout: TimeInterval, retries: Int) async -> BackupMuteReadResult {
            trace.append(on ? "mute:on" : "mute:off")
            if on, let override = setMuteOnResult { return override }
            if !on, let override = setMuteOffResult { return override }
            muteOutput = on
            return BackupMuteReadResult(
                ok: true, fresh: true, confirmed: true,
                reportedRaw: on ? 1 : 0, reportedBool: on
            )
        }

        func loadAndSettlePreset(_ number: Int, timeout: TimeInterval, retries: Int, originRestore: Bool) async -> BackupPresetReadResult {
            trace.append((originRestore ? "restore-origin:" : "switch:") + "\(number)")
            switchedPresets.append(number)
            if hiddenLeftoverSlots.contains(number) {
                XCTFail("BUG: empty slot \(number) with hidden leftovers must NEVER be loaded!")
            }
            if originRestore && failOriginRestore {
                return BackupPresetReadResult(ok: false, error: "Origin preset \(number) failed to reload.")
            }
            currentPreset = number
            if !originRestore {
                completedScans += 1
                if let c = cancelAfterScanCount, completedScans >= c { cancelFlag = true }
                if let d = disconnectAfterScans, completedScans >= d {
                    connected = false
                    return BackupPresetReadResult(ok: false, error: "Pedal disconnected.")
                }
            }
            return BackupPresetReadResult(ok: true)
        }

        func settleCurrentPreset(_ number: Int, timeout: TimeInterval, retries: Int) async -> BackupPresetReadResult {
            trace.append("settle:\(number)")
            completedScans += 1
            if let c = cancelAfterScanCount, completedScans >= c { cancelFlag = true }
            if let d = disconnectAfterScans, completedScans >= d {
                connected = false
                return BackupPresetReadResult(ok: false, error: "Pedal disconnected.")
            }
            return BackupPresetReadResult(ok: true)
        }

        func serializeCurrentPreset(_ number: Int) async -> BackupSerializedPreset {
            do {
                let p = try samplePresetBuilder(number, names[number] ?? "Preset \(number)")
                return BackupSerializedPreset(
                    ok: true,
                    presetJSON: p,
                    status: .ok,
                    bypassedUnreadSlots: ["post1"],
                    cabSlotMic: (1, BackupCabMicInfo(mic: "Dynamic 57", position: 3))
                )
            } catch {
                return BackupSerializedPreset(ok: false, error: error.localizedDescription)
            }
        }

        func createBackupStorage(startedAt: Date, manifest: BackupManifest) async throws -> BackupStorageCreateResult {
            let res = try store.createBackup(startedAt: startedAt, manifest: manifest)
            return BackupStorageCreateResult(ok: true, backupId: res.backupId, manifest: res.manifest)
        }

        func saveBackupStorage(backupId: String, backupData: Data?, manifest: BackupManifest?, marker: BackupMarkerUpdate) async throws -> BackupStorageSaveResult {
            if backupData != nil {
                backupSaveCalls += 1
                if let target = failCheckpointOnSaveCall, backupSaveCalls == target {
                    return BackupStorageSaveResult(ok: false, error: "Simulated checkpoint failure")
                }
            }
            let res = try store.saveBackup(backupId: backupId, backupData: backupData, manifest: manifest, interruptedMarker: marker)
            return BackupStorageSaveResult(ok: true, bytes: res.bytes, sha256: res.sha256, manifest: res.manifest)
        }
    }

    func testRunnerHappyPathExactWireOrderOriginFirstEmptyNamePreserved() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = LibraryStore(rootURL: dir)
        let env = MockEnv(store: store) { _, name in try self.samplePresetJSON(name: name) }
        env.hiddenLeftoverSlots = Set(4...64)

        let res = await BackupRunner.run(env: env)
        XCTAssertTrue(res.ok)
        XCTAssertEqual(res.phase, .done)
        XCTAssertTrue(res.complete)
        XCTAssertEqual(res.counts, BackupCounts(ok: 3, empty: 61, partial: 0, failed: 0))
        XCTAssertEqual(env.trace, [
            "read-list-and-library",
            "mute:read-fresh",
            "mute:on",
            "settle:2",
            "switch:1",
            "switch:3",
            "restore-origin:2",
            "mute:off",
        ])
        XCTAssertFalse(env.muteOutput)
        XCTAssertEqual(env.currentPreset, 2)
        XCTAssertNil(try store.interruptedBackup())

        let id = try XCTUnwrap(res.backupId)
        let record = try store.getBackup(backupId: id)
        XCTAssertEqual(record.backup["complete"]?.boolValue, true)
        // Preset 3 literally named "Empty" is backed up as status: "ok"!
        let p3 = record.backup["presets"]?.arrayValue?[2]
        XCTAssertEqual(p3?["status"]?.stringValue, "ok")
        XCTAssertEqual(p3?["preset"]?["name"]?.stringValue, "Empty")
        // Bypassed unread slot recorded transparently in manifest
        XCTAssertEqual(res.bypassedUnreadSlots.count, 3)
    }

    func testRunnerCachedMuteOnStillRequiresFreshConfirmAndHandlesStaleCache() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = LibraryStore(rootURL: dir)

        // Case 1: Cached ON, fresh read returns raw 2 (nonzero != 1) -> abort with ZERO switches!
        let envBadRaw = MockEnv(store: store, initialMute: true) { _, name in try self.samplePresetJSON(name: name) }
        envBadRaw.freshMuteResult = BackupMuteReadResult(ok: true, fresh: true, confirmed: true, reportedRaw: 2, reportedBool: true)
        let rBad = await BackupRunner.run(env: envBadRaw)
        XCTAssertFalse(rBad.ok)
        XCTAssertEqual(rBad.code, "mute_unconfirmed")
        XCTAssertFalse(rBad.switchedAny)
        XCTAssertTrue(envBadRaw.switchedPresets.isEmpty)

        // Case 2: Cached ON was stale (fresh read returns raw 0) -> turns Mute ON and restores OFF afterward!
        let envStale = MockEnv(store: store, initialMute: true) { _, name in try self.samplePresetJSON(name: name) }
        envStale.freshMuteResult = BackupMuteReadResult(ok: true, fresh: true, confirmed: true, reportedRaw: 0, reportedBool: false)
        let rStale = await BackupRunner.run(env: envStale)
        XCTAssertTrue(rStale.ok)
        XCTAssertEqual(envStale.trace.prefix(3), ["read-list-and-library", "mute:read-fresh", "mute:on"])
        XCTAssertEqual(envStale.trace.last, "mute:off")
        XCTAssertEqual(rStale.originalMuteOutput, false)
        XCTAssertTrue(rStale.muteRestored)
    }

    func testRunnerUnconfirmedMuteOnKeepsRecoveryMarkerWhenNotFreshOff() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = LibraryStore(rootURL: dir)
        let env = MockEnv(store: store, initialMute: false) { _, name in try self.samplePresetJSON(name: name) }
        // Dropped retry reply with stale OFF -> fresh == false MUST keep recovery marker!
        env.setMuteOnResult = BackupMuteReadResult(
            ok: false, fresh: false, confirmed: false,
            reportedRaw: nil, reportedBool: false, error: "Dropped retry reply"
        )
        let res = await BackupRunner.run(env: env)
        XCTAssertFalse(res.ok)
        XCTAssertEqual(res.code, "mute_unconfirmed")
        XCTAssertFalse(res.switchedAny)
        XCTAssertTrue(env.switchedPresets.isEmpty)
        let marker = try XCTUnwrap(store.interruptedBackup())
        XCTAssertEqual(marker.state, .muteUnrestored)
        XCTAssertTrue(marker.muteWasForcedOn)
        XCTAssertFalse(marker.muteRestored)
    }

    func testRunnerCheckpointSaveFailureStillRestoresOriginAndMute() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = LibraryStore(rootURL: dir)
        let env = MockEnv(store: store, usedPresets: [1, 2, 3, 4, 5], originPreset: 2, initialMute: false) { _, name in
            try self.samplePresetJSON(name: name)
        }
        env.failCheckpointOnSaveCall = 1

        let res = await BackupRunner.run(env: env, timing: BackupTiming(checkpointEvery: 2))
        XCTAssertFalse(res.ok)
        XCTAssertEqual(res.phase, .failed)
        XCTAssertEqual(res.code, "storage_write_failed")
        // Pedal cleanup MUST still have run!
        XCTAssertEqual(env.currentPreset, 2)
        XCTAssertFalse(env.muteOutput)
        XCTAssertTrue(res.originRestored)
        XCTAssertTrue(res.muteRestored)
        XCTAssertTrue(env.trace.contains("restore-origin:2"))
        XCTAssertTrue(env.trace.contains("mute:off"))
        XCTAssertNil(try store.interruptedBackup())
    }

    func testRunnerEmptyOriginIsNeverReloadedAndFailedOriginKeepsMuteOn() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = LibraryStore(rootURL: dir)

        // 1. Empty origin: skip reloading empty origin, still restore Mute OFF
        let envEmptyOrig = MockEnv(store: store, usedPresets: [1, 2], originPreset: 10, initialMute: false) { _, name in
            try self.samplePresetJSON(name: name)
        }
        envEmptyOrig.hiddenLeftoverSlots = [10]
        let r1 = await BackupRunner.run(env: envEmptyOrig)
        XCTAssertTrue(r1.ok)
        XCTAssertTrue(r1.originSkippedEmpty)
        XCTAssertTrue(r1.muteRestored)
        XCTAssertFalse(envEmptyOrig.switchedPresets.contains(10))
        XCTAssertFalse(envEmptyOrig.muteOutput)

        // 2. Non-empty origin restore failure: DO NOT unmute, keep recovery marker active, ok == false!
        let envFailOrig = MockEnv(store: store, usedPresets: [1, 2], originPreset: 2, initialMute: false) { _, name in
            try self.samplePresetJSON(name: name)
        }
        envFailOrig.failOriginRestore = true
        let r2 = await BackupRunner.run(env: envFailOrig)
        XCTAssertFalse(r2.ok)
        XCTAssertEqual(r2.phase, .partial)
        XCTAssertEqual(r2.code, "origin_restore_failed")
        XCTAssertFalse(r2.originRestored)
        XCTAssertFalse(r2.muteRestored)
        XCTAssertTrue(envFailOrig.muteOutput, "Mute MUST stay ON when origin restore failed!")
        XCTAssertFalse(envFailOrig.trace.contains("mute:off"))
        let marker = try XCTUnwrap(store.interruptedBackup())
        XCTAssertEqual(marker.state, .muteUnrestored)
    }

    func testRunnerCancelAndDisconnectRecovery() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = LibraryStore(rootURL: dir)

        // 1. Cancel after 1 preset
        let envCancel = MockEnv(store: store, usedPresets: [1, 2, 3], originPreset: 2, initialMute: false) { _, name in
            try self.samplePresetJSON(name: name)
        }
        envCancel.cancelAfterScanCount = 1
        let rCancel = await BackupRunner.run(env: envCancel, isCancelRequested: { envCancel.cancelFlag })
        XCTAssertFalse(rCancel.ok)
        XCTAssertEqual(rCancel.phase, .cancelled)
        XCTAssertFalse(rCancel.complete)
        XCTAssertTrue(rCancel.muteRestored)
        XCTAssertFalse(envCancel.muteOutput)
        XCTAssertNil(try store.interruptedBackup())

        // 2. Disconnect mid-backup
        let envDisc = MockEnv(store: store, usedPresets: [1, 2, 3], originPreset: 2, initialMute: false) { _, name in
            try self.samplePresetJSON(name: name)
        }
        envDisc.disconnectAfterScans = 2
        let rDisc = await BackupRunner.run(env: envDisc)
        XCTAssertFalse(rDisc.ok)
        XCTAssertEqual(rDisc.phase, .interrupted)
        XCTAssertFalse(rDisc.muteRestored)
        let marker = try XCTUnwrap(store.interruptedBackup())
        XCTAssertEqual(marker.state, .interrupted)
        XCTAssertEqual(marker.originalMuteOutput, false)
        XCTAssertTrue(marker.muteWasForcedOn)
    }

    // MARK: - 4. Astra Review Regression Tests (P1 #4, #5, #6)

    /// P1 (4): Stale cached OFF must NOT unmute an originally muted pedal — always read fresh mute first!
    func testP1_4_StaleCachedOffDoesNotUnmuteOriginallyMutedPedal() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = LibraryStore(rootURL: dir)
        let env = MockEnv(store: store, usedPresets: [1, 2], originPreset: 2, initialMute: false) { _, name in
            try self.samplePresetJSON(name: name)
        }
        // Cache says OFF (initialMute: false), but pedal hardware is ACTUALLY muted ON (fresh type 66 field 16 === 1)!
        env.freshMuteResult = BackupMuteReadResult(
            ok: true, fresh: true, confirmed: true, reportedRaw: 1, reportedBool: true
        )

        let res = await BackupRunner.run(env: env)
        XCTAssertTrue(res.ok)
        XCTAssertTrue(env.trace.contains("mute:read-fresh"), "Must perform fresh pre-backup mute read even when cached mute is OFF")
        XCTAssertFalse(env.trace.contains("mute:off"), "Must NEVER unmute a pedal that was actually muted ON!")
        XCTAssertEqual(res.originalMuteOutput, true)
        XCTAssertFalse(res.muteWasForcedOn)
    }

    /// P1 (5): A later backup run MUST NOT clear or overwrite an earlier unresolved recovery marker!
    func testP1_5_LaterRunDoesNotClearEarlierUnresolvedRecoveryMarker() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = LibraryStore(rootURL: dir)
        let backupData = try sampleValidBackupData()

        let b1 = try store.createBackup(startedAt: Date(timeIntervalSince1970: 1_766_312_130))
        let unresolved = BackupInterruptedMarker(
            backupId: b1.backupId,
            state: .muteUnrestored,
            startedAt: "2026-12-21T10:15:30Z",
            updatedAt: "2026-12-21T10:15:35Z",
            originPreset: 2,
            originalMuteOutput: false,
            muteConfirmed: true,
            muteWasForcedOn: true,
            muteRestored: false,
            reason: "Earlier run failed to restore Mute OFF"
        )
        _ = try store.saveBackup(backupId: b1.backupId, manifest: b1.manifest, interruptedMarker: .set(unresolved))

        // A second backup folder B2 trying to clear or overwrite B1's unresolved recovery marker MUST NOT remove B1's marker!
        let b2 = try store.createBackup(startedAt: Date(timeIntervalSince1970: 1_766_312_131))
        var b2Manifest = b2.manifest
        b2Manifest.state = .complete
        b2Manifest.inProgress = false
        b2Manifest.incomplete = false
        _ = try? store.saveBackup(backupId: b2.backupId, backupData: backupData, manifest: b2Manifest, interruptedMarker: .clear)

        let stillThere = try store.interruptedBackup()
        XCTAssertEqual(stillThere?.backupId, b1.backupId, "B2 must NEVER clear B1's unresolved recovery marker!")
        XCTAssertEqual(stillThere?.state, .muteUnrestored)
    }

    /// P1 (6a): Manifest-only update MUST verify existing backup JSON SHA-256 instead of blessing tampered bytes!
    func testP1_6_ManifestOnlySaveRejectsTamperedBackupInsteadOfBlessingHash() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = LibraryStore(rootURL: dir)
        let backupData = try sampleValidBackupData()

        let created = try store.createBackup(startedAt: Date(timeIntervalSince1970: 1_766_312_130))
        let saved = try store.saveBackup(backupId: created.backupId, backupData: backupData)
        let origSHA = try XCTUnwrap(saved.sha256)

        // Tamper with backup.nano-backup.json on disk
        let backupURL = dir.appendingPathComponent("backups/\(created.backupId)/backup.nano-backup.json")
        var tampered = try Data(contentsOf: backupURL)
        tampered.append(contentsOf: " \n".utf8)
        try tampered.write(to: backupURL)

        // Manifest-only save MUST throw integrityMismatch instead of recomputing and blessing the tampered hash!
        var nextManifest = try XCTUnwrap(saved.manifest)
        nextManifest.lastCompletedPreset = 2
        XCTAssertThrowsError(try store.saveBackup(backupId: created.backupId, backupData: nil, manifest: nextManifest)) { err in
            XCTAssertEqual(err as? LibraryStoreError, .integrityMismatch(created.backupId))
        }

        // Manifest on disk must STILL hold original SHA, not tampered SHA
        let manifestData = try Data(contentsOf: dir.appendingPathComponent("backups/\(created.backupId)/manifest.json"))
        let manifestJSON = try JSONValue.parse(manifestData)
        XCTAssertEqual(manifestJSON["backupSha256"]?.stringValue, origSHA)
    }

    /// P1 (6b): If the second rename (manifest.json) fails after backup.nano-backup.json rename, rollback keeps files hash-consistent!
    func testP1_6_FailedManifestRenameRollsBackBackupFileToStayHashConsistent() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = LibraryStore(rootURL: dir)
        let v1Data = try sampleValidBackupData(usedPresets: [1])
        let v2Data = try sampleValidBackupData(usedPresets: [1, 2])

        let created = try store.createBackup(startedAt: Date(timeIntervalSince1970: 1_766_312_130))
        let savedV1 = try store.saveBackup(backupId: created.backupId, backupData: v1Data)
        let shaV1 = try XCTUnwrap(savedV1.sha256)

        // Fail right before manifest.json rename on v2 save!
        store.onBeforeBackupManifestRename = {
            throw LibraryStoreError.ioError("Simulated second rename failure")
        }
        XCTAssertThrowsError(try store.saveBackup(backupId: created.backupId, backupData: v2Data))
        store.onBeforeBackupManifestRename = nil

        // Backup on disk MUST still match manifest.json's shaV1 (no stale hash mismatch!)
        let rec = try store.getBackup(backupId: created.backupId)
        XCTAssertEqual(rec.manifest.backupSha256, shaV1)
        XCTAssertEqual(rec.rawData, v1Data)
    }

    // MARK: - 5. Astra Round-2 Regression Tests (P1 #3, #4, #5)

    /// Round-2 P1 (3): Stale cached OFF MUST NOT be persisted into manifest.json before fresh ON readback completes!
    func testR2_P1_3_StaleCachedOffIsNotPersistedBeforeFreshMuteRead() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = LibraryStore(rootURL: dir)

        // Capture the initial manifest written by createBackupStorage (before readFreshMuteOutput completes!)
        // AND the manifest persisted when readFreshMuteOutput fails!
        final class CapturingEnv: BackupEnvironment, @unchecked Sendable {
            let inner: MockEnv
            var createdManifests: [BackupManifest] = []
            var savedManifests: [BackupManifest] = []
            init(inner: MockEnv) { self.inner = inner }
            func preflightInput() async -> BackupPreflightInput { await inner.preflightInput() }
            func isStillConnected() async -> Bool { await inner.isStillConnected() }
            func isListStillValid(token: Int) async -> Bool { await inner.isListStillValid(token: token) }
            func isMuteConfirmedOn() async -> Bool { await inner.isMuteConfirmedOn() }
            func isDirty() async -> Bool { await inner.isDirty() }
            func preSwitchSafetyCheck(expectedOrigin: Int, timeout: TimeInterval) async -> BackupPreSwitchCheckResult {
                await inner.preSwitchSafetyCheck(expectedOrigin: expectedOrigin, timeout: timeout)
            }
            func currentPresetNumber() async -> Int { await inner.currentPresetNumber() }
            func appVersion() async -> String? { await inner.appVersion() }
            func stopAudition() async -> Bool { await inner.stopAudition() }
            func readFreshListAndLibrary(timeout: TimeInterval) async -> BackupListAndLibraryResult {
                await inner.readFreshListAndLibrary(timeout: timeout)
            }
            func readFreshMuteOutput(timeout: TimeInterval, retries: Int) async -> BackupMuteReadResult {
                await inner.readFreshMuteOutput(timeout: timeout, retries: retries)
            }
            func setAndConfirmMuteOutput(_ on: Bool, timeout: TimeInterval, retries: Int) async -> BackupMuteReadResult {
                await inner.setAndConfirmMuteOutput(on, timeout: timeout, retries: retries)
            }
            func loadAndSettlePreset(_ number: Int, timeout: TimeInterval, retries: Int, originRestore: Bool) async -> BackupPresetReadResult {
                await inner.loadAndSettlePreset(number, timeout: timeout, retries: retries, originRestore: originRestore)
            }
            func settleCurrentPreset(_ number: Int, timeout: TimeInterval, retries: Int) async -> BackupPresetReadResult {
                await inner.settleCurrentPreset(number, timeout: timeout, retries: retries)
            }
            func serializeCurrentPreset(_ number: Int) async -> BackupSerializedPreset {
                await inner.serializeCurrentPreset(number)
            }
            func createBackupStorage(startedAt: Date, manifest: BackupManifest) async throws -> BackupStorageCreateResult {
                createdManifests.append(manifest)
                return try await inner.createBackupStorage(startedAt: startedAt, manifest: manifest)
            }
            func saveBackupStorage(backupId: String, backupData: Data?, manifest: BackupManifest?, marker: BackupMarkerUpdate) async throws -> BackupStorageSaveResult {
                if let manifest { savedManifests.append(manifest) }
                return try await inner.saveBackupStorage(backupId: backupId, backupData: backupData, manifest: manifest, marker: marker)
            }
        }

        // Case A: Cached mute is stale OFF (`initialMute: false`), while fresh read fails (timeout / crash window).
        let baseA = MockEnv(store: store, usedPresets: [1, 2], originPreset: 2, initialMute: false) { _, name in
            try self.samplePresetJSON(name: name)
        }
        baseA.freshMuteResult = BackupMuteReadResult(ok: false, fresh: false, confirmed: false, error: "Timed out")
        let envA = CapturingEnv(inner: baseA)

        let resA = await BackupRunner.run(env: envA)
        XCTAssertFalse(resA.ok)
        XCTAssertEqual(resA.code, "mute_unconfirmed")
        // Neither the pre-read initial manifest nor the failed manifest may persist stale cached `false`!
        let createdA = try XCTUnwrap(envA.createdManifests.first)
        XCTAssertNil(createdA.originalMuteOutput, "Initial manifest before fresh mute read MUST persist originalMuteOutput: nil, never stale cached OFF!")
        for m in envA.savedManifests {
            XCTAssertNil(m.originalMuteOutput, "Failed manifest when fresh mute read failed MUST persist originalMuteOutput: nil!")
        }

        // Case B: Cached mute is stale OFF (`initialMute: false`), while fresh read discovers pedal is actually muted ON (`raw == 1`).
        let baseB = MockEnv(store: store, usedPresets: [1, 2], originPreset: 2, initialMute: false) { _, name in
            try self.samplePresetJSON(name: name)
        }
        baseB.freshMuteResult = BackupMuteReadResult(ok: true, fresh: true, confirmed: true, reportedRaw: 1, reportedBool: true)
        let envB = CapturingEnv(inner: baseB)

        let resB = await BackupRunner.run(env: envB)
        XCTAssertTrue(resB.ok)
        XCTAssertEqual(resB.originalMuteOutput, true)
        XCTAssertFalse(resB.muteWasForcedOn)
        let createdB = try XCTUnwrap(envB.createdManifests.first)
        XCTAssertNil(createdB.originalMuteOutput, "Pre-read manifest MUST have originalMuteOutput: nil even when fresh read later returns ON!")
        XCTAssertFalse(envB.savedManifests.contains { $0.originalMuteOutput == false }, "Stale cached OFF must NEVER be persisted in any manifest!")
        XCTAssertTrue(envB.savedManifests.contains { $0.originalMuteOutput == true }, "Freshly confirmed ON must be persisted in manifest!")
    }

    /// Round-2 P1 (4): Stale banner A calling clearInterruptedBackup(backupId: A) MUST NOT delete newer marker B!
    func testR2_P1_4_StaleBannerAClearDoesNotDeleteNewerMarkerB() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = LibraryStore(rootURL: dir)

        let bA = try store.createBackup(startedAt: Date(timeIntervalSince1970: 1_766_312_100))
        let bB = try store.createBackup(startedAt: Date(timeIntervalSince1970: 1_766_312_200))
        let markerB = BackupInterruptedMarker(
            backupId: bB.backupId,
            state: .muteUnrestored,
            startedAt: "2026-12-21T10:16:40Z",
            updatedAt: "2026-12-21T10:16:45Z",
            originPreset: 3,
            originalMuteOutput: false,
            muteConfirmed: true,
            muteWasForcedOn: true,
            muteRestored: false,
            reason: "Newer interrupted run B"
        )
        _ = try store.saveBackup(backupId: bB.backupId, manifest: bB.manifest, interruptedMarker: .set(markerB))

        // Stale banner A tries to dismiss/clear with backupId A -> MUST be a safe no-op for marker B!
        try store.clearInterruptedBackup(backupId: bA.backupId, dismissed: true)

        let active = try store.interruptedBackup()
        XCTAssertEqual(active?.backupId, bB.backupId, "Clearing stale banner A MUST NOT delete newer marker B!")
        XCTAssertEqual(active?.state, .muteUnrestored)

        // Verify backups/interrupted-backup.json itself still exists on disk and points to B!
        let markerFile = dir.appendingPathComponent("backups/interrupted-backup.json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: markerFile.path), "interrupted-backup.json for B must NOT be unlinked by stale banner A!")
    }

    /// Round-2 P1 (5): If manifest rename fails AND rollback rename ALSO fails, the rollback hard link holding the
    /// only remaining reference to the old valid backup v1 MUST NOT be unlinked/deleted!
    func testR2_P1_5_FailedRollbackPreservesOldBackupLink() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = LibraryStore(rootURL: dir)
        let v1Data = try sampleValidBackupData(usedPresets: [1])
        let v2Data = try sampleValidBackupData(usedPresets: [1, 2])

        let created = try store.createBackup(startedAt: Date(timeIntervalSince1970: 1_766_312_130))
        _ = try store.saveBackup(backupId: created.backupId, backupData: v1Data)

        // Inject BOTH manifest rename failure AND rollback rename failure!
        store.onBeforeBackupManifestRename = {
            throw LibraryStoreError.ioError("Simulated manifest rename failure")
        }
        store.onBeforeBackupRollbackRename = {
            throw LibraryStoreError.ioError("Simulated rollback rename failure")
        }
        XCTAssertThrowsError(try store.saveBackup(backupId: created.backupId, backupData: v2Data))
        store.onBeforeBackupManifestRename = nil
        store.onBeforeBackupRollbackRename = nil

        // The rollback hard link holding v1Data MUST still exist in backups/<id>/ (NOT deleted by defer!)
        let backupDir = dir.appendingPathComponent("backups/\(created.backupId)")
        let entries = try FileManager.default.contentsOfDirectory(atPath: backupDir.path)
        let rollbackFiles = entries.filter { $0.hasPrefix(".backup-rollback.") }
        XCTAssertEqual(rollbackFiles.count, 1, "Failed rollback MUST preserve the rollback link holding the old valid backup instead of deleting it!")
        if let rbName = rollbackFiles.first {
            let preserved = try Data(contentsOf: backupDir.appendingPathComponent(rbName))
            XCTAssertEqual(preserved, v1Data, "Preserved rollback link must contain exact intact v1 backup bytes!")
        }
    }

    /// Round-2 P0 (2): Cleanup MUST ONLY send a preset switch when `switchedAny == true && muteConfirmedOn && !dirty`.
    func testR2_P0_2_CleanupGuardsMuteDirtyAndSwitchedAny() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = LibraryStore(rootURL: dir)

        final class MutatingSettleEnv: BackupEnvironment, @unchecked Sendable {
            let inner: MockEnv
            var onSettle: (() -> Void)?
            init(inner: MockEnv) { self.inner = inner }
            func preflightInput() async -> BackupPreflightInput { await inner.preflightInput() }
            func isStillConnected() async -> Bool { await inner.isStillConnected() }
            func isListStillValid(token: Int) async -> Bool { await inner.isListStillValid(token: token) }
            func isMuteConfirmedOn() async -> Bool { await inner.isMuteConfirmedOn() }
            func isDirty() async -> Bool { await inner.isDirty() }
            func preSwitchSafetyCheck(expectedOrigin: Int, timeout: TimeInterval) async -> BackupPreSwitchCheckResult {
                await inner.preSwitchSafetyCheck(expectedOrigin: expectedOrigin, timeout: timeout)
            }
            func currentPresetNumber() async -> Int { await inner.currentPresetNumber() }
            func appVersion() async -> String? { await inner.appVersion() }
            func stopAudition() async -> Bool { await inner.stopAudition() }
            func readFreshListAndLibrary(timeout: TimeInterval) async -> BackupListAndLibraryResult {
                await inner.readFreshListAndLibrary(timeout: timeout)
            }
            func readFreshMuteOutput(timeout: TimeInterval, retries: Int) async -> BackupMuteReadResult {
                await inner.readFreshMuteOutput(timeout: timeout, retries: retries)
            }
            func setAndConfirmMuteOutput(_ on: Bool, timeout: TimeInterval, retries: Int) async -> BackupMuteReadResult {
                await inner.setAndConfirmMuteOutput(on, timeout: timeout, retries: retries)
            }
            func loadAndSettlePreset(_ number: Int, timeout: TimeInterval, retries: Int, originRestore: Bool) async -> BackupPresetReadResult {
                await inner.loadAndSettlePreset(number, timeout: timeout, retries: retries, originRestore: originRestore)
            }
            func settleCurrentPreset(_ number: Int, timeout: TimeInterval, retries: Int) async -> BackupPresetReadResult {
                let res = await inner.settleCurrentPreset(number, timeout: timeout, retries: retries)
                onSettle?()
                return res
            }
            func serializeCurrentPreset(_ number: Int) async -> BackupSerializedPreset {
                await inner.serializeCurrentPreset(number)
            }
            func createBackupStorage(startedAt: Date, manifest: BackupManifest) async throws -> BackupStorageCreateResult {
                try await inner.createBackupStorage(startedAt: startedAt, manifest: manifest)
            }
            func saveBackupStorage(backupId: String, backupData: Data?, manifest: BackupManifest?, marker: BackupMarkerUpdate) async throws -> BackupStorageSaveResult {
                try await inner.saveBackupStorage(backupId: backupId, backupData: backupData, manifest: manifest, marker: marker)
            }
        }

        // Subcase 1: Cancel + hardware preset change while switchedAny == false -> ZERO switches, no blind unmute, marker kept!
        let base1 = MockEnv(store: store, usedPresets: [1, 2], originPreset: 2, initialMute: false) { _, name in
            try self.samplePresetJSON(name: name)
        }
        let env1 = MutatingSettleEnv(inner: base1)
        env1.onSettle = {
            base1.currentPreset = 1 // Hardware footswitch moved to preset 1
            base1.cancelFlag = true
        }
        let res1 = await BackupRunner.run(env: env1, isCancelRequested: { base1.cancelFlag })
        XCTAssertFalse(res1.ok)
        XCTAssertFalse(res1.switchedAny)
        XCTAssertTrue(base1.switchedPresets.isEmpty, "Cleanup MUST send ZERO preset switches when switchedAny == false! Got: \(base1.switchedPresets)")
        XCTAssertFalse(res1.muteRestored, "Must NOT unmute blindly after hardware preset change!")
        XCTAssertTrue(base1.muteOutput, "Pedal must stay muted ON when hardware changed preset!")
        XCTAssertNotNil(try store.interruptedBackup(), "Recovery marker must stay active!")
    }

    /// Round-3 P0 (1): Empty-origin backup MUST fail closed (zero switches, zero OFF writes, marker retained)
    /// when preSwitchSafetyCheck reports `origin_changed` or `state_unconfirmed`!
    func testR3_P0_1_EmptyOriginChangedOrUnconfirmedStateFailsClosedWithZeroOffWrites() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = LibraryStore(rootURL: dir)

        final class PreSwitchOverrideEnv: BackupEnvironment, @unchecked Sendable {
            let inner: MockEnv
            var preSwitchOverride: () -> BackupPreSwitchCheckResult
            init(inner: MockEnv, preSwitchOverride: @escaping () -> BackupPreSwitchCheckResult) {
                self.inner = inner
                self.preSwitchOverride = preSwitchOverride
            }
            func preflightInput() async -> BackupPreflightInput { await inner.preflightInput() }
            func isStillConnected() async -> Bool { await inner.isStillConnected() }
            func isListStillValid(token: Int) async -> Bool { await inner.isListStillValid(token: token) }
            func isMuteConfirmedOn() async -> Bool { await inner.isMuteConfirmedOn() }
            func isDirty() async -> Bool { await inner.isDirty() }
            func preSwitchSafetyCheck(expectedOrigin: Int, timeout: TimeInterval) async -> BackupPreSwitchCheckResult {
                preSwitchOverride()
            }
            func currentPresetNumber() async -> Int { await inner.currentPresetNumber() }
            func appVersion() async -> String? { await inner.appVersion() }
            func stopAudition() async -> Bool { await inner.stopAudition() }
            func readFreshListAndLibrary(timeout: TimeInterval) async -> BackupListAndLibraryResult {
                await inner.readFreshListAndLibrary(timeout: timeout)
            }
            func readFreshMuteOutput(timeout: TimeInterval, retries: Int) async -> BackupMuteReadResult {
                await inner.readFreshMuteOutput(timeout: timeout, retries: retries)
            }
            func setAndConfirmMuteOutput(_ on: Bool, timeout: TimeInterval, retries: Int) async -> BackupMuteReadResult {
                await inner.setAndConfirmMuteOutput(on, timeout: timeout, retries: retries)
            }
            func loadAndSettlePreset(_ number: Int, timeout: TimeInterval, retries: Int, originRestore: Bool) async -> BackupPresetReadResult {
                await inner.loadAndSettlePreset(number, timeout: timeout, retries: retries, originRestore: originRestore)
            }
            func settleCurrentPreset(_ number: Int, timeout: TimeInterval, retries: Int) async -> BackupPresetReadResult {
                await inner.settleCurrentPreset(number, timeout: timeout, retries: retries)
            }
            func serializeCurrentPreset(_ number: Int) async -> BackupSerializedPreset {
                await inner.serializeCurrentPreset(number)
            }
            func createBackupStorage(startedAt: Date, manifest: BackupManifest) async throws -> BackupStorageCreateResult {
                try await inner.createBackupStorage(startedAt: startedAt, manifest: manifest)
            }
            func saveBackupStorage(backupId: String, backupData: Data?, manifest: BackupManifest?, marker: BackupMarkerUpdate) async throws -> BackupStorageSaveResult {
                try await inner.saveBackupStorage(backupId: backupId, backupData: backupData, manifest: manifest, marker: marker)
            }
        }

        // Subcase 1: Empty origin (slot 6) + `origin_changed` (even if cached currentPreset wasn't updated yet!)
        let base1 = MockEnv(store: store, usedPresets: [1, 2], originPreset: 6, initialMute: false) { _, name in
            try self.samplePresetJSON(name: name)
        }
        let env1 = PreSwitchOverrideEnv(inner: base1) {
            BackupPreSwitchCheckResult(ok: false, code: "origin_changed", error: "Active preset changed to Preset 1")
        }
        let res1 = await BackupRunner.run(env: env1)
        XCTAssertFalse(res1.ok)
        XCTAssertFalse(res1.switchedAny)
        XCTAssertTrue(base1.switchedPresets.isEmpty)
        XCTAssertFalse(base1.trace.contains("mute:off"), "Empty-origin origin_changed MUST send ZERO Mute OFF writes!")
        XCTAssertFalse(res1.muteRestored)
        XCTAssertTrue(base1.muteOutput)
        let marker1 = try store.interruptedBackup()
        XCTAssertNotNil(marker1, "Recovery marker MUST be retained on empty-origin origin_changed!")
        if let id = res1.backupId { try store.clearInterruptedBackup(backupId: id, dismissed: true) }

        // Subcase 2: Empty origin (slot 6) + `state_unconfirmed`
        let base2 = MockEnv(store: store, usedPresets: [1, 2], originPreset: 6, initialMute: false) { _, name in
            try self.samplePresetJSON(name: name)
        }
        let env2 = PreSwitchOverrideEnv(inner: base2) {
            BackupPreSwitchCheckResult(ok: false, code: "state_unconfirmed", error: "State request timed out")
        }
        let res2 = await BackupRunner.run(env: env2)
        XCTAssertFalse(res2.ok)
        XCTAssertFalse(res2.switchedAny)
        XCTAssertFalse(base2.trace.contains("mute:off"), "Empty-origin state_unconfirmed MUST send ZERO Mute OFF writes!")
        XCTAssertFalse(res2.muteRestored)
        XCTAssertTrue(base2.muteOutput)
        XCTAssertNotNil(try store.interruptedBackup(), "Recovery marker MUST be retained on empty-origin state_unconfirmed!")
    }

    /// Round-3 P1 (2): Cancellation arriving during `preSwitchSafetyCheck` MUST abort with ZERO preset switches!
    func testR3_P1_2_CancelDuringPreSwitchSafetyCheckSendsZeroSwitches() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = LibraryStore(rootURL: dir)

        final class CancelDuringPreSwitchEnv: BackupEnvironment, @unchecked Sendable {
            let inner: MockEnv
            init(inner: MockEnv) { self.inner = inner }
            func preflightInput() async -> BackupPreflightInput { await inner.preflightInput() }
            func isStillConnected() async -> Bool { await inner.isStillConnected() }
            func isListStillValid(token: Int) async -> Bool { await inner.isListStillValid(token: token) }
            func isMuteConfirmedOn() async -> Bool { await inner.isMuteConfirmedOn() }
            func isDirty() async -> Bool { await inner.isDirty() }
            func preSwitchSafetyCheck(expectedOrigin: Int, timeout: TimeInterval) async -> BackupPreSwitchCheckResult {
                inner.cancelFlag = true
                return BackupPreSwitchCheckResult(ok: true)
            }
            func currentPresetNumber() async -> Int { await inner.currentPresetNumber() }
            func appVersion() async -> String? { await inner.appVersion() }
            func stopAudition() async -> Bool { await inner.stopAudition() }
            func readFreshListAndLibrary(timeout: TimeInterval) async -> BackupListAndLibraryResult {
                await inner.readFreshListAndLibrary(timeout: timeout)
            }
            func readFreshMuteOutput(timeout: TimeInterval, retries: Int) async -> BackupMuteReadResult {
                await inner.readFreshMuteOutput(timeout: timeout, retries: retries)
            }
            func setAndConfirmMuteOutput(_ on: Bool, timeout: TimeInterval, retries: Int) async -> BackupMuteReadResult {
                await inner.setAndConfirmMuteOutput(on, timeout: timeout, retries: retries)
            }
            func loadAndSettlePreset(_ number: Int, timeout: TimeInterval, retries: Int, originRestore: Bool) async -> BackupPresetReadResult {
                await inner.loadAndSettlePreset(number, timeout: timeout, retries: retries, originRestore: originRestore)
            }
            func settleCurrentPreset(_ number: Int, timeout: TimeInterval, retries: Int) async -> BackupPresetReadResult {
                await inner.settleCurrentPreset(number, timeout: timeout, retries: retries)
            }
            func serializeCurrentPreset(_ number: Int) async -> BackupSerializedPreset {
                await inner.serializeCurrentPreset(number)
            }
            func createBackupStorage(startedAt: Date, manifest: BackupManifest) async throws -> BackupStorageCreateResult {
                try await inner.createBackupStorage(startedAt: startedAt, manifest: manifest)
            }
            func saveBackupStorage(backupId: String, backupData: Data?, manifest: BackupManifest?, marker: BackupMarkerUpdate) async throws -> BackupStorageSaveResult {
                try await inner.saveBackupStorage(backupId: backupId, backupData: backupData, manifest: manifest, marker: marker)
            }
        }

        let base = MockEnv(store: store, usedPresets: [1, 2], originPreset: 2, initialMute: false) { _, name in
            try self.samplePresetJSON(name: name)
        }
        let env = CancelDuringPreSwitchEnv(inner: base)
        let res = await BackupRunner.run(env: env, isCancelRequested: { base.cancelFlag })
        XCTAssertFalse(res.ok)
        XCTAssertEqual(res.phase, .cancelled)
        XCTAssertFalse(res.switchedAny)
        XCTAssertTrue(base.switchedPresets.isEmpty, "ZERO preset switches allowed after cancel during preSwitchSafetyCheck! Got: \(base.switchedPresets)")
    }
}
