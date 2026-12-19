// A move can give the loaded preset another number, and the footswitches too. The list tells the places only: until a state
// asked for afterwards has been read, nothing goes by the number of the loaded preset and no assistant is told one
// (DECISIONS #59). Deleting the loaded preset is the same.
import XCTest
import NanoCore

@MainActor
final class PresetShiftTests: XCTestCase {
    private func rig(on i: Int) async throws -> StoreRig {
        let rig = try await StoreRig(); await rig.pedal.rememberPresets()
        if i != rig.store.presetIndex { rig.store.selectPreset(i); try await rig.until("preset \(i + 1)") { rig.store.presetIndex == i && !rig.store.loads.loading } }
        try await rig.settled(); return rig
    }
    private func list(_ o: AgentBridge.Outcome) -> JSONValue? { if case .success(let v) = o { v } else { nil } }
    /// Nothing that goes by the loaded preset's number opens, goes out or is told.
    private func nothingGoesByTheNumber(_ rig: StoreRig, _ what: String, line: UInt = #line) async {
        let s = rig.store, from = await rig.pedal.writes.count, names = await rig.pedal.state.presetNames
        XCTAssertFalse(s.openSaveAs(), what, line: line); XCTAssertFalse(s.openRename(), what, line: line); XCTAssertFalse(s.openDelete(7), what, line: line); XCTAssertNil(s.footswitch, what, line: line)
        async let saved = s.save(), copied = s.saveAs(index: 30, name: "Too quick"), named = s.rename("Too quick"), reloaded = s.discardEdits()
        let (a, b, c, d) = await (saved, copied, named, reloaded)
        XCTAssertFalse(a.ok, "\(what): Save", line: line); XCTAssertNotNil(b, "\(what): Save as", line: line); XCTAssertNotNil(c, "\(what): Rename", line: line); XCTAssertFalse(d, "\(what): Discard", line: line)
        let told = list(await rig.call("get_status")); XCTAssertEqual(told?["preset"], .null, what, line: line)
        s.saveAsOpen = false; s.deleteTarget = nil; s.renameRequested = false
        let sent = await rig.types(since: from), after = await rig.pedal.state.presetNames
        XCTAssertTrue(Set(sent).isDisjoint(with: [3, 29, 50, 111]), "\(what): \(sent)", line: line); XCTAssertEqual(after, names, what, line: line)
    }

    /// Only the answer with the state is held back: once the loaded preset is the one that moves, once it is in between.
    func testAfterAMoveTheNumberComesWithTheState() async throws {
        for (loaded, now) in [(4, 24), (10, 9)] {
            let rig = try await rig(on: loaded), s = rig.store, name = s.presetName(loaded), what = "preset \(loaded + 1)", begun = await rig.pedal.writes.count
            await rig.pedal.holdStates(true); let moving = Task { await s.movePreset(from: 4, to: 24) }
            try await rig.until("the list: \(what)") { s.presetNames[now] == name && s.positions == .known }
            let asking = Task { await rig.call("list_presets") }
            await nothingGoesByTheNumber(rig, what)
            s.stepPreset(1); XCTAssertNil(s.pendingPreset, what)
            await rig.pedal.holdStates(false); let moved = await moving.value; XCTAssertTrue(moved, what); XCTAssertEqual(s.presetIndex, now, what)
            let told = list(await asking.value), there = await rig.pedal.state.footswitch
            XCTAssertEqual(told?["current"], .number(Double(now + 1)), what); for slot in FootswitchSlot.allCases { XCTAssertEqual(told?["footswitches"]?[slot.label], .number(Double(there[slot] + 1)), what) }
            try await rig.until("the neighbour it has now: \(what)") { s.presetIndex == now + 1 && !s.loads.loading }
            s.selectPreset(now); try await rig.until("back: \(what)") { s.presetIndex == now && !s.loads.loading }; try await rig.settled()
            XCTAssertNil(s.presetListRefusal, what); s.setAmp(.gain, 77, commit: true); let saved = await s.save(); XCTAssertTrue(saved.ok, s.notice ?? what)
            let saves = await rig.pedal.writes.dropFirst(begun).filter { Frame.type(of: $0) == 3 }; XCTAssertEqual(saves, [Writes.save(index: now, name: name)], what); await rig.close()
        }
    }
    /// The state never comes: it stays unknown, the places are known, and the tries of every load bring it in the end.
    func testWithoutAStateTheNumberStaysUnknown() async throws {
        for again in [true, false] {
            let rig = try await rig(on: 4), s = rig.store, name = s.presetName(4), what = again ? "Refresh" : "by itself"
            await rig.pedal.setStateAnswer { _ in nil }
            let moved = await s.movePreset(from: 4, to: 24); XCTAssertFalse(moved); XCTAssertTrue(s.reorder.knowledge.unknown); XCTAssertEqual(s.presetName(24), name); XCTAssertEqual(s.presetListRefusal, PresetKnowledge.message)
            await nothingGoesByTheNumber(rig, what)
            let told = list(await rig.call("list_presets")); XCTAssertEqual(told?["current"], .null); XCTAssertEqual(told?["footswitches"]?["IA"], .null); XCTAssertEqual(told?["presets"]?.arrayValue?[24]["name"], .string(name))
            guard case .failure = await rig.call("get_current_preset") else { XCTFail("answered without a state"); await rig.close(); continue }
            if again { s.refresh() } else { await rig.pedal.setStateAnswer(nil) }
            try await rig.until("the state: \(what)") { s.presetIndex == 24 && s.presetListRefusal == nil }; XCTAssertNotNil(s.footswitch)
            XCTAssertTrue(s.openSaveAs(), s.notice ?? ""); s.saveAsOpen = false; let saved = await s.save(); XCTAssertTrue(saved.ok, s.notice ?? ""); await rig.close()
        }
    }
    /// Choosing a preset settles it as well, also for an assistant, and the footswitch that goes along is the one it has now: preset 7
    /// was on IIA and is none of the four any more.
    func testChoosingAPresetSettlesIt() async throws {
        let rig = try await rig(on: 4), s = rig.store; XCTAssertEqual(s.footswitch?[.iia], 6); await rig.pedal.setStateAnswer { _ in nil }; let begun = await rig.pedal.writes.count
        let moving = Task { await s.movePreset(from: 4, to: 24) }
        try await rig.until("the question that is lost") { await rig.pedal.writes.dropFirst(begun).contains(Writes.stateRequest) }
        await rig.pedal.holdStates(true); await rig.pedal.setStateAnswer(nil); _ = await moving.value; XCTAssertTrue(s.reorder.knowledge.unknown); let from = await rig.pedal.writes.count
        let picking = Task { await rig.call("select_preset", ["number": 7]) }
        try await rig.until("the change") { await rig.types(since: from).contains(29) }; await rig.pedal.holdStates(false)
        guard case .success = await picking.value else { XCTFail("refused: \(s.notice ?? "")"); return await rig.close() }
        XCTAssertEqual(s.presetIndex, 6); XCTAssertNil(s.presetListRefusal)
        let sent = await rig.pedal.writes.dropFirst(from).first { Frame.type(of: $0) == 29 }; XCTAssertEqual(sent, Messages.presetChange(index: 6, footswitch: nil)); await rig.close()
    }
    /// The loaded preset is deleted: the list is there, its state not yet. Save would store what is left of the sound.
    func testDeletingTheLoadedPresetIsALoad() async throws {
        let rig = try await rig(on: 6), s = rig.store
        await rig.pedal.holdStates(true); let deleting = Task { await s.deletePreset(index: 6) }
        try await rig.until("the list") { s.positions == .known && s.presetIsEmpty(6) }
        await nothingGoesByTheNumber(rig, "delete"); s.setAmp(.gain, 99, commit: true); XCTAssertNotEqual(s.amp[.gain], 99)
        let from = await rig.pedal.writes.count, switched = await s.switchPreset(20)?.value; XCTAssertNotEqual(switched, true)
        let sent = await rig.types(since: from); XCTAssertFalse(sent.contains(29), "nor is a switch sent behind it")
        await rig.pedal.holdStates(false); let why = await deleting.value; XCTAssertNil(why); XCTAssertEqual(s.presetIndex, 6); XCTAssertNil(s.presetListRefusal)
        // Another preset than the loaded one: nothing waits for a state.
        await rig.pedal.holdStates(true); let other = await s.deletePreset(index: 8); XCTAssertNil(other); XCTAssertTrue(s.openSaveAs()); s.saveAsOpen = false; await rig.pedal.holdStates(false); await rig.close()
    }
    /// The state after it is lost: the one that comes in the end is a load's all the same, so the cab is read again.
    func testTheStateThatComesInTheEndIsALoads() async throws {
        let rig = try await rig(on: 4), s = rig.store; XCTAssertTrue(s.cab.on)
        await rig.pedal.setStateAnswer { _ in nil }; let why = await s.deletePreset(index: 4); XCTAssertNil(why); XCTAssertTrue(s.reorder.knowledge.unknown); await nothingGoesByTheNumber(rig, "lost")
        let from = await rig.pedal.writes.count; await rig.pedal.setStateAnswer(nil); try await rig.until("the state") { s.presetListRefusal == nil }; try await rig.settled()
        let sent = await rig.types(since: from); XCTAssertTrue(sent.contains(95), "\(sent)"); await rig.close()
    }
    /// A refused delete leaves everything as it was, and known again.
    func testARefusedDeleteIsReadBackToo() async throws {
        let rig = try await rig(on: 4), s = rig.store, name = s.presetName(4); await rig.pedal.refuseDeletes(true)
        let why = await s.deletePreset(index: 4); XCTAssertTrue(why?.contains("refused") == true, why ?? "deleted"); try await rig.until("the list") { s.presetListRefusal == nil }
        XCTAssertEqual(s.presetName(4), name); XCTAssertNotNil(s.footswitch); let saved = await s.save(); XCTAssertTrue(saved.ok, s.notice ?? ""); await rig.close()
    }
    /// list_presets waits for the assignments: the list may be out of date, or of another connection, by the end of that.
    func testTheListIsLookedAtAgainAfterTheAssignments() async throws {
        let rig = try await rig(on: 4), s = rig.store
        for what in ["the places", "the connection"] {
            await rig.pedal.setStateAnswer { _ in nil }; s.assignments = .unknown
            let asking = Task { await rig.call("list_presets") }; try await Task.sleep(for: .milliseconds(100))
            if what == "the places" { s.positions = .unknown } else { s.firstRead = .done(99) }
            s.assignments = .known; guard case .failure(let r) = await asking.value else { XCTFail("answered: \(what)"); continue }
            XCTAssertTrue(r.message.contains(what == "the places" ? "not known" : "connected again"), r.message); s.positions = .known
        }
        await rig.close()
    }
}
