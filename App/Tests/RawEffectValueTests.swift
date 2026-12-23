// The pedal's own floats of effect values, kept beside the rounded ones on screen and exported as `raw`.
import XCTest
import NanoCore

@MainActor
final class RawEffectValueTests: XCTestCase {
    private static let model = Models.post2.first { $0.name == "Analog Delay" }!, sync = model.params.firstIndex { $0.name == "Sync Note" }!
    /// Analog Delay in Post FX 2 with Sync Note at 0.5: exactly between 1/4 and 1/2T.
    private func prepare(_ rig: StoreRig, sync: Float = 0.5) async throws {
        var floats = Self.model.defaultWireFloats; floats[Self.model.params[Self.sync].wireIndex] = sync; floats[0] = 0.12345
        await rig.pedal.setModelOnPedal(.post2, id: Self.model.id!)
        await rig.pedal.mutate { $0.fxOn[.post2] = false }   // values are read when an effect comes on
        _ = await rig.store.refreshState(); try await rig.settled()
        await rig.pedal.mutate { [floats] s in s.fxOn[.post2] = true; s.fxParams[.post2] = floats }
        _ = await rig.store.refreshState(); try await rig.settled()
        try await rig.until("the values") { rig.store.blocks[.post2]!.valuesKnown(preset: rig.store.presetIndex) }
    }
    private func exported(_ rig: StoreRig, _ name: String = "Sync Note") async throws -> JSONValue {
        let data = try await rig.store.buildCurrentPresetExportData().get().data
        let checked = NanoPresetChecker.shared.check(data)
        XCTAssertTrue(checked.ok, "\(checked.errors)"); XCTAssertFalse(checked.warnings.contains { $0.code == "value.mismatch" }, "\(checked.warnings)")
        return try XCTUnwrap(checked.data?["preset"]?["effects"]?["post2"]?["params"]?[name])
    }

    func testTheExportHasThePedalsOwnFloat() async throws {
        try await StoreRig.with { rig in
            try await self.prepare(rig)
            let note = try await self.exported(rig); XCTAssertEqual(note["raw"]?.numberValue, 0.5); XCTAssertEqual(note["value"]?.stringValue, "1/2T")
            let mix = try await self.exported(rig, "Mix"); XCTAssertEqual(try XCTUnwrap(mix["raw"]?.numberValue), Double(Float(0.12345)), accuracy: 1e-9)
        }
    }

    func testAnEditDropsOnlyThatFloat() async throws {
        try await StoreRig.with { rig in
            try await self.prepare(rig)
            // The value that is shown already: it goes out as 7/13, so that is what the pedal has.
            rig.store.setFXParam(.post2, index: Self.sync, value: 7, commit: true); try await rig.settled()
            var note = try await self.exported(rig); XCTAssertEqual(try XCTUnwrap(note["raw"]?.numberValue), 7.0 / 13, accuracy: 1e-6)
            let mix = try await self.exported(rig, "Mix"); XCTAssertEqual(try XCTUnwrap(mix["raw"]?.numberValue), Double(Float(0.12345)), accuracy: 1e-9)
            rig.store.setFXParam(.post2, index: Self.sync, value: 3, commit: true); try await rig.settled()
            note = try await self.exported(rig); XCTAssertEqual(note["value"]?.stringValue, "1/8"); XCTAssertEqual(try XCTUnwrap(note["raw"]?.numberValue), 3.0 / 13, accuracy: 1e-6)
        }
    }

    /// Turned on the pedal within the same option: what it reports counts, not what was read before.
    func testAReportFromThePedalReplacesIt() async throws {
        try await StoreRig.with { rig in
            try await self.prepare(rig)
            await rig.pedal.turnFXOnPedal(.post2, index: Self.model.params[Self.sync].wireIndex, raw: 0.55 * 255)
            try await rig.until("the report") { (try? await self.exported(rig)["raw"]?.numberValue).flatMap { $0 }.map { abs($0 - 0.55) < 0.001 } == true }
        }
    }

    /// Less than half a step away and the same option: no edit, but the float is the pedal's newest.
    func testAReportWithinHalfAStepReplacesItToo() async throws {
        try await StoreRig.with { rig in
            try await self.prepare(rig); let before = rig.store.live.applied["fxParam", default: 0]
            await rig.pedal.turnFXOnPedal(.post2, index: Self.model.params[Self.sync].wireIndex, raw: 128)
            try await rig.until("the report") { rig.store.live.applied["fxParam", default: 0] > before }
            let note = try await self.exported(rig); XCTAssertEqual(note["value"]?.stringValue, "1/2T")
            XCTAssertEqual(try XCTUnwrap(note["raw"]?.numberValue), 128.0 / 255, accuracy: 1e-6)
        }
    }

    // MARK: the same preset loaded again

    /// The preset is stored with the effect as it is now, on or off; then Sync Note is turned to 1/8 and not saved.
    private func editUnsaved(_ rig: StoreRig, storedOn: Bool) async throws {
        try await prepare(rig)
        await rig.pedal.mutate { $0.fxOn[.post2] = storedOn }; await rig.pedal.rememberPresets(); await rig.pedal.mutate { $0.fxOn[.post2] = true }
        rig.store.setFXParam(.post2, index: Self.sync, value: 3, commit: true); try await rig.settled()
        if !storedOn { rig.store.setFX(.post2, on: false); try await rig.settled() }
        XCTAssertTrue(rig.store.blocks[.post2]!.valuesKnown(preset: rig.store.presetIndex)); XCTAssertEqual(rig.store.blocks[.post2]!.values[Self.sync], 3)
    }

    /// Off, so the pedal can't say what it has now: the discarded value is not exported as if it could.
    func testDiscardedValuesOfAnEffectThatIsOffAreNotKnown() async throws {
        try await StoreRig.with { rig in
            try await self.editUnsaved(rig, storedOn: false); let s = rig.store, here = s.presetIndex
            // An ordinary read, and Refresh, keep them.
            _ = await s.refreshState(); XCTAssertTrue(s.blocks[.post2]!.valuesKnown(preset: here))
            let from = await rig.sent(); s.refresh(); try await rig.until("the refresh") { await rig.sent() > from }
            try await rig.settled(); try await Task.sleep(for: .milliseconds(100)); XCTAssertTrue(s.blocks[.post2]!.valuesKnown(preset: here))
            let done = await s.discardEdits(); XCTAssertTrue(done); XCTAssertEqual(s.presetIndex, here); XCTAssertEqual(s.blocks[.post2]?.on, false)
            XCTAssertFalse(s.blocks[.post2]!.valuesKnown(preset: here))
            try await rig.settled(); let data = try await s.buildCurrentPresetExportData().get().data
            XCTAssertNil(NanoPresetChecker.shared.check(data).data?["preset"]?["effects"]?["post2"]?["params"]?["Sync Note"])
            let asked = await rig.pedal.bypassedReads; XCTAssertEqual(asked, 0)
        }
    }

    /// On: not known until the pedal has said them again.
    func testDiscardedValuesOfAnEffectThatIsOnWaitForARead() async throws {
        try await StoreRig.with { rig in
            try await self.editUnsaved(rig, storedOn: true); let s = rig.store, here = s.presetIndex
            var h = FakePedal.Hooks(); h.dropFXReads = true; await rig.pedal.setHooks(h)
            let from = await rig.sent(), done = await s.discardEdits(); XCTAssertTrue(done); XCTAssertFalse(s.blocks[.post2]!.valuesKnown(preset: here))
            // The first read is lost, whichever effect it is for: until all that are on have been read there is no export.
            try await rig.until("a read") { await rig.types(since: from).contains(137) }
            if case .success = await s.buildCurrentPresetExportData() { XCTFail("exported without the pedal's values") }
            await rig.pedal.setHooks(FakePedal.Hooks())
            @MainActor func unread() -> [Slot] { Slot.allCases.filter { s.blocks[$0]!.on && !s.blocks[$0]!.valuesKnown(preset: here) } }
            try await rig.until("the values", seconds: 20) {
                for slot in unread() { s.readAfterEnable(slot) }
                if !unread().isEmpty { try? await Task.sleep(for: .milliseconds(600)) }
                return unread().isEmpty
            }
            let note = try await self.exported(rig); XCTAssertEqual(note["raw"]?.numberValue, 0.5)
        }
    }

    /// Refused, so nothing was loaded: the edits are still on the pedal, and so are their values here.
    func testARefusedDiscardKeepsThem() async throws {
        try await StoreRig.with { rig in
            try await self.editUnsaved(rig, storedOn: false); let s = rig.store, here = s.presetIndex
            var h = FakePedal.Hooks(); h.refusePresetLoads = [here]; await rig.pedal.setHooks(h)
            let done = await s.discardEdits(); XCTAssertFalse(done); try await rig.settled()
            XCTAssertTrue(s.dirtyForPrompt); XCTAssertTrue(s.blocks[.post2]!.valuesKnown(preset: here)); XCTAssertEqual(s.blocks[.post2]!.values[Self.sync], 3)
        }
    }

    func testABackupAndAnImportKeepIt() async throws {
        try await StoreRig.with { rig in
            try await self.prepare(rig); await rig.pedal.rememberPresets()
            await rig.store.readMonitoring(); rig.store.importSettleMs = 5
            let here = rig.store.presetIndex + 1, made = await rig.store.runMutedBackup(); XCTAssertTrue(made.ok, "\(made.errors)")
            let valid = try rig.store.loadAndValidateBackupForRestore(backupId: try XCTUnwrap(made.backupId)).get()
            let entry = try XCTUnwrap(valid.backup["presets"]?.arrayValue?.first { $0["number"]?.intValue == here }?["preset"])
            XCTAssertEqual(entry["effects"]?["post2"]?["params"]?["Sync Note"]?["raw"]?.numberValue, 0.5)
            // Imported with the effect off, which the pedal is never asked about: what was written is what a new export says.
            let file = try await rig.store.buildCurrentPresetExportData().get().data
            var text = String(decoding: file, as: UTF8.self)
            let at = try XCTUnwrap(text.range(of: "\"post2\"")), on = try XCTUnwrap(text.range(of: "\"on\": true", range: at.upperBound..<text.endIndex))
            text.replaceSubrange(on, with: "\"on\": false")
            let r = await rig.store.importPreset(data: Data(text.utf8), fileName: "x.nano-preset.json", showReportSheet: false); XCTAssertTrue(r.mismatches.isEmpty, "\(r.mismatches)")
            let got = await rig.pedal.state.fxParams[.post2]?[Self.model.params[Self.sync].wireIndex]; XCTAssertEqual(got, 0.5)
            let note = try await self.exported(rig); XCTAssertEqual(note["raw"]?.numberValue, 0.5)
            let asked = await rig.pedal.bypassedReads; XCTAssertEqual(asked, 0)
        }
    }
}
