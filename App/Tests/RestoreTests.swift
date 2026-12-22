// Phase D integration tests against NanoCore's FakePedal (no Bluetooth, no real hardware).
// Covers full & selected restore, empty-slot deletion + fresh list verification, Preset 1 omitted
// field-3 type-112 handling, ambiguous save dirty preservation, zero type-137 reads for bypassed FX,
// Settings unmute blocking + immediate abort, live Mute OFF/invalid report clearing confirmed mute,
// expectedGeneration Mute OFF cancellation, mid-restore disconnect recovery + `.index.lock` journal
// re-validation on Restore Mute & Stop, unknown originalMuteOutput guard, and local IR WAV preflight.

import XCTest
import CryptoKit
import NanoCore

@MainActor
final class RestoreTests: XCTestCase {

    // MARK: - Helpers

    private func makeBackupOnDisk(
        rig: StoreRig,
        usedPresets: [Int: JSONValue]
    ) throws -> RestoreValidatedBackup {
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
            "complete": .bool(true),
            "pedal": .object([
                "footswitches": .object([
                    "IA": .number(1),
                    "IB": .number(3),
                    "IIA": .number(7),
                    "IIB": .number(15),
                ]),
                "captureSlots": .array([
                    .object([
                        "slot": .number(1),
                        "source": .string("factory"),
                        "name": .string("Silver Jubilee Ch1"),
                        "hash": .string(String(repeating: "0", count: 62) + "00"),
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
        let sha = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let created = try rig.library.createBackup(startedAt: Date(timeIntervalSince1970: 1766318400))
        let manifest = BackupManifest(
            backupId: created.backupId,
            state: .complete,
            inProgress: false,
            interrupted: false,
            incomplete: false,
            startedAt: "2026-12-21T12:00:00Z",
            finishedAt: "2026-12-21T12:01:00Z",
            originPreset: 2,
            originalMuteOutput: false,
            muteConfirmed: true,
            muteWasForcedOn: true,
            muteRestored: true,
            counts: BackupCounts(ok: usedPresets.count, empty: 64 - usedPresets.count),
            backupSha256: sha,
            firmware: "2.3.0"
        )
        _ = try rig.library.saveBackup(backupId: created.backupId, backupData: data, manifest: manifest)
        return try rig.store.loadAndValidateBackupForRestore(backupId: created.backupId).get()
    }

    private func makePresetJSON(
        name: String,
        gainRaw: Int = 111,
        tempoBpm: Double = 120.0,
        pre2BypassedUnread: Bool = true
    ) -> JSONValue {
        var pre2: [String: JSONValue] = [
            "id": .number(27),
            "model": .string("Green 808"),
            "on": .bool(false),
        ]
        if pre2BypassedUnread {
            pre2["unread"] = .bool(true)
        }
        return .object([
            "name": .string(name),
            "tempo": .object(["value": .number(tempoBpm), "unit": .string("BPM")]),
            "gate": .object([
                "on": .bool(true),
                "reduction": .object(["value": .number(50), "unit": .string("%"), "raw": .number(158)]),
            ]),
            "amp": .object([
                "gain": .object(["value": .number(Double(gainRaw) / 25.5), "raw": .number(Double(gainRaw))]),
                "bass": .object(["value": .number(5.0), "raw": .number(127)]),
                "mid": .object(["value": .number(5.0), "raw": .number(127)]),
                "treble": .object(["value": .number(5.0), "raw": .number(127)]),
                "level": .object(["value": .number(5.0), "raw": .number(127)]),
            ]),
            "capture": .object([
                "on": .bool(true),
                "source": .string("factory"),
                "name": .string("Silver Jubilee Ch1"),
                "hash": .string(String(repeating: "0", count: 62) + "00"),
                "cloudId": .null,
                "slotHint": .number(1),
                "volume": .object(["value": .number(0.0), "unit": .string("dB"), "raw": .number(127)]),
            ]),
            "cab": .object([
                "on": .bool(true),
                "source": .string("factory"),
                "name": .string("412 V30"),
                "slotHint": .number(1),
                "mic": .string("Dynamic 57"),
                "position": .number(3),
                "level": .object(["value": .number(-10.0), "unit": .string("dB"), "raw": .number(Cab.levelDbToNormalized(-10.0))]),
                "highPass": .object(["value": .number(20.0), "unit": .string("Hz"), "raw": .number(Cab.highPassToNormalized(20.0))]),
                "lowPass": .object(["value": .number(20000.0), "unit": .string("Hz"), "raw": .number(Cab.lowPassToNormalized(20000.0))]),
            ]),
            "effects": .object([
                "pre1": .object([
                    "id": .number(27),
                    "model": .string("Green 808"),
                    "on": .bool(true),
                    "params": .object([
                        "Overdrive": .object(["value": .number(5.0), "raw": .number(0.5)]),
                        "Tone": .object(["value": .number(5.0), "raw": .number(0.5)]),
                        "Level": .object(["value": .number(50.0), "unit": .string("%"), "raw": .number(0.5)]),
                    ]),
                ]),
                "pre2": .object(pre2),
                "post1": .null,
                "post2": .null,
                "post3": .null,
            ]),
            "expression": .object(["sweeps": .object([:]), "switches": .object([:])]),
        ])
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
        d.append(contentsOf: u16(1))
        d.append(contentsOf: u16(channels))
        d.append(contentsOf: LE.bytes(sampleRate))
        d.append(contentsOf: LE.bytes(byteRate))
        d.append(contentsOf: u16(blockAlign))
        d.append(contentsOf: u16(bitsPerSample))
        d.append(contentsOf: "data".utf8)
        d.append(contentsOf: LE.bytes(dataBytes))
        d.append(Data(repeating: 0x02, count: Int(dataBytes)))
        return d
    }

    // MARK: - 1. End-to-End Selected Restore (Empty Delete + Save + Read-Back + Mute ON/OFF + Zero Bypassed FX Reads)

    func testSelectedRestoreEndToEndWithEmptyDeletionAndZeroBypassedReads() async throws {
        try await StoreRig.with { rig in
            await rig.pedal.rememberPresets()
            rig.store.restore.settleMs = 5
            rig.store.restore.timing = RestoreTiming(muteTimeoutSeconds: 2, presetTimeoutSeconds: 3, listTimeoutSeconds: 4)

            // Backup has Preset 1 ("Restored One", gain 90) and Preset 3 EMPTY (currently used on DemoState!)
            let validated = try makeBackupOnDisk(rig: rig, usedPresets: [
                1: makePresetJSON(name: "Restored One", gainRaw: 90, tempoBpm: 120.0),
                2: makePresetJSON(name: "Origin Keep", gainRaw: 120, tempoBpm: 96.0),
            ])
            XCTAssertFalse(rig.store.presetIsEmpty(2), "Preset 3 (index 2) starts used on demo pedal")

            let res = await rig.store.runMutedRestore(
                validatedBackup: validated,
                options: RestoreOptions(
                    mode: .selected,
                    selectedSlots: [1, 3],
                    restoreSlots: false,
                    restoreFootswitches: false,
                    applyExpression: false,
                    ensureEmptyCleared: true
                )
            )

            XCTAssertEqual(res.phase, .done, "Expected DONE, got \(res.phase) error=\(res.error ?? "") outcomes=\(res.slotOutcomes)")
            XCTAssertTrue(res.ok)
            XCTAssertEqual(res.counts.verified + res.counts.verifiedWithWarnings, 2)
            XCTAssertEqual(res.counts.mismatch, 0)
            XCTAssertEqual(res.counts.failed, 0)
            XCTAssertTrue(res.originVerified)
            XCTAssertTrue(res.muteRestored)
            XCTAssertTrue(res.journalCleared)
            XCTAssertNil(try rig.library.getRestoreJournal().journal)

            // Preset 3 (index 2) must be deleted and reported empty in fresh metadata!
            XCTAssertTrue(rig.store.presetIsEmpty(2))
            // Origin Preset 2 (index 1) restored and Mute Guitar Output restored back to OFF!
            XCTAssertEqual(rig.store.presetIndex, 1)
            let muteState = await rig.pedal.state.muteOutputs
            XCTAssertFalse(muteState)
            // Zero bypassed FX type-137 reads!
            let bypassed = await rig.pedal.bypassedReads
            XCTAssertEqual(bypassed, 0, "NEVER query bypassed FX slots via type 137!")
        }
    }

    // MARK: - 2. Preset 1 Omitted Field-3 Type-112 Handled & Non-Preset-1 Ambiguous Reply Preserves Dirty

    func testPreset1OmittedField3Type112AcceptedAndNonPreset1AmbiguousPreservesDirty() async throws {
        try await StoreRig.with { rig in
            await rig.pedal.rememberPresets()
            rig.store.restore.settleMs = 5
            rig.store.restore.timing = RestoreTiming(muteTimeoutSeconds: 2, presetTimeoutSeconds: 3, listTimeoutSeconds: 4)

            // Real pedal Preset 1 (index 0) omits field 3 in type-112 reply (`{1: 6, 4: 1}`)!
            await rig.pedal.setOddAnswer(
                to: 3,
                ProtoWriter().int(1, 6).int(4, 1).build(),
                type: 112,
                done: true
            )
            let validated1 = try makeBackupOnDisk(rig: rig, usedPresets: [
                1: makePresetJSON(name: "Preset One 112", gainRaw: 105, tempoBpm: 120.0),
                2: makePresetJSON(name: "JP2C Lead", gainRaw: 120, tempoBpm: 96.0),
            ])
            let res1 = await rig.store.runMutedRestore(
                validatedBackup: validated1,
                options: RestoreOptions(mode: .selected, selectedSlots: [1], restoreSlots: false, restoreFootswitches: false)
            )
            XCTAssertEqual(res1.phase, .done, "Preset 1 omitted field-3 type-112 must succeed, error=\(res1.error ?? "") outcomes=\(res1.slotOutcomes)")
            XCTAssertEqual(res1.counts.verified + res1.counts.verifiedWithWarnings, 1)
            XCTAssertEqual(res1.counts.mismatch, 0)
            XCTAssertEqual(res1.counts.failed, 0)

            // Non-Preset-1 (Preset 3, index 2) receiving omitted field-3 type-112 WITHOUT actually saving (`done: false`):
            // MUST reject as ambiguous, preserve dirty state, and fail the slot (NEVER clear dirty)!
            await rig.pedal.setOddAnswer(
                to: 3,
                ProtoWriter().int(1, 6).int(4, 1).build(),
                type: 112,
                done: false
            )
            let validated3 = try makeBackupOnDisk(rig: rig, usedPresets: [
                2: makePresetJSON(name: "JP2C Lead", gainRaw: 120, tempoBpm: 96.0),
                3: makePresetJSON(name: "Ambiguous Slot 3", gainRaw: 133, tempoBpm: 140.0),
            ])
            let res3 = await rig.store.runMutedRestore(
                validatedBackup: validated3,
                options: RestoreOptions(mode: .selected, selectedSlots: [3], restoreSlots: false, restoreFootswitches: false)
            )
            await rig.pedal.noOddAnswers()
            XCTAssertEqual(res3.phase, .partial)
            XCTAssertEqual(res3.counts.failed, 1)
            XCTAssertTrue(rig.store.dirty, "Ambiguous save reply MUST preserve dirty state!")
            XCTAssertFalse(res3.muteRestored, "Must keep Mute ON when dirty state prevents safe origin switch/unmute!")
        }
    }

    // MARK: - 3. Settings Unmute Blocked During Restore (Zero Mute OFF Writes) AND Aborts Immediately

    func testSettingsUnmuteBlockedDuringRestoreAndAbortsImmediately() async throws {
        try await StoreRig.with { rig in
            await rig.pedal.rememberPresets()
            rig.store.restore.settleMs = 15
            rig.store.restore.timing = RestoreTiming(muteTimeoutSeconds: 2, presetTimeoutSeconds: 3, listTimeoutSeconds: 4)

            let validated = try makeBackupOnDisk(rig: rig, usedPresets: [
                1: makePresetJSON(name: "Slot One", gainRaw: 88),
                2: makePresetJSON(name: "Slot Two", gainRaw: 99),
                3: makePresetJSON(name: "Slot Three", gainRaw: 110),
                4: makePresetJSON(name: "Slot Four", gainRaw: 121),
            ])

            let task = Task {
                await rig.store.runMutedRestore(
                    validatedBackup: validated,
                    options: RestoreOptions(mode: .selected, selectedSlots: [1, 2, 3, 4], restoreSlots: false, restoreFootswitches: false)
                )
            }

            // Wait until restore is actively running presets with Mute ON confirmed
            try await rig.until("restore enters restorePresets with Mute ON") {
                rig.store.restore.running && rig.store.restore.phase == .restorePresets
            }

            let writesBefore = await rig.pedal.writes.count
            // User attempts to unmute in Settings -> MUST be blocked (zero type-67 OFF writes) AND abort immediately!
            rig.store.setMute(.outputs, false)

            let res = await task.value
            XCTAssertEqual(res.phase, .pausedCancelled)
            XCTAssertEqual(res.pauseState, "unmute_aborted")
            XCTAssertFalse(res.journalCleared)

            // Verify ZERO type-67 Mute OFF (field 13 == 0) writes were sent after restore started!
            let laterWrites = await rig.pedal.writes.dropFirst(writesBefore)
            let muteOffWrites = laterWrites.filter { bytes in
                guard Frame.type(of: bytes) == 67, let body = Frame.body(of: bytes) else { return false }
                let f = ProtoFields.parse(body)
                return f.int(13) == 0
            }
            XCTAssertEqual(muteOffWrites.count, 0, "Settings unmute during restore MUST emit ZERO Mute OFF writes!")
            // Journal kept on disk
            XCTAssertNotNil(try rig.library.getRestoreJournal().journal)
        }
    }

    // MARK: - 4. Live OFF/Invalid Type-66 Report Clears Confirmed Mute Immediately

    func testLaterOffOrInvalidType66ReportClearsConfirmedMute() async throws {
        try await StoreRig.with { rig in
            rig.store.restore.flags.setMuteConfirmedOn(true)
            XCTAssertTrue(rig.store.restore.flags.isMuteConfirmedOn)

            // Report with muteOutputsRaw == 0 clears immediately
            var sOff = DeviceSettings()
            sOff.muteOutputsRaw = 0
            sOff.muteOutputs = false
            rig.store.applyMonitoringReport(sOff)
            XCTAssertFalse(rig.store.restore.flags.isMuteConfirmedOn)

            // Report with invalid nonzero muteOutputsRaw == 2 also clears immediately!
            rig.store.restore.flags.setMuteConfirmedOn(true)
            var sInvalid = DeviceSettings()
            sInvalid.muteOutputsRaw = 2
            sInvalid.muteOutputs = true
            rig.store.applyMonitoringReport(sInvalid)
            XCTAssertFalse(rig.store.restore.flags.isMuteConfirmedOn)
        }
    }

    // MARK: - 5. Mid-Restore Recovery: No Auto-Resume, Unknown Mute Guard, & `.index.lock` Re-Validation

    func testRecoveryBannerNoAutoResumeUnknownMuteGuardAndLockRevalidation() async throws {
        try await StoreRig.with { rig in
            let validated = try makeBackupOnDisk(rig: rig, usedPresets: [
                1: makePresetJSON(name: "Slot One", gainRaw: 95),
            ])
            let tokA = "r_111111111111111111111111"
            let tokB = "r_222222222222222222222222"

            // 1. Journal with unknown originalMuteOutput == nil -> button disabled AND zero mute writes!
            let unknownMuteJournal = RestoreJournal(
                backupId: validated.backupId,
                runToken: tokA,
                backupSha256: validated.backupSha256,
                status: .pausedDisconnected,
                mode: .selected,
                startedAt: "2026-12-21T12:00:00Z",
                updatedAt: "2026-12-21T12:01:00Z",
                originPreset: 2,
                originalMuteOutput: nil,
                muteWasForcedOn: true,
                targetSlots: [1],
                pendingSlots: [1]
            )
            _ = try rig.library.writeRestoreJournal(backupId: validated.backupId, runToken: tokA, journal: unknownMuteJournal, create: true)
            rig.store.refreshRestoreRecoveryBanner()
            XCTAssertNotNil(rig.store.restore.activeJournal)
            XCTAssertFalse(rig.store.canRestorePausedMute, "Must disable Restore Mute & Stop when originalMuteOutput is unknown!")

            let writesBeforeUnknown = await rig.pedal.writes.count
            let stopUnknown = await rig.store.restorePausedMuteAndStop()
            XCTAssertFalse(stopUnknown)
            let writesAfterUnknown = await rig.pedal.writes.count
            XCTAssertEqual(writesAfterUnknown, writesBeforeUnknown, "Must send ZERO mute writes when originalMuteOutput is nil!")

            // 2. Replace journal on disk with tokB while UI banner holds stale tokA (originalMuteOutput = false):
            //    `restorePausedMuteAndStop` MUST re-validate under `.index.lock` and send ZERO mute writes!
            var knownA = unknownMuteJournal
            knownA.originalMuteOutput = false
            _ = try rig.library.writeRestoreJournal(backupId: validated.backupId, runToken: tokA, journal: knownA, create: false)
            rig.store.refreshRestoreRecoveryBanner()
            XCTAssertTrue(rig.store.canRestorePausedMute)

            // Simulate another process/run replacing journal with tokB
            _ = try rig.library.clearRestoreJournal(backupId: validated.backupId, runToken: tokA)
            var knownB = knownA
            knownB.runToken = tokB
            _ = try rig.library.writeRestoreJournal(backupId: validated.backupId, runToken: tokB, journal: knownB, create: true)

            let writesBeforeStale = await rig.pedal.writes.count
            let stopStale = await rig.store.restorePausedMuteAndStop()
            XCTAssertFalse(stopStale, "Stale runToken MUST be refused under .index.lock!")
            let writesAfterStale = await rig.pedal.writes.count
            XCTAssertEqual(writesAfterStale, writesBeforeStale, "Stale runToken MUST send ZERO mute writes!")
            // Newer tokB journal MUST remain intact on disk!
            XCTAssertEqual(try rig.library.getRestoreJournal().journal?.runToken, tokB)

            // 3. Now refresh banner to tokB, set Mute ON on pedal, and call restorePausedMuteAndStop -> succeeds!
            await rig.pedal.mutate { $0.muteOutputs = true }
            _ = await rig.store.readFreshMuteOutput()
            rig.store.refreshRestoreRecoveryBanner()
            let stopValid = await rig.store.restorePausedMuteAndStop()
            XCTAssertTrue(stopValid)
            let finalMute = await rig.pedal.state.muteOutputs
            XCTAssertFalse(finalMute)
            XCTAssertNil(try rig.library.getRestoreJournal().journal)
            XCTAssertNil(rig.store.restore.activeJournal)
        }
    }

    // MARK: - 6. Automatic Mute OFF Bound to expectedGeneration (Cancels on Footswitch Switch!)

    func testMuteOffBoundToExpectedGenerationCancelsOnPresetSwitch() async throws {
        try await StoreRig.with { rig in
            await rig.pedal.mutate { $0.muteOutputs = true }
            _ = await rig.store.readFreshMuteOutput()

            // Hold type-67 writes at the transport boundary so a footswitch switch arrives before transmission!
            rig.gate.hold(67)
            let muteTask = Task {
                await rig.store.setAndConfirmMuteOutput(
                    false,
                    timeout: 2.0,
                    retries: 0,
                    expectedPresetForUnmute: rig.store.presetIndex + 1,
                    allowDirtyForUnmute: false
                )
            }
            try await rig.until("type 67 reached write gate") { rig.gate.arrived(67) > 0 }
            // Pedal switches preset via footswitch -> cancels queued/held type-67 write with presetChanged!
            await rig.pedal.pressFootswitch(to: 5, report: true)
            try await rig.until("store saw reported footswitch change") { rig.store.loads.loading || rig.store.presetIndex == 5 }
            try? await Task.sleep(for: .milliseconds(30))
            rig.gate.open(67)

            let res = await muteTask.value
            XCTAssertFalse(res.confirmed)
            let stillMuted = await rig.pedal.state.muteOutputs
            XCTAssertTrue(stillMuted, "Cancelled Mute OFF write MUST keep Mute Guitar Output ON!")
        }
    }

    // MARK: - 7. Local IR WAV Upload Requires Full RIFF/WAVE + MD5 + Preflight

    func testLocalIRWavUploadPreflightAndValidation() async throws {
        try await StoreRig.with { rig in
            let validWav = makeValidWAV()
            let validMd5 = Transfer.md5Hex([UInt8](validWav))
            try rig.library.ensureLayout()
            let irsDir = rig.library.rootURL.appendingPathComponent("irs", isDirectory: true)
            try validWav.write(to: irsDir.appendingPathComponent("\(validMd5).wav"))

            let cabItem = RestoreMissingCab(
                key: "cab:test custom ir",
                name: "Test Custom IR",
                source: "pedal",
                cloudId: nil,
                wavMd5: validMd5,
                localIr: RestoreLocalIRInfo(md5: validMd5, filename: "Test Custom IR.wav", bytes: validWav.count),
                inLibrary: false,
                usedByPresets: [1],
                defaultChoice: .keep
            )

            // Blocked when dirty!
            rig.store.dirty = true
            let dirtyRes = await rig.store.uploadVerifiedLocalIrForRestore(cabItem)
            if case .success = dirtyRes { XCTFail("Must refuse local IR upload when pedal is dirty") }
            rig.store.dirty = false

            // Succeeds when clean & valid WAV + matching MD5!
            let okRes = await rig.store.uploadVerifiedLocalIrForRestore(cabItem)
            if case .failure(let err) = okRes { XCTFail("Expected verified local IR upload to succeed, got \(err)") }
            let userIRs = await rig.pedal.state.userIRs
            XCTAssertTrue(userIRs.contains { IRTransfer.sameName($0, "Test Custom IR") })
        }
    }

    // MARK: - 8. Pre-flight Rejects Tampered Backup & Review Defaults Are Safe

    func testRequestRestoreRejectsTamperedBackupAndSetsSafeReviewDefaults() async throws {
        try await StoreRig.with { rig in
            let validated = try makeBackupOnDisk(rig: rig, usedPresets: [
                1: makePresetJSON(name: "Safe Defaults", gainRaw: 100),
            ])

            // Valid backup opens review session with safe defaults (restoreSlots OFF, applyExpression OFF, safetyAcked OFF!)
            let opened = await rig.store.requestRestoreBackup(backupId: validated.backupId)
            XCTAssertTrue(opened)
            let rev = try XCTUnwrap(rig.store.restore.reviewSession)
            XCTAssertFalse(rev.restoreSlots, "Shared slot restore MUST be OFF by default!")
            XCTAssertFalse(rev.applyExpression, "Expression restore MUST be OFF by default!")
            XCTAssertFalse(rev.safetyAcked, "Safety acknowledgement MUST start unchecked!")
            rig.store.restore.reviewSession = nil

            // Tamper backup.nano-backup.json on disk -> requestRestoreBackup MUST fail closed!
            let bkURL = rig.library.rootURL
                .appendingPathComponent("backups/\(validated.backupId)/backup.nano-backup.json")
            var tampered = try Data(contentsOf: bkURL)
            tampered.append(contentsOf: " ".utf8)
            try tampered.write(to: bkURL)

            let openedTampered = await rig.store.requestRestoreBackup(backupId: validated.backupId)
            XCTAssertFalse(openedTampered)
            XCTAssertNil(rig.store.restore.reviewSession)
            XCTAssertNotNil(rig.store.restore.blockedMessage)
        }
    }
}
