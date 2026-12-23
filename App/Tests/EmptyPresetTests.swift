// Only a preset the pedal itself lists as empty is free, whatever its name (DECISIONS #58; NanoCore's PresetEntryTests has
// the entries one by one).
import XCTest
import NanoCore

@MainActor
final class EmptyPresetTests: XCTestCase {
    /// Presets 24–26 of the demo pedal are in use though nothing readable says so; 27 is the first empty one.
    private func oddList(_ rig: StoreRig) async {
        let demo: @Sendable (String) -> [UInt8] = { ProtoWriter().string(1, $0).message(4, ProtoWriter().string(1, "demo").string(2, "demo")).int(5, 0).string(7, "A capture").build() }
        await rig.pedal.mutate { $0.presetEntries = [23: demo("Empty"), 24: [0x0A, 0x7F, 0x41], 25: demo(String(repeating: "x", count: 130))]; $0.presetNames[30] = "Anchor" }
        let lists = try? await rig.store.session?.requestMetadata(); rig.store.metadata = lists
    }
    func testOnlyWhatThePedalListsAsEmptyIsOffered() async throws {
        let rig = try await StoreRig(), s = rig.store; await oddList(rig)
        XCTAssertEqual((22...30).map(s.presetName), [s.presetNames[22], "Empty", "Preset 25", "Preset 26", "Empty", "Empty", "Empty", "Empty", "Anchor"])
        XCTAssertEqual((22...30).map(s.presetIsEmpty), [false, false, false, false, true, true, true, true, false])
        XCTAssertEqual(s.saveAsDefault, 26)
        guard case .success(let r) = await rig.call("list_presets"), let presets = r["presets"]?.arrayValue else { return XCTFail("no list") }
        XCTAssertEqual(presets[23], ["number": 24, "name": "Empty", "empty": false]); XCTAssertEqual(presets[24], ["number": 25, "name": "Preset 25", "empty": false])
        XCTAssertEqual(presets[26], ["number": 27, "name": nil, "empty": true]); XCTAssertEqual(presets[30], ["number": 31, "name": "Anchor", "empty": false])
        // An assistant's save_as without a number goes to a free one as well.
        let saving = Task { await rig.call("save_as", ["name": "From outside"]) }
        try await rig.until("the sheet") { s.saveAsOpen }; XCTAssertEqual(s.saveAsTarget, 26)
        s.saveAsOpen = false; s.resolveAgent(.saveAs, .cancelled); _ = await saving.value
        await rig.close()
    }
    func testTheScanGoesThroughThemToo() async throws {
        let rig = try await StoreRig(), s = rig.store; await oddList(rig); let from = await rig.pedal.writes.count
        let done = await s.scanSlotUsage(); XCTAssertTrue(done)
        let loaded = await rig.pedal.writes.dropFirst(from).filter { Frame.type(of: $0) == 29 }.compactMap { Frame.body(of: $0).flatMap { ProtoFields.parse($0).int(4) }.map { Int($0) } }
        XCTAssertEqual(loaded.dropLast(), [Int](0...25) + [30]); await rig.close()
    }
    /// A preset that was saved or named is in use from then on; a deleted one is empty.
    func testASaveOrANameTakesAPresetOutOfTheFreeOnes() async throws {
        let rig = try await StoreRig(), s = rig.store; await rig.pedal.rememberPresets()
        s.selectPreset(40); try await rig.until("preset 41") { s.presetIndex == 40 && !s.loads.loading }; XCTAssertTrue(s.presetIsEmpty(40))
        let saved = await s.save().ok; XCTAssertTrue(saved); XCTAssertFalse(s.presetIsEmpty(40)); XCTAssertEqual(s.presetName(40), "Preset 41")
        let why = await s.saveAs(index: 41, name: "Empty"); XCTAssertNil(why); try await rig.until("preset 42") { s.presetIndex == 41 && !s.loads.loading }
        XCTAssertFalse(s.presetIsEmpty(41)); XCTAssertEqual(s.presetName(41), "Empty")
        s.selectPreset(42); try await rig.until("preset 43") { s.presetIndex == 42 && !s.loads.loading }
        let named = await s.rename("Named here"); XCTAssertNil(named); XCTAssertFalse(s.presetIsEmpty(42))
        let here = s.metadata, there = try await s.session?.requestMetadata(); XCTAssertEqual(here, there, "as the pedal has it")
        let deleted = await s.deletePreset(index: 41); XCTAssertNil(deleted); XCTAssertTrue(s.presetIsEmpty(41)); await rig.close()
    }
    /// No answer to a save: the preset may be in use now, and the list then says it.
    func testASaveWithoutAnAnswerMayHaveUsedIt() async throws {
        for other in [false, true] {
            let rig = try await StoreRig(), s = rig.store, i = other ? 41 : 40; await rig.pedal.rememberPresets()
            s.selectPreset(40); try await rig.until("preset 41") { s.presetIndex == 40 && !s.loads.loading }; XCTAssertTrue(s.presetIsEmpty(i)); await rig.pedal.setLostReplies([4])
            if other { let why = await s.saveAs(index: 41, name: "Maybe there"); XCTAssertNotNil(why) } else { let saved = await s.save().ok; XCTAssertFalse(saved) }
            XCTAssertFalse(s.presetIsEmpty(i)); XCTAssertFalse(s.openSaveAs(), "not before the list"); s.saveAsOpen = false
            try await rig.until("the list") { s.presetListRefusal == nil }; XCTAssertEqual(s.presetNames[i], other ? "Maybe there" : "Preset 41"); XCTAssertFalse(s.presetIsEmpty(i)); XCTAssertTrue(s.openSaveAs()); await rig.close()
        }
    }
    /// An empty preset can load the names of an old capture and cab, bypassed: the editor shows them, and nothing as playing.
    func testALoadedEmptyPresetShowsWhatThePedalReports() async throws {
        let rig = try await StoreRig(), s = rig.store; await rig.pedal.rememberPresets(); await rig.pedal.letDeletesLeaveNames()
        let load: (Int) async throws -> Void = { i in s.selectPreset(i); try await rig.until("preset \(i + 1)") { s.presetIndex == i && !s.loads.loading } }
        try await load(5); let capture = s.captureName, cab = s.cab.name; XCTAssertFalse(capture.isEmpty); XCTAssertFalse(cab.isEmpty)
        let why = await s.deletePreset(index: 5); XCTAssertNil(why); try await load(0); try await load(5)
        XCTAssertTrue(s.presetIsEmpty(5)); XCTAssertEqual(s.captureName, capture); XCTAssertEqual(s.cab.name, cab)
        XCTAssertFalse(s.captureOn); XCTAssertNil(s.captureSlot); XCTAssertFalse(s.cab.on); XCTAssertEqual(s.cab.slot, 0); await rig.close()
    }

    // MARK: Right after a delete, when the list still names the old capture and cab (firmware 2.3.0, 2026-12-23)

    /// As on that pedal: 31 presets in use (one of them called "Empty"), 60 and 61 among them.
    private func thirtyOneUsed(_ rig: StoreRig) async throws {
        await rig.pedal.mutate { p in
            for i in 0..<64 { p.presetNames[i] = i < 27 ? "Used \(i + 1)" : "" }
            p.presetNames[59] = "Gone 60"; p.presetNames[60] = "Gone 61"; p.presetNames[61] = "Empty"; p.presetNames[62] = "Used 63"
        }
        await rig.pedal.rememberPresets(); await rig.pedal.letDeletesLeaveNames(inList: true)
        let listed = await rig.store.readTheList(); XCTAssertTrue(listed); _ = await rig.store.refreshState(); await rig.store.readMonitoring(); try await rig.settled()
    }
    private func used(_ s: PedalStore) -> [Int] { s.presetNames.indices.filter { !s.presetLooksEmpty($0) } }

    func testAJustDeletedPresetIsFreeEverywhere() async throws {
        try await StoreRig.with { rig in
            let s = rig.store; try await self.thirtyOneUsed(rig); XCTAssertEqual(self.used(s).count, 31)
            for i in [59, 60] { let why = await s.deletePreset(index: i); XCTAssertNil(why) }
            let listed = await s.readTheList(); XCTAssertTrue(listed)
            XCTAssertEqual(self.used(s), Array(0..<27) + [61, 62], "29 of 64")
            // The Save as sheet warns about, and the row menu names, only what is in use.
            for i in [59, 60] { XCTAssertTrue(s.presetIsEmpty(i)); XCTAssertEqual(s.presetName(i), "Empty"); XCTAssertNil(s.storedName(i)) }
            XCTAssertFalse(s.presetIsEmpty(61), "in use, and called Empty"); XCTAssertEqual(s.storedName(61), "Empty")
            // A backup leaves them out.
            s.backup.timing = BackupTiming(); await rig.pedal.clearLoadedPresets()
            let r = await s.runMutedBackup(); XCTAssertTrue(r.ok, r.error ?? ""); XCTAssertEqual(r.counts, BackupCounts(ok: 29, empty: 35, partial: 0, failed: 0))
            let loaded = await rig.pedal.loadedPresets; XCTAssertTrue(Set(loaded).isDisjoint(with: [59, 60]))
            // A new sound in one of them, and it is in use again.
            let why = await s.saveAs(index: 59, name: "Back again"); XCTAssertNil(why); let again = await s.readTheList(); XCTAssertTrue(again)
            XCTAssertFalse(s.presetIsEmpty(59)); XCTAssertEqual(s.presetName(59), "Back again"); XCTAssertEqual(self.used(s).count, 30)
        }
    }
}
