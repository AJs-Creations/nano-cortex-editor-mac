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
