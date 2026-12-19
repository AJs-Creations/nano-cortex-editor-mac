// The metronome's slider and its tempo field, while it follows the preset, change only the preset they were begun on (DECISIONS #56).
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
                let sent = await rig.pedal.writes.dropFirst(from).filter { Frame.type(of: $0) == 145 && $0 != Writes.tempoScreenClose }, now = await rig.pedal.state
                XCTAssertEqual(sent, [], firmware); XCTAssertEqual(now.tempo, theirs, firmware); XCTAssertEqual(s.presetTempo, theirs, firmware); XCTAssertFalse(s.dirtyForPrompt, firmware)
                metro.holdSlider(true); metro.slide(to: 120); metro.holdSlider(false); try await rig.until("taken again, it sets this one: \(firmware)") { await rig.pedal.state.tempo == 120 }
            }
        } }
    }
    /// The same for a number typed into its field, also when the next preset has the same tempo, so that nothing else changes there.
    func testATypedTempoStopsAtTheNextPreset() async throws {
        try await following(true) { for firmware in ["2.2.1", "2.3.0"] { for same in [true, false] {
            try await StoreRig.with(firmware: firmware) { rig in
                let s = rig.store, metro = Metronome(), next = 9, own = try XCTUnwrap(s.presetTempo), theirs = same ? own : own + 7, what = "\(firmware), the same tempo: \(same)"
                s.attach(metro); metro.adopt(presetTempo: Int(own)); let before = await rig.sent(); metro.typed(nil)
                var entry = metro.typing("13", in: nil); entry = metro.typing("131", in: entry); XCTAssertEqual(metro.fieldText(entry), "131", what)
                await rig.footswitch(next); await rig.pedal.mutate { $0.tempo = theirs; $0.liveTempo = theirs }
                try await rig.until("preset 10") { s.presetIndex == next && !s.loads.loading }; try await rig.settled(); XCTAssertEqual(metro.fieldText(entry), "\(Int(theirs))", what)
                metro.typed(entry); try await Task.sleep(for: .seconds(Tempo23.settleMetronome + 0.4)); try await rig.settled()
                let sent = await rig.types(since: before), now = await rig.pedal.state
                XCTAssertFalse(sent.contains(145), "\(what): \(sent)"); XCTAssertEqual(now.tempo, theirs, what); XCTAssertEqual(s.presetTempo, theirs, what); XCTAssertFalse(s.dirtyForPrompt, what)
                metro.typed(metro.typing("120", in: entry)); try await rig.until("typed again, it sets this one: \(what)") { await rig.pedal.state.tempo == 120 }
            }
        } } }
    }
    /// The screen really is open after a load (opened on the pedal). The editor knows it from a state it asks for then, so the tempo goes
    /// out at once and not 300 ms later, when a footswitch may have loaded the next preset.
    func testATempoDoesNotWaitForAScreenThatIsOpen() async throws {
        try await following(true) { for how in ["the slider", "a typed tempo"] {
            try await StoreRig.with { rig in
                let s = rig.store, metro = Metronome(); s.attach(metro); metro.adopt(presetTempo: Int(s.presetTempo!))
                @MainActor func load(_ i: Int, _ bpm: Double) async throws {
                    await rig.pedal.mutate { $0.presetIndex = i; $0.tempo = bpm; $0.liveTempo = bpm }; await rig.footswitch(i)
                    try await rig.until("preset \(i + 1)") { s.presetIndex == i && !s.loads.loading }; try await rig.settled()
                }
                metro.holdSlider(true); metro.slide(to: 131); try await rig.until("it plays") { await rig.pedal.state.liveTempo == 131 }
                try await load(6, 100); metro.holdSlider(false); try await rig.until("closed after the load") { await !rig.pedal.state.tempoScreenOpen }
                try await Task.sleep(for: .milliseconds(650)); try await rig.settled(); await rig.pedal.setTempoHooks(screenOpen: true); let read = await s.refreshState(); XCTAssertTrue(read)
                await rig.pedal.setReplyDelay(80); let from = await rig.sent()
                if how == "the slider" { metro.holdSlider(true); metro.slide(to: 150) } else { metro.typed(metro.typing("151", in: nil)) }
                try await rig.until("the first frame") { await rig.types(since: from).contains(145) }; try await Task.sleep(for: .milliseconds(260))
                try await load(9, 90); try await Task.sleep(for: .milliseconds(600)); try await rig.settled()
                let now = await rig.pedal.state, sent = await rig.types(since: from); XCTAssertEqual(now.tempo, 90, "\(how): \(sent)"); XCTAssertFalse(now.dirty, how); XCTAssertEqual(s.presetTempo, 90, how); XCTAssertFalse(s.dirtyForPrompt, how)
                XCTAssertEqual(sent.prefix { $0 != 30 }.filter { $0 == 145 }.count, 1, "\(how): the tempo itself, without opening the screen first: \(sent)")
            }
        } }
    }
    /// On its own the metronome has no preset: a load doesn't take the slider out of the hand.
    func testWithoutFollowingItGoesOn() async throws {
        try await following(false) { try await StoreRig.with { rig in
            let metro = Metronome(); rig.store.attach(metro); metro.holdSlider(true); metro.slide(to: 130); await rig.footswitch(9)
            try await rig.until("preset 10") { rig.store.presetIndex == 9 && !rig.store.loads.loading }; metro.slide(to: 131); XCTAssertEqual(metro.bpm, 131)
            let entry = metro.typing("99", in: nil); await rig.footswitch(4); try await rig.until("preset 5") { rig.store.presetIndex == 4 && !rig.store.loads.loading }; metro.typed(entry); XCTAssertEqual(metro.bpm, 99)
        } }
    }
}
