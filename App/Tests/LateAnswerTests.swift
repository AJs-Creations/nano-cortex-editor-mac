// What comes late, or not at all, after a save or a move must not be taken for something else (DECISIONS #59).
import XCTest
import NanoCore

@MainActor
final class LateAnswerTests: XCTestCase {
    /// The answer to the first Save as comes after the editor has given it up. It confirms none of the later ones to the same place:
    /// not one that can't start yet, not one that never went out because an edit failed, not one whose own answer is lost.
    func testALateAnswerConfirmsNoLaterSave() async throws {
        try await StoreRig.with { rig in
            let s = rig.store, begun = await rig.sent(); await rig.pedal.rememberPresets(); await rig.pedal.setLostReplies([4]); rig.gate.hold(1)
            let first = await s.saveAs(index: 40, name: "First try"); XCTAssertTrue(first?.contains("could not confirm") == true, first ?? "saved")
            let second = await s.saveAs(index: 40, name: "Second try"); XCTAssertNotNil(second, "nothing is known of the first yet")
            await rig.pedal.setLostReplies([]); await rig.pedal.notifyAsPedal(type: 4, body: ProtoWriter().int(1, 6).int(3, 40).int(4, 1).build()); await rig.pedal.setLostReplies([4]); rig.gate.open()   // the late answer, and the list after it
            try await rig.until("the list after the first") { s.presetListRefusal == nil }; XCTAssertEqual(s.presetName(40), "First try")
            rig.gate.fail(26); s.setAmp(.gain, 77, commit: true)
            let third = await s.saveAs(index: 40, name: "Third try"); XCTAssertNotNil(third, "an edit before it failed"); rig.gate.open()
            var n = await rig.saves(since: begun); XCTAssertEqual(n, 1, "only the first went out")
            try await rig.until("read again") { !s.live.edits.open }; try await rig.settled()
            let fourth = await s.saveAs(index: 40, name: "Fourth try"); XCTAssertTrue(fourth?.contains("could not confirm") == true, fourth ?? "saved"); n = await rig.saves(since: begun); XCTAssertEqual(n, 2); XCTAssertNotEqual(s.presetIndex, 40)
        }
    }
    /// No list after a move: the rows have no names of the old order, and neither a click nor an arrow key loads by one.
    func testNoPresetIsLoadedByTheOldOrder() async throws {
        try await StoreRig.with { rig in
            let s = rig.store, old = s.presetName(5); await rig.pedal.setListAnswer { _ in nil }; _ = await s.movePreset(from: 4, to: 24); XCTAssertEqual(s.positions, .unknown)
            let from = await rig.sent(), i = s.presetIndex; XCTAssertEqual(s.presetName(5), "Preset 6"); XCTAssertNotEqual(old, "Preset 6")
            for choose in [{ s.selectPreset(5) }, { s.stepPreset(1) }, { s.stepPreset(-1) }, { s.requestRename(5) }] as [@MainActor () -> Void] { s.notice = nil; choose(); XCTAssertEqual(s.notice, PedalStore.positionsUnknown) }
            let switched = await s.switchPreset(5)?.value; XCTAssertNotEqual(switched, true); try await rig.settled()
            let sent = await rig.types(since: from); XCTAssertFalse(sent.contains(29), "\(sent)"); XCTAssertEqual(s.presetIndex, i)
            await rig.pedal.setListAnswer(nil); s.refresh(); try await rig.until("Try again") { s.positions == .known }; s.stepPreset(1); try await rig.until("the next one") { s.presetIndex == i + 1 }
        }
    }
}
