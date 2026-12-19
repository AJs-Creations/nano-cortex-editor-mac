// The pedal's answer to a save, a rename, a delete or a move counts only when it names the preset that was asked for. One that names none
// decides nothing, not for preset 1 either: what is read from the pedal after it, on the same connection, decides (DECISIONS #60).
import XCTest
import NanoCore

@MainActor
final class AnswerNameTests: XCTestCase {
    private struct Act { let what: String, loaded: Int, request: UInt32, reply: UInt32, run: (PedalStore) async -> String? }
    private static func body(_ fields: (Int, UInt64)...) -> [UInt8] { fields.reduce(ProtoWriter().int(1, 6)) { $0.int($1.0, $1.1) }.build() }
    private static func save(_ i: Int) -> Act { Act(what: "Save to \(i + 1)", loaded: i, request: 3, reply: 4) { let r = await $0.save(); return r.ok ? nil : r.text } }
    private static func saveAs(_ i: Int, _ name: String = "Brand new one") -> Act { Act(what: "Save as \(i + 1)", loaded: 1, request: 3, reply: 4) { await $0.saveAs(index: i, name: name) } }
    private static func rename(_ i: Int, _ name: String = "Brand new one") -> Act { Act(what: "Rename \(i + 1)", loaded: i, request: 111, reply: 112) { await $0.rename(name) } }
    private static func delete(_ i: Int, loaded: Int = 1) -> Act { Act(what: "Delete \(i + 1), loaded \(loaded + 1)", loaded: loaded, request: 50, reply: 51) { await $0.deletePreset(index: i) } }
    private static func move(_ from: Int, _ to: Int) -> Act {
        Act(what: "Move \(from + 1) to \(to + 1)", loaded: 1, request: 143, reply: 144) { await $0.movePreset(from: from, to: to) ? nil : $0.notice ?? "no word" }
    }
    /// A pedal that keeps its presets, `loaded` on it, with an edit that isn't saved when `edited`.
    private func with(_ act: Act, edited: Bool = true, _ body: (StoreRig) async throws -> Void) async throws {
        try await StoreRig.with { rig in
            let s = rig.store; await rig.pedal.rememberPresets()
            if act.loaded != s.presetIndex { s.selectPreset(act.loaded); try await rig.until("preset \(act.loaded + 1)") { s.presetIndex == act.loaded && !s.loads.loading }; try await rig.settled() }
            if edited, act.request == 3 { s.setAmp(.gain, s.amp[.gain] == 77 ? 78 : 77, commit: true); try await rig.settled(); XCTAssertTrue(s.dirtyForPrompt, act.what) }
            try await body(rig)
        }
    }
    /// Nothing was done, and the answer is for nobody in particular, or for another preset: never a success.
    private func confirmsNothing(_ act: Act, _ answer: [UInt8], _ which: String, file: StaticString = #filePath, line: UInt = #line) async throws {
        try await with(act) { rig in
            let s = rig.store, names = s.presetNames, free = s.metadata?.emptyPresets, from = await rig.sent(), what = act.what + ", " + which
            await rig.pedal.setOddAnswer(to: act.request, answer, type: act.reply, done: false)
            let why = await act.run(s); XCTAssertTrue(why?.contains("not confirm") == true, "\(what): \(why ?? "success")", file: file, line: line)
            if act.request == 3 { XCTAssertTrue(s.dirtyForPrompt, what, file: file, line: line); XCTAssertEqual(s.presetIndex, act.loaded, what, file: file, line: line) }
            try await rig.until("the list after it: \(what)", file: file, line: line) { s.presetListRefusal == nil }
            XCTAssertEqual(s.presetNames, names, what, file: file, line: line); XCTAssertEqual(s.metadata?.emptyPresets, free, what, file: file, line: line)
            let sent = await rig.types(since: from).filter { $0 == act.request }.count; XCTAssertEqual(sent, 1, what + ": never sent again", file: file, line: line)
        }
    }

    func testAnAnswerThatNamesNoPresetDoesNotConfirmASave() async throws {
        for act in [Self.save(0), Self.saveAs(0), Self.save(2)] { try await confirmsNothing(act, Self.body((4, 1)), "names none") }
    }
    func testAnAnswerThatNamesNoPresetDoesNotConfirmARename() async throws {
        for act in [Self.rename(0), Self.rename(2)] { try await confirmsNothing(act, Self.body((4, 1)), "names none") }
    }
    func testAnAnswerThatNamesNoPresetDoesNotConfirmADelete() async throws {
        for act in [Self.delete(0), Self.delete(7), Self.delete(2, loaded: 2)] { try await confirmsNothing(act, Self.body((4, 1)), "names none") }
    }
    func testAnAnswerWithoutAPositionDoesNotConfirmAMove() async throws {
        try await confirmsNothing(Self.move(0, 4), Self.body((4, 4), (5, 1)), "names no source")
        try await confirmsNothing(Self.move(4, 0), Self.body((3, 4), (5, 1)), "names no destination")
    }
    func testAnAnswerForAnotherPresetConfirmsNoRenameAndNoDelete() async throws {
        for act in [Self.rename(2), Self.delete(7)] { try await confirmsNothing(act, Self.body((3, 40), (4, 1)), "names another") }
    }
    /// These were right before.
    func testAnAnswerForAnotherPresetConfirmsNoSaveAndNoMove() async throws {
        for act in [Self.save(2), Self.saveAs(7)] { try await confirmsNothing(act, Self.body((3, 40), (4, 1)), "names another") }
        try await confirmsNothing(Self.move(4, 9), Self.body((3, 5), (4, 9), (5, 1)), "names another")
    }
    /// The pedal did it, and its answer names nobody: what is read after it says so, also when that answer looks like a refusal.
    func testWhatIsReadAfterItConfirmsIt() async throws {
        for act in [Self.save(0), Self.save(2), Self.saveAs(0), Self.saveAs(7), Self.rename(0), Self.rename(2), Self.delete(0), Self.delete(7), Self.delete(2, loaded: 2), Self.move(0, 4), Self.move(4, 0)] {
            for status in [UInt64(1), 0] {
                try await with(act) { rig in
                    let s = rig.store, what = "\(act.what), status \(status)"
                    await rig.pedal.setOddAnswer(to: act.request, Self.body((act.request == 143 ? 5 : 4, status)), type: act.reply, done: true)
                    let why = await act.run(s); XCTAssertNil(why, what); try await rig.settled(); try await rig.until("known again: \(what)") { s.presetListRefusal == nil }; XCTAssertFalse(s.dirtyForPrompt, what)
                }
            }
        }
    }
    /// The same, but nothing can be read: it is not confirmed, and nobody is told that the pedal refused.
    func testWithoutAListNothingIsConfirmed() async throws {
        for act in [Self.save(0), Self.saveAs(0), Self.rename(0), Self.delete(0), Self.move(0, 4)] {
            try await with(act) { rig in
                let s = rig.store; await rig.pedal.setOddAnswer(to: act.request, Self.body((act.request == 143 ? 5 : 4, 1)), type: act.reply, done: true); await rig.pedal.setListAnswer { _ in [0x08, 0x01] }
                let why = await act.run(s); XCTAssertTrue(why?.contains("not confirm") == true, "\(act.what): \(why ?? "success")"); XCTAssertNotNil(s.presetListRefusal, act.what); await rig.pedal.setListAnswer(nil)
            }
        }
    }
    /// A free preset is shown as "Empty". That is a label, not a name the pedal has stored.
    func testTheLabelOfAFreePresetIsNoName() async throws {
        for act in [Self.rename(40, "Empty"), Self.saveAs(0, "Empty")] {
            try await with(act) { rig in
                let s = rig.store; if act.request == 3 { let gone = await s.deletePreset(index: 0); XCTAssertNil(gone); s.setAmp(.gain, 66, commit: true); try await rig.settled() }
                let i = act.request == 3 ? 0 : 40; XCTAssertTrue(s.presetIsEmpty(i)); XCTAssertEqual(s.presetName(i), "Empty")
                await rig.pedal.setOddAnswer(to: act.request, Self.body((4, 1)), type: act.reply, done: false)
                let why = await act.run(s); XCTAssertTrue(why?.contains("not confirm") == true, "\(act.what): \(why ?? "success")")
                try await rig.until("the list") { s.presetListRefusal == nil }; XCTAssertTrue(s.presetIsEmpty(i), "still free")
                await rig.pedal.setOddAnswer(to: act.request, Self.body((4, 1)), type: act.reply, done: true)   // and one that really has that name
                let now = await act.run(s); XCTAssertNil(now, act.what); XCTAssertFalse(s.presetIsEmpty(i)); XCTAssertEqual(s.metadata?.presetNames[i], "Empty")
            }
        }
    }
    /// Right before: a refusal and a lost answer are no success, for the user and for an assistant that waits.
    func testARenameTheNanoRefusesOrNeverAnswersIsNone() async throws {
        for refused in [true, false] {
            try await with(Self.rename(2)) { rig in
                let s = rig.store, name = s.presetName(2); var told: AgentOutcome?; let waiting = Task { told = await s.waitForAgent(.rename) }; try await rig.until("the assistant waits") { s.agentWait != nil }
                if refused { await rig.pedal.setOddAnswer(to: 111, Self.body((3, 2), (4, 0)), type: 112, done: false) } else { await rig.pedal.setOddAnswer(to: 111, [], type: 0, done: false) }
                let why = await s.rename("Brand new one"); XCTAssertNotNil(why, "refused \(refused)"); XCTAssertNil(told); try await rig.until("the list") { s.presetListRefusal == nil }; XCTAssertEqual(s.presetName(2), name)
                s.resolveAgent(.rename, .cancelled); await waiting.value; XCTAssertEqual(told, .cancelled)
            }
        }
    }
    /// The link goes while the save's answer, or what is read after it, is awaited. The next connection's clean state confirms nothing and
    /// takes no edit away there.
    func testASaveIsNotCheckedOnTheNextConnection() async throws {
        for awaited in ["the answer", "the list", "the state"] {
            try await with(Self.save(0)) { rig in
                let s = rig.store, from = await rig.sent(), reads = awaited == "the list" ? 1 : 2
                if awaited == "the answer" { await rig.pedal.setLostReplies([4]) } else { await rig.pedal.setOddAnswer(to: 3, Self.body((4, 1)), type: 4, done: true) }
                if awaited == "the list" { await rig.pedal.setListAnswer { _ in nil } } else { await rig.pedal.holdStates(true) }
                let saving = Task { await s.save() }; try await rig.until("the save") { await rig.types(since: from).contains(3) }
                if awaited != "the answer" { try await rig.until("the question for \(awaited)") { await rig.types(since: from).drop { $0 != 3 }.filter { $0 == 1 }.count >= reads } }
                await s.sessionLost(); await rig.pedal.setLostReplies([]); await rig.pedal.setListAnswer(nil); await rig.pedal.holdStates(false); await rig.pedal.noOddAnswers(); await s.startSession(); XCTAssertNotNil(s.firstRead.number)
                s.setAmp(.bass, 12, commit: true); try await rig.until("an edit there") { s.dirtyForPrompt }
                let r = await saving.value; XCTAssertFalse(r.ok, awaited); XCTAssertTrue(r.text.contains("could not confirm"), "\(awaited): \(r.text)"); try await rig.settled(); XCTAssertTrue(s.dirtyForPrompt, awaited)
            }
        }
    }
    /// `save_as` (mcp/tools.json): when the pedal refuses the save or does not confirm it, the call fails with the reason and nothing is sent again.
    func testAnAssistantIsToldThatItsSaveAsIsNotConfirmed() async throws {
        let odd: [(String, [UInt8]?, String)] = [("refused", Self.body((3, 7), (4, 0)), "refused"), ("another preset", Self.body((3, 9), (4, 1)), "not confirm"), ("no answer", nil, "not confirm"), ("link lost", nil, "connection to the pedal was lost")]
        for (what, answer, expected) in odd {
            try await with(Self.saveAs(7)) { rig in
                let s = rig.store, from = await rig.sent(); var told: AgentOutcome?; s.openSaveAs(into: 7); let waiting = Task { told = await s.waitForAgent(.saveAs) }; try await rig.until("the assistant waits") { s.agentWait != nil }
                await rig.pedal.setOddAnswer(to: 3, answer ?? [], type: answer == nil ? 0 : 4, done: false)
                let saving = Task { await s.saveAs(index: 7, name: "Brand new one") }
                if what == "link lost" { try await rig.until("the save") { await rig.types(since: from).contains(3) }; await s.sessionLost() }
                let why = await saving.value; XCTAssertNotNil(why, what)
                let end = Date() + 1; while told == nil, Date() < end { try await Task.sleep(for: .milliseconds(5)) }
                guard case .failed(let text)? = told else { XCTFail("\(what): the assistant was told \(told.map { "\($0)" } ?? "nothing")"); s.resolveAgent(.saveAs, .cancelled); await waiting.value; return }
                XCTAssertTrue(text.contains(expected), "\(what): \(text)"); XCTAssertFalse(s.saveAsOpen, what); XCTAssertTrue(s.notice?.contains(text) == true, "\(what): \(s.notice ?? "no notice")")
                if what != "link lost" { try await rig.until("the list: \(what)") { s.presetListRefusal == nil } }; let n = await rig.saves(since: from); XCTAssertEqual(n, 1, what)
            }
        }
    }
}
