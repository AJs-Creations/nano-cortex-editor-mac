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
        usedPresets: [Int: JSONValue],
        cabSlot1Mic: String = "Dynamic 57",
        cabSlot1Pos: Int = 3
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
                        "mic": .string(cabSlot1Mic),
                        "position": .number(Double(cabSlot1Pos)),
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
        pre2BypassedUnread: Bool = true,
        cabChanges: [String: JSONValue] = [:]
    ) -> JSONValue {
        let cab: [String: JSONValue] = [
            "on": .bool(true),
            "source": .string("factory"),
            "name": .string("412 V30"),
            "slotHint": .number(1),
            "mic": .string("Dynamic 57"),
            "position": .number(3),
            "level": .object(["value": .number(-10.0), "unit": .string("dB"), "raw": .number(Cab.levelDbToNormalized(-10.0))]),
            "highPass": .object(["value": .number(20.0), "unit": .string("Hz"), "raw": .number(Cab.highPassToNormalized(20.0))]),
            "lowPass": .object(["value": .number(20000.0), "unit": .string("Hz"), "raw": .number(Cab.lowPassToNormalized(20000.0))]),
        ]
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
            "cab": .object(cab.merging(cabChanges) { $1 }),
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

    /// Firmware 2.3.0 keeps the old capture and cab names in the list entry of a preset it just deleted (hardware, 2026-12-23):
    /// the restore called 60 and 61 failed though they were gone.
    func testClearedPresetsWhoseEntryKeepsOldNamesAreVerifiedEmpty() async throws {
        try await StoreRig.with { rig in
            await rig.pedal.rememberPresets()
            await rig.pedal.letDeletesLeaveNames(inList: true)
            rig.store.restore.settleMs = 5
            rig.store.restore.timing = RestoreTiming(muteTimeoutSeconds: 2, presetTimeoutSeconds: 3, listTimeoutSeconds: 4)
            let validated = try makeBackupOnDisk(rig: rig, usedPresets: [2: makePresetJSON(name: "Origin Keep")])
            let options = RestoreOptions(mode: .selected, selectedSlots: [3, 4], restoreSlots: false, restoreFootswitches: false,
                                         applyExpression: false, ensureEmptyCleared: true)

            let res = await rig.store.runMutedRestore(validatedBackup: validated, options: options)
            XCTAssertTrue(res.ok, "\(res.phase) \(res.error ?? "") \(res.slotOutcomes)")
            XCTAssertEqual(res.counts.failed, 0)
            XCTAssertEqual(res.counts.verified, 2)
            XCTAssertTrue(rig.store.presetIsEmpty(2) && rig.store.presetIsEmpty(3))

            // A second restore finds nothing left to delete there.
            let from = await rig.sent()
            _ = await rig.store.runMutedRestore(validatedBackup: validated, options: options)
            let types = await rig.types(since: from)
            XCTAssertFalse(types.contains(50))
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

    // MARK: - 6. Automatic Mute OFF Bound to expectedGeneration (Cancels on Footswitch Switch! — P2 #8)

    func testMuteOffBoundToExpectedGenerationCancelsOnPresetSwitch() async throws {
        try await StoreRig.with { rig in
            await rig.pedal.mutate { $0.muteOutputs = true }
            _ = await rig.store.readFreshMuteOutput()

            // Hold type-67 writes at the transport boundary so a footswitch switch arrives before transmission!
            rig.gate.forget()
            rig.gate.hold(67)
            let muteTask = Task {
                await rig.store.setAndConfirmMuteOutput(
                    false,
                    timeout: 2.0,
                    retries: 1,
                    expectedPresetForUnmute: rig.store.presetIndex + 1,
                    allowDirtyForUnmute: false
                )
            }
            try await rig.until("type 67 reached write gate") { rig.gate.arrived(67) >= 1 }
            let sentBeforeOff = await rig.sent()

            // Pedal switches preset via footswitch -> cancels queued/held type-67 write with TransportError.presetChanged!
            await rig.pedal.pressFootswitch(to: 5, report: true)
            try await rig.until("store saw reported footswitch change") { rig.store.loads.loading || rig.store.presetIndex == 5 }
            try? await Task.sleep(for: .milliseconds(30))
            rig.gate.open(67)

            let res = await muteTask.value
            XCTAssertFalse(res.ok)
            XCTAssertFalse(res.confirmed)
            // Assert exact TransportError.presetChanged cancellation path (NOT a generic timeout/failure)!
            XCTAssertTrue(
                res.error?.contains("cancelled OFF write") == true,
                "Expected exact TransportError.presetChanged cancellation error, got: \(res.error ?? "nil")"
            )
            // Assert EXACT transmitted frame count: ZERO type-67 OFF frames delivered (attempt 0 cancelled AND retry 1 suppressed)!
            let deliveredAfterHold = await rig.types(since: sentBeforeOff)
            XCTAssertEqual(
                deliveredAfterHold.filter { $0 == 67 }.count,
                0,
                "ZERO type-67 OFF frames may be transmitted after presetChanged (attempt 0 + retry 1)! Got: \(deliveredAfterHold)"
            )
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

    // MARK: - 9. Astra Round-1 P0 (1): Resume/Stop Overlap Blocked & Synchronous Ownership Claim

    func testP0_1_ResumeStopOverlapBlockedAndOwnershipClaimedSynchronously() async throws {
        try await StoreRig.with { rig in
            await rig.pedal.rememberPresets()
            rig.store.restore.settleMs = 5
            rig.store.restore.timing = RestoreTiming(muteTimeoutSeconds: 2, presetTimeoutSeconds: 3, listTimeoutSeconds: 4)

            let validated = try makeBackupOnDisk(rig: rig, usedPresets: [
                1: makePresetJSON(name: "Overlap Slot 1", gainRaw: 95),
            ])
            let tok = "r_aabbccddeeff001122334455"
            let journal = RestoreJournal(
                backupId: validated.backupId,
                runToken: tok,
                backupSha256: validated.backupSha256,
                status: .pausedDisconnected,
                mode: .selected,
                startedAt: "2026-12-21T12:00:00Z",
                updatedAt: "2026-12-21T12:01:00Z",
                originPreset: 2,
                originalMuteOutput: false,
                muteWasForcedOn: true,
                targetSlots: [1],
                pendingSlots: [1]
            )
            _ = try rig.library.writeRestoreJournal(backupId: validated.backupId, runToken: tok, journal: journal, create: true)
            rig.store.refreshRestoreRecoveryBanner()

            // Part A: While restoringMute == true, busy checks MUST block Resume AND runMutedRestore!
            rig.store.restore.restoringMute = true
            XCTAssertFalse(rig.store.canResumePausedRestore, "canResumePausedRestore must be false while restoringMute!")
            XCTAssertNotNil(rig.store.restoreBusyReason, "restoreBusyReason must include restoringMute!")
            let blockedRes = await rig.store.runMutedRestore(
                validatedBackup: validated,
                options: RestoreOptions(mode: .selected, selectedSlots: [1]),
                resumeJournal: journal
            )
            XCTAssertFalse(blockedRes.ok)
            XCTAssertEqual(blockedRes.code, "busy")
            rig.store.restore.restoringMute = false

            // Part B: Calling resumePausedRestore() MUST claim restore.running SYNCHRONOUSLY before Task executes,
            // so an immediate restorePausedMuteAndStop() returns false with ZERO Mute OFF writes!
            await rig.pedal.mutate { $0.muteOutputs = true }
            _ = await rig.store.readFreshMuteOutput()
            rig.gate.forget()
            rig.gate.hold(1) // Hold readAll inside resumed restore so we can verify Stop is locked out!
            let sentBeforeResume = await rig.sent()

            rig.store.resumePausedRestore(allowUnexpectedChanges: true)
            XCTAssertTrue(rig.store.restore.running, "resumePausedRestore MUST claim restore.running synchronously!")
            XCTAssertFalse(rig.store.canRestorePausedMute, "canRestorePausedMute must flip false immediately on Resume!")

            let stopDuringResume = await rig.store.restorePausedMuteAndStop()
            XCTAssertFalse(stopDuringResume, "Restore Mute & Stop MUST be refused while Resume owns the run!")
            let typesSent = await rig.types(since: sentBeforeResume)
            XCTAssertFalse(typesSent.contains(67), "Refused Stop MUST send ZERO type-67 Mute OFF frames!")

            // Let resumed restore finish cleanly
            rig.gate.open(1)
            try await rig.until("resumed restore finished") { !rig.store.restore.running }
        }
    }

    // MARK: - 10. Astra Round-1 P0 (2): Session Write Gate Blocks Actor-Hop Writes & Save Never Re-Samples Generation

    func testP0_2_SessionWriteGateBlocksActorHopWritesAndSaveNeverResamplesGeneration() async throws {
        try await StoreRig.with { rig in
            await rig.pedal.rememberPresets()
            rig.store.restore.settleMs = 5
            rig.store.restore.timing = RestoreTiming(muteTimeoutSeconds: 2, presetTimeoutSeconds: 3, listTimeoutSeconds: 4)

            // Part A: Session.setMutatingWriteGate synchronously blocks mutating BLE frames across actor hops!
            let session = try XCTUnwrap(rig.store.session)
            await session.setMutatingWriteGate { false }
            let sentBeforeGate = await rig.sent()
            let ampOk = await session.setAmp(.gain, 200)
            XCTAssertFalse(ampOk, "Mutating write must be blocked when restore write gate is closed!")
            let deliveredGated = await rig.types(since: sentBeforeGate)
            XCTAssertTrue(deliveredGated.isEmpty, "ZERO BLE frames may be transmitted when restore write gate is closed! Got: \(deliveredGated)")
            await session.setMutatingWriteGate(nil)

            // Part B: If presetGeneration advances between applyPresetPlan and savePresetSlot
            // (even if pedal switches away AND back to the SAME target slot!), Save MUST use the originally
            // pinned expectedGeneration (NEVER re-sampling!), preserve dirty, and transmit ZERO type-3 Save frames!
            let validated = try makeBackupOnDisk(rig: rig, usedPresets: [
                1: makePresetJSON(name: "Pinned Gen Slot", gainRaw: 111),
            ])
            var sentBeforeHook = 0
            rig.store.restore.testHookBeforeSave = {
                sentBeforeHook = await rig.sent()
                // Bounce preset via footswitch away (slot 5) and right back to slot 0 (Preset 1):
                // state.presetIndex returns to 0, but Session.presetGeneration has strictly incremented!
                await rig.pedal.pressFootswitch(to: 4, report: true)
                try? await Task.sleep(for: .milliseconds(30))
                await rig.pedal.pressFootswitch(to: 0, report: true)
                try? await Task.sleep(for: .milliseconds(40))
            }
            let res = await rig.store.runMutedRestore(
                validatedBackup: validated,
                options: RestoreOptions(mode: .selected, selectedSlots: [1], restoreSlots: false, restoreFootswitches: false)
            )
            rig.store.restore.testHookBeforeSave = nil

            XCTAssertNotEqual(res.phase, .done, "Save must fail closed when presetGeneration advanced before Save!")
            let framesAfterHook = await rig.types(since: sentBeforeHook)
            XCTAssertFalse(framesAfterHook.contains(3), "ZERO type-3 Save frames may be transmitted after pinned generation changed! Got: \(framesAfterHook)")
        }
    }

    // MARK: - 11. Astra Round-1 P0 (3): Persistent Mic Write Blocked on Missing or Wrong-Cab Type-96 Reply

    func testP0_3_PersistentMicWriteBlockedOnMissingOrWrongCabReply() async throws {
        try await StoreRig.with { rig in
            await rig.pedal.rememberPresets()
            rig.store.restore.settleMs = 5
            rig.store.restore.timing = RestoreTiming(muteTimeoutSeconds: 2, presetTimeoutSeconds: 3, listTimeoutSeconds: 4)

            // Backup wants factory cab slot 1 ("412 V30") to have Ribbon 121 pos 2 (pedal starts at Dynamic 57 pos 3).
            let validated = try makeBackupOnDisk(
                rig: rig,
                usedPresets: [1: makePresetJSON(name: "Cab Slot Test", gainRaw: 100)],
                cabSlot1Mic: "Ribbon 121",
                cabSlot1Pos: 2
            )

            // Hold type-95 cab refresh AND inject an UNRELATED wrong-cab type-96 reply with matching mic/pos!
            // Missing correlated reply + wrong-cab reply MUST both be rejected -> ZERO type-94 mic writes sent!
            rig.gate.forget()
            rig.gate.hold(95)
            let sentBefore = await rig.sent()

            let task = Task {
                await rig.store.runMutedRestore(
                    validatedBackup: validated,
                    options: RestoreOptions(mode: .selected, selectedSlots: [1], restoreSlots: true, restoreFootswitches: false)
                )
            }
            try await rig.until("type 95 cab refresh reached gate") { rig.gate.arrived(95) >= 1 }
            // Inject an unrelated unsolicited type-96 reply naming a DIFFERENT cab ("Wrong Cab") with matching mic/pos!
            let wrongRec = ProtoWriter()
                .int(1, 0)
                .string(2, "Wrong Cab")
                .int(3, 1)
                .string(4, "Ribbon 121")
                .string(5, "Wrong Cab/Ribbon 121/1")
            let wrongBody = ProtoWriter().int(1, 6).int(3, 1).message(5, wrongRec).build()
            await rig.pedal.notify(type: 96, body: wrongBody)

            // Let fetchFreshCabSettings time out (1.6s) without releasing type 95, then release type 95 for preset read-back.
            try? await Task.sleep(for: .milliseconds(1750))
            rig.gate.open(95)

            let res = await task.value
            // Shared cab slot restore MUST fail closed (ok == false) and send ZERO persistent cab-mic (type 94 field 3) writes!
            let cabSlotResult = res.slotResults.first { $0.kind == .cab && $0.slot == 1 }
            XCTAssertNotNil(cabSlotResult)
            XCTAssertEqual(cabSlotResult?.ok, false, "Missing/wrong cab reply MUST fail closed on shared cab slot mic check!")
            let laterWrites = await rig.pedal.writes.dropFirst(sentBefore)
            let micWrites = laterWrites.filter { bytes in
                guard Frame.type(of: bytes) == 94, let body = Frame.body(of: bytes) else { return false }
                return ProtoFields.parse(body).message(3) != nil
            }
            XCTAssertEqual(micWrites.count, 0, "ZERO persistent cab mic (type 94 field 3) writes may be sent on missing/wrong cab reply!")
        }
    }

    // MARK: - 12. Astra Round-1 P0 (4) + Round-2 P0 (2) + P1 (6): Held Switch Cancelled Before Delivery, Actual Pedal & Edit Preserved

    func testP0_4_CleanLoadReplyNeverWipesDirtyOrCancelState() async throws {
        try await StoreRig.with { rig in
            await rig.pedal.rememberPresets()
            rig.store.restore.settleMs = 5
            rig.store.restore.timing = RestoreTiming(muteTimeoutSeconds: 2, presetTimeoutSeconds: 3, listTimeoutSeconds: 4)

            let validated = try makeBackupOnDisk(rig: rig, usedPresets: [
                1: makePresetJSON(name: "Target Slot 1", gainRaw: 90),
            ])
            // Pedal starts on Preset 2 (index 1). Hold type-29 preset switch to Preset 1 at the transport gate.
            rig.gate.forget()
            rig.gate.hold(29)
            let sentBeforeSwitch = await rig.sent()
            let task = Task {
                await rig.store.runMutedRestore(
                    validatedBackup: validated,
                    options: RestoreOptions(mode: .selected, selectedSlots: [1], restoreSlots: false, restoreFootswitches: false)
                )
            }
            try await rig.until("type 29 preset switch held at gate") { rig.gate.arrived(29) >= 1 }

            // User makes a hardware knob edit (dirty!) while type-29 switch is HELD at transport boundary:
            // Synchronous gate close (`cancelGatedWriteSync`) MUST cancel the held type-29 write BEFORE delivery
            // with ZERO grace sleep!
            await rig.pedal.turnOnPedal(.amp(.gain), raw: 210)
            try await rig.until("store latched external dirty edit") { rig.store.restore.flags.isExternalDirtyEdit && rig.store.dirty }
            rig.gate.open(29)

            let res = await task.value
            XCTAssertNotEqual(res.phase, .done, "Restore must abort when dirty edit arrived during held preset load!")
            XCTAssertFalse(res.switchedAny, "Cancelled unsent type-29 switch MUST NOT mark switchedAny = true!")
            // Assert ZERO type-29 switch frames actually reached FakePedal!
            let deliveredTypes = await rig.types(since: sentBeforeSwitch)
            XCTAssertFalse(deliveredTypes.contains(29), "Held type-29 switch MUST be cancelled BEFORE delivery! Got: \(deliveredTypes)")
            // Assert ACTUAL FakePedal hardware state + editor state BOTH preserve the user's edit on Preset 2!
            let pedalState = await rig.pedal.state
            XCTAssertEqual(pedalState.presetIndex, 1, "FakePedal MUST remain on Preset 2 (index 1)!")
            XCTAssertEqual(pedalState.amp[.gain], 210, "FakePedal hardware gain=210 edit MUST be preserved!")
            XCTAssertTrue(pedalState.dirty, "FakePedal dirty flag MUST remain true!")
            XCTAssertTrue(rig.store.dirty, "Editor store.dirty MUST remain true!")
            XCTAssertEqual(rig.store.presetIndex, 1, "Editor must still agree with FakePedal on Preset 2!")

            // Round-3 P1 (5): Proven-unsent switch MUST NOT leave `presetUnread == true` — subsequent edits must still work!
            let session = try XCTUnwrap(rig.store.session)
            let followUpOk = await session.setAmp(.gain, 215)
            XCTAssertTrue(followUpOk, "Subsequent edit after truly unsent switch MUST succeed (presetUnread restored)!")
            let updatedGain = await rig.pedal.state.amp[.gain]
            XCTAssertEqual(updatedGain, 215)
        }
    }

    // MARK: - 13. Astra Round-1 P1 (7): Zero-Pending Unknown-Mute Journal Can Be Safely Dismissed

    func testP1_7_ZeroPendingUnknownMuteJournalCanBeSafelyDismissedWithZeroMuteWrites() async throws {
        try await StoreRig.with { rig in
            let validated = try makeBackupOnDisk(rig: rig, usedPresets: [
                1: makePresetJSON(name: "Done Slot 1", gainRaw: 95),
            ])
            let tok = "r_999988887777666655554444"
            let stuckJournal = RestoreJournal(
                backupId: validated.backupId,
                runToken: tok,
                backupSha256: validated.backupSha256,
                status: .muteUnrestored,
                mode: .selected,
                startedAt: "2026-12-21T12:00:00Z",
                updatedAt: "2026-12-21T12:01:00Z",
                originPreset: 2,
                originalMuteOutput: nil,
                muteWasForcedOn: true,
                targetSlots: [1],
                pendingSlots: []
            )
            _ = try rig.library.writeRestoreJournal(backupId: validated.backupId, runToken: tok, journal: stuckJournal, create: true)
            rig.store.refreshRestoreRecoveryBanner()
            XCTAssertNotNil(rig.store.restore.activeJournal)
            XCTAssertFalse(rig.store.canRestorePausedMute, "Restore Mute & Stop must remain disabled when originalMuteOutput is nil!")

            // Clear failure MUST be surfaced and keep the banner intact!
            rig.library.onBeforeRestoreJournalClear = { throw LibraryStoreError.ioError("Simulated EIO on dismiss") }
            let writesBeforeFail = await rig.pedal.writes.count
            XCTAssertFalse(rig.store.dismissUnknownMuteRestoreJournal(), "Dismiss must return false when clear fails!")
            let writesAfterFail = await rig.pedal.writes.count
            XCTAssertEqual(writesAfterFail, writesBeforeFail, "Dismiss must send ZERO mute writes!")
            XCTAssertNotNil(rig.store.restore.activeJournal, "Banner must remain visible when journal clear fails!")
            rig.library.onBeforeRestoreJournalClear = nil

            // Now dismiss succeeds with ZERO mute writes and clears the journal on disk!
            let writesBeforeOk = await rig.pedal.writes.count
            XCTAssertTrue(rig.store.dismissUnknownMuteRestoreJournal(), "Zero-pending unknown-mute journal must be dismissible!")
            let writesAfterOk = await rig.pedal.writes.count
            XCTAssertEqual(writesAfterOk, writesBeforeOk, "Dismiss must send ZERO mute writes!")
            XCTAssertNil(try rig.library.getRestoreJournal().journal)
            XCTAssertNil(rig.store.restore.activeJournal)
        }
    }

    // MARK: - 14. Astra Round-2 P0 (1): Synchronous Stop Ownership & Reconnect Cannot Redirect OFF

    func testR2_P0_1_StartRestorePausedMuteAndStopClaimsSyncAndRejectsReconnect() async throws {
        try await StoreRig.with { rig in
            let validated = try makeBackupOnDisk(rig: rig, usedPresets: [
                1: makePresetJSON(name: "Stop Pin Slot", gainRaw: 95),
            ])
            let tok = "r_1234567890abcdef123456"
            let journal = RestoreJournal(
                backupId: validated.backupId,
                runToken: tok,
                backupSha256: validated.backupSha256,
                status: .pausedDisconnected,
                mode: .selected,
                startedAt: "2026-12-21T12:00:00Z",
                updatedAt: "2026-12-21T12:01:00Z",
                originPreset: 2,
                originalMuteOutput: false,
                muteWasForcedOn: true,
                targetSlots: [1],
                pendingSlots: [1]
            )
            _ = try rig.library.writeRestoreJournal(backupId: validated.backupId, runToken: tok, journal: journal, create: true)
            await rig.pedal.mutate { $0.muteOutputs = true }
            _ = await rig.store.readFreshMuteOutput()
            rig.store.refreshRestoreRecoveryBanner()

            // Calling `startRestorePausedMuteAndStop()` MUST claim `restoringMute` SYNCHRONOUSLY BEFORE its Task runs!
            rig.gate.forget()
            rig.gate.hold(67)
            XCTAssertTrue(rig.store.startRestorePausedMuteAndStop())
            XCTAssertTrue(rig.store.restore.restoringMute, "Must claim restoringMute synchronously before Task runs!")
            XCTAssertFalse(rig.store.canResumePausedRestore, "Resume must be blocked immediately once Stop claimed ownership!")

            // Immediately disconnect + reconnect to a NEW demo pedal session before the Stop Task can finish:
            // The pinned session/connection check MUST abort the old Stop without sending Mute OFF to the NEW session!
            rig.gate.open(67)
            await rig.store.disconnect()
            await rig.store.connect(demo: true, firmware: "2.3.0", demoReplyMs: 2)
            let newPedal = try XCTUnwrap(rig.store.demoPedal)
            await newPedal.mutate { $0.muteOutputs = true }
            try await rig.until("old stop released restoringMute") { !rig.store.restore.restoringMute }
            let newPedalMute = await newPedal.state.muteOutputs
            XCTAssertTrue(newPedalMute, "Queued Stop from previous connection MUST NEVER redirect Mute OFF to a reconnected pedal!")
            // Journal must still remain intact on disk since old Stop aborted!
            XCTAssertNotNil(try rig.library.getRestoreJournal().journal)
        }
    }

    // MARK: - 15. Astra Round-2 P0 (3): Post-Send Diverged Switch Stays Locked (Never Unlocks Stale Old Preset!)

    func testR2_P0_3_PostSendAbortDivergedPresetStaysLockedNeverUnlocksStaleOldPreset() async throws {
        try await StoreRig.with { rig in
            await rig.pedal.rememberPresets()
            rig.store.restore.settleMs = 5
            rig.store.restore.timing = RestoreTiming(muteTimeoutSeconds: 2, presetTimeoutSeconds: 3, listTimeoutSeconds: 4)

            let validated = try makeBackupOnDisk(rig: rig, usedPresets: [
                1: makePresetJSON(name: "Diverge Target", gainRaw: 90),
            ])

            // Wait until type-29 switch has ALREADY been delivered to FakePedal (switching pedal to Preset 1),
            // hold the follow-up type-1 state request inside `selectPreset`, and cancel restore before `selectPreset` returns!
            rig.gate.forget()
            rig.gate.hold(29)
            let task = Task {
                await rig.store.runMutedRestore(
                    validatedBackup: validated,
                    options: RestoreOptions(mode: .selected, selectedSlots: [1], restoreSlots: false, restoreFootswitches: false)
                )
            }
            try await rig.until("type 29 reached gate") { rig.gate.arrived(29) >= 1 }
            // Hold type-1 (state read inside selectPreset) BEFORE releasing type-29 so type-29 actually switches FakePedal!
            let type1Before = rig.gate.arrived(1)
            rig.gate.hold(1)
            rig.gate.open(29)
            try await rig.until("type 1 follow-up state read held after switch") { rig.gate.arrived(1) > type1Before }

            // Confirm FakePedal ALREADY switched to Preset 1 (index 0) while editor still has old Preset 2 (index 1)!
            let pedalIdx = await rig.pedal.state.presetIndex
            XCTAssertEqual(pedalIdx, 0, "FakePedal must have already switched to Preset 1")
            // Now cancel restore and release type-1 so `selectPreset` returns Preset 1's state during cancel!
            rig.store.cancelRestore()
            rig.gate.open(1)

            let res = await task.value
            XCTAssertEqual(res.phase, .pausedCancelled)
            // Because FakePedal diverged to Preset 1 while old state was Preset 2, editor MUST NOT unlock stale Preset 2!
            XCTAssertTrue(
                rig.store.loads.loading || rig.store.reorder.knowledge.unknown,
                "Editor MUST stay locked / unknown when post-send abort diverged from stale old preset!"
            )
            XCTAssertFalse(rig.store.canResumePausedRestore, "Resume must remain blocked until authoritative state is re-synced!")
        }
    }

    // MARK: - 16. Astra Round-2 P1 (5): Tokenized Write Gate Clear Cannot Uninstall Newer Run's Gate

    func testR2_P1_5_TokenizedWriteGateClearCannotUninstallNewerRunGate() async throws {
        try await StoreRig.with { rig in
            let session = try XCTUnwrap(rig.store.session)
            let token1 = await session.setMutatingWriteGate { true }
            let token2 = await session.setMutatingWriteGate { false }

            // Clearing stale token1 MUST NOT uninstall token2's active closed gate!
            await session.clearMutatingWriteGate(token: token1)
            let sentBefore = await rig.sent()
            let blocked = await session.setAmp(.gain, 180)
            XCTAssertFalse(blocked, "Stale token1 clear must NOT uninstall token2's closed gate!")
            let delivered = await rig.types(since: sentBefore)
            XCTAssertTrue(delivered.isEmpty, "ZERO frames may transmit while token2's closed gate is active!")

            // Clearing matching token2 restores normal writes.
            await session.clearMutatingWriteGate(token: token2)
            let allowed = await session.setAmp(.gain, 180)
            XCTAssertTrue(allowed, "Matching token2 clear must uninstall gate cleanly!")
        }
    }

    // MARK: - 17. Astra Round-2 P1 (7): Same-Name Stale Type-96 Reply Before Type-95 Completes Is Strictly Ignored

    func testR2_P1_7_SameNameStaleType96BeforeType95CompletesIsStrictlyIgnored() async throws {
        try await StoreRig.with { rig in
            await rig.pedal.rememberPresets()
            rig.store.restore.settleMs = 5
            rig.store.restore.timing = RestoreTiming(muteTimeoutSeconds: 2, presetTimeoutSeconds: 3, listTimeoutSeconds: 4)

            // Pedal starts on factory cab "412 V30" with Dynamic 57 pos 3.
            // Backup wants "412 V30" with Ribbon 121 pos 2 (DIFFERING mic/pos!).
            let validated = try makeBackupOnDisk(
                rig: rig,
                usedPresets: [1: makePresetJSON(name: "Same Name Stale Cab", gainRaw: 100)],
                cabSlot1Mic: "Ribbon 121",
                cabSlot1Pos: 2
            )

            // Hold type-95 cab refresh BEFORE transmission completes, and inject a SAME-NAME ("412 V30") stale
            // type-96 reply claiming mic is ALREADY "Ribbon 121" pos 2!
            // With `requireWriteComplete: true`, this pre-write stale same-name reply MUST be strictly ignored
            // (so cabSlotResult MUST fail closed with ok == false instead of falsely believing it already matched!).
            rig.gate.forget()
            rig.gate.hold(95)
            let sentBefore = await rig.sent()

            let task = Task {
                await rig.store.runMutedRestore(
                    validatedBackup: validated,
                    options: RestoreOptions(mode: .selected, selectedSlots: [1], restoreSlots: true, restoreFootswitches: false)
                )
            }
            try await rig.until("type 95 held before transmission completes") { rig.gate.arrived(95) >= 1 }

            let staleSameNameRec = ProtoWriter()
                .int(1, 0)
                .string(2, "412 V30")
                .int(3, 1)
                .string(4, "Ribbon 121")
                .string(5, "412 V30/Ribbon 121/1")
            let staleSameNameBody = ProtoWriter().int(1, 6).int(3, 1).message(5, staleSameNameRec).build()
            await rig.pedal.notify(type: 96, body: staleSameNameBody)

            // Wait for fetchFreshCabSettings timeout (1.6s) while type-95 stays held, then open gate for preset read-back.
            try? await Task.sleep(for: .milliseconds(1750))
            rig.gate.open(95)

            let res = await task.value
            let cabSlotResult = res.slotResults.first { $0.kind == .cab && $0.slot == 1 }
            XCTAssertNotNil(cabSlotResult)
            XCTAssertEqual(
                cabSlotResult?.ok,
                false,
                "Same-name stale type-96 arriving BEFORE type-95 completes MUST be ignored (fail closed, NOT falsely ok)!"
            )
            let laterWrites = await rig.pedal.writes.dropFirst(sentBefore)
            let micWrites = laterWrites.filter { bytes in
                guard Frame.type(of: bytes) == 94, let body = Frame.body(of: bytes) else { return false }
                return ProtoFields.parse(body).message(3) != nil
            }
            XCTAssertEqual(micWrites.count, 0, "ZERO persistent cab mic writes allowed when post-write type-96 did not arrive!")
        }
    }

    // MARK: - 18. Astra Round-3 P0 (1): Post-Submission Cancel Throws cancelledAfterSubmission (Never Unsent!)

    func testR3_P0_1_PostSubmissionCancellationThrowsCancelledAfterSubmissionNeverUnsent() async throws {
        // Part A: BluetoothTransport.PendingWrite distinguishes pre-submission vs post-submission cancel!
        let pre = BluetoothTransport.PendingWrite()
        let preTask = Task {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { c in
                    _ = pre.install(c)
                }
            } onCancel: {
                pre.cancel()
            }
        }
        try? await Task.sleep(for: .milliseconds(10))
        preTask.cancel()
        do {
            try await preTask.value
            XCTFail("Expected pre-submission cancel to throw CancellationError")
        } catch is CancellationError {
            // Expected: proven unsent!
        } catch {
            XCTFail("Expected CancellationError for pre-submission cancel, got \(error)")
        }

        let post = BluetoothTransport.PendingWrite()
        let postTask = Task {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { c in
                    if post.install(c) {
                        // Simulate writeValue already submitted to CoreBluetooth, waiting for didWriteValueFor ack!
                        post.transmitIfNotCancelled { }
                    }
                }
            } onCancel: {
                post.cancel()
            }
        }
        try? await Task.sleep(for: .milliseconds(10))
        postTask.cancel()
        do {
            try await postTask.value
            XCTFail("Expected post-submission cancel to throw TransportError.cancelledAfterSubmission")
        } catch TransportError.cancelledAfterSubmission {
            // Expected: possibly sent!
        } catch {
            XCTFail("Expected TransportError.cancelledAfterSubmission, got \(error)")
        }

        // Part B: Session propagates TransportError.cancelledAfterSubmission (NOT .notSent) on post-submission cancel!
        try await StoreRig.with { rig in
            let session = try XCTUnwrap(rig.store.session)
            await rig.pedal.setWriteGate { bytes in
                if Frame.type(of: bytes) == 29 {
                    throw TransportError.cancelledAfterSubmission
                }
            }
            do {
                _ = try await session.selectPreset(index: 0)
                XCTFail("Expected TransportError.cancelledAfterSubmission from selectPreset")
            } catch TransportError.cancelledAfterSubmission {
                // Expected!
            } catch {
                XCTFail("Expected TransportError.cancelledAfterSubmission (NOT notSent!), got \(error)")
            }
            await rig.pedal.setWriteGate(nil)
        }
    }

    // MARK: - 19. Astra Round-3 P0 (2): Hardware Edits During Held Type 50 Delete & Held Type 3 Save

    func testR3_P0_2_HardwareEditDuringHeldDeleteAndHeldSaveCancelsBeforeDeliveryAndPreservesDirty() async throws {
        // Part A: Hardware knob edit during held type-50 delete cancels type-50 BEFORE delivery & preserves edit!
        try await StoreRig.with { rig in
            await rig.pedal.rememberPresets()
            rig.store.restore.settleMs = 5
            rig.store.restore.timing = RestoreTiming(muteTimeoutSeconds: 2, presetTimeoutSeconds: 3, listTimeoutSeconds: 4)

            // Backup has Preset 3 empty (currently used on DemoState).
            let validated = try makeBackupOnDisk(rig: rig, usedPresets: [
                1: makePresetJSON(name: "Slot One", gainRaw: 90),
                2: makePresetJSON(name: "Origin Two", gainRaw: 120),
            ])
            rig.gate.forget()
            rig.gate.hold(50)
            let sentBeforeDelete = await rig.sent()
            let task = Task {
                await rig.store.runMutedRestore(
                    validatedBackup: validated,
                    options: RestoreOptions(mode: .selected, selectedSlots: [3], restoreSlots: false, restoreFootswitches: false, ensureEmptyCleared: true)
                )
            }
            try await rig.until("type 50 delete held at gate") { rig.gate.arrived(50) >= 1 }

            // User turns hardware amp gain knob to 222 while type-50 delete is held!
            await rig.pedal.turnOnPedal(.amp(.gain), raw: 222)
            try await rig.until("store saw dirty edit during held delete") { rig.store.dirty }
            // Round-4 P0 (3): ZERO grace sleep — synchronous gate close MUST have already cancelled the held write!
            rig.gate.open(50)

            let res = await task.value
            XCTAssertNotEqual(res.phase, .done, "Restore must abort when hardware edit arrived during held delete!")
            let delivered = await rig.types(since: sentBeforeDelete)
            XCTAssertFalse(delivered.contains(50), "Held type-50 delete MUST be cancelled BEFORE delivery! Got: \(delivered)")
            let pedalState = await rig.pedal.state
            XCTAssertFalse(rig.store.presetIsEmpty(2), "Preset 3 must NOT have been deleted!")
            XCTAssertEqual(pedalState.amp[.gain], 222, "Hardware edit gain=222 MUST be preserved on pedal!")
            XCTAssertTrue(pedalState.dirty)
            XCTAssertTrue(rig.store.dirty, "Editor store.dirty MUST remain true!")
        }

        // Part B: Hardware knob edit during held type-3 Save cancels type-3 BEFORE delivery & NEVER erases dirty!
        try await StoreRig.with { rig in
            await rig.pedal.rememberPresets()
            rig.store.restore.settleMs = 5
            rig.store.restore.timing = RestoreTiming(muteTimeoutSeconds: 2, presetTimeoutSeconds: 3, listTimeoutSeconds: 4)

            let validated = try makeBackupOnDisk(rig: rig, usedPresets: [
                1: makePresetJSON(name: "Held Save Slot", gainRaw: 90),
            ])
            rig.gate.forget()
            rig.gate.hold(3)
            let sentBeforeSave = await rig.sent()
            let task = Task {
                await rig.store.runMutedRestore(
                    validatedBackup: validated,
                    options: RestoreOptions(mode: .selected, selectedSlots: [1], restoreSlots: false, restoreFootswitches: false)
                )
            }
            try await rig.until("type 3 save held at gate") { rig.gate.arrived(3) >= 1 }

            // User turns hardware amp gain knob to 233 while type-3 Save is held!
            // Note: `store.dirty` is already `true` from applying the preset before Save, so wait specifically for
            // `flags.isExternalDirtyEdit` (set synchronously when the hardware BLE notification reaches PedalStore),
            // then IMMEDIATELY release the gate with ZERO grace sleep!
            await rig.pedal.turnOnPedal(.amp(.gain), raw: 233)
            try await rig.until("store latched external dirty edit during held save") { rig.store.restore.flags.isExternalDirtyEdit }
            // Round-4 P0 (3): ZERO grace sleep — synchronous gate close MUST have already cancelled the held Save!
            rig.gate.open(3)

            let res = await task.value
            XCTAssertNotEqual(res.phase, .done, "Restore must fail/abort when hardware edit arrived during held Save!")
            let delivered = await rig.types(since: sentBeforeSave)
            XCTAssertFalse(delivered.contains(3), "Held type-3 Save MUST be cancelled BEFORE delivery! Got: \(delivered)")
            let pedalState = await rig.pedal.state
            XCTAssertEqual(pedalState.amp[.gain], 233, "Hardware edit gain=233 MUST be preserved on pedal!")
            XCTAssertTrue(pedalState.dirty, "FakePedal dirty flag MUST remain true!")
            XCTAssertTrue(rig.store.dirty, "Editor store.dirty MUST NEVER be erased!")
        }
    }

    // MARK: - 20. Astra Round-3 P0 (3): Timed-Out Held Automatic Mute OFF Cancelled & Never Lands After Exit

    func testR3_P0_3_TimedOutHeldAutomaticMuteOffCancelledAndNeverLandsAfterRestoreExits() async throws {
        try await StoreRig.with { rig in
            await rig.pedal.rememberPresets()
            rig.store.restore.settleMs = 5
            // Short mute timeout so held final automatic OFF times out quickly!
            rig.store.restore.timing = RestoreTiming(muteTimeoutSeconds: 0.35, presetTimeoutSeconds: 3, listTimeoutSeconds: 4)

            let validated = try makeBackupOnDisk(rig: rig, usedPresets: [
                1: makePresetJSON(name: "Timeout Off Slot", gainRaw: 95),
            ])

            // Let Mute ON succeed, then hold the FINAL automatic Mute OFF (type 67) past timeout!
            rig.gate.forget()
            let task = Task {
                await rig.store.runMutedRestore(
                    validatedBackup: validated,
                    options: RestoreOptions(mode: .selected, selectedSlots: [1], restoreSlots: false, restoreFootswitches: false)
                )
            }
            try await rig.until("Mute ON confirmed on pedal") { await rig.pedal.state.muteOutputs == true }
            rig.gate.forget()
            rig.gate.hold(67)

            // Round-4 Tests (5): Prove automatic Mute OFF (type 67) actually reached the gate before timing out!
            try await rig.until("automatic Mute OFF type 67 reached gate") { rig.gate.arrived(67) >= 1 }

            // Wait for `runMutedRestore` to time out and EXIT COMPLETELY while type-67 OFF is held!
            let res = await task.value
            XCTAssertGreaterThanOrEqual(rig.gate.arrived(67), 1, "Automatic Mute OFF must have reached the gate")
            XCTAssertFalse(res.muteRestored, "Timed-out automatic Mute OFF must NOT report muteRestored = true!")
            XCTAssertFalse(rig.store.restore.running)
            let sentAtExit = await rig.sent()

            // Now release the gate AFTER restore has exited and torn down its write gate!
            rig.gate.open(67)
            try? await Task.sleep(for: .milliseconds(80))

            let deliveredAfterExit = await rig.types(since: sentAtExit)
            XCTAssertFalse(
                deliveredAfterExit.contains(67),
                "Timed-out held automatic Mute OFF MUST be cancelled before exit and NEVER land later! Got: \(deliveredAfterExit)"
            )
            let stillMuted = await rig.pedal.state.muteOutputs
            XCTAssertTrue(stillMuted, "Pedal MUST remain safely muted ON after restore exited with timed-out OFF!")
        }
    }

    // MARK: - 21. Astra Round-3 P1 (4): Scoped Cancellation Does Not Cancel Subsequent Run's Writes

    func testR3_P1_4_ScopedCancellationDoesNotCancelSubsequentRunWrites() async throws {
        try await StoreRig.with { rig in
            let session = try XCTUnwrap(rig.store.session)
            let token1 = await session.setMutatingWriteGate { true }
            let token2 = await session.setMutatingWriteGate { true }

            rig.gate.forget()
            rig.gate.hold(26) // Amp gain frame type
            let writeTask = Task { await session.setAmp(.gain, 177) }
            try await rig.until("amp write held under token2") { rig.gate.arrived(26) >= 1 }

            // Stale cancellation for token1 MUST NOT cancel token2's in-flight write!
            await session.cancelGatedWrites(token: token1)
            try? await Task.sleep(for: .milliseconds(20))
            rig.gate.open(26)

            let ok = await writeTask.value
            XCTAssertTrue(ok, "Stale cancelGatedWrites(token: token1) MUST NOT cancel token2's write!")
            await session.clearMutatingWriteGate(token: token2)
        }
    }

    // MARK: - 22. Astra Round-3 P1 (6): Per-Preset Readback Ignores Uncorrelated Cab Reply & Uses Fresh Correlated Read

    func testR3_P1_6_PerPresetReadbackIgnoresUncorrelatedCabReplyAndUsesFreshCorrelatedRead() async throws {
        try await StoreRig.with { rig in
            await rig.pedal.rememberPresets()
            rig.store.restore.settleMs = 5
            rig.store.restore.timing = RestoreTiming(muteTimeoutSeconds: 2, presetTimeoutSeconds: 3, listTimeoutSeconds: 4)

            // Selected-preset restore (restoreSlots: false) with factory cab slot 1 ("412 V30").
            let validated = try makeBackupOnDisk(
                rig: rig,
                usedPresets: [1: makePresetJSON(name: "Correlated Cab Readback", gainRaw: 112)]
            )

            // Hold Save (type 3) so we can engage the type-95 hold strictly for reloadAndReadBackOnMain!
            rig.gate.forget()
            rig.gate.hold(3)

            let task = Task {
                await rig.store.runMutedRestore(
                    validatedBackup: validated,
                    options: RestoreOptions(mode: .selected, selectedSlots: [1], restoreSlots: false, restoreFootswitches: false)
                )
            }

            try await rig.until("Save type-3 reached gate") { rig.gate.arrived(3) >= 1 }
            // Round-4 Tests (5): Baseline type-95 count AFTER Save reached the gate so pre-Save loads cannot satisfy it!
            let preSave95 = rig.gate.arrived(95)
            rig.gate.hold(95)
            rig.gate.open(3)

            try await rig.until("post-Save readback issued explicit type-95 cab refresh") { rig.gate.arrived(95) > preSave95 }

            // Inject bogus uncorrelated type-96 (wrong cab/mic!) while type-95 is held before transmission completes.
            // If reloadAndReadBackOnMain accepted uncorrelated replies, it would finish immediately with this bogus
            // cab and fail verification; instead it MUST ignore it and wait for its own post-write correlated reply!
            let bogusRec = ProtoWriter()
                .int(1, 0)
                .string(2, "Bogus Uncorrelated Cab")
                .int(3, 1)
                .string(4, "Condenser 414")
                .string(5, "Bogus/Condenser 414/1")
            let bogusBody = ProtoWriter().int(1, 6).int(3, 1).message(5, bogusRec).build()
            await rig.pedal.notify(type: 96, body: bogusBody)
            try? await Task.sleep(for: .milliseconds(50))

            // Release the held type-95 so the real post-write correlated reply arrives!
            rig.gate.open(95)

            let res = await task.value
            XCTAssertGreaterThanOrEqual(
                rig.gate.arrived(95),
                preSave95 + 1,
                "Post-Save readback must have issued its own type-95 cab refresh after Save!"
            )
            XCTAssertEqual(res.phase, .done, "Per-preset read-back must ignore uncorrelated type-96 and verify via fresh correlated type-95 -> 96! Got: \(res)")
            let p1 = try XCTUnwrap(res.slotOutcomes.first { $0.number == 1 })
            XCTAssertTrue(
                p1.outcome.status == .verified || p1.outcome.status == .verifiedWithWarnings,
                "Expected verified or verifiedWithWarnings, got \(p1.outcome)"
            )
            XCTAssertEqual(p1.outcome.diffs, [], "Must have ZERO read-back diffs after ignoring uncorrelated bogus type-96!")
            XCTAssertEqual(p1.outcome.retries, 0, "Must verify on first pass without retrying due to bogus type-96!")
            XCTAssertFalse(
                p1.outcome.warnings.contains { $0.contains("Bogus") || $0.contains("414") },
                "Uncorrelated bogus type-96 must never leak into read-back warnings: \(p1.outcome.warnings)"
            )
            XCTAssertEqual(res.counts.mismatch, 0)
            XCTAssertEqual(res.counts.failed, 0)
            XCTAssertEqual(res.muteRestored, true)
        }
    }

    // MARK: - 23. Astra Round-4 P0 (1): Held Stop Mute OFF Cancelled Past Both Timeouts & Never Lands After Exit

    func testR4_P0_1_HeldStopMuteOffCancelledPastBothTimeoutsAndNeverLandsAfterExit() async throws {
        try await StoreRig.with { rig in
            rig.store.restore.timing = RestoreTiming(muteTimeoutSeconds: 0.30, presetTimeoutSeconds: 3, listTimeoutSeconds: 4)
            let validated = try makeBackupOnDisk(rig: rig, usedPresets: [
                1: makePresetJSON(name: "Stop Timeout Slot", gainRaw: 95),
            ])
            let runToken = RestoreJournalValidator.generateRunToken()
            let j = RestoreJournal(
                backupId: validated.backupId,
                runToken: runToken,
                backupSha256: validated.backupSha256,
                status: .pausedDisconnected,
                mode: .selected,
                startedAt: "2026-12-22T00:00:00.000Z",
                updatedAt: "2026-12-22T00:00:00.000Z",
                originPreset: 2,
                originPresetWasEmpty: false,
                originPresetName: "Origin",
                originalMuteOutput: false,
                muteConfirmed: true,
                muteWasForcedOn: true,
                muteRestored: false,
                switchedAny: true,
                targetSlots: [1],
                pendingSlots: [1]
            )
            _ = try rig.library.writeRestoreJournal(backupId: validated.backupId, runToken: runToken, journal: j, create: true)
            await rig.pedal.mutate { $0.muteOutputs = true }
            rig.store.refreshRestoreRecoveryBanner()
            XCTAssertNotNil(rig.store.restore.activeJournal)

            rig.gate.forget()
            rig.gate.hold(67)
            let stopTask = Task { await rig.store.restorePausedMuteAndStop() }

            // Wait until BOTH Stop attempts (initial + retry) have reached the gate and timed out!
            try await rig.until("Stop attempt 1 type-67 reached gate") { rig.gate.arrived(67) >= 1 }
            let ok = await stopTask.value
            XCTAssertFalse(ok, "Held Stop OFF past both timeouts must return false!")
            XCTAssertFalse(rig.store.restore.restoringMute, "Ownership must be released after Stop exits!")
            XCTAssertGreaterThanOrEqual(rig.gate.arrived(67), 2, "Both Stop Mute OFF attempts must have been attempted and timed out!")

            let sentAtExit = await rig.sent()
            rig.gate.open(67)
            try? await Task.sleep(for: .milliseconds(80))

            let deliveredAfterExit = await rig.types(since: sentAtExit)
            XCTAssertFalse(
                deliveredAfterExit.contains(67),
                "Timed-out held Stop Mute OFF MUST be cancelled before ownership releases and NEVER land after exit! Got: \(deliveredAfterExit)"
            )
            let stillMuted = await rig.pedal.state.muteOutputs
            XCTAssertTrue(stillMuted, "Pedal MUST remain safely muted ON after Stop timed out!")
            XCTAssertNotNil(rig.store.restore.activeJournal, "Journal must remain active on disk after Stop failed!")
        }
    }

    // MARK: - 24. Astra Round-4 P0 (2) + Round-5: Acked Switch Followed By Queued State-Read `notSent` Keeps Locked & Marks switchedAny

    func testR4_P0_2_AckedSwitchFollowedByQueuedStateReadTimeoutKeepsStateLockedAndMarksSwitchedAny() async throws {
        try await StoreRig.with { rig in
            await rig.pedal.rememberPresets()
            rig.store.restore.settleMs = 5
            rig.store.restore.timing = RestoreTiming(muteTimeoutSeconds: 0.5, presetTimeoutSeconds: 0.35, listTimeoutSeconds: 2)

            let validated = try makeBackupOnDisk(rig: rig, usedPresets: [
                1: makePresetJSON(name: "Switched Then Queued NotSent", gainRaw: 105),
            ])
            XCTAssertEqual(rig.store.presetIndex, 1, "Starts on origin Preset 2 (index 1)")
            let session = try XCTUnwrap(rig.store.session)

            rig.gate.forget()
            let task = Task {
                await rig.store.runMutedRestore(
                    validatedBackup: validated,
                    options: RestoreOptions(mode: .selected, selectedSlots: [1], restoreSlots: false, restoreFootswitches: false)
                )
            }
            // Wait until Mute ON is confirmed, then hold BOTH type-29 and type-95 so we can place type-95
            // directly behind type-29 in `Session.queue`!
            try await rig.until("Mute ON confirmed on pedal") { await rig.pedal.state.muteOutputs == true }
            rig.gate.hold(29, 95)
            defer {
                rig.gate.open(29)
                rig.gate.open(95)
            }

            try await rig.until("type-29 preset switch held at gate") { rig.gate.arrived(29) >= 1 }
            // Queue a non-gated type-95 cab refresh right behind the in-flight type-29 so that the moment
            // type-29 completes and switches the pedal, `pump()` blocks on type-95 — keeping `selectPreset`'s
            // follow-up type-1 (`requestState`) UNSENT in `Session.queue` until its timeout fires `TransportError.notSent`!
            await session.refreshCab(slot: 1)
            let type1Before = rig.gate.arrived(1)
            rig.gate.open(29)

            // Wait until type-29 switch ACTUALLY switched FakePedal to Preset 1 (index 0) and type-95 blocked pump()!
            try await rig.until("FakePedal switched to Preset 1 via acked type-29") { await rig.pedal.state.presetIndex == 0 }
            try await rig.until("type-95 blocking Session.pump at gate") { rig.gate.arrived(95) >= 1 }

            let res = await task.value
            XCTAssertEqual(
                rig.gate.arrived(1),
                type1Before,
                "Follow-up type-1 MUST have timed out IN Session.queue (queued TransportError.notSent, never reaching markSent/transport)!"
            )
            XCTAssertNotEqual(res.phase, .done, "Restore must NOT succeed when follow-up type-1 state read failed with queued notSent!")
            XCTAssertTrue(
                res.switchedAny,
                "Acked type-29 followed by queued type-1 notSent MUST report switchedAny = true (never masked as unsent switch)!"
            )
            XCTAssertTrue(
                rig.store.loads.loading,
                "Editor MUST stay locked (loads.loading == true) instead of unlocking stale Preset 2 after type-29 switched the pedal!"
            )
            XCTAssertFalse(
                rig.store.mayEdit(),
                "Edits must be blocked while state is locked/unconfirmed after a sent switch!"
            )
        }
    }

    // MARK: - 25. Astra Round-4 P0 (3): Synchronous Gate Close Cancels Held BluetoothTransport Write Before bleQueue Submits

    func testR4_P0_3_SynchronousGateCloseCancelsHeldBluetoothTransportWriteWithZeroSleep() async throws {
        let bleQueue = DispatchQueue(label: "test.r4.p0.3.sync-cancel")
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var _ampWrites = 0
            private var _metaWrites = 0
            func incAmp() { lock.withLock { _ampWrites += 1 } }
            func incMeta() { lock.withLock { _metaWrites += 1 } }
            var ampWrites: Int { lock.withLock { _ampWrites } }
            var metaWrites: Int { lock.withLock { _metaWrites } }
        }
        final class TransportBox: @unchecked Sendable { var transport: BluetoothTransport? }
        let counter = Counter()
        let box = TransportBox()
        let transport = BluetoothTransport(testQueue: bleQueue) { data in
            let t = Frame.type(of: Array(data))
            if t == 1 {
                counter.incMeta()
                bleQueue.async { box.transport?.deliverTestWriteAck() }
            } else if t == 26 {
                counter.incAmp()
                bleQueue.async { box.transport?.deliverTestWriteAck() }
            }
        }
        box.transport = transport
        let tx26Started = LockedFlag(false)
        let session = Session(transport: transport, tap: { dir, bytes, _ in
            if dir == .tx, Frame.type(of: bytes) == 26 { tx26Started.set(true) }
        })
        let connectTask = Task { _ = try? await session.connect() }
        defer { connectTask.cancel() }

        // Wait until `session.connected == true` and the initial type-1 write has been acked so pump() is idle.
        let deadline1 = Date().addingTimeInterval(2)
        while Date() < deadline1 {
            let conn = await session.connected
            if conn && counter.metaWrites >= 1 { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let isConn = await session.connected
        XCTAssertTrue(isConn, "Session must be connected before testing BluetoothTransport write cancellation")
        try await Task.sleep(for: .milliseconds(15))

        let gateOpen = LockedFlag(true)
        let token = await session.setMutatingWriteGate { gateOpen.value }

        // Block bleQueue so BluetoothTransport.write enqueues its submission block behind our barrier!
        let bleRelease = DispatchSemaphore(value: 0)
        await withCheckedContinuation { (entered: CheckedContinuation<Void, Never>) in
            bleQueue.async {
                entered.resume()
                bleRelease.wait()
            }
        }

        // Start a gated mutating write (type 26 amp gain) and wait until Session.pump dispatches it to BluetoothTransport.
        let writeFinished = LockedFlag(false)
        let writeTask = Task {
            let ok = await session.setAmp(.gain, 200)
            writeFinished.set(true)
            return ok
        }
        let deadline2 = Date().addingTimeInterval(2)
        while !tx26Started.value && Date() < deadline2 {
            try await Task.sleep(for: .milliseconds(2))
        }
        XCTAssertTrue(tx26Started.value, "Session.pump must have dispatched type-26 write into BluetoothTransport")
        // Give BluetoothTransport.write a moment to enqueue its `queue.async` closure behind our blocked bleQueue barrier.
        try await Task.sleep(for: .milliseconds(25))
        XCTAssertFalse(writeFinished.value, "Write must be actively suspended inside BluetoothTransport waiting on bleQueue")

        // Close gate + call SYNCHRONOUS cancelGatedWriteSync, then IMMEDIATELY release bleQueue with ZERO sleep!
        gateOpen.set(false)
        session.cancelGatedWriteSync(token: token)
        bleRelease.signal()

        let ok = await writeTask.value
        // Drain bleQueue to prove the queued block executed and saw cancellation!
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            bleQueue.async { c.resume() }
        }
        XCTAssertFalse(ok, "Synchronously cancelled gated write must return false!")
        XCTAssertEqual(counter.ampWrites, 0, "BluetoothTransport MUST NOT submit type-26 cancelled synchronously right before bleQueue runs!")
        await session.clearMutatingWriteGate(token: token)
        await session.disconnect()
    }

    // MARK: - 26. Astra Round-4 P1 (4): Ambiguous Save Preserves Dirty When Hardware Edit Occurred

    func testR4_P1_4_AmbiguousSaveNeverClearsDirtyWhenHardwareEditOccurred() async throws {
        try await StoreRig.with { rig in
            await rig.pedal.rememberPresets()
            rig.store.restore.settleMs = 5
            rig.store.restore.timing = RestoreTiming(muteTimeoutSeconds: 2, presetTimeoutSeconds: 3, listTimeoutSeconds: 4)

            // Preset 3 (index 2) gets an ACTUAL ambiguous Save reply (`type 4` with missing field 3, `done: true`)!
            // Note: FakePedal substitutes `done: true` bodies matching the Save reply type (`type: 4`), so using
            // `type: 4, done: true` with `{1: 6, 4: 1}` (no field 3) causes `Session.saveForRestore` to throw
            // `TransportError.otherAnswer` and genuinely enter the ambiguous Save branch!
            await rig.pedal.setOddAnswer(
                to: 3,
                ProtoWriter().int(1, 6).int(4, 1).build(),
                type: 4,
                done: true
            )
            let validated = try makeBackupOnDisk(rig: rig, usedPresets: [
                3: makePresetJSON(name: "Ambiguous Dirty Save", gainRaw: 108),
            ])

            rig.gate.forget()
            rig.gate.hold(3)
            let task = Task {
                await rig.store.runMutedRestore(
                    validatedBackup: validated,
                    options: RestoreOptions(mode: .selected, selectedSlots: [3], restoreSlots: false, restoreFootswitches: false)
                )
            }

            try await rig.until("Save type-3 reached gate") { rig.gate.arrived(3) >= 1 }
            // Hold type-1 so savePresetSlotOnMain pauses inside `catch TransportError.otherAnswer` (`readTheList()`)!
            let preSave1 = rig.gate.arrived(1)
            rig.gate.hold(1)
            rig.gate.open(3)

            try await rig.until("ambiguous save branch fired and started fresh list check (type-1)") {
                rig.gate.arrived(1) > preSave1 && rig.store.log.contains { $0.contains("ambiguous answer for Preset 3") }
            }

            // Hardware knob edit arrives during ambiguous save verification!
            await rig.pedal.turnOnPedal(.amp(.gain), raw: 244)
            try await rig.until("store latched external dirty edit") { rig.store.restore.flags.isExternalDirtyEdit }
            // Even if the pedal's state dump reports clean (`dirty == false`), `isExternalDirtyEdit` + edit sequence
            // MUST prevent `catch TransportError.otherAnswer` from clearing `store.dirty`, AND RestoreRunner MUST
            // pause and preserve slot 3 in `pendingSlots` for Resume!
            await rig.pedal.mutate { $0.dirty = false }
            rig.gate.open(1)

            let res = await task.value
            XCTAssertTrue(
                rig.store.log.contains { $0.contains("ambiguous answer for Preset 3") },
                "Test MUST have genuinely exercised the ambiguous Save (`TransportError.otherAnswer`) branch!"
            )
            XCTAssertNotEqual(res.phase, .done, "Ambiguous save with concurrent hardware edit must NOT succeed!")
            XCTAssertEqual(res.pauseState, "dirty", "Restore must pause with dirty state on ambiguous Save hardware edit!")
            XCTAssertEqual(res.counts.verified, 0, "Slot 3 must NOT be verified when hardware edit occurred during ambiguous save!")
            XCTAssertEqual(res.counts.verifiedWithWarnings, 0, "Slot 3 must NOT be verifiedWithWarnings when hardware edit occurred during ambiguous save!")
            XCTAssertEqual(rig.store.restore.activeJournal?.pendingSlots, [3], "Slot 3 MUST remain in pendingSlots for Resume after ambiguous Save hardware edit!")
            XCTAssertTrue(rig.store.dirty, "Ambiguous save MUST NOT clear store.dirty when an external hardware edit occurred!")
        }
    }

    // MARK: - 27. Astra Delta Fix 1: Post-Submission Generic Write Error Keeps `missing[write]` So Late Reply Cannot Confirm Retry

    func testDelta_1_PostSubmissionWriteErrorKeepsMissingWriteCountSoLateReplyCannotConfirmRetry() async throws {
        let bleQueue = DispatchQueue(label: "test.delta.1.missing-write")
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var _meta = 0
            private var _saves = 0
            func incMeta() { lock.withLock { _meta += 1 } }
            func incSave() { lock.withLock { _saves += 1 } }
            var meta: Int { lock.withLock { _meta } }
            var saves: Int { lock.withLock { _saves } }
        }
        final class TransportBox: @unchecked Sendable { var transport: BluetoothTransport? }
        let counter = Counter()
        let box = TransportBox()
        let transport = BluetoothTransport(testQueue: bleQueue) { data in
            let t = Frame.type(of: Array(data))
            if t == 1 {
                counter.incMeta()
                bleQueue.async { box.transport?.deliverTestWriteAck() }
            } else if t == 3 {
                counter.incSave()
            }
        }
        box.transport = transport
        let session = Session(transport: transport)
        let connectTask = Task { _ = try? await session.connect() }
        defer { connectTask.cancel() }

        let deadline1 = Date().addingTimeInterval(2)
        while Date() < deadline1 {
            if await session.connected, counter.meta >= 1 { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let isConn = await session.connected
        XCTAssertTrue(isConn)

        // Save #1 (preset index 40) is submitted to CoreBluetooth, then fails AFTER submission with a generic CBATTError!
        let save1 = Task { try await session.save(index: 40, name: "Try One") }
        let deadline2 = Date().addingTimeInterval(2)
        while counter.saves < 1 && Date() < deadline2 { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(counter.saves, 1, "Save #1 must have been submitted to transport")
        transport.deliverTestWriteAck(error: NSError(domain: "CBATTErrorDomain", code: 14, userInfo: nil))
        do {
            _ = try await save1.value
            XCTFail("Save #1 failed post-submission and must throw")
        } catch {
            // Expected failure!
        }

        // Save #2 (same preset index 40) succeeds its write, then receives ONLY ONE type-4 reply (which could be Save #1's late reply!).
        // Because Save #1 failed AFTER submission, `missing[write]` MUST NOT have been rolled back — so a single reply MUST throw `otherAnswer`!
        let save2 = Task { try await session.save(index: 40, name: "Try Two") }
        let deadline3 = Date().addingTimeInterval(2)
        while counter.saves < 2 && Date() < deadline3 { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(counter.saves, 2, "Save #2 must have been submitted to transport")
        transport.deliverTestWriteAck(error: nil)
        try await Task.sleep(for: .milliseconds(20))
        let singleReplyBody = ProtoWriter().int(1, 6).int(3, 40).int(4, 1).build()
        for chunk in Frame.chunks(body: singleReplyBody, type: 4, pad: false) {
            transport.deliverTestNotification(chunk)
        }

        do {
            let confirmed = try await save2.value
            XCTFail("Single late reply after post-submission write error MUST NOT confirm retry! Got confirmed=\(confirmed)")
        } catch TransportError.otherAnswer {
            // Expected: `missing[write]` stayed incremented so 1 reply was held back and timed out as `otherAnswer`!
        } catch {
            XCTFail("Expected TransportError.otherAnswer, got \(error)")
        }
        await session.disconnect()

        // Part B: Submitted-write disconnect on BluetoothTransport throws `disconnectedAfterSubmission` (NOT `notConnected`),
        // and `Session.pump()` preserves `missing[write]` on `disconnectedAfterSubmission`!
        let bleQueueB = DispatchQueue(label: "test.delta.1b.disconnect-after-submit")
        let counterB = Counter()
        let boxB = TransportBox()
        let transportB = BluetoothTransport(testQueue: bleQueueB) { data in
            let t = Frame.type(of: Array(data))
            if t == 1 {
                counterB.incMeta()
                bleQueueB.async { boxB.transport?.deliverTestWriteAck() }
            } else if t == 3 {
                counterB.incSave()
            }
        }
        boxB.transport = transportB
        // Directly verify BluetoothTransport.disconnect() fails submitted write with `disconnectedAfterSubmission`!
        let directWrite = Task { try await transportB.write(Writes.save(index: 41, name: "Disc Save")) }
        let deadlineB1 = Date().addingTimeInterval(2)
        while counterB.saves < 1 && Date() < deadlineB1 { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(counterB.saves, 1)
        await transportB.disconnect()
        do {
            try await directWrite.value
            XCTFail("Submitted write interrupted by disconnect must throw TransportError.disconnectedAfterSubmission")
        } catch TransportError.disconnectedAfterSubmission {
            // Expected!
        } catch {
            XCTFail("Expected TransportError.disconnectedAfterSubmission (NOT notConnected!), got \(error)")
        }

        // Verify Session preserves `missing[write]` when a submitted save fails with `disconnectedAfterSubmission`!
        let bleQueueC = DispatchQueue(label: "test.delta.1c.missing-preserve")
        let counterC = Counter()
        let boxC = TransportBox()
        let transportC = BluetoothTransport(testQueue: bleQueueC) { data in
            let t = Frame.type(of: Array(data))
            if t == 1 {
                counterC.incMeta()
                bleQueueC.async { boxC.transport?.deliverTestWriteAck() }
            } else if t == 3 {
                counterC.incSave()
            }
        }
        boxC.transport = transportC
        let sessionC = Session(transport: transportC)
        let connectTaskC = Task { _ = try? await sessionC.connect() }
        defer { connectTaskC.cancel() }
        let deadlineC1 = Date().addingTimeInterval(2)
        while Date() < deadlineC1 {
            if await sessionC.connected, counterC.meta >= 1 { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let saveC1 = Task { try await sessionC.save(index: 42, name: "Try C1") }
        let deadlineC2 = Date().addingTimeInterval(2)
        while counterC.saves < 1 && Date() < deadlineC2 { try await Task.sleep(for: .milliseconds(5)) }
        transportC.deliverTestWriteAck(error: TransportError.disconnectedAfterSubmission)
        do { _ = try await saveC1.value; XCTFail("Expected Save C1 to fail") } catch {}

        let saveC2 = Task { try await sessionC.save(index: 42, name: "Try C2") }
        let deadlineC3 = Date().addingTimeInterval(2)
        while counterC.saves < 2 && Date() < deadlineC3 { try await Task.sleep(for: .milliseconds(5)) }
        transportC.deliverTestWriteAck(error: nil)
        try await Task.sleep(for: .milliseconds(20))
        let singleReplyC = ProtoWriter().int(1, 6).int(3, 42).int(4, 1).build()
        for chunk in Frame.chunks(body: singleReplyC, type: 4, pad: false) {
            transportC.deliverTestNotification(chunk)
        }
        do {
            let confirmed = try await saveC2.value
            XCTFail("Single late reply after disconnectedAfterSubmission MUST NOT confirm retry! Got confirmed=\(confirmed)")
        } catch TransportError.otherAnswer {
            // Expected: `missing[write]` stayed incremented!
        } catch {
            XCTFail("Expected TransportError.otherAnswer, got \(error)")
        }
        await sessionC.disconnect()
    }

    // MARK: - 28. Astra Delta Fix 2: Standalone `type-115(true)` During Held Save Cancels Save, Advances Sequence & Preserves Dirty

    func testDelta_2_StandaloneType115DirtyDuringHeldSaveCancelsSaveAdvancesSequenceAndPreservesDirty() async throws {
        try await StoreRig.with { rig in
            await rig.pedal.rememberPresets()
            rig.store.restore.settleMs = 5
            rig.store.restore.timing = RestoreTiming(muteTimeoutSeconds: 2, presetTimeoutSeconds: 3, listTimeoutSeconds: 4)

            let validated = try makeBackupOnDisk(rig: rig, usedPresets: [
                1: makePresetJSON(name: "Standalone 115 Slot", gainRaw: 96),
            ])
            rig.gate.forget()
            rig.gate.hold(3)
            let sentBeforeSave = await rig.sent()
            let task = Task {
                await rig.store.runMutedRestore(
                    validatedBackup: validated,
                    options: RestoreOptions(mode: .selected, selectedSlots: [1], restoreSlots: false, restoreFootswitches: false)
                )
            }

            try await rig.until("Save type-3 reached gate") { rig.gate.arrived(3) >= 1 }
            XCTAssertFalse(rig.store.restore.applyingPreset, "`applyingPreset` MUST be false during Save!")
            let seqBefore = rig.store.live.edits.sequence

            // Inject a STANDALONE `type 115 (dirty = true)` with ZERO live control report!
            await rig.pedal.notify(type: 115, body: ProtoWriter().int(1, 1).int(3, 1).build())
            try await rig.until("standalone type-115 latched external dirty edit") { rig.store.restore.flags.isExternalDirtyEdit }
            // ZERO grace sleep: synchronous gate close must have already cancelled held Save type-3!
            rig.gate.open(3)

            let res = await task.value
            XCTAssertGreaterThan(rig.store.live.edits.sequence, seqBefore, "Standalone type-115(true) must advance live.edits.sequence!")
            let delivered = await rig.types(since: sentBeforeSave)
            XCTAssertFalse(delivered.contains(3), "Held type-3 Save MUST be cancelled BEFORE delivery on standalone type-115(true)! Got: \(delivered)")
            XCTAssertNotEqual(res.phase, .done)
            XCTAssertEqual(res.pauseState, "dirty")
            XCTAssertEqual(rig.store.restore.activeJournal?.pendingSlots, [1])
            XCTAssertTrue(rig.store.dirty, "Editor store.dirty MUST remain true after standalone type-115(true)!")
        }
    }

    // MARK: - 29. Astra Delta Fix 3 + Delta-2 P1 (2): Real Fence Timeout, In-Flight Disconnect, & Pre-Save Dirty Preservation

    func testDelta_3_DrainSessionEventsReturnsFalseOnDisconnectOrTimeout() async throws {
        // Part A: Live fence succeeds, real timeout fails closed, and in-flight disconnect wakes immediately & returns false!
        try await StoreRig.with { rig in
            let session = try XCTUnwrap(rig.store.session)
            let okLive = await rig.store.drainSessionEvents(for: session, timeout: .milliseconds(500))
            XCTAssertTrue(okLive, "Live connected session event fence must succeed!")

            // Real timeout while connected: drop `.fence` emission so the timer actually fires!
            rig.store.testDropEventFence = true
            defer { rig.store.testDropEventFence = false }
            let okTimeout = await rig.store.drainSessionEvents(for: session, timeout: .milliseconds(60))
            XCTAssertFalse(okTimeout, "Timed-out event fence on a connected session MUST explicitly return false!")

            // In-flight disconnect while waiting on a long (5s) fence: must wake immediately and return false!
            let start = Date()
            let fenceTask = Task { await rig.store.drainSessionEvents(for: session, timeout: .seconds(5)) }
            try await Task.sleep(for: .milliseconds(25))
            await rig.store.disconnect()
            let okInFlightDisc = await fenceTask.value
            let elapsed = Date().timeIntervalSince(start)
            XCTAssertFalse(okInFlightDisc, "In-flight disconnect during event fence MUST return false!")
            XCTAssertLessThan(elapsed, 2.0, "In-flight disconnect must wake event fence immediately instead of waiting 5s!")
        }

        // Part B: Pre-Save fence timeout during `runMutedRestore` aborts BEFORE Save AND marks/preserves `store.dirty = true`
        // even when `quietDirty` prevented any `type-115(true)` from arriving yet!
        try await StoreRig.with { rig in
            await rig.pedal.rememberPresets()
            rig.store.restore.settleMs = 5
            rig.store.restore.timing = RestoreTiming(muteTimeoutSeconds: 2, presetTimeoutSeconds: 3, listTimeoutSeconds: 4)
            // Suppress pedal type-115 notifications so `store.dirty` starts false and ONLY `applyPresetPlanOnMain`'s
            // explicit dirty preservation on pre-Save fence failure can set `store.dirty = true`!
            var hooks = FakePedal.Hooks()
            hooks.quietDirty = true
            await rig.pedal.setHooks(hooks)
            rig.store.testDropEventFence = true
            rig.store.restore.testEventFenceTimeout = .milliseconds(60)
            defer {
                rig.store.testDropEventFence = false
                rig.store.restore.testEventFenceTimeout = nil
            }

            let validated = try makeBackupOnDisk(rig: rig, usedPresets: [
                1: makePresetJSON(name: "Fence Timeout Slot", gainRaw: 97),
            ])
            let sentBefore = await rig.sent()
            let res = await rig.store.runMutedRestore(
                validatedBackup: validated,
                options: RestoreOptions(mode: .selected, selectedSlots: [1], restoreSlots: false, restoreFootswitches: false)
            )
            let delivered = await rig.types(since: sentBefore)
            XCTAssertFalse(delivered.contains(3), "Save (type 3) MUST NOT be sent when pre-Save event fence times out!")
            XCTAssertNotEqual(res.phase, .done)
            XCTAssertEqual(res.pauseState, "event_fence_timeout")
            XCTAssertTrue(rig.store.dirty, "Pre-Save event fence failure MUST preserve/mark store.dirty = true!")
        }
    }

    // MARK: - 30. Astra Delta Fix 4 + Delta-2 P2 (4): `applyingPreset` Cleared Immediately On `applyPresetPlanOnMain` Exit

    func testDelta_4_ApplyingPresetClearedImmediatelyOnSkippedSaveWhileRestoreStillRunning() async throws {
        // Part A: Observe `applyingPreset == false` immediately when `applyPresetPlanOnMain` exits,
        // STRICTLY BEFORE `savePresetSlotOnMain` entry or `releaseRestoreOwnershipSync` could mask it!
        try await StoreRig.with { rig in
            await rig.pedal.rememberPresets()
            rig.store.restore.settleMs = 5
            rig.store.restore.timing = RestoreTiming(muteTimeoutSeconds: 2, presetTimeoutSeconds: 3, listTimeoutSeconds: 4)

            let validated = try makeBackupOnDisk(rig: rig, usedPresets: [
                1: makePresetJSON(name: "Apply Exit Clean", gainRaw: 98),
            ])
            var exitObserved = false
            var runningAtApplyExit = false
            var applyingAtApplyExit = true
            rig.store.restore.testOnApplyPlanExit = { applying in
                exitObserved = true
                runningAtApplyExit = rig.store.restore.running
                applyingAtApplyExit = applying
            }
            defer { rig.store.restore.testOnApplyPlanExit = nil }

            let res = await rig.store.runMutedRestore(
                validatedBackup: validated,
                options: RestoreOptions(mode: .selected, selectedSlots: [1], restoreSlots: false, restoreFootswitches: false)
            )
            XCTAssertTrue(exitObserved, "testOnApplyPlanExit must observe applyPresetPlanOnMain exit before Save entry!")
            XCTAssertTrue(runningAtApplyExit, "Restore must still be running immediately on applyPresetPlanOnMain exit!")
            XCTAssertFalse(applyingAtApplyExit, "`applyingPreset` MUST already be false on applyPresetPlanOnMain exit BEFORE Save entry!")
            XCTAssertEqual(res.phase, .done)
            XCTAssertFalse(rig.store.restore.applyingPreset)
        }

        // Part B: When an apply step fails and Save (type 3) is skipped, `applyingPreset` is ALREADY `false`
        // immediately on `applyPresetPlanOnMain` exit while `restore.running == true` (BEFORE ownership release!).
        try await StoreRig.with { rig in
            await rig.pedal.rememberPresets()
            rig.store.restore.settleMs = 5
            rig.store.restore.timing = RestoreTiming(muteTimeoutSeconds: 2, presetTimeoutSeconds: 3, listTimeoutSeconds: 4)

            let validated = try makeBackupOnDisk(rig: rig, usedPresets: [
                1: makePresetJSON(name: "Skipped Save Slot", gainRaw: 98),
            ])
            var exitObserved = false
            var runningAtApplyExit = false
            var applyingAtApplyExit = true
            rig.store.restore.testOnApplyPlanExit = { applying in
                exitObserved = true
                runningAtApplyExit = rig.store.restore.running
                applyingAtApplyExit = applying
            }
            defer { rig.store.restore.testOnApplyPlanExit = nil }

            rig.gate.forget()
            rig.gate.fail(26, 1)
            let sentBefore = await rig.sent()
            let res = await rig.store.runMutedRestore(
                validatedBackup: validated,
                options: RestoreOptions(mode: .selected, selectedSlots: [1], restoreSlots: false, restoreFootswitches: false)
            )
            let delivered = await rig.types(since: sentBefore)
            XCTAssertTrue(exitObserved, "testOnApplyPlanExit must fire on skipped-Save apply exit!")
            XCTAssertTrue(runningAtApplyExit, "Restore must still be running when applyPresetPlanOnMain exits on skipped Save!")
            XCTAssertFalse(applyingAtApplyExit, "`applyingPreset` MUST already be false on skipped-Save exit BEFORE ownership release!")
            XCTAssertFalse(delivered.contains(3), "Save (type 3) must be skipped when apply failed on slot 1!")
            XCTAssertEqual(res.counts.failed, 1)
            XCTAssertFalse(rig.store.restore.applyingPreset)
            XCTAssertTrue(rig.store.dirty)
        }
    }

    // MARK: - Unread cab tone

    private static let unreadTone: [String: JSONValue] = [
        "level": ["value": .number(0), "unit": "dB"], "highPass": ["value": .number(20), "unit": "Hz"],
        "lowPass": ["value": .number(20000), "unit": "Hz"], "x-toneUnread": .bool(true),
    ]

    /// Restores preset 1 on a pedal whose presets hold -9 dB, 150 Hz and 6000 Hz. Gives its outcome, the cab tone fields written,
    /// and the pedal's state with the restored preset loaded again.
    private func restoreFirstPreset(_ rig: StoreRig, cab: [String: JSONValue]) async throws -> (RestoreSlotOutcome, [Int], DemoState) {
        await rig.pedal.mutate { $0.cabLevelDb = -9; $0.cabHighPassHz = 150; $0.cabLowPassHz = 6000 }
        await rig.pedal.rememberPresets()
        rig.store.restore.settleMs = 5
        rig.store.restore.timing = RestoreTiming(muteTimeoutSeconds: 2, presetTimeoutSeconds: 3, listTimeoutSeconds: 4)
        let validated = try makeBackupOnDisk(rig: rig, usedPresets: [1: makePresetJSON(name: "Cab Tone", gainRaw: 90, cabChanges: cab)])
        let before = await rig.sent()
        let res = await rig.store.runMutedRestore(
            validatedBackup: validated,
            options: RestoreOptions(mode: .selected, selectedSlots: [1], restoreSlots: false, restoreFootswitches: false)
        )
        XCTAssertEqual(res.phase, .done, res.error ?? "")
        let outcome = try XCTUnwrap(res.slotOutcomes.first { $0.number == 1 }).outcome
        let writes = await rig.cabToneWrites(since: before)
        await rig.pedal.pressFootswitch(to: 0)
        return (outcome, writes, await rig.pedal.state)
    }

    func testRestoreNeverWritesUnreadCabTone() async throws {
        let cases: [(String, [String: JSONValue], Int)] = [
            ("cab in a slot", [:], 1),
            ("library cab that is also in a slot", ["fromLibrary": .bool(true)], 1),
            ("cab off", ["on": .bool(false)], 0),
        ]
        for (what, changes, slot) in cases {
            try await StoreRig.with { rig in
                let (outcome, writes, st) = try await restoreFirstPreset(rig, cab: Self.unreadTone.merging(changes) { $1 })
                XCTAssertEqual(writes, [], "\(what): no cab level, high pass or low pass may be sent")
                XCTAssertEqual(outcome.status, .verifiedWithWarnings, "\(what): \(outcome)")
                XCTAssertEqual(outcome.diffs, [], what)
                XCTAssertEqual(outcome.warnings.filter { $0.contains("Cab level and filters were unread") }.count, 1, "\(what): \(outcome.warnings)")
                XCTAssertEqual(st.presetNames[0], "Cab Tone", what)
                XCTAssertEqual(st.cabSlot, slot, what)
                XCTAssertEqual(st.cabLevelDb, -9, accuracy: 0.1, what)
                XCTAssertEqual(st.cabHighPassHz, 150, accuracy: 1, what)
                XCTAssertEqual(st.cabLowPassHz, 6000, accuracy: 10, what)
            }
        }
    }

    /// The second try after a mismatch doesn't write it either.
    func testRestoreRetryNeverWritesUnreadCabTone() async throws {
        try await StoreRig.with { rig in
            rig.store.restore.testHookMismatchOnce = (slot: 1, ampGainDelta: 5)
            let (outcome, writes, st) = try await restoreFirstPreset(rig, cab: Self.unreadTone)
            XCTAssertEqual(outcome.retries, 1, "\(outcome)")
            XCTAssertEqual(outcome.status, .verifiedWithWarnings, "\(outcome)")
            XCTAssertEqual(writes, [])
            XCTAssertEqual(st.cabLevelDb, -9, accuracy: 0.1)
        }
    }

    func testRestoreStillWritesKnownCabTone() async throws {
        try await StoreRig.with { rig in
            let (outcome, writes, st) = try await restoreFirstPreset(rig, cab: [:])
            XCTAssertEqual(writes, [5, 6, 7])
            XCTAssertEqual(outcome.diffs, [])
            XCTAssertFalse(outcome.warnings.contains { $0.contains("Cab level and filters were unread") })
            XCTAssertEqual(st.cabLevelDb, -10, accuracy: 0.1)
            XCTAssertEqual(st.cabHighPassHz, 20, accuracy: 1)
            XCTAssertEqual(st.cabLowPassHz, 20000, accuracy: 10)
        }
    }
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: Bool
    init(_ initial: Bool) { self._value = initial }
    var value: Bool { lock.withLock { _value } }
    func set(_ newValue: Bool) { lock.withLock { _value = newValue } }
}
