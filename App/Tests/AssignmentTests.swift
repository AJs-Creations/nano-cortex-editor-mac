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
}
