// A save, rename, delete or move that was never answered, and the same once more. Answers carry no number: a late one to the first try says
// nothing about the second. That one is confirmed once every answer is in, all good, or by what is read from the pedal after it (DECISIONS #60).
import XCTest
import NanoCore

@MainActor
final class SecondTryTests: XCTestCase {
    /// `run(store, n)` is the n-th try. `firstDone`: whether the pedal does what the first one asked; its answer is lost either way.
    private struct Act { let what: String, request: UInt32, reply: UInt32, good: [UInt8], firstDone: Bool, run: (PedalStore, Int) async -> String? }
    private static func body(_ fields: (Int, UInt64)...) -> [UInt8] { fields.reduce(ProtoWriter().int(1, 6)) { $0.int($1.0, $1.1) }.build() }
    private static let saveAs = Act(what: "Save as", request: 3, reply: 4, good: body((3, 40), (4, 1)), firstDone: true) { await $0.saveAs(index: 40, name: "Try number \($1)") }
    private static let save = Act(what: "Save", request: 3, reply: 4, good: body((3, 1), (4, 1)), firstDone: true) { s, _ in let r = await s.save(); return r.ok ? nil : r.text }
    private static let rename = Act(what: "Rename", request: 111, reply: 112, good: body((3, 1), (4, 1)), firstDone: true) { await $0.rename("Try number \($1)") }
    private static let delete = Act(what: "Delete", request: 50, reply: 51, good: body((3, 7), (4, 1)), firstDone: false) { s, _ in await s.deletePreset(index: 7) }
    private static let move = Act(what: "Move", request: 143, reply: 144, good: body((3, 4), (4, 9), (5, 1)), firstDone: false) { s, _ in await s.movePreset(from: 4, to: 9) ? nil : s.notice ?? "no word" }
    private static let all = [saveAs, save, rename, delete, move]

    /// The first try has gone out and got no answer; a whole list has come after it.
    private func afterAFirstTry(_ act: Act, _ body: (StoreRig) async throws -> Void) async throws {
        try await StoreRig.with { rig in
            let s = rig.store; await rig.pedal.rememberPresets(); XCTAssertEqual(s.presetIndex, 1)
            if act.request == 3 { try await edit(rig, 70) }
            if act.firstDone { await rig.pedal.setLostReplies([act.reply]) } else { await rig.pedal.setOddAnswer(to: act.request, [], type: 0, done: false) }
            let why = await act.run(s, 1); XCTAssertTrue(why?.contains("not confirm") == true, "\(act.what): \(why ?? "success")"); XCTAssertFalse(why?.contains("timeout") == true || why?.contains("failed") == true, why ?? "")
            try await rig.until("the list after it: \(act.what)") { s.presetListRefusal == nil }; try await rig.settled()
            await rig.pedal.setLostReplies([]); await rig.pedal.noOddAnswers()
            if act.request == 3 { try await edit(rig, 80) }
            try await body(rig)
        }
    }
    private func edit(_ rig: StoreRig, _ gain: Int) async throws { rig.store.setAmp(.gain, gain, commit: true); try await rig.settled(); XCTAssertTrue(rig.store.dirtyForPrompt) }

    func testALateAnswerConfirmsNoSecondTry() async throws {
        for act in Self.all {
            try await afterAFirstTry(act) { rig in
                let s = rig.store, names = s.presetNames, free = s.metadata?.emptyPresets, from = await rig.sent(), forAgent = act.what == "Save as"
                var told: AgentOutcome?; var waiting: Task<Void, Never>?
                if forAgent { s.openSaveAs(into: 40); waiting = Task { told = await s.waitForAgent(.saveAs) }; try await rig.until("the assistant waits") { s.agentWait != nil } }
                await rig.pedal.setOddAnswer(to: act.request, [], type: 0, done: false)   // the pedal does nothing this time
                let second = Task { await act.run(s, 2) }; try await rig.until("the second try: \(act.what)") { await rig.types(since: from).contains(act.request) }
                if forAgent { s.saveAsOpen = false; s.agentSheetClosed(.saveAs) }
                await rig.pedal.notifyAsPedal(type: act.reply, body: act.good)   // the first one's
                let why = await second.value; XCTAssertTrue(why?.contains("not confirm") == true, "\(act.what): \(why ?? "success")")
                if forAgent { await waiting?.value; guard case .failed(let text)? = told else { return XCTFail("the assistant was told \(told.map { "\($0)" } ?? "nothing")") }; XCTAssertTrue(text.contains("not confirm"), text) }
                try await rig.until("the list: \(act.what)") { s.presetListRefusal == nil }; XCTAssertEqual(s.presetNames, names, act.what); XCTAssertEqual(s.metadata?.emptyPresets, free, act.what)
                if act.request == 3 { XCTAssertTrue(s.dirtyForPrompt, act.what); XCTAssertEqual(s.presetIndex, 1, act.what) }
                let n = await rig.types(since: from).filter { $0 == act.request }.count; XCTAssertEqual(n, 1, act.what + ": never sent again")
            }
        }
    }
    /// The pedal does the second one. Only one answer comes, or none; what is read after it shows that it was done.
    func testWhatIsReadConfirmsTheSecondTry() async throws {
        for (act, answered) in Self.all.map({ ($0, true) }) + [(Self.saveAs, false), (Self.rename, false)] {
            try await afterAFirstTry(act) { rig in
                let s = rig.store; await rig.pedal.setOddAnswer(to: act.request, answered ? act.good : [], type: answered ? act.reply : 0, done: true)
                if !answered { await rig.pedal.setLostReplies([act.reply]) }
                let why = await act.run(s, 2); XCTAssertNil(why, "\(act.what), answered \(answered)"); await rig.pedal.setLostReplies([]); try await rig.settled(); XCTAssertFalse(s.dirtyForPrompt, act.what)
            }
        }
    }
    /// Save as once more under the same name: the list looks the same before and after. Both answers confirm it, unless one of them is a no.
    func testEveryAnswerInConfirmsTheSecondTry() async throws {
        for firstGood in [true, false] {
            try await afterAFirstTry(Self.saveAs) { rig in
                let s = rig.store, from = await rig.sent(); await rig.pedal.setOddAnswer(to: 3, [], type: 0, done: false)
                let second = Task { await Self.saveAs.run(s, 1) }; try await rig.until("the second try") { await rig.types(since: from).contains(3) }
                for good in [firstGood, true] { await rig.pedal.notifyAsPedal(type: 4, body: Self.body((3, 40), (4, good ? 1 : 0))) }
                let why = await second.value; XCTAssertEqual(why == nil, firstGood, why ?? "success"); if !firstGood { XCTAssertTrue(why?.contains("not confirm") == true, why ?? "") }
            }
        }
    }
    /// Nothing is missing after a write that the link refused, nor on the next connection: the next try's own answer is enough, without any list.
    func testAnOrdinarySecondTryIsConfirmedByItsOwnAnswer() async throws {
        for act in [Self.saveAs, Self.rename, Self.delete] {
            for reconnected in [false, true] {
                try await StoreRig.with { rig in
                    let s = rig.store, what = "\(act.what), reconnected \(reconnected)"; await rig.pedal.rememberPresets()
                    if reconnected {
                        let from = await rig.sent(); await rig.pedal.setOddAnswer(to: act.request, [], type: 0, done: false)
                        let first = Task { await act.run(s, 1) }; try await rig.until("the first try") { await rig.types(since: from).contains(act.request) }
                        await s.sessionLost(); let why = await first.value; XCTAssertNotNil(why, what); await rig.pedal.noOddAnswers(); await s.startSession()
                    } else { rig.gate.fail(act.request); let why = await act.run(s, 1); XCTAssertNotNil(why, what) }
                    try await rig.until("the list: \(what)") { s.presetListRefusal == nil }; try await rig.settled(); await rig.pedal.setListAnswer { _ in [0x08, 0x01] }
                    let why = await act.run(s, 2); XCTAssertNil(why, what); await rig.pedal.setListAnswer(nil)
                }
            }
        }
    }
}
