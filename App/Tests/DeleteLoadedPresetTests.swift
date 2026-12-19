// Deleting the loaded preset is a load: from the moment it goes out until a state asked for after it has been read, no tempo and no
// edit is written, and nothing of the sound before counts as known (DECISIONS #56).
import XCTest
import NanoCore

@MainActor
final class DeleteLoadedPresetTests: XCTestCase {
    private static let firmwares = ["2.2.1", "2.3.0"]
    /// Every frame that sets or plays a tempo.
    private func tempos(_ rig: StoreRig, since from: Int) async -> Int {
        await rig.pedal.writes.dropFirst(from).filter { Frame.type(of: $0) == 145 && Frame.body(of: $0).map { ProtoFields.parse($0).first(5) != nil } == true }.count
    }
    private func set(_ rig: StoreRig, _ bpm: Double) async -> String? {
        switch await rig.call("set_tempo", ["bpm": .number(bpm)]) { case .success: nil; case .failure(let r): r.message }
    }

    /// The tap runs out between the delete and its confirmation; the lists and the state take their time after it.
    func testNoTempoFromBeforeTheDeleteGoesOutOrCounts() async throws {
        for firmware in Self.firmwares {
            try await StoreRig.with(firmware: firmware) { rig in
                let s = rig.store, own = s.presetTempo!, i = s.presetIndex; XCTAssertNotEqual(own, 153)
                s.nudgeTempo(153, settle: 0.6); try await rig.until("it plays") { await rig.pedal.state.liveTempo == 153 }
                await rig.pedal.holdStates(true); let asked = await rig.sent(); s.requestState(); try await rig.until("a state asked for before it") { await rig.types(since: asked).contains(1) }
                rig.gate.hold(1); await rig.pedal.setReplyDelay(700)
                let begun = await rig.sent(), deleting = Task { await s.deletePreset(index: i) }
                try await rig.until("the delete") { await rig.types(since: begun).contains(50) }; let from = await rig.sent()
                await rig.pedal.mutate { $0.tempo = own; $0.liveTempo = own; $0.amp[.gain] = 33 }
                @MainActor func nothing(_ when: String) async {
                    XCTAssertFalse(s.hasTempo(153), "\(firmware), \(when)"); s.setTempo(99, live: true); s.setTempo(98, live: false); s.nudgeTempo(97, settle: 0.01); s.setAmp(.gain, 12, commit: true)
                    let saved = await s.save(); XCTAssertFalse(saved.ok, "\(firmware), \(when)")
                    let asking = Task { await self.set(rig, 153) }; try? await Task.sleep(for: .milliseconds(120)); asking.cancel()
                    let n = await self.tempos(rig, since: from), sent = await rig.types(since: from)
                    XCTAssertEqual(n, 0, "\(firmware), \(when)"); XCTAssertTrue(Set(sent).isDisjoint(with: [3, 26]), "\(firmware), \(when): \(sent)")
                }
                await nothing("before the confirmation"); try await Task.sleep(for: .milliseconds(700))
                await rig.pedal.setReplyDelay(5); await nothing("while the lists are read")
                await rig.pedal.holdStates(false); await rig.pedal.holdStates(true); try await Task.sleep(for: .milliseconds(60)); await nothing("after the answer from before the delete"); rig.gate.open()
                try await rig.until("the question about the state") { await rig.types(since: from).filter { $0 == 1 }.count >= 2 }; await nothing("before the state")
                await rig.pedal.holdStates(false); let why = await deleting.value; XCTAssertNil(why); try await rig.until("the state") { !s.loads.loading }
                XCTAssertEqual(s.amp[.gain], 33, "\(firmware): not the state from before"); try await rig.settled(); let now = await rig.pedal.state.tempo
                XCTAssertEqual(s.presetTempo, now, firmware)
                let after = await self.set(rig, 144), there = await rig.pedal.state.tempo; XCTAssertNil(after); XCTAssertEqual(there, 144, "\(firmware): and then it is really set")
            }
        }
    }
    /// The state after it is lost: the number on screen is the old preset's, so set_tempo with it must not pass for done.
    func testWithoutAStateSetTempoIsNotTakenForDone() async throws {
        for firmware in Self.firmwares {
            try await StoreRig.with(firmware: firmware) { rig in
                let s = rig.store, own = s.presetTempo!; s.nudgeTempo(153, settle: Tempo23.settleTap); try await rig.until("it plays") { await rig.pedal.state.liveTempo == 153 }
                var h = await rig.pedal.hooks; h.dropStateReads = true; await rig.pedal.setHooks(h)
                let why = await s.deletePreset(index: s.presetIndex); XCTAssertNil(why); await rig.pedal.mutate { $0.tempo = own; $0.liveTempo = own }
                let early = await self.set(rig, 153), there = await rig.pedal.state.tempo; XCTAssertTrue(early != nil || there == 153, "\(firmware): said to be done, the pedal has \(there)")
                h.dropStateReads = false; await rig.pedal.setHooks(h); try await rig.until("a later try", seconds: 12) { !s.loads.loading }; try await rig.settled()
                XCTAssertEqual(s.presetTempo, own, firmware)
                let late = await self.set(rig, 153), now = await rig.pedal.state.tempo; XCTAssertNil(late); XCTAssertEqual(now, 153, firmware)
            }
        }
    }
    /// The tempo that waited goes out before the delete, so a preset that is still there has it: refused, or never answered.
    func testATempoThatWaitedGoesOutBeforeTheDelete() async throws {
        for firmware in Self.firmwares { for how in ["refused", "refused, no state", "not answered"] {
            try await StoreRig.with(firmware: firmware) { rig in
                let s = rig.store, what = "\(firmware), \(how)"
                if how == "not answered" { await rig.pedal.setLostReplies([51]) }; await rig.pedal.refuseDeletes(true)
                if how == "refused, no state" { var h = await rig.pedal.hooks; h.dropStateReads = true; await rig.pedal.setHooks(h) }
                s.nudgeTempo(153, settle: Tempo23.settleTap); let begun = await rig.sent()
                let why = await s.deletePreset(index: s.presetIndex); XCTAssertNotNil(why, what); XCTAssertFalse(why?.contains("not kept") == true, why ?? what)
                let sent = await rig.types(since: begun); XCTAssertFalse(sent.drop { $0 != 50 }.contains(145), "\(what): \(sent)"); let there = await rig.pedal.state; XCTAssertEqual(there.tempo, 153, what); XCTAssertTrue(there.dirty, what)
                guard how == "refused" else { return }
                try await rig.settled(); XCTAssertEqual(s.presetTempo, 153, what); XCTAssertTrue(s.dirtyForPrompt, what)
                let saved = await s.save(); XCTAssertTrue(saved.ok, saved.text); let stored = await rig.pedal.saved.tempo; XCTAssertEqual(stored, 153, what)
            }
        } }
    }
    /// It did not reach the pedal, and the delete is refused: the user is told.
    func testARefusedDeleteSaysWhenTheTempoIsGone() async throws {
        for firmware in Self.firmwares {
            try await StoreRig.with(firmware: firmware) { rig in
                let s = rig.store, own = s.presetTempo!; await rig.pedal.refuseDeletes(true); rig.gate.fail(145, 9); s.nudgeTempo(153, settle: Tempo23.settleTap)
                let why = await s.deletePreset(index: s.presetIndex); XCTAssertTrue(why?.contains("not kept") == true, "\(firmware): \(why ?? "deleted")"); rig.gate.open()
                try await rig.until("the state") { !s.loads.loading }; try await rig.settled(); XCTAssertEqual(s.presetTempo, own, firmware)
            }
        }
    }
    /// What an assistant's limits compare with: the values of an effect that is on are read again, and the old ones are gone until then.
    func testNoEffectValueFromBeforeCounts() async throws {
        for lost in [false, true] {
            try await StoreRig.with(firmware: "2.3.0") { rig in
                let s = rig.store, i = s.presetIndex; let slot = try XCTUnwrap(Slot.allCases.first { s.blocks[$0]?.on == true && s.blocks[$0]?.valuesKnown(preset: i) == true && s.blocks[$0]?.model?.params.isEmpty == false })
                XCTAssertTrue(s.cab.on); XCTAssertFalse(s.cab.known.isEmpty)
                var h = await rig.pedal.hooks; h.dropFXReads = true; h.dropStateReads = lost; await rig.pedal.setHooks(h); rig.gate.hold(95)
                let why = await s.deletePreset(index: i); XCTAssertNil(why); XCTAssertFalse(s.blocks[slot]!.valuesKnown(preset: i), "lost \(lost)")
                if lost { h.dropStateReads = false; await rig.pedal.setHooks(h); try await rig.until("the state", seconds: 12) { !s.loads.loading } }
                XCTAssertFalse(s.blocks[slot]!.valuesKnown(preset: i), "lost \(lost)"); XCTAssertEqual(s.blocks[slot]!.values, s.blocks[slot]!.model!.params.map(\.defaultValue), "lost \(lost)"); XCTAssertTrue(s.cab.known.isEmpty, "lost \(lost)")
                rig.gate.open()
            }
        }
    }
}
