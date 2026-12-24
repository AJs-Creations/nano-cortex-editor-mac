import XCTest
@testable import NanoCore

final class RestorePlanTests: XCTestCase {

    // MARK: - Helpers

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("nano-restore-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeValidWAV(sampleCount: Int = 64) -> Data {
        let channels: UInt16 = 1
        let sampleRate: UInt32 = 48000
        let bitsPerSample: UInt16 = 16
        let blockAlign: UInt16 = channels * (bitsPerSample / 8)
        let byteRate: UInt32 = sampleRate * UInt32(blockAlign)
        let dataBytes: UInt32 = UInt32(sampleCount) * UInt32(blockAlign)
        let riffSize: UInt32 = 36 + dataBytes

        func u16(_ v: UInt16) -> [UInt8] { [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF)] }
        var d = Data()
        d.append(contentsOf: "RIFF".utf8)
        d.append(contentsOf: LE.bytes(riffSize))
        d.append(contentsOf: "WAVE".utf8)
        d.append(contentsOf: "fmt ".utf8)
        d.append(contentsOf: LE.bytes(UInt32(16)))
        d.append(contentsOf: u16(1)) // PCM
        d.append(contentsOf: u16(channels))
        d.append(contentsOf: LE.bytes(sampleRate))
        d.append(contentsOf: LE.bytes(byteRate))
        d.append(contentsOf: u16(blockAlign))
        d.append(contentsOf: u16(bitsPerSample))
        d.append(contentsOf: "data".utf8)
        d.append(contentsOf: LE.bytes(dataBytes))
        d.append(Data(repeating: 0x01, count: Int(dataBytes)))
        return d
    }

    private func makeMinimalPresetJSON(
        name: String = "Clean Sparkle",
        gainRaw: Int = 128,
        captureName: String = "Silver Jubilee Ch1",
        captureHash: String? = String(repeating: "a", count: 64),
        captureCloudId: String? = "5d3e0c10-0d00-4a11-8c55-0000000000a5",
        cabName: String = "412 V30",
        cabSlotHint: Int? = 1,
        cabSource: String = "factory",
        cabMic: String? = "Dynamic 57",
        cabPos: Int? = 3,
        cabLevelRaw: Double = 0.5,
        cabWavMd5: String? = nil,
        pre1On: Bool = true,
        pre1Unread: Bool = false,
        pre2On: Bool = false,
        pre2Unread: Bool = true,
        tempoBpm: Double = 120.0
    ) -> JSONValue {
        var capObj: [String: JSONValue] = [
            "on": .bool(true),
            "source": .string(captureCloudId != nil ? "cloud" : "factory"),
            "name": .string(captureName),
            "hash": captureHash.map(JSONValue.string) ?? .null,
            "cloudId": captureCloudId.map(JSONValue.string) ?? .null,
            "slotHint": .number(1),
            "volume": .object(["value": .number(0.0), "unit": .string("dB"), "raw": .number(128)]),
        ]
        if captureName.isEmpty { capObj["on"] = .bool(false) }

        var cabObj: [String: JSONValue] = [
            "on": .bool(true),
            "source": .string(cabSource),
            "name": .string(cabName),
            "slotHint": cabSlotHint.map { .number(Double($0)) } ?? .null,
            "level": .object(["value": .number(Cab.levelNormalizedToDb(cabLevelRaw)), "unit": .string("dB"), "raw": .number(cabLevelRaw)]),
            "highPass": .object(["value": .number(20.0), "unit": .string("Hz"), "raw": .number(0.0)]),
            "lowPass": .object(["value": .number(20000.0), "unit": .string("Hz"), "raw": .number(1.0)]),
        ]
        if let cabMic { cabObj["mic"] = .string(cabMic) }
        if let cabPos { cabObj["position"] = .number(Double(cabPos)) }
        if let cabWavMd5 {
            cabObj["wav"] = .object(["file": .string("irs/test.wav"), "md5": .string(cabWavMd5)])
        }

        var pre1Obj: [String: JSONValue] = [
            "id": .number(27),
            "model": .string("Green 808"),
            "on": .bool(pre1On),
        ]
        if pre1Unread {
            pre1Obj["unread"] = .bool(true)
        } else {
            pre1Obj["params"] = .object([
                "Overdrive": .object(["value": .number(5.0), "raw": .number(0.5)]),
                "Tone": .object(["value": .number(5.0), "raw": .number(0.5)]),
                "Level": .object(["value": .number(50.0), "unit": .string("%"), "raw": .number(0.5)]),
            ])
        }

        var pre2Obj: [String: JSONValue] = [
            "id": .number(27),
            "model": .string("Green 808"),
            "on": .bool(pre2On),
        ]
        if pre2Unread {
            pre2Obj["unread"] = .bool(true)
        }

        return .object([
            "name": .string(name),
            "tempo": .object(["value": .number(tempoBpm), "unit": .string("BPM")]),
            "gate": .object([
                "on": .bool(true),
                "reduction": .object(["value": .number(50), "unit": .string("%"), "raw": .number(158)]),
            ]),
            "amp": .object([
                "gain": .object(["value": .number(5.0), "raw": .number(Double(gainRaw))]),
                "bass": .object(["value": .number(5.0), "raw": .number(128)]),
                "mid": .object(["value": .number(5.0), "raw": .number(128)]),
                "treble": .object(["value": .number(5.0), "raw": .number(128)]),
                "level": .object(["value": .number(5.0), "raw": .number(128)]),
            ]),
            "capture": .object(capObj),
            "cab": .object(cabObj),
            "effects": .object([
                "pre1": .object(pre1Obj),
                "pre2": .object(pre2Obj),
                "post1": .null,
                "post2": .null,
                "post3": .null,
            ]),
            "expression": .object(["sweeps": .object([:]), "switches": .object([:])]),
        ])
    }

    private func makeBackupDocument(usedPresets: [Int: JSONValue], complete: Bool = true) -> (json: JSONValue, data: Data, sha256: String) {
        var entries: [JSONValue] = []
        for n in 1...64 {
            if let p = usedPresets[n] {
                entries.append(.object([
                    "number": .number(Double(n)),
                    "status": .string("ok"),
                    "preset": p,
                ]))
            } else {
                entries.append(.object([
                    "number": .number(Double(n)),
                    "status": .string("empty"),
                    "preset": .null,
                ]))
            }
        }
        let doc: JSONValue = .object([
            "format": .string("nano-backup"),
            "formatVersion": .string(NanoPresetChecker.version),
            "origin": .object([
                "app": .string("Nano Cortex Editor"),
                "appVersion": .string("1.4.0"),
                "firmware": .string("2.3.0"),
                "exportedAt": .string("2026-12-21T12:00:00Z"),
            ]),
            "complete": .bool(complete),
            "pedal": .object([
                "footswitches": .object([
                    "IA": .number(1),
                    "IB": .number(2),
                    "IIA": .number(3),
                    "IIB": .number(4),
                ]),
                "captureSlots": .array([
                    .object([
                        "slot": .number(1),
                        "source": .string("factory"),
                        "name": .string("Silver Jubilee Ch1"),
                        "hash": .string(String(repeating: "a", count: 64)),
                        "cloudId": .null,
                        "author": .string("NeuralDSP"),
                    ]),
                ]),
                "cabSlots": .array([
                    .object([
                        "slot": .number(1),
                        "source": .string("factory"),
                        "name": .string("412 V30"),
                        "cloudId": .null,
                        "mic": .string("Dynamic 57"),
                        "position": .number(3),
                    ]),
                ]),
            ]),
            "presets": .array(entries),
        ])
        let data = Data((doc.pretty + "\n").utf8)
        let sha = LibraryStore.sha256Hex(data)
        return (doc, data, sha)
    }

    private func makeValidManifest(backupId: String, sha256: String, state: BackupManifestState = .complete, inProgress: Bool = false) -> BackupManifest {
        BackupManifest(
            backupId: backupId,
            state: state,
            inProgress: inProgress,
            interrupted: false,
            incomplete: state != .complete,
            startedAt: "2026-12-21T12:00:00Z",
            finishedAt: inProgress ? nil : "2026-12-21T12:01:00Z",
            originPreset: 1,
            originalMuteOutput: false,
            muteConfirmed: true,
            muteWasForcedOn: true,
            muteRestored: true,
            counts: BackupCounts(ok: 2, empty: 62, partial: 0, failed: 0),
            backupSha256: sha256,
            firmware: "2.3.0"
        )
    }

    // MARK: - 1. Backup Validation (Fail-Closed)

    func testValidateBackupFailsClosedOnInvalidManifestInProgressAndBadDigest() {
        let p1 = makeMinimalPresetJSON(name: "Clean One")
        let bk = makeBackupDocument(usedPresets: [1: p1])
        let backupId = "2026-12-21-120000"
        let goodManifest = makeValidManifest(backupId: backupId, sha256: bk.sha256)

        // Valid verified backup passes
        switch RestorePlan.validateBackupForRestore(
            backupId: backupId,
            backup: bk.json,
            rawBackupData: bk.data,
            manifest: goodManifest,
            manifestValid: true,
            digestVerified: true
        ) {
        case .success(let v):
            XCTAssertEqual(v.backupId, backupId)
            XCTAssertEqual(v.backupSha256, bk.sha256)
            XCTAssertEqual(v.summary.counts.ok, 1)
            XCTAssertEqual(v.summary.counts.empty, 63)
        case .failure(let err):
            XCTFail("Expected valid backup to pass, got \(err)")
        }

        // manifestValid == false fails closed
        if case .success = RestorePlan.validateBackupForRestore(
            backupId: backupId, backup: bk.json, rawBackupData: bk.data,
            manifest: goodManifest, manifestValid: false, digestVerified: true
        ) { XCTFail("Must reject invalid manifest") }

        // in_progress backup with null digest fails closed
        let inProg = BackupManifest(backupId: backupId, state: .inProgress, inProgress: true, startedAt: "2026-12-21T12:00:00Z", backupSha256: nil)
        if case .failure(let f) = RestorePlan.validateBackupForRestore(
            backupId: backupId, backup: bk.json, rawBackupData: bk.data,
            manifest: inProg, manifestValid: true, digestVerified: false
        ) {
            XCTAssertEqual(f.code, "backup_in_progress")
        } else {
            XCTFail("Must reject in_progress backup")
        }

        // digestVerified == false fails closed
        if case .failure(let f) = RestorePlan.validateBackupForRestore(
            backupId: backupId, backup: bk.json, rawBackupData: bk.data,
            manifest: goodManifest, manifestValid: true, digestVerified: false
        ) {
            XCTAssertEqual(f.code, "digest_unverified")
        } else {
            XCTFail("Must reject unverified digest")
        }

        // Malformed SHA-256 fails closed
        var badDigestManifest = goodManifest
        badDigestManifest.backupSha256 = "not-a-valid-sha256"
        if case .failure(let f) = RestorePlan.validateBackupForRestore(
            backupId: backupId, backup: bk.json, rawBackupData: bk.data,
            manifest: badDigestManifest, manifestValid: true, digestVerified: true
        ) {
            XCTAssertEqual(f.code, "digest_unverified")
        } else {
            XCTFail("Must reject malformed digest")
        }
    }

    // MARK: - 2. Pre-flight Blocking Rules

    func testPreflightBlocksAllUnsafeConditions() {
        let base = RestorePreflightInput(
            connected: true, busyReason: nil, listReady: true, listUnknownReason: nil,
            dirty: false, muteOutput: false, originPreset: 1,
            unresolvedBackupRecoveryId: nil, existingRestoreJournalId: nil, isResume: false
        )
        XCTAssertTrue(RestorePlan.checkPreflight(base).ok)

        var d = base; d.connected = false
        XCTAssertEqual(RestorePlan.checkPreflight(d).code, .disconnected)

        var b = base; b.busyReason = "Audition active"
        XCTAssertEqual(RestorePlan.checkPreflight(b).code, .busy)

        var l = base; l.listReady = false
        XCTAssertEqual(RestorePlan.checkPreflight(l).code, .listUnknown)

        var dirty = base; dirty.dirty = true
        XCTAssertEqual(RestorePlan.checkPreflight(dirty).code, .dirty)

        var muteNil = base; muteNil.muteOutput = nil
        XCTAssertEqual(RestorePlan.checkPreflight(muteNil).code, .muteUnreadable)

        var conflict = base; conflict.existingRestoreJournalId = "2026-12-21-120000"
        XCTAssertEqual(RestorePlan.checkPreflight(conflict).code, .journalConflict)

        // When resuming, existingRestoreJournalId is allowed
        var resume = conflict; resume.isResume = true
        XCTAssertTrue(RestorePlan.checkPreflight(resume).ok)
    }

    // MARK: - 3. Dry-Run Diff & Missing Asset Resolver

    func testDryRunDiffDetectsMissingAssetsEmptySlotsAndSharedSlotDiffs() {
        let p1 = makeMinimalPresetJSON(
            name: "Preset One",
            captureName: "Missing Amp",
            captureHash: String(repeating: "b", count: 64),
            captureCloudId: "5d3e0c10-0d00-4a11-8c55-0000000000a5",
            cabName: "Missing Custom IR",
            cabSource: "pedal",
            cabMic: nil,
            cabPos: nil,
            cabWavMd5: "0123456789abcdef0123456789abcdef"
        )
        let bk = makeBackupDocument(usedPresets: [1: p1])
        let pedal = RestorePedalSnapshot(
            captureSlots: [1: "Other Cap"],
            cabSlots: [1: "Other Cab"],
            library: nil,
            emptyPresets: Set(3...64), // Slot 2 is currently USED on pedal, empty in backup -> must appear in toDelete!
            presetNames: [1: "Old 1", 2: "Old 2"],
            footswitches: ["IA": 1, "IB": 5, "IIA": 3, "IIB": 4]
        )
        let localIr = RestoreLocalIRInfo(md5: "0123456789abcdef0123456789abcdef", filename: "Missing Custom IR.wav", bytes: 4096)
        let dry = RestorePlan.analyzeDryRun(
            backup: bk.json,
            pedal: pedal,
            localIrMap: ["md5:0123456789abcdef0123456789abcdef": localIr],
            mode: .full
        )

        XCTAssertEqual(dry.emptySlotsToDelete, [2])
        XCTAssertEqual(dry.emptySlotsAlreadyEmpty.count, 62)
        XCTAssertEqual(dry.missingCaptures.count, 1)
        XCTAssertEqual(dry.missingCaptures[0].name, "Missing Amp")
        XCTAssertEqual(dry.missingCaptures[0].cloudId, "5d3e0c10-0d00-4a11-8c55-0000000000a5")
        XCTAssertEqual(dry.missingCabs.count, 1)
        XCTAssertEqual(dry.missingCabs[0].name, "Missing Custom IR")
        XCTAssertEqual(dry.missingCabs[0].localIr?.md5, "0123456789abcdef0123456789abcdef")
        XCTAssertEqual(dry.captureSlotDiffs.count, 1)
        XCTAssertEqual(dry.cabSlotDiffs.count, 1)
        XCTAssertEqual(dry.footswitchDiffs.count, 1) // IB differs (5 vs 2)
    }

    // MARK: - 4. Exact Read-Back Comparator (±0 int/byte/enum, ±1e-4 float32, cabSlot -1->N warning)

    func testReadBackComparatorTolerancesAndCabRelinkWarning() {
        let presetJSON = makeMinimalPresetJSON(
            name: "Clean Relink",
            gainRaw: 128,
            captureName: "Silver Jubilee Ch1",
            captureHash: nil,
            captureCloudId: nil,
            cabName: "412 V30",
            cabSlotHint: nil, // Unlinked -1 in backup!
            cabSource: "factory",
            cabMic: "Dynamic 57",
            cabPos: 3,
            cabLevelRaw: 0.5,
            pre1On: true,
            pre1Unread: false,
            pre2On: false,
            pre2Unread: true,
            tempoBpm: 120.0
        )
        let wrapped: JSONValue = .object([
            "format": .string("nano-preset"),
            "formatVersion": .string(NanoPresetChecker.version),
            "origin": .object(["app": .string("Nano Cortex Editor"), "exportedAt": .string("2026-12-21T12:00:00Z")]),
            "preset": presetJSON,
        ])
        let env = PresetImportEnvironment(
            captureSlotNames: ["Silver Jubilee Ch1"],
            cabSlotNames: ["412 V30"],
            library: nil,
            currentCabMic: "Dynamic 57",
            currentCabPosition: 3,
            firmware: "2.3.0"
        )
        let checked = PresetFormatCheckResult(ok: true, kind: .preset, data: wrapped, errors: [], warnings: [])
        guard case .valid(let plan) = PresetImportPlanner.plan(checked: checked, environment: env) else {
            return XCTFail("Plan failed")
        }

        var demo = DemoState.demo()
        demo.presetIndex = 0
        demo.amp = [.gain: 128, .bass: 128, .mid: 128, .treble: 128, .level: 128]
        demo.captureSlot = 1
        demo.captureVolumeRaw = 128
        demo.cabSlot = 1 // Firmware normalized -1 -> 1!
        demo.cabMic = "Dynamic 57"
        demo.cabPosition = 3
        demo.gateOn = true
        demo.gateReduction = 50 // raw 158
        let green808 = Models.pre1.first { $0.name == "Green 808" }!.id
        demo.fxModel = [.pre1: green808, .pre2: green808]
        demo.fxOn = [.pre1: true, .pre2: false, .post1: false, .post2: false, .post3: false]
        demo.tempo = 120.04 // within ±0.05 BPM on 2.3+
        let dump = StateDump.parse(StateEncoder.dump(demo, withLists: false))

        let exactCab = CabSettings(
            libraryIndex: 0, name: "412 V30", mic: "Dynamic 57", position: 3,
            levelDb: Cab.levelNormalizedToDb(0.5), highPassHz: 20, lowPassHz: 20000,
            levelNorm: 0.50005, highPassNorm: 0.0, lowPassNorm: 1.0 // within ±1e-4
        )
        let actualOk = RestoreActualPreset(
            name: "Clean Relink",
            state: dump,
            cab: exactCab,
            activeFXWireFloats: [.pre1: [0.50005, 0.5, 0.5]], // pre2 bypassed & unread -> NOT present!
            tempo: 120.04
        )
        let cmpOk = RestorePlan.compareRestoredPreset(
            expectedPreset: presetJSON, plan: plan, applyCabMic: false, applyExpression: false, actual: actualOk, fwAtLeast23: true
        )
        XCTAssertEqual(cmpOk.status, .verifiedWithWarnings, "cabSlot -1->1 must be verified_with_warnings, diffs=\(cmpOk.diffs)")
        XCTAssertTrue(cmpOk.diffs.isEmpty)
        XCTAssertTrue(cmpOk.warnings.contains { $0.contains("Firmware relinked cabSlot from -1 to slot 1") })

        // Float32 out of ±1e-4 tolerance -> mismatch
        var badCab = exactCab
        badCab.levelNorm = 0.5003
        let actualBadFloat = RestoreActualPreset(
            name: "Clean Relink", state: dump, cab: badCab, activeFXWireFloats: [.pre1: [0.5, 0.5, 0.5]], tempo: 120.0
        )
        let cmpBadFloat = RestorePlan.compareRestoredPreset(
            expectedPreset: presetJSON, plan: plan, applyCabMic: false, applyExpression: false, actual: actualBadFloat, fwAtLeast23: true
        )
        XCTAssertEqual(cmpBadFloat.status, .mismatch)
        XCTAssertTrue(cmpBadFloat.diffs.contains { $0.contains("Cab level raw") })

        // Int off by 1 -> mismatch (±0 tolerance!)
        var badState = dump
        badState.gain = 129
        let actualBadInt = RestoreActualPreset(
            name: "Clean Relink", state: badState, cab: exactCab, activeFXWireFloats: [.pre1: [0.5, 0.5, 0.5]], tempo: 120.0
        )
        let cmpBadInt = RestorePlan.compareRestoredPreset(
            expectedPreset: presetJSON, plan: plan, applyCabMic: false, applyExpression: false, actual: actualBadInt, fwAtLeast23: true
        )
        XCTAssertEqual(cmpBadInt.status, .mismatch)
        XCTAssertTrue(cmpBadInt.diffs.contains { $0.contains("Amp gain raw") })
    }

    // MARK: - 5. Strict Restore Journal Parsing (Booleans, Slot Subsets, Null Mute)

    func testStrictJournalParsingRejectsStringFalseAndInvalidPendingSlots() throws {
        let bkId = "2026-12-21-120000"
        let sha = String(repeating: "a", count: 64)
        let token = RestoreJournalValidator.generateRunToken()

        let good = RestoreJournal(
            backupId: bkId,
            runToken: token,
            backupSha256: sha,
            status: .pausedDisconnected,
            mode: .selected,
            startedAt: "2026-12-21T12:00:00Z",
            updatedAt: "2026-12-21T12:01:00Z",
            originPreset: 1,
            originalMuteOutput: nil, // unknown mute preserved as null!
            restoreSlots: true,
            slotsDone: true,
            targetSlots: [1, 2, 3],
            pendingSlots: [2, 3],
            currentSlot: 2,
            slotResults: [RestoreSharedSlotResult(kind: .capture, slot: 1, name: "MissingCap", ok: false, error: "Not in library")]
        )
        let encoded = try RestoreJournalValidator.encodeStrict(good)
        let parsed = try RestoreJournalValidator.parseStrict(from: encoded, expectedBackupId: bkId).get()
        XCTAssertNil(parsed.originalMuteOutput)
        XCTAssertEqual(parsed.slotResults.count, 1)
        XCTAssertFalse(parsed.slotResults[0].ok)

        // Reject string "false" for boolean flag (NEVER coerce!)
        var objBadBool = try XCTUnwrap(RestoreJournalValidator.toJSONValue(good).objectValue)
        objBadBool["restoreSlots"] = .string("false")
        let badBoolData = Data((JSONValue.object(objBadBool).pretty + "\n").utf8)
        if case .success = RestoreJournalValidator.parseStrict(from: badBoolData, expectedBackupId: bkId) {
            XCTFail("Must reject string \"false\" for restoreSlots")
        }

        // Reject string "false" for originalMuteOutput
        var objBadMute = try XCTUnwrap(RestoreJournalValidator.toJSONValue(good).objectValue)
        objBadMute["originalMuteOutput"] = .string("false")
        let badMuteData = Data((JSONValue.object(objBadMute).pretty + "\n").utf8)
        if case .success = RestoreJournalValidator.parseStrict(from: badMuteData, expectedBackupId: bkId) {
            XCTFail("Must reject string \"false\" for originalMuteOutput")
        }

        // Reject pendingSlots outside targetSlots
        var badPending = good
        badPending.pendingSlots = [2, 5] // 5 is NOT in targetSlots [1, 2, 3]!
        XCTAssertNotNil(RestoreJournalValidator.validate(badPending, expectedBackupId: bkId))
        let badPendingData = try RestoreJournalValidator.encodeStrict(badPending)
        if case .success = RestoreJournalValidator.parseStrict(from: badPendingData, expectedBackupId: bkId) {
            XCTFail("Must reject pendingSlots outside targetSlots")
        }

        // Reject out-of-range slot 0 or 65
        var badRange = good
        badRange.targetSlots = [0, 1]
        badRange.pendingSlots = [1]
        XCTAssertNotNil(RestoreJournalValidator.validate(badRange, expectedBackupId: bkId))
    }

    // MARK: - 6. LibraryStore Journal Locking, Identity, Symlink Rejection & Local IR WAV Validation

    func testLibraryStoreJournalIdentitySymlinkAndLocalIRValidation() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = LibraryStore(rootURL: dir)
        let created = try store.createBackup(startedAt: Date(timeIntervalSince1970: 1766318400))
        let bkId = created.backupId
        let sha = String(repeating: "c", count: 64)
        let tokA = "r_aaaaaaaaaaaaaaaaaaaaaaaa"
        let tokB = "r_bbbbbbbbbbbbbbbbbbbbbbbb"

        let jA = RestoreJournal(
            backupId: bkId, runToken: tokA, backupSha256: sha,
            status: .pausedDisconnected, mode: .selected,
            startedAt: "2026-12-21T12:00:00Z", updatedAt: "2026-12-21T12:00:00Z",
            originPreset: 1, originalMuteOutput: nil,
            targetSlots: [1, 2], pendingSlots: [2]
        )
        _ = try store.writeRestoreJournal(backupId: bkId, runToken: tokA, journal: jA, create: true)

        // verifyRestoreJournal MUST reject unknown originalMuteOutput == nil!
        let verifyUnknown = try store.verifyRestoreJournal(backupId: bkId, runToken: tokA)
        XCTAssertFalse(verifyUnknown.ok)
        XCTAssertTrue(verifyUnknown.unknownMute)

        // Second create with another runToken MUST fail with conflict!
        XCTAssertThrowsError(try store.writeRestoreJournal(backupId: bkId, runToken: tokB, journal: jA, create: true)) { err in
            if case LibraryStoreError.restoreJournalConflict = err {} else { XCTFail("Expected conflict, got \(err)") }
        }

        // Update with mismatched runToken MUST fail with identity mismatch!
        XCTAssertThrowsError(try store.writeRestoreJournal(backupId: bkId, runToken: tokB, journal: jA, create: false)) { err in
            if case LibraryStoreError.restoreJournalIdentityMismatch = err {} else { XCTFail("Expected mismatch, got \(err)") }
        }

        // Clear with mismatched runToken MUST fail and preserve journal!
        XCTAssertThrowsError(try store.clearRestoreJournal(backupId: bkId, runToken: tokB))
        XCTAssertEqual(try store.getRestoreJournal().journal?.runToken, tokA)

        // Update with known originalMuteOutput = false -> verifyRestoreJournal succeeds!
        var jAKnown = jA
        jAKnown.originalMuteOutput = false
        _ = try store.writeRestoreJournal(backupId: bkId, runToken: tokA, journal: jAKnown, create: false)
        let verifyOk = try store.verifyRestoreJournal(backupId: bkId, runToken: tokA)
        XCTAssertTrue(verifyOk.ok)
        XCTAssertEqual(verifyOk.journal?.originalMuteOutput, false)

        // Exact identity clear succeeds!
        XCTAssertTrue(try store.clearRestoreJournal(backupId: bkId, runToken: tokA))
        XCTAssertNil(try store.getRestoreJournal().journal)

        // Symlinked restore-journal.json is rejected!
        let decoy = dir.appendingPathComponent("decoy.json")
        try Data("{}".utf8).write(to: decoy)
        let journalPath = dir.appendingPathComponent("backups/\(bkId)/restore-journal.json")
        try FileManager.default.createSymbolicLink(at: journalPath, withDestinationURL: decoy)
        XCTAssertThrowsError(try store.getRestoreJournal(backupId: bkId))
        XCTAssertThrowsError(try store.writeRestoreJournal(backupId: bkId, runToken: tokA, journal: jAKnown, create: true))
        XCTAssertThrowsError(try store.clearRestoreJournal(backupId: bkId, runToken: tokA))
        try FileManager.default.removeItem(at: journalPath)

        // Verified local IR WAV tests
        let irsDir = dir.appendingPathComponent("irs", isDirectory: true)
        let validWav = makeValidWAV()
        let validMd5 = Transfer.md5Hex([UInt8](validWav))
        try validWav.write(to: irsDir.appendingPathComponent("\(validMd5).wav"))
        let found = try store.readVerifiedLocalIR(md5: validMd5, name: "My IR")
        XCTAssertEqual(found?.info.md5, validMd5)
        XCTAssertEqual(found?.wavBytes, validWav)

        // Garbage bytes with matching MD5 MUST be rejected by RIFF/WAVE chunk validation!
        let garbage = Data("NOT A RIFF WAVE FILE AT ALL 123456789012345678901234567890".utf8)
        let garbageMd5 = Transfer.md5Hex([UInt8](garbage))
        try garbage.write(to: irsDir.appendingPathComponent("\(garbageMd5).wav"))
        XCTAssertThrowsError(try store.readVerifiedLocalIR(md5: garbageMd5, name: "Fake IR"))
    }

    // MARK: - 7. Headless RestoreRunner Safety Invariants

    func testRestoreRunnerPersistsFailedSharedSlotAcrossResumeAndPropagatesJournalErrors() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let libStore = LibraryStore(rootURL: dir)
        let created = try libStore.createBackup(startedAt: Date(timeIntervalSince1970: 1766318400))
        let bkId = created.backupId

        let p1 = makeMinimalPresetJSON(name: "Preset One", gainRaw: 100)
        let p2 = makeMinimalPresetJSON(name: "Preset Two", gainRaw: 140)
        let bk = makeBackupDocument(usedPresets: [1: p1, 2: p2])
        let saved = try libStore.saveBackup(
            backupId: bkId,
            backupData: bk.data,
            manifest: makeValidManifest(backupId: bkId, sha256: bk.sha256)
        )
        let validated = try RestorePlan.validateBackupForRestore(
            backupId: bkId,
            backup: bk.json,
            rawBackupData: bk.data,
            manifest: saved.manifest,
            manifestValid: true,
            digestVerified: true
        ).get()

        // Run 1: restoreSlots=true -> capture slot 1 FAILS; cancel right after preset 1 completes so preset 2 remains pending!
        let mock1 = MockRestoreEnv(libraryStore: libStore, failCaptureSlot: true)
        let res1 = await RestoreRunner.run(
            validatedBackup: validated,
            env: mock1,
            options: RestoreOptions(mode: .selected, selectedSlots: [1, 2], restoreSlots: true, restoreFootswitches: false),
            isCancelRequested: { mock1.cancelled },
            onProgress: { prog in
                if prog.phase == .restorePresets && prog.done >= 1 {
                    mock1.cancelled = true
                }
            }
        )
        XCTAssertEqual(res1.phase, .pausedCancelled)
        XCTAssertEqual(res1.pendingSlots, [2])
        XCTAssertFalse(res1.journalCleared)

        // Verify persisted journal holds failed slotResults across pause!
        let persisted = try XCTUnwrap(try libStore.getRestoreJournal(backupId: bkId).journal)
        XCTAssertEqual(persisted.pendingSlots, [2])
        XCTAssertTrue(persisted.slotResults.contains { $0.kind == .capture && !$0.ok })

        // Run 2: Resume remaining slot 2 (succeeds!) -> MUST still report PARTIAL (never DONE!) due to persisted failed shared slot!
        let mock2 = MockRestoreEnv(libraryStore: libStore, failCaptureSlot: false)
        let res2 = await RestoreRunner.run(
            validatedBackup: validated,
            env: mock2,
            options: RestoreOptions(mode: .selected, selectedSlots: [1, 2], restoreSlots: true, restoreFootswitches: false),
            resumeJournal: persisted
        )
        XCTAssertEqual(res2.phase, .partial, "Failed shared slot persisted across resume must prevent DONE!")
        XCTAssertFalse(res2.ok)
        XCTAssertTrue(res2.slotResults.contains { !$0.ok })
        XCTAssertTrue(res2.journalCleared)

        // Run 3: Journal clear error MUST propagate and NEVER report DONE!
        libStore.onBeforeRestoreJournalClear = { throw LibraryStoreError.ioError("Simulated clear EIO") }
        let mock3 = MockRestoreEnv(libraryStore: libStore, failCaptureSlot: false)
        let res3 = await RestoreRunner.run(
            validatedBackup: validated,
            env: mock3,
            options: RestoreOptions(mode: .selected, selectedSlots: [1], restoreSlots: false, restoreFootswitches: false)
        )
        libStore.onBeforeRestoreJournalClear = nil
        XCTAssertEqual(res3.phase, .partial)
        XCTAssertEqual(res3.code, "journal_clear_failed")
        XCTAssertFalse(res3.journalCleared)
        XCTAssertFalse(res3.ok)
    }

    func testRestoreRunnerAbortsSlotWithoutSaveOnApplyFailureAndRetriesMismatchAtMostOnce() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let libStore = LibraryStore(rootURL: dir)
        let created = try libStore.createBackup(startedAt: Date(timeIntervalSince1970: 1766318400))
        let bkId = created.backupId

        let p1 = makeMinimalPresetJSON(name: "Preset One", gainRaw: 100)
        let p2 = makeMinimalPresetJSON(name: "Preset Two", gainRaw: 140)
        let bk = makeBackupDocument(usedPresets: [1: p1, 2: p2])
        let saved = try libStore.saveBackup(
            backupId: bkId,
            backupData: bk.data,
            manifest: makeValidManifest(backupId: bkId, sha256: bk.sha256)
        )
        let validated = try RestorePlan.validateBackupForRestore(
            backupId: bkId, backup: bk.json, rawBackupData: bk.data,
            manifest: saved.manifest, manifestValid: true, digestVerified: true
        ).get()

        // Slot 1 apply fails -> Save MUST NOT be called for slot 1!
        // Slot 2 always mismatches read-back -> retried at most once (2 saves total for slot 2)!
        let mock = MockRestoreEnv(libraryStore: libStore, failApplySlots: [1], mismatchAlwaysSlots: [2])
        let res = await RestoreRunner.run(
            validatedBackup: validated,
            env: mock,
            options: RestoreOptions(mode: .selected, selectedSlots: [1, 2], restoreSlots: false, restoreFootswitches: false)
        )
        XCTAssertEqual(res.phase, .partial)
        XCTAssertEqual(mock.savedSlots.filter { $0 == 1 }.count, 0, "Must NEVER call Save when apply fails!")
        XCTAssertEqual(mock.savedSlots.filter { $0 == 2 }.count, 2, "Must retry mismatch at most once (2 attempts total)!")
        XCTAssertEqual(res.counts.failed, 1)
        XCTAssertEqual(res.counts.mismatch, 1)
    }

    func testRestoreRunnerCleanupFailsClosedOnUnconfirmedOriginAndEmptyOrigin() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let libStore = LibraryStore(rootURL: dir)
        let created = try libStore.createBackup(startedAt: Date(timeIntervalSince1970: 1766318400))
        let bkId = created.backupId

        let p1 = makeMinimalPresetJSON(name: "Preset One", gainRaw: 100)
        let bk = makeBackupDocument(usedPresets: [1: p1])
        let saved = try libStore.saveBackup(
            backupId: bkId, backupData: bk.data,
            manifest: makeValidManifest(backupId: bkId, sha256: bk.sha256)
        )
        let validated = try RestorePlan.validateBackupForRestore(
            backupId: bkId, backup: bk.json, rawBackupData: bk.data,
            manifest: saved.manifest, manifestValid: true, digestVerified: true
        ).get()

        let mock = MockRestoreEnv(libraryStore: libStore, failOriginVerify: true)
        let res = await RestoreRunner.run(
            validatedBackup: validated,
            env: mock,
            options: RestoreOptions(mode: .selected, selectedSlots: [1], restoreSlots: false, restoreFootswitches: false)
        )
        XCTAssertEqual(res.phase, .partial)
        XCTAssertFalse(res.originVerified)
        XCTAssertFalse(res.muteRestored)
        XCTAssertFalse(res.journalCleared, "Must keep journal when origin could not be verified and Mute stayed ON!")
        XCTAssertEqual(mock.muteOffAttempts, 0, "Must send ZERO Mute OFF writes when origin verify fails!")
    }

    func testFormatReportTextAndAtomicExport() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = LibraryStore(rootURL: dir)
        let rep = RestoreRunResult(
            ok: false,
            phase: .partial,
            backupId: "2026-12-21-120000",
            mode: .selected,
            startedAt: "2026-12-21T12:00:00Z",
            finishedAt: "2026-12-21T12:01:00Z",
            totalSlots: 2,
            completedCount: 2,
            counts: RestoreSummaryCounts(verified: 1, mismatch: 1),
            slotOutcomes: [
                RestoreSlotOutcomeRow(number: 1, outcome: RestoreSlotOutcome(status: .verified, name: "Clean")),
                RestoreSlotOutcomeRow(number: 2, outcome: RestoreSlotOutcome(status: .mismatch, name: "Lead", diffs: ["Amp gain raw mismatch"])),
            ],
            slotResults: [RestoreSharedSlotResult(kind: .capture, slot: 1, name: "Cap", ok: false, error: "Missing")],
            originWarning: "Origin check failed"
        )
        let text = RestorePlan.formatReportText(rep)
        XCTAssertTrue(text.contains("Backup ID: 2026-12-21-120000"))
        XCTAssertTrue(text.contains("Verified: 1"))
        XCTAssertTrue(text.contains("Mismatches: 1"))
        XCTAssertTrue(text.contains("Amp gain raw mismatch"))
        XCTAssertTrue(text.contains("Origin warning: Origin check failed"))

        let outURL = dir.appendingPathComponent("report.txt")
        let written = try store.exportRestoreReport(text: text, to: outURL)
        XCTAssertEqual(written, Data(text.utf8).count)
        XCTAssertEqual(try String(contentsOf: outURL, encoding: .utf8), text)
    }

    // MARK: - Astra Round-1 Regression Tests (P1 #5, P1 #6)

    func testP1_5_SwitchedAnyNotPrematureAndExternalFootswitchChangePreventsOriginOverwrite() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = LibraryStore(rootURL: dir)
        let created = try store.createBackup(startedAt: Date(timeIntervalSince1970: 1766318400))
        let bkId = created.backupId
        // Backup has Preset 1 (ok) and Preset 2 (empty). Origin is Preset 1.
        let p1 = makeMinimalPresetJSON(name: "Keep One", gainRaw: 100)
        let bk = makeBackupDocument(usedPresets: [1: p1])
        let saved = try store.saveBackup(
            backupId: bkId, backupData: bk.data,
            manifest: makeValidManifest(backupId: bkId, sha256: bk.sha256)
        )
        let validated = try RestorePlan.validateBackupForRestore(
            backupId: bkId, backup: bk.json, rawBackupData: bk.data,
            manifest: saved.manifest, manifestValid: true, digestVerified: true
        ).get()

        // Part A: Deleting an INACTIVE slot (Preset 2 while origin is Preset 1) MUST NOT set switchedAny = true!
        let mockInactiveDel = MockRestoreEnv(libraryStore: store)
        mockInactiveDel.currentSlot = 1
        let resDel = await RestoreRunner.run(
            validatedBackup: validated,
            env: mockInactiveDel,
            options: RestoreOptions(mode: .selected, selectedSlots: [2], ensureEmptyCleared: true)
        )
        XCTAssertEqual(resDel.phase, .done)
        XCTAssertFalse(resDel.switchedAny, "Deleting an inactive slot must NOT mark switchedAny = true!")

        // Part B: Restoring ONLY the already-active origin slot (Preset 1) MUST NOT mark switchedAny = true,
        // AND if an external footswitch changed the pedal to Preset 5 right before cleanup, cleanup MUST NOT
        // overwrite the footswitch selection with origin Preset 1 (zero origin switch + zero Mute OFF)!
        let mockFootswitch = MockRestoreEnv(libraryStore: store)
        mockFootswitch.currentSlot = 1
        mockFootswitch.footswitchJumpAfterSlot = (slot: 1, toPreset: 5)
        let resFs = await RestoreRunner.run(
            validatedBackup: validated,
            env: mockFootswitch,
            options: RestoreOptions(mode: .selected, selectedSlots: [1])
        )
        XCTAssertFalse(resFs.switchedAny, "Restoring only the already-active slot must NOT mark switchedAny = true!")
        XCTAssertEqual(mockFootswitch.originReturnAttempts, 0, "Must NOT send an origin switch overwriting an external footswitch change!")
        XCTAssertFalse(resFs.originVerified)
        XCTAssertFalse(resFs.muteRestored)
        XCTAssertEqual(mockFootswitch.muteOffAttempts, 0)
    }

    func testP1_6_FailedMuteOnFreshOffClearsJournalAndPropagatesJournalErrors() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = LibraryStore(rootURL: dir)
        let created = try store.createBackup(startedAt: Date(timeIntervalSince1970: 1766318400))
        let bkId = created.backupId
        let p1 = makeMinimalPresetJSON(name: "Slot One", gainRaw: 100)
        let bk = makeBackupDocument(usedPresets: [1: p1])
        let saved = try store.saveBackup(
            backupId: bkId, backupData: bk.data,
            manifest: makeValidManifest(backupId: bkId, sha256: bk.sha256)
        )
        let validated = try RestorePlan.validateBackupForRestore(
            backupId: bkId, backup: bk.json, rawBackupData: bk.data,
            manifest: saved.manifest, manifestValid: true, digestVerified: true
        ).get()

        // Case A: setAndConfirmMuteOutput(true) fails with ok=false, fresh=true, reportedRaw=0 (pedal confirmed still OFF!):
        // MUST recognize fresh confirmed OFF via isFreshConfirmedOff (NOT isFreshExactMute requiring ok==true) and clear fresh journal!
        let mockFreshOff = MockRestoreEnv(libraryStore: store)
        mockFreshOff.muteOnResultOverride = BackupMuteReadResult(
            ok: false, fresh: true, confirmed: false, reportedRaw: 0, reportedBool: false,
            error: "Pedal refused Mute ON and freshly confirmed OFF (raw 0)."
        )
        let resA = await RestoreRunner.run(
            validatedBackup: validated,
            env: mockFreshOff,
            options: RestoreOptions(mode: .selected, selectedSlots: [1])
        )
        XCTAssertEqual(resA.phase, .failed)
        XCTAssertEqual(resA.code, "mute_unconfirmed")
        XCTAssertTrue(resA.journalCleared, "Fresh confirmed OFF (ok=false, fresh=true, raw=0) MUST clear the fresh journal!")
        XCTAssertNil(try store.getRestoreJournal().journal, "Journal must be cleared when Mute ON failed with fresh OFF readback!")

        // Case B: Same fresh-OFF failure, but clearRestoreJournal FAILS -> error MUST be propagated (NOT discarded)!
        let mockClearFail = MockRestoreEnv(libraryStore: store)
        mockClearFail.muteOnResultOverride = BackupMuteReadResult(
            ok: false, fresh: true, confirmed: false, reportedRaw: 0, reportedBool: false,
            error: "Pedal refused Mute ON and freshly confirmed OFF (raw 0)."
        )
        store.onBeforeRestoreJournalClear = { throw LibraryStoreError.ioError("Simulated clear EIO") }
        let resB = await RestoreRunner.run(
            validatedBackup: validated,
            env: mockClearFail,
            options: RestoreOptions(mode: .selected, selectedSlots: [1])
        )
        store.onBeforeRestoreJournalClear = nil
        XCTAssertEqual(resB.phase, .failed)
        XCTAssertFalse(resB.journalCleared)
        XCTAssertTrue(resB.error?.contains("Simulated clear EIO") == true, "Journal clear error MUST be propagated, got: \(resB.error ?? "nil")")
        // Clean up for Case C
        if let j = try store.getRestoreJournal().journal {
            _ = try store.clearRestoreJournal(backupId: j.backupId, runToken: j.runToken)
        }

        // Case C: Mute ON fails without fresh OFF (ambiguous/timeout) AND persisting mute_unrestored journal FAILS ->
        // journal write error MUST be propagated in result.error!
        let mockWriteFail = MockRestoreEnv(libraryStore: store)
        mockWriteFail.muteOnResultOverride = BackupMuteReadResult(
            ok: false, fresh: false, confirmed: false, reportedRaw: nil, reportedBool: nil,
            error: "Timed out waiting for Mute ON."
        )
        final class WriteCounter: @unchecked Sendable {
            let lock = NSLock()
            var n = 0
            func next() -> Int { lock.withLock { n += 1; return n } }
        }
        let counter = WriteCounter()
        store.onBeforeRestoreJournalWrite = {
            if counter.next() >= 2 { throw LibraryStoreError.ioError("Simulated write ENOSPC") }
        }
        let resC = await RestoreRunner.run(
            validatedBackup: validated,
            env: mockWriteFail,
            options: RestoreOptions(mode: .selected, selectedSlots: [1])
        )
        store.onBeforeRestoreJournalWrite = nil
        XCTAssertEqual(resC.phase, .failed)
        XCTAssertTrue(resC.error?.contains("Simulated write ENOSPC") == true, "Journal write error MUST be propagated, got: \(resC.error ?? "nil")")
    }

    // MARK: - Astra Round-2 Regression Tests (P0 #4)

    func testR2_P0_4_FinalAutoMuteOffBlockedOnExternalChangeLiveMuteLossAndGenBump() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = LibraryStore(rootURL: dir)
        let created = try store.createBackup(startedAt: Date(timeIntervalSince1970: 1766318400))
        let bkId = created.backupId
        let p1 = makeMinimalPresetJSON(name: "Slot One", gainRaw: 100)
        let bk = makeBackupDocument(usedPresets: [1: p1])
        let saved = try store.saveBackup(
            backupId: bkId, backupData: bk.data,
            manifest: makeValidManifest(backupId: bkId, sha256: bk.sha256)
        )
        let validated = try RestorePlan.validateBackupForRestore(
            backupId: bkId, backup: bk.json, rawBackupData: bk.data,
            manifest: saved.manifest, manifestValid: true, digestVerified: true
        ).get()

        // Case A: External preset change arrives right BEFORE final auto Mute OFF!
        let mockExt = MockRestoreEnv(libraryStore: store)
        mockExt.onBeforeMuteOffGuard = { env in env.setExternalPresetChanged(true) }
        let resExt = await RestoreRunner.run(
            validatedBackup: validated,
            env: mockExt,
            options: RestoreOptions(mode: .selected, selectedSlots: [1])
        )
        XCTAssertFalse(resExt.muteRestored, "Final auto Mute OFF MUST be blocked when external preset change occurred!")
        XCTAssertEqual(mockExt.muteOffAttempts, 0, "ZERO Mute OFF attempts allowed after external preset change!")
        if let j = try store.getRestoreJournal().journal {
            _ = try store.clearRestoreJournal(backupId: j.backupId, runToken: j.runToken)
        }

        // Case B: Live Mute ON is lost right BEFORE final auto Mute OFF!
        let mockMuteLost = MockRestoreEnv(libraryStore: store)
        mockMuteLost.onBeforeMuteOffGuard = { env in env.setMuteConfirmed(false) }
        let resMute = await RestoreRunner.run(
            validatedBackup: validated,
            env: mockMuteLost,
            options: RestoreOptions(mode: .selected, selectedSlots: [1])
        )
        XCTAssertFalse(resMute.muteRestored, "Final auto Mute OFF MUST be blocked when live Mute ON was lost!")
        XCTAssertEqual(mockMuteLost.muteOffAttempts, 0, "ZERO Mute OFF attempts allowed after live Mute ON loss!")
        if let j = try store.getRestoreJournal().journal {
            _ = try store.clearRestoreJournal(backupId: j.backupId, runToken: j.runToken)
        }

        // Case C: Preset generation bumps right BEFORE final auto Mute OFF (even if currentPresetNumber is still origin!)
        let mockGenBump = MockRestoreEnv(libraryStore: store)
        mockGenBump.onBeforeMuteOffGuard = { env in env.bumpGeneration() }
        let resGen = await RestoreRunner.run(
            validatedBackup: validated,
            env: mockGenBump,
            options: RestoreOptions(mode: .selected, selectedSlots: [1])
        )
        XCTAssertFalse(resGen.muteRestored, "Final auto Mute OFF MUST be blocked when preset generation bumped!")
        XCTAssertEqual(mockGenBump.muteOffAttempts, 0, "ZERO Mute OFF attempts allowed after generation bump!")
    }
}

// MARK: - Headless MockRestoreEnv

private final class MockRestoreEnv: RestoreEnvironment, @unchecked Sendable {
    private let lock = NSLock()
    let libraryStore: LibraryStore
    var failCaptureSlot: Bool
    var cancelAfterSaveSlot: Int?
    var failApplySlots: Set<Int>
    var mismatchAlwaysSlots: Set<Int>
    var failOriginVerify: Bool

    var currentSlot = 1
    var generation: UInt64 = 1
    var externalChanged = false
    var muteOn = false
    var muteConfirmed = false
    var cancelled = false
    var savedSlots: [Int] = []
    var muteOffAttempts = 0
    var originReturnAttempts = 0
    var footswitchJumpAfterSlot: (slot: Int, toPreset: Int)? = nil
    var muteOnResultOverride: BackupMuteReadResult? = nil
    var onBeforeMuteOffGuard: (@Sendable (MockRestoreEnv) -> Void)? = nil
    var appliedPlans: [Int: PresetImportPlan] = [:]

    func setExternalPresetChanged(_ v: Bool) { lock.withLock { externalChanged = v } }
    func setMuteConfirmed(_ v: Bool) { lock.withLock { muteConfirmed = v; if !v { muteOn = false } } }
    func bumpGeneration() { lock.withLock { generation += 1 } }

    init(
        libraryStore: LibraryStore,
        failCaptureSlot: Bool = false,
        cancelAfterSaveSlot: Int? = nil,
        failApplySlots: Set<Int> = [],
        mismatchAlwaysSlots: Set<Int> = [],
        failOriginVerify: Bool = false
    ) {
        self.libraryStore = libraryStore
        self.failCaptureSlot = failCaptureSlot
        self.cancelAfterSaveSlot = cancelAfterSaveSlot
        self.failApplySlots = failApplySlots
        self.mismatchAlwaysSlots = mismatchAlwaysSlots
        self.failOriginVerify = failOriginVerify
    }

    func preflightInput(isResume: Bool) async -> RestorePreflightInput {
        RestorePreflightInput(connected: true, listReady: true, dirty: false, muteOutput: muteOn, originPreset: currentSlot, isResume: isResume)
    }
    func isStillConnected() async -> Bool { true }
    func isListStillValid(token: Int) async -> Bool { true }
    func isMuteConfirmedOn() async -> Bool { lock.withLock { muteConfirmed && muteOn } }
    func markMuteConfirmedOn(_ on: Bool) async { lock.withLock { muteConfirmed = on } }
    func isDirty() async -> Bool { false }
    func currentPresetNumber() async -> Int { lock.withLock { currentSlot } }
    func currentPresetGeneration() async -> UInt64? { lock.withLock { generation } }
    func externalPresetChangeDetected() async -> Bool { lock.withLock { externalChanged } }
    func isPresetEmpty(_ number: Int) async -> Bool { number > 2 }
    func presetName(_ number: Int) async -> String? { number <= 2 ? "Initial \(number)" : nil }
    func captureSlotName(_ slot: Int) async -> String? { slot == 1 ? (failCaptureSlot ? "Different Cap" : "Silver Jubilee Ch1") : "" }
    func footswitchPreset(_ label: String) async -> Int? { 1 }
    func fwAtLeast23() async -> Bool { true }
    func buildPedalSnapshot() async -> RestorePedalSnapshot {
        RestorePedalSnapshot(
            captureSlots: [1: "Silver Jubilee Ch1"],
            cabSlots: [1: "412 V30"],
            emptyPresets: Set(3...64),
            presetNames: [1: "Initial 1", 2: "Initial 2"],
            currentCabMic: "Dynamic 57",
            currentCabPosition: 3,
            firmware: "2.3.0"
        )
    }
    func stopAudition() async -> Bool { true }
    func readFreshListAndLibrary(timeout: TimeInterval) async -> RestoreListAndLibraryResult {
        RestoreListAndLibraryResult(
            ok: true, presetCount: 64, captureSlotCount: 25, cabSlotCount: 5,
            emptyPresets: Set(3...64), presetNames: [1: "Initial 1", 2: "Initial 2"], listToken: 1
        )
    }
    func readFreshMuteOutput(timeout: TimeInterval, retries: Int) async -> BackupMuteReadResult {
        let on = lock.withLock { muteOn }
        return BackupMuteReadResult(ok: true, fresh: true, confirmed: true, reportedRaw: on ? 1 : 0, reportedBool: on)
    }
    func setAndConfirmMuteOutput(
        _ on: Bool, timeout: TimeInterval, retries: Int, expectedPresetForUnmute: Int?,
        guardBeforeWrite: (@Sendable () async -> String?)?
    ) async -> BackupMuteReadResult {
        if on, let override = muteOnResultOverride {
            return override
        }
        if !on, let hook = lock.withLock({ onBeforeMuteOffGuard }) {
            hook(self)
        }
        if let g = guardBeforeWrite, let err = await g() {
            return BackupMuteReadResult(ok: false, fresh: false, confirmed: false, error: err)
        }
        lock.withLock {
            if !on { muteOffAttempts += 1 }
            muteOn = on
            muteConfirmed = on
        }
        return BackupMuteReadResult(ok: true, fresh: true, confirmed: true, reportedRaw: on ? 1 : 0, reportedBool: on)
    }
    func loadAndSettlePreset(_ number: Int, timeout: TimeInterval, retries: Int, originRestore: Bool, canSwitch: @Sendable () async -> String?) async -> RestoreSwitchResult {
        if let why = await canSwitch() { return RestoreSwitchResult(ok: false, aborted: true, sentSwitch: false, code: why) }
        lock.withLock {
            if originRestore { originReturnAttempts += 1 }
            currentSlot = number
        }
        return RestoreSwitchResult(ok: true, sentSwitch: true, pinnedGeneration: 1)
    }
    func verifyFreshOriginState(_ originPreset: Int, timeout: TimeInterval) async -> RestoreOriginVerifyResult {
        if failOriginVerify { return RestoreOriginVerifyResult(ok: false, reason: "origin_changed") }
        return RestoreOriginVerifyResult(ok: true)
    }
    func deleteAndVerifyEmptyPreset(_ number: Int, timeout: TimeInterval) async -> RestoreDeleteEmptyResult {
        RestoreDeleteEmptyResult(ok: true, verifiedEmpty: true, sentDelete: true)
    }
    func applyPresetPlan(slotNum: Int, plan: PresetImportPlan, applyCabMic: Bool, applyExpression: Bool, expectedGeneration: UInt64?) async -> RestoreApplyResult {
        if failApplySlots.contains(slotNum) {
            return RestoreApplyResult(ok: false, failedSteps: ["Amp gain"], pinnedGeneration: expectedGeneration, error: "Simulated write failure")
        }
        lock.withLock { appliedPlans[slotNum] = plan }
        return RestoreApplyResult(ok: true, pinnedGeneration: expectedGeneration)
    }
    func savePresetSlot(_ number: Int, name: String, timeout: TimeInterval, expectedGeneration: UInt64?) async -> RestoreSaveResult {
        lock.withLock {
            savedSlots.append(number)
            if cancelAfterSaveSlot == number { cancelled = true }
        }
        return RestoreSaveResult(ok: true)
    }
    func reloadAndReadBackPreset(
        _ number: Int, timeout: TimeInterval, expectCabTone: Bool, expectOnFxSlots: [Slot],
        readExpression: Bool, canSwitch: @Sendable () async -> String?
    ) async -> RestoreReadBackResult {
        guard let plan = lock.withLock({ appliedPlans[number] }) else {
            return RestoreReadBackResult(ok: false, error: "No plan")
        }
        var demo = DemoState.demo()
        demo.presetIndex = number - 1
        for k in AmpKnob.allCases { demo.amp[k] = plan.ampRaw[k] ?? 128 }
        if mismatchAlwaysSlots.contains(number) {
            demo.amp[.gain] = ((demo.amp[.gain] ?? 128) + 20) % 256
        }
        demo.captureSlot = 1
        demo.captureVolumeRaw = plan.captureVolumeRaw
        demo.cabSlot = 1
        demo.cabMic = "Dynamic 57"
        demo.cabPosition = 3
        demo.gateOn = plan.gateOn
        demo.gateReduction = plan.gateReductionRaw - 108
        let green808 = Models.pre1.first { $0.name == "Green 808" }!.id
        demo.fxModel = [.pre1: green808, .pre2: green808]
        demo.fxOn = [.pre1: true, .pre2: false, .post1: false, .post2: false, .post3: false]
        demo.tempo = plan.tempoBpm
        let dump = StateDump.parse(StateEncoder.dump(demo, withLists: false))
        let cab = CabSettings(
            libraryIndex: 0, name: "412 V30", mic: "Dynamic 57", position: 3,
            levelDb: Cab.levelNormalizedToDb(Double(plan.cabLevelNorm)),
            highPassHz: Cab.normalizedToHighPass(Double(plan.cabHighPassNorm)),
            lowPassHz: Cab.normalizedToLowPass(Double(plan.cabLowPassNorm)),
            levelNorm: plan.cabLevelNorm, highPassNorm: plan.cabHighPassNorm, lowPassNorm: plan.cabLowPassNorm
        )
        let actual = RestoreActualPreset(
            name: plan.presetName, state: dump, cab: cab,
            activeFXWireFloats: [.pre1: [0.5, 0.5, 0.5]], tempo: plan.tempoBpm
        )
        if let jump = footswitchJumpAfterSlot, jump.slot == number {
            lock.withLock { currentSlot = jump.toPreset }
        }
        return RestoreReadBackResult(ok: true, actual: actual)
    }
    func restoreCaptureSlot(slot: Int, name: String, hash: String?) async -> RestoreSharedSlotResult {
        if failCaptureSlot {
            return RestoreSharedSlotResult(kind: .capture, slot: slot, name: name, ok: false, error: "Capture not in library")
        }
        return RestoreSharedSlotResult(kind: .capture, slot: slot, name: name, ok: true)
    }
    func restoreCabSlot(slot: Int, name: String, isFactory: Bool, mic: String?, position: Int?) async -> RestoreSharedSlotResult {
        RestoreSharedSlotResult(kind: .cab, slot: slot, name: name, ok: true)
    }
    func assignFootswitch(label: String, presetNumber: Int) async -> RestoreFootswitchResult {
        RestoreFootswitchResult(label: label, preset: presetNumber, ok: true)
    }
    func writeRestoreJournal(backupId: String, runToken: String, journal: RestoreJournal, create: Bool) async -> RestoreJournalIOError {
        do {
            _ = try libraryStore.writeRestoreJournal(backupId: backupId, runToken: runToken, journal: journal, create: create)
            return RestoreJournalIOError(ok: true)
        } catch {
            return RestoreJournalIOError(ok: false, error: error.localizedDescription)
        }
    }
    func clearRestoreJournal(backupId: String, runToken: String) async -> RestoreJournalIOError {
        do {
            _ = try libraryStore.clearRestoreJournal(backupId: backupId, runToken: runToken)
            return RestoreJournalIOError(ok: true)
        } catch {
            return RestoreJournalIOError(ok: false, error: error.localizedDescription)
        }
    }
}
