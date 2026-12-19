// The metronome's slider, while it follows the preset, changes only the preset it was taken for (DECISIONS #56).
import XCTest
import NanoCore

@MainActor
final class MetronomeSliderTests: XCTestCase {
    private func following(_ on: Bool, _ body: () async throws -> Void) async throws {
        let was = AppSettings.shared.metroFollowsPreset; defer { AppSettings.shared.metroFollowsPreset = was }
        AppSettings.shared.metroFollowsPreset = on; try await body()
    }
    func testAHeldSliderStopsAtTheNextPreset() async throws {
        try await following(true) { for firmware in ["2.2.1", "2.3.0"] {
            try await StoreRig.with(firmware: firmware) { rig in
                let s = rig.store, metro = Metronome(), next = 9, theirs = await rig.pedal.state.presetTempos[next] ?? 0; s.attach(metro); metro.adopt(presetTempo: Int(s.presetTempo!))
                metro.holdSlider(true); metro.slide(to: 130); try await rig.until("it plays: \(firmware)") { await rig.pedal.state.liveTempo == 130 }
                await rig.footswitch(next); await rig.pedal.mutate { $0.tempo = theirs; $0.liveTempo = theirs }
                try await rig.until("preset 10") { s.presetIndex == next && !s.loads.loading }; try await rig.settled(); let from = await rig.sent()
                metro.slide(to: 131); metro.slide(to: 140); XCTAssertEqual(metro.bpm, Int(theirs), firmware); metro.holdSlider(false)
                try await Task.sleep(for: .seconds(Tempo23.settleMetronome + 0.4)); try await rig.settled()
                let sent = await rig.types(since: from), now = await rig.pedal.state
                XCTAssertFalse(sent.contains(145), "\(firmware): \(sent)"); XCTAssertEqual(now.tempo, theirs, firmware); XCTAssertEqual(s.presetTempo, theirs, firmware); XCTAssertFalse(s.dirtyForPrompt, firmware)
                metro.holdSlider(true); metro.slide(to: 120); metro.holdSlider(false); try await rig.until("taken again, it sets this one: \(firmware)") { await rig.pedal.state.tempo == 120 }
            }
        } }
    }
    /// On its own the metronome has no preset: a load doesn't take the slider out of the hand.
    func testWithoutFollowingItGoesOn() async throws {
        try await following(false) { try await StoreRig.with { rig in
            let metro = Metronome(); rig.store.attach(metro); metro.holdSlider(true); metro.slide(to: 130); await rig.footswitch(9)
            try await rig.until("preset 10") { rig.store.presetIndex == 9 && !rig.store.loads.loading }; metro.slide(to: 131); XCTAssertEqual(metro.bpm, 131)
        } }
    }
}
