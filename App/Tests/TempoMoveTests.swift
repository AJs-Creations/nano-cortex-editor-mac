// A step, a tap or a drag that waits is an edit of the preset it was made for: it is settled there before a move, a switch, an
// assignment or a delete asks or goes out. While a load is under way there is no new one (DECISIONS #56).
import XCTest
import NanoCore

@MainActor
final class TempoMoveTests: XCTestCase {
    private static let firmwares = ["2.2.1", "2.3.0"]
    private static let edits: [(String, (PedalStore, Double) -> Void)] = [
        ("a step", { $0.nudgeTempo($1) }), ("a tap", { $0.nudgeTempo($1, settle: Tempo23.settleTap) }), ("a drag", { $0.dragTempo($1) })]

    /// 90 ms before the move: the editor asks, and the answer is for the tempo too.
    func testATempoThatWaitsIsAskedAboutBeforeAMove() async throws {
        for firmware in Self.firmwares { for (how, edit) in Self.edits { for answer in ["save", "discard", "cancel"] {
            try await StoreRig.with(firmware: firmware) { rig in
                let s = rig.store, own = s.presetTempo!, i = s.presetIndex, wanted = own + 1, what = "\(firmware), \(how), \(answer)"; await rig.pedal.setReplyDelay(40); let from = await rig.sent()
                edit(s, wanted); try await Task.sleep(for: .milliseconds(90))
                let moving = Task { await s.movePreset(from: i, to: 24) }; try await rig.until("the question: \(what)") { s.reorder.prompt != nil }
                try await rig.until("it is in the preset already: \(what)", seconds: 0.6) { await rig.pedal.state.tempo == wanted }
                if answer == "discard" { await rig.pedal.mutate { $0.tempo = own; $0.liveTempo = own; $0.dirty = false } }   // what the fake's reload leaves
                s.endTempoDrag(); s.reorder.resolve(answer); let moved = await moving.value; XCTAssertEqual(moved, answer != "cancel", what)
                let after = await rig.sent(); try await Task.sleep(for: .milliseconds(900)); try await rig.settled()
                let now = await rig.pedal.state, kept = answer == "discard" ? own : wanted, sent = await rig.types(since: from)
                XCTAssertEqual(now.tempo, kept, what); XCTAssertEqual(now.liveTempo, kept, what); XCTAssertEqual(s.presetTempo, kept, what); XCTAssertEqual(s.shownTempo, kept, what); XCTAssertEqual(now.presetIndex, answer == "cancel" ? i : 24, what)
                XCTAssertEqual(s.dirtyForPrompt, answer == "cancel", what); XCTAssertEqual(sent.contains(143), answer != "cancel", what); XCTAssertEqual(sent.contains(3), answer == "save", what)
                if answer != "cancel" { let late = await rig.types(since: after); XCTAssertFalse(late.contains(145), "\(what): \(late)") }
            }
        } } }
    }
    /// While the move waits for its state: refused like every other edit, and nothing goes out, also not live.
    func testNoTempoEditWhileAMoveIsReadBack() async throws {
        for firmware in Self.firmwares { for (how, edit) in Self.edits {
            try await StoreRig.with(firmware: firmware) { rig in
                let s = rig.store, own = s.presetTempo!, what = "\(firmware), \(how)"; await rig.pedal.setReplyDelay(120); let from = await rig.sent()
                let moving = Task { await s.movePreset(from: s.presetIndex, to: 24) }
                try await rig.until("the question about the state: \(what)") { await rig.pedal.writes.dropFirst(from).contains(Writes.stateRequest) }
                s.notice = nil; edit(s, own + 1); XCTAssertEqual(s.notice, PedalStore.loadingNotice, what); XCTAssertEqual(s.shownTempo, own, what); s.endTempoDrag()
                let moved = await moving.value; XCTAssertTrue(moved, what); try await Task.sleep(for: .milliseconds(1000)); try await rig.settled()
                let sent = await rig.types(since: from), now = await rig.pedal.state; XCTAssertFalse(sent.contains(145), "\(what): \(sent)")
                XCTAssertEqual(now.liveTempo, own, what); XCTAssertEqual(now.tempo, own, what); XCTAssertEqual(s.shownTempo, own, what); XCTAssertFalse(s.dirtyForPrompt, what)
                edit(s, own + 2); s.endTempoDrag(); s.settleTempo(); try await rig.until("and then it works: \(what)") { await rig.pedal.state.tempo == own + 2 }
            }
        } }
    }
    /// A switch, an assignment and a delete ask with the tempo in the preset; nothing of it comes after the load.
    func testNoLateWriteAfterASwitch() async throws {
        for firmware in Self.firmwares { for (how, edit) in Self.edits {
            try await StoreRig.with(firmware: firmware) { rig in
                let s = rig.store, own = s.presetTempo!, next = 9, what = "\(firmware), \(how)", theirs = await rig.pedal.state.presetTempos[next] ?? 0
                edit(s, own + 1); s.selectPreset(next); XCTAssertEqual(s.pendingPreset, next, "\(what): it asks")
                try await rig.until("in the preset: \(what)", seconds: 0.6) { await rig.pedal.state.tempo == own + 1 }
                let from = await rig.sent(); _ = await s.switchPreset(next)?.value; s.endTempoDrag(); try await Task.sleep(for: .milliseconds(900)); try await rig.settled()
                let sent = await rig.pedal.writes.dropFirst(from).filter { Frame.type(of: $0) == 145 && Frame.body(of: $0).map { ProtoFields.parse($0).first(5) != nil } == true }, now = await rig.pedal.state
                XCTAssertEqual(sent, [], what); XCTAssertEqual(now.tempo, theirs, what); XCTAssertEqual(s.presetTempo, theirs, what); XCTAssertFalse(s.dirtyForPrompt, what)
                edit(s, theirs + 1); s.requestAssignment(.iib, index: 3); XCTAssertNotNil(s.pendingAssignment, what); s.resolveAssignment("cancel")
                try await rig.until("in this one: \(what)", seconds: 0.6) { await rig.pedal.state.tempo == theirs + 1 }; s.endTempoDrag(); s.settleTempo(); try await rig.settled()
                edit(s, theirs + 2); s.deleteTarget = next; try await rig.until("before the delete's question: \(what)", seconds: 0.6) { await rig.pedal.state.tempo == theirs + 2 }; s.deleteTarget = nil
            }
        } }
    }
}
