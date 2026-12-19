// While a preset loads, the tempo known is the one of the sound before it, so the fields say that it is being read (DECISIONS #56).
import XCTest
import NanoCore

@MainActor
final class TempoReadingTests: XCTestCase {
    func testTheTempoBeforeIsNotShownWhileTheStateIsMissing() async throws {
        for firmware in ["2.2.1", "2.3.0"] {
            try await StoreRig.with(firmware: firmware) { rig in
                let s = rig.store, before = Tempo23.format(try XCTUnwrap(s.presetTempo)); XCTAssertEqual(s.tempoText, before, firmware)
                await rig.pedal.setStateAnswer { _ in nil }; let why = await s.deletePreset(index: s.presetIndex); XCTAssertNil(why, firmware)
                XCTAssertTrue(s.tempoReading, firmware); XCTAssertEqual(s.tempoText, "…", firmware); s.notice = nil; s.nudgeTempo(99); XCTAssertEqual(s.notice, PedalStore.loadingNotice, firmware)
                await rig.pedal.mutate { $0.tempo = 96; $0.liveTempo = 96 }; await rig.pedal.setStateAnswer(nil); try await rig.until("the state: \(firmware)") { !s.loads.loading }
                XCTAssertEqual(s.tempoText, "96", firmware)
                await s.disconnect(); XCTAssertFalse(s.tempoReading, firmware); XCTAssertEqual(s.tempoText, "–", firmware)
            }
        }
    }
}
