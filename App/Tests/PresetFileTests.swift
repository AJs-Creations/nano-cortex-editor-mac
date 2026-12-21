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

            // Now scramble the pedal's current sound completely so import must rebuild everything!
            await rig.pedal.mutate { s in
                s.amp = [.gain: 20, .bass: 20, .mid: 20, .treble: 20, .level: 20]
                s.captureSlot = 1
                s.captureVolumeRaw = 200
                s.cabSlot = 1
                s.cabMic = "Dynamic 57"
                s.cabPosition = 1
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
            rig.store.importSettleMs = 5
            let bluesData = try formatExample("blues-club.nano-preset.json")

            // Hold FX param writes (type 99) so we can trigger a footswitch preset change mid-import.
            rig.gate.hold(99)
            let importTask = Task {
                await rig.store.importPreset(data: bluesData, fileName: "blues-club.nano-preset.json", showReportSheet: false)
            }

            // Wait until the first FX param write reaches the gate.
            try await rig.until("FX param write reaches gate") { rig.gate.arrived(99) >= 1 }

            // User steps on a footswitch on the pedal -> switches to preset 5!
            await rig.footswitch(5)
            try await Task.sleep(for: .milliseconds(30))
            rig.gate.open()

            let report = await importTask.value
            XCTAssertEqual(report.status, .aborted, "Import must abort when pedal switches presets mid-import")
            XCTAssertTrue(report.summary.lowercased().contains("switched presets"))
            let bypassedAfterAbort = await rig.pedal.bypassedReads
            XCTAssertEqual(bypassedAfterAbort, 0)
            // Never sent Save or expression assignments to the new preset!
            let finalState = await rig.pedal.state
            XCTAssertEqual(finalState.presetIndex, 5)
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
}
