// End-to-end single-preset JSON export and live-edit import tests through
// PedalStore + Session + FakePedal (no window, no Bluetooth).

import XCTest
import NanoCore

@MainActor
final class PresetFileTests: XCTestCase {
    private static let repoRoot: URL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()

    private func formatExample(_ name: String) throws -> Data {
        try Data(contentsOf: Self.repoRoot.appending(path: "format/examples").appending(path: name))
    }

    // MARK: - Guards

    func testExportAndImportRefusedWhenDisconnectedOrSyncing() async {
        let log = FileManager.default.temporaryDirectory.appending(path: "nano-preset-guard-\(UUID().uuidString)/activity.log")
        defer { try? FileManager.default.removeItem(at: log.deletingLastPathComponent()) }
        let store = PedalStore(logFile: log)

        XCTAssertNotNil(store.presetFileRefusal)
        if case .success = await store.buildCurrentPresetExportData() {
            XCTFail("Export must fail when disconnected")
        }
        let report = await store.importPreset(data: Data("{}".utf8), fileName: "test.json", showReportSheet: false)
        XCTAssertEqual(report.status, .failed)
    }

    // MARK: - Export -> schema valid -> round-trip import as unsaved edits

    func testExportAndRoundTripImportAsUnsavedEdits() async throws {
        try await StoreRig.with { rig in
            rig.store.importSettleMs = 10

            // Configure a rich preset on the fake pedal with custom amp, capture, factory cab mic+pos,
            // gate, active FX, and a bypassed FX (never read live!).
            await rig.pedal.mutate { s in
                s.amp = [.gain: 162, .bass: 110, .mid: 145, .treble: 170, .level: 130]
                s.captureSlot = 4
                s.captureVolumeRaw = 118
                s.cabSlot = 2 // "412 Greenback"
                s.cabMic = "Ribbon 160"
                s.cabPosition = 5
                s.cabLevelDb = -2.0
                s.cabHighPassHz = 95
                s.cabLowPassHz = 7500
                s.gateOn = true
                s.gateReduction = 35
                s.tempo = 108.5
                s.expression[s.presetIndex] = ExpressionAssignments(
                    ranges: [.gain: .init(inverted: false, min: 40, max: 210), .level: .init(inverted: true, min: 20, max: 180)],
                    bypasses: [.pre1: .heelToe(inverted: false, delayMs: 500)]
                )
            }
            _ = await rig.store.refreshState()
            try await rig.settled()

            // Verify bypassed pre2 was NEVER read from the pedal during sync or export.
            let readsBeforeExport = await rig.pedal.bypassedReads
            XCTAssertEqual(readsBeforeExport, 0)

            // Export current preset
            let exportResult = await rig.store.buildCurrentPresetExportData()
            guard case .success(let payload) = exportResult else {
                return XCTFail("Expected export to succeed: \(exportResult)")
            }
            XCTAssertTrue(payload.suggestedName.hasSuffix(".nano-preset.json"))

            // Schema & meaning check on exported JSON
            let checked = NanoPresetChecker.shared.check(payload.data)
            XCTAssertTrue(checked.ok, "Exported JSON must be valid: \(checked.errors)")
            XCTAssertEqual(checked.kind, .preset)
            // Bypassed pre2 was never read live -> exported with unread: true and no params, zero bypassed reads!
            XCTAssertEqual(checked.data?["preset"]?["effects"]?["pre2"]?["unread"]?.boolValue, true)
            XCTAssertNil(checked.data?["preset"]?["effects"]?["pre2"]?["params"])
            XCTAssertEqual(checked.data?["preset"]?["cab"]?["mic"]?.stringValue, "Ribbon 160")
            XCTAssertEqual(checked.data?["preset"]?["cab"]?["position"]?.intValue, 5)
            let readsAfterExport = await rig.pedal.bypassedReads
            XCTAssertEqual(readsAfterExport, 0)

            // Now scramble the pedal's current preset-scoped sound completely so import must rebuild everything!
            // Keep shared cab slot mic/position at Ribbon 160 pos 5 (live-edit import never silently mutates shared cab slots).
            await rig.pedal.mutate { s in
                s.amp = [.gain: 20, .bass: 20, .mid: 20, .treble: 20, .level: 20]
                s.captureSlot = 1
                s.captureVolumeRaw = 200
                s.cabSlot = 1
                s.cabLevelDb = -12.0
                s.cabHighPassHz = 20
                s.cabLowPassHz = 20000
                s.gateOn = false
                s.gateReduction = 0
                s.tempo = 140
                s.dirty = false
                s.expression[s.presetIndex] = nil
            }
            _ = await rig.store.refreshState()
            try await rig.settled()

            let writesBefore = await rig.sent()
            let report = await rig.store.importPreset(data: payload.data, fileName: payload.suggestedName, showReportSheet: false)

            XCTAssertTrue(report.status == .applied || report.status == .appliedWithWarnings, "Unexpected status: \(report)")
            XCTAssertTrue(report.mismatches.isEmpty, "Unexpected read-back mismatches: \(report.mismatches)")

            // Never auto-save or auto-rename!
            let sentTypes = await rig.types(since: writesBefore)
            XCTAssertFalse(sentTypes.contains(3), "Import must NEVER send Save (type 3)")
            XCTAssertFalse(sentTypes.contains(111), "Import must NEVER send Rename (type 111)")
            XCTAssertTrue(rig.store.dirty, "Preset must remain marked unsaved after import")

            // Never query bypassed effects!
            let readsAfterImport = await rig.pedal.bypassedReads
            XCTAssertEqual(readsAfterImport, 0, "Import must NEVER query bypassed effect values")

            // Verify pedal state matches exported preset including cab mic + position!
            let finalPedal = await rig.pedal.state
            XCTAssertEqual(finalPedal.amp[.gain], 162)
            XCTAssertEqual(finalPedal.amp[.bass], 110)
            XCTAssertEqual(finalPedal.amp[.mid], 145)
            XCTAssertEqual(finalPedal.amp[.treble], 170)
            XCTAssertEqual(finalPedal.amp[.level], 130)
            XCTAssertEqual(finalPedal.captureSlot, 4)
            XCTAssertEqual(finalPedal.captureVolumeRaw, 118)
            XCTAssertEqual(finalPedal.cabSlot, 2)
            XCTAssertEqual(finalPedal.cabMic, "Ribbon 160")
            XCTAssertEqual(finalPedal.cabPosition, 5)
            XCTAssertEqual(finalPedal.cabLevelDb, -2.0, accuracy: 0.2)
            XCTAssertEqual(finalPedal.cabHighPassHz, 95, accuracy: 2.0)
            XCTAssertEqual(finalPedal.cabLowPassHz, 7500, accuracy: 25.0)
            XCTAssertTrue(finalPedal.gateOn)
            XCTAssertEqual(finalPedal.gateReduction, 35)
            XCTAssertEqual(finalPedal.tempo, 108.5, accuracy: 0.2)
            XCTAssertEqual(finalPedal.expression[finalPedal.presetIndex]?.ranges[.level], .init(inverted: true, min: 20, max: 180))
        }
    }

    // MARK: - Electron fixtures: switched-off effects applied, missing capture/cab warned, never slot-hint blindly

    func testImportElectronBluesClubAppliesSwitchedOffEffectAndWarnsOnMissingRefs() async throws {
        try await StoreRig.with { rig in
            rig.store.importSettleMs = 10
            let bluesData = try formatExample("blues-club.nano-preset.json")

            // Demo pedal has capture slot 2 and cab slot 1 initially; neither matches blues-club's names.
            let initialCapture = await rig.pedal.state.captureSlot
            let initialCab = await rig.pedal.state.cabSlot
            let writesBefore = await rig.sent()

            let report = await rig.store.importPreset(data: bluesData, fileName: "blues-club.nano-preset.json", showReportSheet: false)
            XCTAssertEqual(report.status, .appliedWithWarnings)
            XCTAssertTrue(report.mismatches.isEmpty, "Mismatches: \(report.mismatches)")

            // Clear missing capture & cab warnings, and did NOT blindly jump to slotHint 12 or 3!
            XCTAssertTrue(report.unapplied.contains { $0.contains("Brit 2555 Rhy 12") })
            XCTAssertTrue(report.unapplied.contains { $0.contains("412 Brit TV GB75Hz '69") })
            let pedalState = await rig.pedal.state
            XCTAssertEqual(pedalState.captureSlot, initialCapture, "Missing capture must NOT blindly use slotHint")
            XCTAssertEqual(pedalState.cabSlot, initialCab, "Missing cab must NOT blindly use slotHint")

            // Switched-off post2 (Analog Delay, id 6010, on: false) MUST have its model and ALL params applied!
            XCTAssertEqual(pedalState.fxOn[.post2], false)
            XCTAssertEqual(pedalState.fxModel[.post2], Varint.encode(6010))
            let post2Floats = try XCTUnwrap(pedalState.fxParams[.post2])
            XCTAssertEqual(post2Floats.count, 12)
            XCTAssertEqual(post2Floats[0], 0.25, accuracy: 0.001, "Mix of switched-off Analog Delay must be applied")
            XCTAssertEqual(post2Floats[1], 0.30, accuracy: 0.001, "Feedback of switched-off Analog Delay must be applied")
            XCTAssertEqual(post2Floats[5], 0.405576228, accuracy: 0.001, "Delay Time of switched-off Analog Delay must be applied")

            // Zero saves, zero bypassed reads, preset stays unsaved!
            let saveCount = await rig.saves(since: writesBefore)
            let bypassed = await rig.pedal.bypassedReads
            XCTAssertEqual(saveCount, 0)
            XCTAssertEqual(bypassed, 0)
            XCTAssertTrue(rig.store.dirty)
        }
    }

    // MARK: - Invalid files rejected without sending a single byte

    func testInvalidFilesRejectedBeforeTouchingPedal() async throws {
        try await StoreRig.with { rig in
            let before = await rig.sent()

            let badJson = await rig.store.importPreset(data: Data("{not valid json".utf8), fileName: "bad.json", showReportSheet: false)
            XCTAssertEqual(badJson.status, .failed)
            XCTAssertEqual(badJson.errors.first?.code, "file.notJson")

            let wrongVer = Data("""
            {"format":"nano-preset","formatVersion":"9.9","preset":{}}
            """.utf8)
            let badVer = await rig.store.importPreset(data: wrongVer, fileName: "future.json", showReportSheet: false)
            XCTAssertEqual(badVer.status, .failed)
            XCTAssertEqual(badVer.errors.first?.code, "format.version")

            let backupData = try formatExample("whole-pedal.nano-backup.json")
            let backupRes = await rig.store.importPreset(data: backupData, fileName: "whole-pedal.nano-backup.json", showReportSheet: false)
            XCTAssertEqual(backupRes.status, .failed)
            XCTAssertTrue(backupRes.summary.contains("nano-backup"))

            let sentAfter = await rig.sent()
            XCTAssertEqual(sentAfter, before, "Rejected files must not send a single byte to the pedal")
        }
    }

    // MARK: - Preset named "Empty" is never treated as free

    func testPresetNamedEmptyPreservesItsNameOnExport() async throws {
        try await StoreRig.with { rig in
            // Preset index 1 is NOT in emptyPresets, rename it literally to "Empty"
            await rig.pedal.mutate { s in
                s.presetNames[s.presetIndex] = "Empty"
            }
            _ = await rig.store.readTheList()
            XCTAssertFalse(rig.store.presetIsEmpty(rig.store.presetIndex), "A user preset named \"Empty\" must never be treated as free")
            XCTAssertEqual(rig.store.currentExportPresetName(), "Empty")

            let exported = await rig.store.buildCurrentPresetExportData()
            guard case .success(let payload) = exported else { return XCTFail("Export failed") }
            let checked = NanoPresetChecker.shared.check(payload.data)
            XCTAssertTrue(checked.ok)
            XCTAssertEqual(checked.data?["preset"]?["name"]?.stringValue, "Empty")
        }
    }

    // MARK: - Mid-import preset-change abort (preset-change lock)

    func testMidImportPresetChangeAbortsCleanly() async throws {
        try await StoreRig.with { rig in
            // Round 2 P0-2: Hold type 99 (FX param write) genuinely IN FLIGHT while the pedal switches presets,
            // then release the gate and assert the held type-99 was cancelled and preset 6 stayed 100% clean!
            rig.store.importSettleMs = 5
            await rig.pedal.rememberPresets()
            let bluesData = try formatExample("blues-club.nano-preset.json")

            rig.gate.hold(99)
            let importTask = Task {
                await rig.store.importPreset(data: bluesData, fileName: "blues-club.nano-preset.json", showReportSheet: false)
            }

            // Wait until the first FX param write (type 99) is genuinely held in flight at the transport gate.
            try await rig.until("FX param write held in flight") { rig.gate.arrived(99) >= 1 }

            // User steps on a footswitch on the pedal -> switches to preset 5 (reloading preset 5's clean sound)!
            await rig.pedal.pressFootswitch(to: 5)
            try await Task.sleep(for: .milliseconds(30))
            rig.gate.open()

            let report = await importTask.value
            try await rig.settled()
            XCTAssertEqual(report.status, .aborted, "Import must abort when pedal switches presets mid-import")
            XCTAssertTrue(report.summary.lowercased().contains("switched presets"))
            let bypassedAfterAbort = await rig.pedal.bypassedReads
            XCTAssertEqual(bypassedAfterAbort, 0)

            let finalState = await rig.pedal.state
            XCTAssertEqual(finalState.presetIndex, 5)
            XCTAssertFalse(finalState.dirty, "Preset 6 must remain clean — held in-flight type-99 must NOT leak onto preset 6")
            XCTAssertEqual(finalState.amp[.gain], 65, "Preset 6 amp gain must stay untouched")
            XCTAssertNil(finalState.fxParams[.pre1], "Preset 6 FX params must stay untouched")
            XCTAssertNil(finalState.expression[5], "Expression assignments from aborted import must not land on preset 6")
        }
    }

    // MARK: - Mid-import disconnect abort

    func testMidImportDisconnectAbortsCleanly() async throws {
        try await StoreRig.with { rig in
            rig.store.importSettleMs = 5
            let bluesData = try formatExample("blues-club.nano-preset.json")

            rig.gate.hold(99)
            let importTask = Task {
                await rig.store.importPreset(data: bluesData, fileName: "blues-club.nano-preset.json", showReportSheet: false)
            }

            try await rig.until("FX param write reaches gate") { rig.gate.arrived(99) >= 1 }
            let disconnectTask = Task { await rig.store.disconnect() }
            try await Task.sleep(for: .milliseconds(20))
            rig.gate.open()
            await disconnectTask.value

            let report = await importTask.value
            XCTAssertEqual(report.status, .aborted, "Import must abort on mid-import disconnect")
            XCTAssertTrue(report.summary.lowercased().contains("connection"))
        }
    }

    // MARK: - Review findings regression tests (P0-1, P0-2, P1-3, P1-4, P1-5)

    /// P0-1: Import must NEVER silently send a persistent shared cab-slot mic/position write (type 94 field 3),
    /// and must report the unapplied mic/position clearly.
    func testImportNeverMutatesSharedCabSlotMicAndReportsUnapplied() async throws {
        try await StoreRig.with { rig in
            rig.store.importSettleMs = 10
            // Slot 2 ("412 Greenback") starts with Dynamic 57 pos 1.
            await rig.pedal.mutate { s in
                s.cabSlot = 2
                s.cabMic = "Dynamic 57"
                s.cabPosition = 1
            }
            _ = await rig.store.refreshState()
            try await rig.settled()

            let handData = try formatExample("hand-written.nano-preset.json")
            // hand-written asks for "412 V30" (slot 1) with mic "Dynamic 57", position 2 (slot currently has pos 1).
            let before = await rig.sent()
            let report = await rig.store.importPreset(data: handData, fileName: "hand-written.nano-preset.json", showReportSheet: false)

            // Assert ZERO type-94 writes carried field 3 (cabMicPosition)!
            let writes = await rig.pedal.writes.dropFirst(before)
            let micWrites = writes.filter { bytes in
                Frame.type(of: bytes) == 94 && (Frame.body(of: bytes).map { ProtoFields.parse($0).message(3) != nil } ?? false)
            }
            XCTAssertEqual(micWrites.count, 0, "Live-edit import must NEVER silently mutate shared cab slot mic/position")
            let pedalPos = await rig.pedal.state.cabPosition
            XCTAssertEqual(pedalPos, 1, "Shared cab slot position must remain untouched")
            XCTAssertEqual(report.status, .appliedWithWarnings)
            XCTAssertTrue(report.unapplied.contains { $0.lowercased().contains("mic") || $0.lowercased().contains("position") },
                          "Report must explain that shared cab mic/position was not changed automatically: \(report.unapplied)")
        }
    }

    /// P0-1b: If cab slot select (type 28) fails, import must NOT send cab tone writes (type 94) to the old cab slot.
    func testFailedCabSelectSkipsCabToneWrites() async throws {
        try await StoreRig.with { rig in
            rig.store.importSettleMs = 5
            let handData = try formatExample("hand-written.nano-preset.json")
            // Fail the first type-28 (cabSelect) write.
            rig.gate.fail(28, 1)
            let before = await rig.sent()
            let report = await rig.store.importPreset(data: handData, fileName: "hand-written.nano-preset.json", showReportSheet: false)
            let types = await rig.types(since: before)
            XCTAssertFalse(types.contains(94), "Failed cabSelect must not send type-94 cab writes to the old slot")
            XCTAssertEqual(report.status, .appliedWithWarnings)
            XCTAssertTrue(report.unapplied.contains { $0.contains("Cab slot") })
        }
    }

    /// P0-2: Mid-import preset switch must leave the newly loaded preset completely untouched (zero leaked writes, clean dirty flag).
    func testMidImportPresetChangeLeavesNewPresetCompletelyClean() async throws {
        try await StoreRig.with { rig in
            rig.store.importSettleMs = 5
            await rig.pedal.rememberPresets()
            let bluesData = try formatExample("blues-club.nano-preset.json")
            let targetPreset = 5

            // Hold library read (type 76, non-mutating) so we trigger a real footswitch switch to preset 5
            // before any preset edit goes out, and ensure zero writes leak onto preset 5 even after its state loads.
            rig.gate.hold(76)
            let importTask = Task {
                await rig.store.importPreset(data: bluesData, fileName: "blues-club.nano-preset.json", showReportSheet: false)
            }
            try await rig.until("Library request reaches gate") { rig.gate.arrived(76) >= 1 }
            await rig.pedal.pressFootswitch(to: targetPreset)
            try await Task.sleep(for: .milliseconds(30))
            rig.gate.open()

            let report = await importTask.value
            try await rig.settled()
            XCTAssertEqual(report.status, .aborted)
            let st = await rig.pedal.state
            XCTAssertEqual(st.presetIndex, targetPreset)
            XCTAssertFalse(st.dirty, "Preset 6 must NOT be dirtied by any leaked write from the aborted import")
            XCTAssertEqual(st.amp[.gain], 60 + targetPreset, "Preset 6 amp gain must stay untouched")
            XCTAssertNil(st.expression[targetPreset], "Preset 6 expression must stay untouched")
        }
    }

    /// P1-3a: Switching presets while stopping an audition must abort import instead of retargeting onto the new preset.
    func testPresetSwitchDuringAuditionStopAbortsImport() async throws {
        try await StoreRig.with { rig in
            rig.store.importSettleMs = 5
            await rig.pedal.rememberPresets()
            _ = await rig.store.ensureLibrary()
            let started = await rig.store.startIRPreview(IRRef(factory: true, index: 0, name: "412 V30"))
            XCTAssertTrue(started)

            let handData = try formatExample("hand-written.nano-preset.json")
            // Hold type 148 (stop audition) so we can switch presets during the stop!
            rig.gate.hold(148)
            let importTask = Task {
                await rig.store.importPreset(data: handData, fileName: "hand-written.nano-preset.json", showReportSheet: false)
            }
            try await rig.until("Stop audition reaches gate") { rig.gate.arrived(148) >= 1 }
            await rig.pedal.pressFootswitch(to: 4)
            try await Task.sleep(for: .milliseconds(30))
            rig.gate.open()

            let report = await importTask.value
            try await rig.settled()
            XCTAssertEqual(report.status, .aborted, "Preset switch during audition stop must abort, never retarget")
            let st = await rig.pedal.state
            XCTAssertEqual(st.presetIndex, 4)
            XCTAssertFalse(st.dirty, "New preset must not receive any edits from the retargeted import")
            XCTAssertEqual(st.amp[.gain], 64, "New preset amp gain must remain untouched")
        }
    }

    /// P1-3b: Disconnecting during the final expression read-back must abort, never report success.
    func testDisconnectDuringFinalExpressionReadAbortsImport() async throws {
        try await StoreRig.with { rig in
            rig.store.importSettleMs = 5
            let bluesData = try formatExample("blues-club.nano-preset.json")

            // Hold type 60 (expression read-back after type 62 write).
            rig.gate.hold(60)
            let importTask = Task {
                await rig.store.importPreset(data: bluesData, fileName: "blues-club.nano-preset.json", showReportSheet: false)
            }
            try await rig.until("Final expression read reaches gate") { rig.gate.arrived(60) >= 1 }
            let disc = Task { await rig.store.disconnect() }
            try await Task.sleep(for: .milliseconds(20))
            rig.gate.open()
            await disc.value

            let report = await importTask.value
            XCTAssertEqual(report.status, .aborted, "Disconnect during final expression read must abort, never report success")
            XCTAssertFalse(rig.store.dirty)
        }
    }

    /// P1-4: Dropped FX read-back (type 137 unanswered) must NOT compare optimistic local writes against themselves;
    /// it must report the active effects as unverified.
    func testDroppedFXReadbackReportsUnverifiedInsteadOfPassingSilently() async throws {
        try await StoreRig.with { rig in
            rig.store.importSettleMs = 5
            var hooks = await rig.pedal.hooks
            hooks.dropFXReads = true
            await rig.pedal.setHooks(hooks)

            let handData = try formatExample("hand-written.nano-preset.json")
            let report = await rig.store.importPreset(data: handData, fileName: "hand-written.nano-preset.json", showReportSheet: false)
            XCTAssertEqual(report.status, .appliedWithWarnings)
            XCTAssertTrue(report.unapplied.contains { $0.contains("Pre FX 1") && $0.lowercased().contains("could not be read back") },
                          "Dropped FX read-back must be reported as unverified, not silently passed: \(report)")
        }
    }

    /// P1-4b: Missing cab (96) and expression (61) read-back replies must report unverified instead of passing silently.
    func testLostCabAndExpressionReadbackReportsUnverified() async throws {
        try await StoreRig.with { rig in
            rig.store.importSettleMs = 5
            // Lose type 96 (cab settings reply) and type 61 (expression read reply).
            await rig.pedal.setLostReplies([96, 61])

            // Use blues-club (which has expression) but match its cab to slot 1 ("412 V30") so cab read-back runs too.
            let raw = try String(contentsOf: Self.repoRoot.appending(path: "format/examples/blues-club.nano-preset.json"), encoding: .utf8)
                .replacingOccurrences(of: "412 Brit TV GB75Hz '69", with: "412 V30")
            let report = await rig.store.importPreset(data: Data(raw.utf8), fileName: "blues-club-v30.json", showReportSheet: false)
            XCTAssertEqual(report.status, .appliedWithWarnings)
            XCTAssertTrue(report.unapplied.contains { $0.lowercased().contains("cab/ir tone") && $0.lowercased().contains("could not be read back") },
                          "Missing cab read-back must be reported as unverified: \(report.unapplied)")
            XCTAssertTrue(report.unapplied.contains { $0.lowercased().contains("expression") && $0.lowercased().contains("could not be read back") },
                          "Missing expression read-back must be reported as unverified: \(report.unapplied)")
        }
    }

    /// P1-6: Bounded file reader rejects oversized files off the main thread without reading them fully into RAM.
    func testBoundedFileReaderRejectsOversizedFile() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "nano-bounded-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let bigURL = dir.appending(path: "huge.json")
        FileManager.default.createFile(atPath: bigURL.path, contents: nil)
        let handle = try FileHandle(forWritingTo: bigURL)
        try handle.truncate(atOffset: UInt64(NanoPresetChecker.maxBytesBackup + 1024))
        try handle.close()

        do {
            _ = try await PresetFileReader.readBounded(url: bigURL)
            XCTFail("Expected PresetFileReadError.tooLarge")
        } catch let err as PresetFileReadError {
            XCTAssertEqual(err, .tooLarge(maxBytes: NanoPresetChecker.maxBytesBackup))
        }
    }

    /// P1-5: Bypassed cab must still apply cab tone (level/HPF/LPF), and null FX slots with an installed model on the pedal
    /// must clearly report the firmware limitation while turning the slot off.
    func testBypassedCabAppliesToneAndNullFXReportsHardwareLimitation() async throws {
        try await StoreRig.with { rig in
            rig.store.importSettleMs = 5
            // Start with cab ON at -12 dB / 20 Hz / 20 kHz, and post2 ON with Analog Delay.
            await rig.pedal.mutate { s in
                s.cabSlot = 1
                s.cabLevelDb = -12.0
                s.cabHighPassHz = 20
                s.cabLowPassHz = 20000
                s.fxOn[.post2] = true
            }
            _ = await rig.store.refreshState()
            try await rig.settled()

            // everything-off.json has cab.on = false, level = 0 dB, highPass = 80 Hz, lowPass = 9000 Hz, and all 5 FX = null.
            let offData = try Data(contentsOf: Self.repoRoot.appending(path: "format/tests/valid/everything-off.json"))
            let report = await rig.store.importPreset(data: offData, fileName: "everything-off.json", showReportSheet: false)

            let st = await rig.pedal.state
            XCTAssertEqual(st.cabSlot, 0, "Cab must be bypassed")
            XCTAssertEqual(st.cabLevelDb, 0.0, accuracy: 0.2, "Bypassed cab level must still be applied")
            XCTAssertEqual(st.cabHighPassHz, 80.0, accuracy: 2.0, "Bypassed cab high pass must still be applied")
            XCTAssertEqual(st.cabLowPassHz, 9000.0, accuracy: 25.0, "Bypassed cab low pass must still be applied")
            XCTAssertEqual(st.fxOn[.post2], false, "Null FX slot must be switched off")
            XCTAssertEqual(report.status, .appliedWithWarnings)
            XCTAssertTrue(report.warnings.contains { $0.contains("Post FX 2") } || report.unapplied.contains { $0.contains("Post FX 2") },
                          "Report must note that firmware keeps the previous model installed in bypassed null FX slot: \(report)")
        }
    }

    /// Round 2 P0-1: Switching presets while a slow file is loading must abort cleanly and never retarget the new preset.
    func testPresetSwitchDuringFileLoadAbortsImport() async throws {
        try await StoreRig.with { rig in
            rig.store.importSettleMs = 5
            await rig.pedal.rememberPresets()
            let bluesData = try formatExample("blues-club.nano-preset.json")
            let url = URL(fileURLWithPath: "/tmp/slow-blues.nano-preset.json")

            let captured = await rig.store.captureImportTarget()
            let pinned = try XCTUnwrap(captured)
            let writesBeforeRace = await rig.sent()
            let gate = AsyncSemaphore()
            let importTask = Task {
                await rig.store.importPreset(
                    from: url,
                    target: pinned,
                    readFile: { _ in
                        await gate.wait()
                        return bluesData
                    },
                    showReportSheet: false
                )
            }
            try await Task.sleep(for: .milliseconds(15))
            await rig.pedal.pressFootswitch(to: 5)
            try await rig.settled()
            await gate.signal()

            let raceReport = await importTask.value
            XCTAssertEqual(raceReport.status, .aborted, "Preset switch during slow file load must abort")
            XCTAssertTrue(raceReport.summary.lowercased().contains("switched presets"))
            let st = await rig.pedal.state
            XCTAssertEqual(st.presetIndex, 5)
            XCTAssertFalse(st.dirty, "Preset 6 must stay clean when preset switched during file load")
            XCTAssertEqual(st.amp[.gain], 65)
            let editWrites = await rig.types(since: writesBeforeRace).filter { [26, 28, 31, 62, 94, 99, 136].contains($0) }
            XCTAssertTrue(editWrites.isEmpty, "Zero edit writes may be sent after file-load retarget abort: \(editWrites)")
        }
    }

    /// Round 2 P1-4: Reimporting an exported bypassed-cab preset (where cab tone was unread) must NOT overwrite the pedal's stored cab tone.
    func testExportedBypassedUnreadCabDoesNotOverwritePedalCabToneOnReimport() async throws {
        try await StoreRig.with { rig in
            rig.store.importSettleMs = 5
            await rig.pedal.mutate { s in
                s.cabSlot = 0
                s.cabLevelDb = -9.0
                s.cabHighPassHz = 150
                s.cabLowPassHz = 6000
            }
            _ = await rig.store.refreshState()
            try await rig.settled()
            XCTAssertFalse(rig.store.cab.loaded)

            let exported = await rig.store.buildCurrentPresetExportData()
            guard case .success(let payload) = exported else { return XCTFail("Export of bypassed cab should succeed with x-toneUnread: \(exported)") }

            let report = await rig.store.importPreset(data: payload.data, fileName: payload.suggestedName, showReportSheet: false)
            XCTAssertEqual(report.status, .appliedWithWarnings)
            let st = await rig.pedal.state
            XCTAssertEqual(st.cabSlot, 0)
            XCTAssertEqual(st.cabLevelDb, -9.0, accuracy: 0.1, "Stored cab level must NOT be overwritten by unread bypassed cab export")
            XCTAssertEqual(st.cabHighPassHz, 150.0, accuracy: 1.0)
            XCTAssertEqual(st.cabLowPassHz, 6000.0, accuracy: 10.0)
        }
    }

    /// Round 3/4 P0-1 + P1: A write queued on the real `BluetoothTransport` serial queue that is cancelled
    /// before transmission MUST NOT invoke CoreBluetooth `writeValue` when the queue unblocks — both
    /// on direct `transport.write` cancellation and end-to-end via `Session` receiving a type-29 preset switch
    /// for actual type-99 (`setFXParam`) and type-136 (`setFXModel`) writes, through the shared `writeWaiters` FIFO path.
    func testBluetoothTransportCancelledQueuedWriteNeverTransmits() async throws {
        let bleQueue = DispatchQueue(label: "test.nano.ble.cancel")
        let holdQueue = DispatchSemaphore(value: 0)
        final class Box: @unchecked Sendable {
            private let lock = NSLock()
            private var packets: [Data] = []
            func append(_ d: Data) { lock.withLock { packets.append(d) } }
            func snapshot() -> [Data] { lock.withLock { packets } }
        }
        final class TransportRef: @unchecked Sendable {
            private let lock = NSLock()
            private var _value: BluetoothTransport?
            var value: BluetoothTransport? {
                get { lock.withLock { _value } }
                set { lock.withLock { _value = newValue } }
            }
        }
        let box = Box()
        let transportRef = TransportRef()

        let transport = BluetoothTransport(testQueue: bleQueue) { data in
            box.append(data)
            transportRef.value?.deliverTestWriteAck()
        }
        transportRef.value = transport

        // Part A: Direct queued type-99 write cancelled before bleQueue runs the closure.
        await withCheckedContinuation { (entered: CheckedContinuation<Void, Never>) in
            bleQueue.async {
                entered.resume()
                holdQueue.wait()
            }
        }

        let type99Frame = Writes.fxParam(.pre1, index: 0, normalized: 0.75)
        XCTAssertEqual(Frame.type(of: type99Frame), 99, "fxParam must produce message type 99")

        let writeTask = Task {
            try await transport.write(type99Frame)
        }
        // Let writeTask submit its closure to bleQueue (behind holdQueue).
        try await Task.sleep(for: .milliseconds(30))
        // Cancel BEFORE the serial queue runs the closure (simulating preset switch / disconnect).
        writeTask.cancel()
        try await Task.sleep(for: .milliseconds(15))
        // Unblock the serial queue and wait for it to drain completely.
        holdQueue.signal()
        await withCheckedContinuation { (drained: CheckedContinuation<Void, Never>) in
            bleQueue.async { drained.resume() }
        }

        do {
            try await writeTask.value
            XCTFail("Cancelled queued BluetoothTransport write must throw CancellationError, not succeed")
        } catch is CancellationError {
            // Expected!
        }

        XCTAssertTrue(box.snapshot().isEmpty, "Cancelled queued BLE write must NEVER call writeValue after cancellation (sent \(box.snapshot().count) packet(s))")

        // A non-cancelled subsequent write on the same transport must still transmit and complete through shared FIFO.
        let normalFrame = Writes.amp(.gain, 120)
        try await transport.write(normalFrame)
        XCTAssertEqual(box.snapshot(), [Data(normalFrame)], "Subsequent uncancelled write must transmit cleanly")

        // Part B: End-to-end Session + real BluetoothTransport queue — type-29 preset switch cancels held type-99
        // (`setFXParam`) and queued type-136 (`setFXModel`) writes so ZERO packets transmit.
        let sessionQueue = DispatchQueue(label: "test.nano.ble.session")
        let sessionHold = DispatchSemaphore(value: 0)
        let sessionBox = Box()
        let demo = DemoState.demo()
        let sessionTransportRef = TransportRef()
        let sessionTransport = BluetoothTransport(testQueue: sessionQueue) { data in
            let bytes = [UInt8](data)
            sessionBox.append(data)
            sessionTransportRef.value?.deliverTestWriteAck()
            if Frame.type(of: bytes) == 1 {
                // Answer initial connect/metadata request so Session.connect() completes cleanly.
                let chunks = Frame.chunks(body: StateEncoder.dump(demo, withLists: true), type: 2, pad: false)
                for chunk in chunks {
                    sessionTransportRef.value?.deliverTestNotification(chunk)
                }
            }
        }
        sessionTransportRef.value = sessionTransport

        let session = Session(transport: sessionTransport)
        _ = try await session.connect()
        let gen = await session.currentPresetGeneration
        let beforeCount = sessionBox.snapshot().count
        let green808 = try XCTUnwrap(Models.pre1.first { $0.name == "Green 808" })
        XCTAssertEqual(Frame.type(of: Writes.fxModel(.pre1, id: try XCTUnwrap(green808.id))), 136, "fxModel must produce message type 136")

        // Hold the real BluetoothTransport serial queue so the upcoming type-99 write sits queued before writeValue.
        await withCheckedContinuation { (entered: CheckedContinuation<Void, Never>) in
            sessionQueue.async {
                entered.resume()
                sessionHold.wait()
            }
        }

        let paramTask = Task {
            await session.setFXParam(.pre1, index: 0, normalized: 0.75, expectedGeneration: gen)
        }
        let modelTask = Task {
            await session.setFXModel(.pre1, green808, expectedGeneration: gen)
        }
        // Wait until Session has started pumping the first write onto the held BLE serial queue.
        let deadline = Date().addingTimeInterval(2.0)
        while !(await session.isBusy) && Date() < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try await Task.sleep(for: .milliseconds(20))

        // Device switches to preset 5 while type-99 is sitting in BluetoothTransport's serial queue.
        let switchPacket = Messages.presetChange(index: 5, footswitch: nil)
        sessionTransport.deliverTestNotification(switchPacket)
        try await Task.sleep(for: .milliseconds(30))

        // Release the BLE queue and verify the queued closure saw cancellation and skipped writeValue.
        sessionHold.signal()
        await withCheckedContinuation { (drained: CheckedContinuation<Void, Never>) in
            sessionQueue.async { drained.resume() }
        }

        let paramSent = await paramTask.value
        let modelSent = await modelTask.value
        XCTAssertFalse(paramSent, "Session preset-scoped type-99 write must return false when cancelled by preset switch")
        XCTAssertFalse(modelSent, "Queued preset-scoped type-136 write must return false after preset switch")
        let newPackets = Array(sessionBox.snapshot().dropFirst(beforeCount))
        let sentTypes = newPackets.compactMap { Frame.type(of: [UInt8]($0)) }
        XCTAssertFalse(sentTypes.contains(99), "Real BluetoothTransport serial queue must NOT transmit cancelled type-99 (setFXParam) write: \(sentTypes)")
        XCTAssertFalse(sentTypes.contains(136), "Real BluetoothTransport serial queue must NOT transmit cancelled type-136 (setFXModel) write: \(sentTypes)")
        // After receiving a device-side type-29 preset switch, Session legitimately enqueues only
        // Messages.presetChangeAck (type 30) followed by Writes.stateRequest (type 1, via askForState()).
        let allowedAfterSwitch = Set([Data(Messages.presetChangeAck), Data(Writes.stateRequest)])
        let unexpectedPackets = newPackets.filter { !allowedAfterSwitch.contains($0) }
        XCTAssertTrue(unexpectedPackets.isEmpty, "Unexpected writes transmitted after preset switch (types: \(unexpectedPackets.compactMap { Frame.type(of: [UInt8]($0)) }))")
        await session.disconnect()
    }

    /// Round 4 P0 + P1:
    /// 1. Cancellation MUST be atomically serialized with waiter registration + writeValue submission
    ///    so `cancel()` cannot complete while submission is still starting/unsettled.
    /// 2. Cancelling AFTER submission followed by two ordered callbacks through the shared `writeWaiters`
    ///    FIFO path MUST absorb the first late callback for the cancelled write and only resolve the
    ///    second write on the second callback (keeping FIFO order exact for subsequent writes too).
    func testBluetoothTransportCancellationSerializedWithSubmission() async throws {
        let bleQueue = DispatchQueue(label: "test.nano.ble.atomic.fifo")
        final class State: @unchecked Sendable {
            private let lock = NSLock()
            private var _submitCount = 0
            private var _firstSubmitFinished = false
            private var _secondCompleted = false
            var submitCount: Int { lock.withLock { _submitCount } }
            var firstSubmitFinished: Bool { lock.withLock { _firstSubmitFinished } }
            var secondCompleted: Bool {
                get { lock.withLock { _secondCompleted } }
                set { lock.withLock { _secondCompleted = newValue } }
            }
            func beginSubmit() -> Int {
                lock.withLock {
                    _submitCount += 1
                    return _submitCount
                }
            }
            func markFirstSubmitFinished() {
                lock.withLock { _firstSubmitFinished = true }
            }
        }
        let state = State()
        let firstEntered = AsyncSemaphore()
        let secondEntered = AsyncSemaphore()
        let thirdEntered = AsyncSemaphore()

        let transport = BluetoothTransport(testQueue: bleQueue) { _ in
            let n = state.beginSubmit()
            if n == 1 {
                Task { await firstEntered.signal() }
                Thread.sleep(forTimeInterval: 0.08)
                state.markFirstSubmitFinished()
            } else if n == 2 {
                Task { await secondEntered.signal() }
            } else if n == 3 {
                Task { await thirdEntered.signal() }
            }
            // Intentionally do NOT auto-ack here: callbacks are delivered manually via deliverTestWriteAck()
            // to exercise the exact shared `writeWaiters` FIFO path.
        }

        // Step 1: Start Write 1 (type 99) and cancel while submission is actively running inside the lock.
        let write1 = Task {
            try await transport.write(Writes.fxParam(.pre1, index: 0, normalized: 0.5))
        }
        await firstEntered.wait()
        write1.cancel()
        do {
            try await write1.value
            XCTFail("Write 1 cancelled after submission before ack must throw TransportError.cancelledAfterSubmission")
        } catch TransportError.cancelledAfterSubmission {
            // Expected: writeValue submission had already begun, so Session must NOT treat it as proven unsent!
        }
        XCTAssertTrue(state.firstSubmitFinished, "Cancellation must not complete before in-progress waiter registration + writeValue submission finishes")

        // Step 2: Submit Write 2 while Write 1's late didWriteValueFor callback has NOT yet arrived.
        let write2 = Task {
            try await transport.write(Writes.amp(.gain, 180))
            state.secondCompleted = true
        }
        await secondEntered.wait()
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertFalse(state.secondCompleted, "Write 2 must still be waiting before any ack arrives")

        // Step 3: Deliver Ack #1 (the late callback for cancelled Write 1).
        // Shared FIFO must absorb it on Write 1's entry and MUST NOT prematurely resolve Write 2!
        transport.deliverTestWriteAck()
        await withCheckedContinuation { (drained: CheckedContinuation<Void, Never>) in
            bleQueue.async { drained.resume() }
        }
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertFalse(state.secondCompleted, "First ack belongs to cancelled Write 1 and must NOT prematurely resolve Write 2")

        // Step 4: Deliver Ack #2 (the callback for Write 2) — now Write 2 must resolve cleanly!
        transport.deliverTestWriteAck()
        try await write2.value
        XCTAssertTrue(state.secondCompleted, "Second ack must resolve Write 2 cleanly through the shared FIFO")

        // Step 5: Verify FIFO remains aligned for a 3rd write with an error callback.
        let write3 = Task {
            try await transport.write(Writes.amp(.bass, 90))
        }
        await thirdEntered.wait()
        transport.deliverTestWriteAck(error: TransportError.notConnected)
        do {
            try await write3.value
            XCTFail("Write 3 must receive the error delivered to its FIFO slot")
        } catch let err as TransportError {
            if case .notConnected = err {
                // Expected!
            } else {
                XCTFail("Unexpected TransportError: \(err)")
            }
        }
    }

    /// Round 3 P1-3: Concurrent import calls (during slow file read OR during detached validation)
    /// must NOT interleave writes or overwrite verification callbacks; the second call must be rejected cleanly.
    func testConcurrentImportIsRejectedCleanlyWithoutInterleaving() async throws {
        try await StoreRig.with { rig in
            rig.store.importSettleMs = 5
            let handData = try formatExample("hand-written.nano-preset.json")
            let bluesData = try formatExample("blues-club.nano-preset.json")
            let url = URL(fileURLWithPath: "/tmp/slow-concurrent.nano-preset.json")

            // Case A: Second import arrives while first import is reading a slow file.
            let gate = AsyncSemaphore()
            let firstFileImport = Task {
                await rig.store.importPreset(
                    from: url,
                    readFile: { _ in
                        await gate.wait()
                        return handData
                    },
                    showReportSheet: false
                )
            }
            try await Task.sleep(for: .milliseconds(15))
            let secondDuringFileRead = await rig.store.importPreset(data: bluesData, fileName: "blues-club.json", showReportSheet: false)
            XCTAssertEqual(secondDuringFileRead.status, .failed, "Concurrent import during file read must be rejected immediately")
            XCTAssertTrue(secondDuringFileRead.summary.lowercased().contains("already running"),
                          "Expected busy refusal, got: \(secondDuringFileRead.summary)")
            await gate.signal()
            let firstFileReport = await firstFileImport.value
            XCTAssertTrue(firstFileReport.status == .applied || firstFileReport.status == .appliedWithWarnings,
                          "First import should complete cleanly: \(firstFileReport)")
            XCTAssertFalse(rig.store.importingPreset)

            // Case B: Two `importPreset(data:)` calls started concurrently before detached validation finishes.
            let firstDataTask = Task {
                await rig.store.importPreset(data: handData, fileName: "first.json", showReportSheet: false)
            }
            let secondDataTask = Task {
                await rig.store.importPreset(data: bluesData, fileName: "second.json", showReportSheet: false)
            }
            let r1 = await firstDataTask.value
            let r2 = await secondDataTask.value
            let rejected = [r1, r2].filter { $0.status == .failed && $0.summary.lowercased().contains("already running") }
            let succeeded = [r1, r2].filter { $0.status == .applied || $0.status == .appliedWithWarnings }
            XCTAssertEqual(rejected.count, 1, "Exactly one concurrent importPreset(data:) must be rejected as busy; got r1=\(r1.status) (\(r1.summary)), r2=\(r2.status) (\(r2.summary))")
            XCTAssertEqual(succeeded.count, 1, "The owning import must succeed cleanly without interference; got r1=\(r1.status), r2=\(r2.status)")
            XCTAssertFalse(rig.store.importingPreset)
        }
    }

    /// The hand-written example (cab "412 V30", which sits in cab slot 1) with changes to its `cab`; a nil removes the key.
    private func handWritten(cab changes: [String: JSONValue?]) throws -> Data {
        guard case .object(var root) = try JSONValue.parse(formatExample("hand-written.nano-preset.json")),
              case .object(var preset)? = root["preset"], case .object(var cab)? = preset["cab"] else { throw CancellationError() }
        for (key, value) in changes { cab[key] = value }
        preset["cab"] = .object(cab); root["preset"] = .object(preset)
        return Data(JSONValue.object(root).pretty.utf8)
    }
    private static let unreadTone: [String: JSONValue?] = [
        "level": ["value": .number(0), "unit": "dB"], "highPass": ["value": .number(20), "unit": "Hz"],
        "lowPass": ["value": .number(20000), "unit": "Hz"], "x-toneUnread": .bool(true),
    ]

    /// A preset marked `x-toneUnread` never sends its placeholders (0 dB, 20 Hz, 20000 Hz), whatever happens to its cab.
    func testUnreadCabToneIsNeverWrittenOnImport() async throws {
        let cases: [(String, [String: JSONValue?], PresetImportOptions, Int)] = [
            ("cab in a slot", [:], .init(), 1),
            ("library cab that is also in a slot", ["fromLibrary": .bool(true)], .init(), 1),
            ("cab off", ["on": .bool(false)], .init(), 0),
            ("missing cab, kept", ["name": "Nowhere Cab", "source": "unknown"], .init(), 2),
            ("missing cab, switched off", ["name": "Nowhere Cab", "source": "unknown"], .init(missingCab: .bypass), 0),
        ]
        for (what, changes, options, wantSlot) in cases {
            try await StoreRig.with { rig in
                rig.store.importSettleMs = 5
                await rig.pedal.mutate { $0.cabSlot = 2; $0.cabLevelDb = -9; $0.cabHighPassHz = 150; $0.cabLowPassHz = 6000 }
                _ = await rig.store.refreshState()
                try await rig.settled()
                let data = try handWritten(cab: Self.unreadTone.merging(changes) { $1 })
                let before = await rig.sent()
                let report = await rig.store.importPreset(data: data, fileName: "unread.nano-preset.json", options: options, showReportSheet: false)
                let writes = await rig.cabToneWrites(since: before)
                XCTAssertEqual(writes, [], "\(what): no cab level, high pass or low pass may be sent")
                let st = await rig.pedal.state
                XCTAssertEqual(st.cabSlot, wantSlot, what)
                XCTAssertEqual(st.cabLevelDb, -9, accuracy: 0.1, what)
                XCTAssertEqual(st.cabHighPassHz, 150, accuracy: 1, what)
                XCTAssertEqual(st.cabLowPassHz, 6000, accuracy: 10, what)
                XCTAssertEqual(report.status, .appliedWithWarnings, what)
                XCTAssertFalse(report.mismatches.contains { $0.field.hasPrefix("Cab") }, "\(what): \(report.mismatches)")
                XCTAssertEqual(report.unverifiedReadbacks, [], what)
                XCTAssertEqual(report.unapplied.filter { $0.contains("Cab level and filters were unread") }.count, 1, "\(what): \(report.unapplied)")
            }
        }
    }

    /// A preset that knows its cab tone still sets all three.
    func testKnownCabToneIsStillWrittenOnImport() async throws {
        for on in [true, false] {
            try await StoreRig.with { rig in
                rig.store.importSettleMs = 5
                await rig.pedal.mutate { $0.cabLevelDb = -9; $0.cabHighPassHz = 150; $0.cabLowPassHz = 6000 }
                let data = try handWritten(cab: ["on": .bool(on)])
                let before = await rig.sent()
                let report = await rig.store.importPreset(data: data, fileName: "known.nano-preset.json", showReportSheet: false)
                let writes = await rig.cabToneWrites(since: before)
                XCTAssertEqual(writes, [5, 6, 7], "cab on: \(on)")
                let st = await rig.pedal.state
                XCTAssertEqual(st.cabLevelDb, 0, accuracy: 0.1)
                XCTAssertEqual(st.cabHighPassHz, 80, accuracy: 1)
                XCTAssertEqual(st.cabLowPassHz, 9000, accuracy: 10)
                XCTAssertFalse(report.unapplied.contains { $0.contains("Cab level and filters were unread") })
            }
        }
    }
}

private actor AsyncSemaphore {
    private var signaled = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        if signaled { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func signal() {
        signaled = true
        let w = waiters; waiters = []
        w.forEach { $0.resume() }
    }
}
