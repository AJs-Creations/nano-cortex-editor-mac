// The link is lost while the pedal's answer is awaited. The sheets close with it, so a notice says that it could not be confirmed, and for which
// preset (DECISIONS #57).
import XCTest
import NanoCore

@MainActor
final class LostLinkTests: XCTestCase {
    func testWhatWaitedForAnAnswerIsToldWhenTheLinkIsLost() async throws {
        let kinds: [(String, UInt32, UInt32, String, (PedalStore) async -> Bool)] = [
            ("Save", 3, 4, "preset 2.", { await $0.save().ok }),
            ("Save as", 3, 4, "preset 41.", { s in s.openSaveAs(into: 40); return await s.saveAs(index: 40, name: "Never sure") == nil }),
            ("Rename", 111, 112, "preset 2.", { s in s.openRename(); return await s.rename("Never sure") == nil }),
            ("Move", 143, 144, "preset 5 to position 25.", { await $0.movePreset(from: 4, to: 24) }),
            ("Delete", 50, 51, "preset 8 was deleted.", { s in s.openDelete(7); return await s.deletePreset(index: 7) == nil }),
        ]
        for (what, question, answer, preset, act) in kinds {
            try await StoreRig.with { rig in
                let s = rig.store, from = await rig.sent(); XCTAssertEqual(s.presetIndex, 1); await rig.pedal.setLostReplies([answer])
                let acting = Task { await act(s) }; try await rig.until("the question: \(what)") { await rig.types(since: from).contains(question) }
                s.notice = nil; await s.sessionLost()
                let end = Date() + 3; while s.notice?.contains("could not confirm") != true, Date() < end { try await Task.sleep(for: .milliseconds(3)) }
                XCTAssertTrue(s.notice?.hasPrefix("The connection to the pedal was lost") == true && s.notice?.hasSuffix(preset) == true, "\(what): \(s.notice ?? "none")")
                let ok = await acting.value; XCTAssertFalse(ok, what); XCTAssertFalse(s.saveAsOpen, what); XCTAssertNil(s.deleteTarget, what)
            }
        }
    }
}
