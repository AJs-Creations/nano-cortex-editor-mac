// Which preset is where is unknown from the moment something goes out that can change the list until a whole list has been
// read after it, or the pedal has confirmed a save or a rename (DECISIONS #59). Nothing that goes by a position opens or goes
// out until then, and assistants are told so.
import XCTest
import NanoCore

@MainActor
final class PresetPositionsTests: XCTestCase {
    private typealias Change = @Sendable ([UInt8]) -> [UInt8]?
    /// The list doesn't come, or not whole.
    private static let noList: [(String, Change)] = [("no list", { _ in nil }), ("half a list", { _ in ProtoWriter().int(1, 1).message(18, ProtoWriter().string(1, "Alone")).build() })]
    private func rig() async throws -> StoreRig { let r = try await StoreRig(); await r.pedal.rememberPresets(); return r }
    private func load(_ rig: StoreRig, _ i: Int) async throws {
        rig.store.selectPreset(i); try await rig.until("preset \(i + 1)") { rig.store.presetIndex == i && !rig.store.loads.loading }; try await rig.settled()
    }
    private func presets(_ rig: StoreRig) async -> (list: [JSONValue]?, why: String) {
        switch await rig.call("list_presets") { case .success(let v): (v["presets"]?.arrayValue, ""); case .failure(let r): (nil, r.message) }
    }
    private func loads(_ rig: StoreRig, since from: Int) async -> Int { await rig.types(since: from).filter { $0 == 29 }.count }
    /// No sheet, no save, no switch; an assistant is told that it is not known.
    private func nothingGoesByAPosition(_ rig: StoreRig, _ what: String, file: StaticString = #filePath, line: UInt = #line) async {
        let s = rig.store, from = await rig.pedal.writes.count, names = await rig.pedal.state.presetNames
        XCTAssertFalse(s.openSaveAs(), what, file: file, line: line); XCTAssertFalse(s.openSaveAs(into: 24), what, file: file, line: line)
        XCTAssertFalse(s.openDelete(24), what, file: file, line: line); XCTAssertFalse(s.openRename(), what, file: file, line: line)
        XCTAssertFalse(s.saveAsOpen, what, file: file, line: line); XCTAssertNil(s.deleteTarget, what, file: file, line: line); s.saveAsOpen = false; s.deleteTarget = nil; s.renameRequested = false
        let copied = await s.saveAs(index: 24, name: "Over the other"); XCTAssertNotNil(copied, what, file: file, line: line)
        s.selectPreset(7); let scanned = await s.scanSlotUsage(); XCTAssertFalse(scanned, what, file: file, line: line)
        for (tool, args) in [("save_as", ["name": "From outside"]), ("rename", ["name": "From outside"]), ("select_preset", ["number": 9]), ("list_presets", [:])] as [(String, JSONValue)] {
            let call = Task { await rig.call(tool, args) }
            let end = Date() + 12; while Date() < end, s.agentWait == nil, !call.isCancelled { if await finished(call) { break }; try? await Task.sleep(for: .milliseconds(10)) }
            if s.agentWait != nil { XCTFail("\(what), \(tool): a dialog opened", file: file, line: line); s.saveAsOpen = false; s.renameRequested = false; s.resolveAgent(.saveAs, .cancelled); s.resolveAgent(.rename, .cancelled) }
            guard case .failure(let r) = await call.value else { XCTFail("\(what), \(tool): answered", file: file, line: line); continue }
            XCTAssertTrue(r.message.contains("not known"), "\(what), \(tool): \(r.message)", file: file, line: line)
        }
        let sent = await rig.types(since: from), after = await rig.pedal.state.presetNames
        XCTAssertTrue(Set(sent).isDisjoint(with: [3, 29, 50, 111, 143]), "\(what): \(sent)", file: file, line: line); XCTAssertEqual(after, names, what, file: file, line: line)
    }
    private final class Flag: @unchecked Sendable { var on = false }
    private func finished(_ t: Task<AgentBridge.Outcome, Never>) async -> Bool { let f = Flag(); Task { @MainActor in _ = await t.value; f.on = true }; try? await Task.sleep(for: .milliseconds(5)); return f.on }

    /// Preset 5 goes to 25, the first free place. A quick Save as must not take that for free.
    func testTheOldPlacesAreNotUsedDuringAMove() async throws {
        let rig = try await rig(), s = rig.store, moved = s.presetName(4); XCTAssertEqual(s.saveAsDefault, 24); let from = await rig.pedal.writes.count
        await rig.pedal.setReplyDelay(400); let moving = Task { await s.movePreset(from: 4, to: 24) }
        try await rig.until("the move on the pedal") { await rig.pedal.state.presetNames[24] == moved }
        XCTAssertFalse(s.openSaveAs()); XCTAssertFalse(s.openSaveAs(into: 24)); XCTAssertFalse(s.openDelete(6)); XCTAssertFalse(s.saveAsOpen); s.saveAsOpen = false; s.deleteTarget = nil
        XCTAssertTrue(s.notice?.contains("Try again in a moment") == true, s.notice ?? "")
        let quick = Task { await s.saveAs(index: 24, name: "Too quick") }, asking = Task { await self.presets(rig) }; s.selectPreset(7)
        let done = await moving.value; XCTAssertTrue(done)
        let why = await quick.value; XCTAssertNotNil(why); let told = await asking.value
        XCTAssertEqual(told.list?[24]["name"], .string(moved), told.why); XCTAssertEqual(told.list?[24]["empty"], false)
        await rig.pedal.setReplyDelay(5); try await Task.sleep(for: .milliseconds(900)); let sent = await rig.types(since: from); XCTAssertFalse(sent.contains(3)); XCTAssertFalse(sent.contains(29), "the row that was clicked holds another preset now")
        XCTAssertFalse(s.presetIsEmpty(24)); XCTAssertEqual(s.saveAsDefault, 23, "the empty one moved up"); let there = await rig.pedal.state.presetNames[24]; XCTAssertEqual(there, moved)
        await rig.close()
    }
    /// The list after the move is lost, the state comes: it stays unknown until Try again brings a list.
    func testWithoutAListAfterTheMoveNothingIsKnown() async throws {
        for (name, answer) in Self.noList {
            let rig = try await rig(), s = rig.store, moved = s.presetName(4); await rig.pedal.setListAnswer(answer)
            let done = await s.movePreset(from: 4, to: 24); XCTAssertFalse(done); XCTAssertTrue(s.notice?.contains("Try again") == true, s.notice ?? "")
            try await rig.settled(); await nothingGoesByAPosition(rig, name); XCTAssertFalse(s.presetIsEmpty(24), name); XCTAssertEqual(s.presetName(5), "Preset 6", "no name of the old list")
            guard case .success(let now) = await rig.call("get_current_preset") else { return XCTFail("\(name): the sound is known") }; XCTAssertEqual(now["name"], .null, name)
            await rig.pedal.setListAnswer(nil); s.refresh(); try await rig.until("the list") { s.presetName(24) == moved }
            XCTAssertTrue(s.openSaveAs(), name); s.saveAsOpen = false; XCTAssertEqual(s.saveAsDefault, 23); let told = await presets(rig); XCTAssertEqual(told.list?[24]["empty"], false, told.why); await rig.close()
        }
    }
    /// The pedal took the name and its answer is lost: the preset is in use.
    func testARenameWithoutAnAnswerIsLookedUp() async throws {
        let rig = try await rig(), s = rig.store; try await load(rig, 24); await rig.pedal.setLostReplies([112])
        let why = await s.rename("Taken quietly"); XCTAssertNotNil(why); XCTAssertFalse(s.openSaveAs() && s.presetIsEmpty(24), "a quick Save as"); s.saveAsOpen = false
        let told = await presets(rig); XCTAssertEqual(told.list?[24]["empty"], false, told.why); XCTAssertEqual(told.list?[24]["name"], "Taken quietly", told.why)
        await rig.pedal.setLostReplies([]); try await load(rig, 3); XCTAssertEqual(s.saveAsDefault, 25); XCTAssertEqual(s.presetName(24), "Taken quietly"); await rig.close()
    }
    /// The same, and then no list either; and a delete whose list doesn't come is not free yet.
    func testWhatTheListDoesNotShowIsNotFree() async throws {
        let rig = try await rig(), s = rig.store; try await load(rig, 24); await rig.pedal.setLostReplies([112]); await rig.pedal.setListAnswer(Self.noList[1].1)
        let why = await s.rename("Taken quietly"); XCTAssertNotNil(why); try await Task.sleep(for: .milliseconds(200)); await nothingGoesByAPosition(rig, "rename"); XCTAssertFalse(s.presetIsEmpty(24))
        await rig.pedal.setLostReplies([]); await rig.pedal.setListAnswer(nil); s.refresh(); try await rig.until("the list") { s.presetName(24) == "Taken quietly" }
        try await load(rig, 3); await rig.pedal.setListAnswer(Self.noList[1].1); _ = await s.deletePreset(index: 6); XCTAssertFalse(s.presetIsEmpty(6)); await nothingGoesByAPosition(rig, "delete")
        await rig.pedal.setListAnswer(nil); s.refresh(); try await rig.until("the list") { s.presetIsEmpty(6) }; XCTAssertEqual(s.saveAsDefault, 6); await rig.close()
    }
    /// A Refresh asked before the rename, answered after it.
    func testAnOlderListDoesNotComeBack() async throws {
        let rig = try await rig(), s = rig.store; try await load(rig, 24); await rig.pedal.setReplyDelay(700); let from = await rig.pedal.writes.count
        s.refresh(); try await rig.until("the question") { await rig.types(since: from).contains(1) }; await rig.pedal.setReplyDelay(5)
        let why = await s.rename("Named here"); XCTAssertNil(why); XCTAssertFalse(s.presetIsEmpty(24))
        let end = Date() + 1.2; while Date() < end { if s.presetIsEmpty(24) { XCTFail("the old list came back"); break }; try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(s.presetName(24), "Named here"); XCTAssertTrue(s.openSaveAs()); s.saveAsOpen = false; await rig.close()
    }
    /// With unsaved edits a click on another preset asks, but only once it is known again which preset that is.
    func testTheQuestionAboutUnsavedEditsWaitsToo() async throws {
        let rig = try await rig(), s = rig.store; s.setAmp(.gain, 77, commit: true); try await rig.settled(); await rig.pedal.setReplyDelay(300); let from = await rig.pedal.writes.count
        let naming = Task { await s.rename("Named here") }; try await rig.until("the rename") { await rig.types(since: from).contains(111) }
        s.selectPreset(7); XCTAssertNil(s.pendingPreset, "not yet"); let why = await naming.value; XCTAssertNil(why); try await rig.until("the question") { s.pendingPreset == 7 }; s.pendingPreset = nil
        await rig.pedal.setReplyDelay(5); await rig.pedal.setLostReplies([112]); await rig.pedal.setListAnswer(Self.noList[1].1); _ = await s.rename("Taken quietly")
        try await rig.until("the list fails") { s.positions == .unknown }; s.selectPreset(7); XCTAssertNil(s.pendingPreset); XCTAssertTrue(s.notice?.contains("not known") == true); await rig.close()
    }
    /// The list changes while a switch waits for a preview to stop: the number may be another preset's by then.
    func testASwitchLooksAtTheListAgainAfterAWait() async throws {
        let rig = try await rig(), s = rig.store, library = await s.ensureLibrary(), ir = try XCTUnwrap(library?.factoryIRs.first)
        let playing = await s.startIRPreview(IRRef(factory: true, index: ir.index, name: ir.name)); XCTAssertTrue(playing); try await rig.settled()
        await rig.pedal.setReplyDelay(700); let from = await rig.pedal.writes.count; s.selectPreset(7); try await rig.until("the stop") { await rig.types(since: from).contains(148) }
        await rig.pedal.setReplyDelay(5); await rig.pedal.mutate { $0.presetNames.swapAt(7, 8) }
        let was = s.presetNames[7]; s.refresh(); try await rig.until("the other list") { s.presetNames[7] != was }
        try await rig.until("the end") { s.notice?.contains("changed meanwhile") == true }; let n = await loads(rig, since: from); XCTAssertEqual(n, 0); await rig.close()
    }
    /// The ordinary case is as quick as ever: no lock afterwards, and what is clicked meanwhile happens.
    func testNothingStaysLockedAfterAnOrdinaryChange() async throws {
        let rig = try await rig(), s = rig.store
        func open(_ what: String) { XCTAssertTrue(s.openSaveAs(), "\(what): \(s.notice ?? "")"); s.saveAsOpen = false }
        let moved = await s.movePreset(from: 4, to: 24); XCTAssertTrue(moved); open("move")
        let named = await s.rename("Named here"); XCTAssertNil(named); open("rename")
        let saved = await s.save().ok; XCTAssertTrue(saved); open("save")
        let deleted = await s.deletePreset(index: 10); XCTAssertNil(deleted); XCTAssertTrue(s.presetIsEmpty(10)); open("delete")
        let copied = await s.saveAs(index: 10, name: "A copy"); XCTAssertNil(copied); try await rig.until("the copy") { s.presetIndex == 10 && !s.loads.loading }; open("save as")
        await rig.pedal.setReplyDelay(150); let first = Task { await s.save() }, second = Task { await s.save() }; let (a, b) = (await first.value, await second.value); XCTAssertTrue(a.ok, a.text); XCTAssertEqual(b.text, PedalStore.saveRunning)
        let naming = Task { await s.rename("Then away") }; try await Task.sleep(for: .milliseconds(40)); s.selectPreset(3)   // the click that ends the name field
        let why = await naming.value; XCTAssertNil(why); try await rig.until("preset 4") { s.presetIndex == 3 && !s.loads.loading }; XCTAssertEqual(s.presetName(10), "Then away"); await rig.close()
    }
}
