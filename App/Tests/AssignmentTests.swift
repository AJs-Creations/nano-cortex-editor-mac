// A footswitch assignment the pedal doesn't confirm: what it has afterwards decides what is said (DECISIONS #52).
import XCTest
import NanoCore

@MainActor
final class AssignmentTests: XCTestCase {
    private enum Pedal: String, CaseIterable { case answers, takesItSilently, ignoresIt, saysNothingMore }
    private func behave(_ how: Pedal, _ pedal: FakePedal) async {
        var h = FakePedal.Hooks(); h.silentAssignment = how == .takesItSilently || how == .saysNothingMore; h.ignoredAssignment = how == .ignoresIt; h.dropStateReads = how == .saysNothingMore
        await pedal.setHooks(h)
    }
    private func assignments(_ pedal: FakePedal) async -> Int { await pedal.writes.filter { $0 == Writes.assignFootswitch(slot: .iib, presetIndex: 12) }.count }

    private func byTheUser(_ how: Pedal) async throws {
        let rig = try await StoreRig(), s = rig.store; await behave(how, rig.pedal)
        let done = await s.assignFootswitch(.iib, index: 12), said = s.notice ?? "", n = await assignments(rig.pedal)
        XCTAssertEqual(n, 1, "never sent again, \(how)"); XCTAssertEqual(done, how == .answers || how == .takesItSilently, "\(how)")
        switch how {
        case .answers, .takesItSilently: XCTAssertEqual(said, "Preset 13 on footswitch IIB", "\(how)"); XCTAssertEqual(s.footswitch?[.iib], 12, "\(how)")
        case .ignoresIt: XCTAssertTrue(said.contains("didn’t take"), said); XCTAssertNotEqual(s.footswitch?[.iib], 12)
        case .saysNothingMore: XCTAssertTrue(said.contains("could not be confirmed"), said)
        }
        await rig.close()
    }
    private func byAnAssistant(_ how: Pedal) async throws {
        let rig = try await StoreRig(), s = rig.store; await behave(how, rig.pedal)
        let asking = Task { await rig.call("assign_footswitch", ["footswitch": "IIB", "preset": 13]) }
        try await rig.until("the question") { s.agentPrompt != nil }; s.answerAgentPrompt(true)
        let answer = await asking.value, n = await assignments(rig.pedal); XCTAssertEqual(n, 1, "never sent again, \(how)")
        switch (how, answer) {
        case (.answers, .success(let v)), (.takesItSilently, .success(let v)): XCTAssertEqual(v["assigned"], true)
        case (.ignoresIt, .failure(let r)): XCTAssertTrue(r.message.contains("didn't take"), r.message)
        case (.saysNothingMore, .failure(let r)): XCTAssertTrue(r.message.contains("could not be confirmed"), r.message)
        default: XCTFail("\(how): \(answer)")
        }
        await rig.close()
    }
    /// All at once: each waits for answers that don't come.
    func testWhatIsSaidIsWhatThePedalHas() async throws {
        let all = Pedal.allCases.flatMap { how in [Task { try await self.byTheUser(how) }, Task { try await self.byAnAssistant(how) }] }
        for one in all { try await one.value }
    }

    // MARK: what is told until the pedal has said it

    /// An answer that is no state and still names the new preset on the footswitch, or no answer.
    private static let silences: [(String, @Sendable ([UInt8]) -> [UInt8]?)] = [
        ("no answer", { _ in nil }), ("no state", { _ in ProtoWriter().int(1, 1).int(FootswitchSlot.iib.stateField, 12).build() })]
    private func presets(_ rig: StoreRig) async -> (footswitches: JSONValue?, why: String) {
        switch await rig.call("list_presets") { case .success(let v): (v["footswitches"], ""); case .failure(let r): (nil, r.message) }
    }
    private func unconfirmed(_ rig: StoreRig, taken: Bool, _ answer: @escaping @Sendable ([UInt8]) -> [UInt8]?, _ what: String) async throws {
        var h = FakePedal.Hooks(); h.silentAssignment = taken; h.ignoredAssignment = !taken; await rig.pedal.setHooks(h); await rig.pedal.setStateAnswer(answer)
        let asking = Task { await rig.call("assign_footswitch", ["footswitch": "IIB", "preset": 13]) }
        try await rig.until("the question") { rig.store.agentPrompt != nil }; rig.store.answerAgentPrompt(true)
        guard case .failure(let r) = await asking.value else { return XCTFail("\(what): said to be assigned") }
        XCTAssertTrue(r.message.contains("could not be confirmed") && r.message.contains("list_presets"), "\(what): \(r.message)")
    }
    /// The call the message tells assistants to make: not the old mapping, and the pedal's once it answers again.
    func testListPresetsTellsNoOldAssignments() async throws {
        let all = Self.silences.flatMap { name, answer in [true, false].map { taken in Task {
            let what = "\(name), \(taken ? "taken" : "not taken")", rig = try await StoreRig(), s = rig.store, old = try XCTUnwrap(s.footswitch?[.iib]); XCTAssertNotEqual(old, 12)
            try await self.unconfirmed(rig, taken: taken, answer, what)
            XCTAssertNil(s.footswitch, what)
            let silent = await self.presets(rig); XCTAssertNil(silent.footswitches, what); XCTAssertTrue(silent.why.contains("not known"), "\(what): \(silent.why)")
            await rig.pedal.setStateAnswer(nil)
            let now = await self.presets(rig); XCTAssertEqual(now.footswitches?["IIB"], .number(taken ? 13 : Double(old + 1)), "\(what): \(now.why)"); XCTAssertEqual(s.footswitch?[.iib], taken ? 12 : old, what)
            let n = await self.assignments(rig.pedal); XCTAssertEqual(n, 1, what); await rig.close()
        } } }
        for one in all { try await one.value }
    }
    /// It waits for the state: the pedal answers again while the call is open.
    func testListPresetsWaitsForTheState() async throws {
        let rig = try await StoreRig(); try await unconfirmed(rig, taken: true, { _ in nil }, "waiting")
        let asking = Task { await self.presets(rig) }; try await Task.sleep(for: .milliseconds(300)); await rig.pedal.setStateAnswer(nil)
        let now = await asking.value; XCTAssertEqual(now.footswitches?["IIB"], 13, now.why); await rig.close()
    }
    /// The user has just clicked: not what was there before.
    func testListPresetsWaitsForAnAssignmentUnderWay() async throws {
        let rig = try await StoreRig(); await rig.pedal.setReplyDelay(400); let assigning = Task { await rig.store.assignFootswitch(.iib, index: 12) }
        try await rig.until("the assignment") { await self.assignments(rig.pedal) == 1 }
        let now = await presets(rig); XCTAssertEqual(now.footswitches?["IIB"], 13, now.why); let done = await assigning.value; XCTAssertTrue(done); await rig.close()
    }
    /// A new connection reads everything again: nothing stays unknown, also when the assignment notices only then.
    func testAConnectionSettlesIt() async throws {
        for late in [false, true] {
            let rig = try await StoreRig(), s = rig.store; var h = FakePedal.Hooks(); h.silentAssignment = true; await rig.pedal.setHooks(h); await rig.pedal.setStateAnswer { _ in nil }
            let assigning = Task { await s.assignFootswitch(.iib, index: 12) }; try await rig.until("the assignment") { await self.assignments(rig.pedal) == 1 }
            if !late { _ = await assigning.value }
            await s.sessionLost(); await rig.pedal.setStateAnswer(nil); await rig.pedal.setHooks(.init()); await s.startSession(); let done = await assigning.value; XCTAssertFalse(done)
            let now = await presets(rig); XCTAssertEqual(now.footswitches?["IIB"], 13, "\(late): \(now.why)"); XCTAssertEqual(s.footswitch?[.iib], 12); await rig.close()
        }
    }
}
