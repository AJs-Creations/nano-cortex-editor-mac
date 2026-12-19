// A tempo edit belongs to the preset it was made for, and what the pedal only plays is not the preset's tempo (DECISIONS #56).
import XCTest
import NanoCore

@MainActor
final class TempoEditTests: XCTestCase {
    private static let begin: [(String, (PedalStore) -> Void)] = [
        ("a step", { $0.nudgeTempo(133) }), ("a tap", { $0.nudgeTempo(133, settle: Tempo23.settleTap) }), ("a drag", { $0.dragTempo(133) }), ("a typed tempo", { $0.setTempo(133, live: false) }),
    ]
    private func refusal(_ o: AgentBridge.Outcome) -> String { if case .failure(let r) = o { return r.message }; return "" }
    private func typed(_ text: String, _ store: PedalStore) -> KnobEntry { var e = KnobEntry(text: "", scope: store.loads.scope); e.type(text); return e }
    /// Frames that put a tempo into the preset.
    private func stored(_ rig: StoreRig, since from: Int) async -> Int {
        await rig.pedal.writes.dropFirst(from).filter { Frame.type(of: $0) == 145 && Frame.body(of: $0).map { b in let f = ProtoFields.parse(b); return f.int(3) == 0 && f.first(5) != nil } == true }.count
    }

    func testATempoEditEndsWithItsPreset() async throws {
        for firmware in ["2.2.1", "2.3.0"] { for (how, edit) in Self.begin { for by in ["a footswitch", "the editor"] {
            try await StoreRig.with(firmware: firmware) { rig in
                let store = rig.store, what = "\(firmware), \(how), \(by)", next = 9
                let theirs = try await XCTUnwrapAsync(await rig.pedal.state.presetTempos[next])
                rig.gate.hold(145); edit(store)
                if by == "the editor" { _ = store.switchPreset(next) } else { await rig.footswitch(next); await rig.pedal.mutate { $0.tempo = theirs; $0.liveTempo = theirs } }
                try await Task.sleep(for: .milliseconds(30)); rig.gate.open()
                try await rig.until("preset 10: \(what)") { store.presetIndex == next && !store.loads.loading }
                store.endTempoDrag()
                try await Task.sleep(for: .milliseconds(1000)); try await rig.settled()
                let now = await rig.pedal.state
                XCTAssertEqual(now.tempo, theirs, what); XCTAssertEqual(store.presetTempo, theirs, what); XCTAssertEqual(store.shownTempo, theirs, what); XCTAssertFalse(store.dirtyForPrompt, what)
            }
        } } }
    }
    /// A step or a tap still waiting when the sound is loaded again: a move with "Don't save", or the current preset emptied.
    func testALoadOfTheSamePresetEndsAWaitingStep() async throws {
        for firmware in ["2.2.1", "2.3.0"] { for how in ["a move", "a delete"] {
            try await StoreRig.with(firmware: firmware) { rig in
                let store = rig.store, own = store.presetTempo!, what = "\(firmware), \(how)", settle = 1.0
                store.nudgeTempo(153, settle: settle); let begun = Date(); try await rig.until("it plays: \(what)") { await rig.pedal.state.liveTempo == 153 }
                if how == "a move" {
                    let moving = try await rig.moveUntilAsked(from: 20, to: 22, what); store.reorder.resolve("discard")
                    let moved = await moving.value; XCTAssertTrue(moved, what)
                } else {
                    await rig.pedal.setReplyDelay(60); let sent = await rig.sent(), deleting = Task { await store.deletePreset(index: store.presetIndex) }
                    try await rig.until("the delete") { await rig.types(since: sent).contains(50) }; await rig.pedal.mutate { $0.tempo = own; $0.liveTempo = own }   // the emptied preset's
                    let why = await deleting.value; XCTAssertNil(why, what); await rig.pedal.setReplyDelay(5)
                }
                XCTAssertLessThan(Date().timeIntervalSince(begun), settle, "\(what): before the step's time is up"); let from = await rig.sent()
                try await Task.sleep(for: .seconds(max(0, settle + 0.3 - Date().timeIntervalSince(begun)))); try await rig.settled()
                let n = await stored(rig, since: from), now = await rig.pedal.state
                XCTAssertEqual(n, 0, what); XCTAssertEqual(now.tempo, own, what); XCTAssertEqual(store.presetTempo, own, what)
                store.setAmp(.gain, 77, commit: true); let r = await store.save(); XCTAssertTrue(r.ok, r.text); let saved = await rig.pedal.saved.tempo; XCTAssertEqual(saved, own, what)
            }
        } }
    }
    /// The screen is open and the first change of the drag has landed when another preset is loaded.
    func testALoadEndsADragThatIsUnderWay() async throws {
        for firmware in ["2.2.1", "2.3.0"] { for by in ["a footswitch", "the editor"] {
            try await StoreRig.with(firmware: firmware) { rig in
                let store = rig.store, next = 9, what = "\(firmware), \(by)", theirs = try await XCTUnwrapAsync(await rig.pedal.state.presetTempos[next]); XCTAssertNotEqual(theirs, 133)
                store.dragTempo(133); try await rig.until("it has landed: \(what)") { await rig.pedal.state.liveTempo == 133 && (!store.tempo23 || store.tempoScreen.phase == .open && !store.tempoScreen.pending) }
                if by == "the editor" { _ = store.switchPreset(next) } else { await rig.pedal.mutate { $0.tempo = theirs; $0.liveTempo = theirs }; await rig.footswitch(next) }
                try await rig.until("preset 10: \(what)") { store.presetIndex == next && !store.loads.loading }; try await rig.settled()
                XCTAssertEqual(store.presetTempo, theirs, "\(what), still held"); store.endTempoDrag(); try await rig.settled()
                var now = await rig.pedal.state; XCTAssertEqual(store.presetTempo, theirs, what); XCTAssertEqual(now.tempo, theirs, what)
                let why = refusal(await rig.call("set_tempo", ["bpm": 133])); now = await rig.pedal.state; XCTAssertEqual(why, "", what); XCTAssertEqual(now.tempo, 133, "\(what): what the assistant was told")
            }
        } }
    }
    /// The pedal still names the stored tempo in a read of the same preset: that doesn't end a step.
    func testAReadOfTheSamePresetKeepsAStep() async throws {
        for firmware in ["2.2.1", "2.3.0"] { for (how, edit) in Self.begin.prefix(3) { for refresh in [false, true] {
            try await StoreRig.with(firmware: firmware) { rig in
                let store = rig.store, what = "\(firmware), \(how), refresh \(refresh)"
                edit(store); if refresh { store.refresh() } else { _ = await store.refreshState() }
                XCTAssertEqual(store.presetTempo, 133, what)
                store.endTempoDrag()
                try await rig.until("the preset's tempo: \(what)") { await rig.pedal.state.tempo == 133 }; try await rig.settled()
                XCTAssertEqual(store.presetTempo, 133, what); XCTAssertTrue(store.dirtyForPrompt, what)
            }
        } } }
    }

    // MARK: what only plays (before 2.3)

    func testATrainerStepOnlyPlays() async throws {
        try await StoreRig.with(firmware: "2.2.1") { rig in
            let store = rig.store, own = store.presetTempo!, from = await rig.sent()
            var told: [Int] = []; store.onPresetTempo = { told.append($0) }
            store.setTempo(own + 10, live: true); try await rig.settled(); _ = await store.refreshState()
            XCTAssertEqual(store.presetTempo, own); XCTAssertEqual(store.shownTempo, own + 10, "a read of the preset says nothing about what plays"); XCTAssertEqual(told.last, Int(own + 10))
            XCTAssertFalse(store.dirtyForPrompt); store.settleTempo(); store.typedTempo(nil); store.typedTempo(KnobEntry(text: "\(Int(own + 10))", scope: store.loads.scope))
            try await rig.settled(); var n = await stored(rig, since: from); XCTAssertEqual(n, 0, "Return in a field nobody typed into")
            // The preset's own tempo is played again, and the trainer's goes into the preset when it is asked for.
            store.typedTempo(typed("\(Int(own))", store)); try await rig.until("the own tempo") { await rig.pedal.state.liveTempo == own }; try await rig.settled()
            XCTAssertEqual(store.shownTempo, own); XCTAssertFalse(store.dirty)
            store.setTempo(own + 10, live: true); try await rig.settled()
            store.typedTempo(typed("\(Int(own + 10))", store)); try await rig.until("in the preset") { await rig.pedal.state.tempo == own + 10 }
            n = await stored(rig, since: from); XCTAssertEqual(n, 2); XCTAssertEqual(store.presetTempo, own + 10)
        }
    }
    func testATapOnThePedalOnlyPlays() async throws {
        try await StoreRig.with(firmware: "2.2.1") { rig in
            let store = rig.store, own = store.presetTempo!
            await rig.pedal.tapTempoOnPedal(bpm: 88); try await rig.until("the tap") { store.shownTempo == 88 }
            XCTAssertEqual(store.presetTempo, own); XCTAssertFalse(store.dirtyForPrompt)
            store.setAmp(.gain, 77, commit: true); let r = await store.save(); XCTAssertTrue(r.ok, r.text)
            let saved = await rig.pedal.saved.tempo; XCTAssertEqual(saved, own); XCTAssertEqual(store.shownTempo, 88)
            await rig.footswitch(9); try await rig.until("preset 10") { store.presetIndex == 9 && !store.loads.loading }
            XCTAssertNil(store.playingTempo, "a preset starts with its own")
        }
    }
    /// The trainer goes on while a step of the user's settles: the step goes into the preset, what plays isn't interrupted.
    func testAStepSettlesUnderTheTrainer() async throws {
        for save in [false, true] {
            try await StoreRig.with(firmware: "2.2.1") { rig in
                let store = rig.store
                store.nudgeTempo(133); store.setTempo(150, live: true)
                if save { let r = await store.save(); XCTAssertTrue(r.ok, r.text) } else { try await rig.until("the step") { await rig.pedal.state.tempo != 120 && !store.live.edits.waiting } }
                try await rig.settled(); let now = await rig.pedal.state
                XCTAssertEqual(now.tempo, 133); XCTAssertEqual(now.liveTempo, 150); XCTAssertEqual(store.presetTempo, 133); XCTAssertEqual(store.shownTempo, 150)
            }
        }
    }
    func testOnlyWhatWasTypedForThisPresetIsSent() async throws {
        for firmware in ["2.2.1", "2.3.0"] {
            try await StoreRig.with(firmware: firmware) { rig in
                let store = rig.store, entry = typed("133", store)
                await rig.footswitch(9); try await rig.until("preset 10") { store.presetIndex == 9 && !store.loads.loading }; try await rig.settled()
                let from = await rig.sent(); store.typedTempo(entry); store.typedTempo(typed("quick", store)); store.typedTempo(typed("\(Int(store.presetTempo!))", store)); try await rig.settled()
                let sent = await rig.types(since: from); XCTAssertFalse(sent.contains(145), firmware)
            }
        }
    }

    // MARK: assistants

    func testAnAssistantsTempoIsThePresets() async throws {
        try await StoreRig.with(firmware: "2.2.1") { rig in
            let store = rig.store, own = store.presetTempo!
            store.setTempo(own + 10, live: true); try await rig.settled()
            for bpm in [own + 10, own] {   // what the trainer plays now, then what the preset has had again and again
                guard case .success = await rig.call("set_tempo", ["bpm": .number(bpm)]) else { return XCTFail("refused") }
                let now = await rig.pedal.state; XCTAssertEqual(now.tempo, bpm); XCTAssertEqual(now.liveTempo, bpm)
                store.setTempo(own + 20, live: true); try await rig.settled()
            }
            let from = await rig.sent(); store.setTempo(own, live: true); try await rig.settled()
            _ = await rig.call("set_tempo", ["bpm": .number(own)]); let n = await stored(rig, since: from); XCTAssertEqual(n, 0, "it has it, and the pedal plays it")
        }
    }
    func testATempoThePedalDidNotTakeIsSentAgain() async throws {
        for (firmware, fails) in [("2.2.1", 1), ("2.2.1", 2), ("2.3.0", 1), ("2.3.0", 2)] {
            try await StoreRig.with(firmware: firmware) { rig in
                let store = rig.store, own = store.presetTempo!, what = "\(firmware), \(fails)"
                rig.gate.fail(145, fails)
                for _ in 1...(firmware == "2.2.1" ? 1 : fails) {   // (before 2.3 one request is two frames, from 2.3 on the first that fails ends it)
                    let why = refusal(await rig.call("set_tempo", ["bpm": 133])); XCTAssertTrue(why.contains("did not take the tempo"), "\(what): \(why)")
                }
                let again = refusal(await rig.call("set_tempo", ["bpm": 133])), now = await rig.pedal.state
                XCTAssertEqual(again, "", what); XCTAssertEqual(now.tempo, 133, what); XCTAssertEqual(now.liveTempo, 133, what); XCTAssertNotEqual(own, 133)
            }
        }
    }
    /// After a failed write the editor asks the pedal what it plays.
    func testWhatPlaysAfterAFailedWriteIsReadBack() async throws {
        try await StoreRig.with(firmware: "2.2.1") { rig in
            let store = rig.store, own = store.presetTempo!
            store.nudgeTempo(133); try await rig.until("it plays") { await rig.pedal.state.liveTempo == 133 }
            rig.gate.hold(1); rig.gate.fail(145, 2); store.settleTempo(); try await rig.until("the failure") { !store.live.edits.failed.isEmpty }
            rig.gate.open(); store.recoverEdits(); try await rig.until("the read") { store.presetTempo == own && store.shownTempo == 133 }
            XCTAssertTrue(store.live.edits.failed.isEmpty)
        }
    }
    private func XCTUnwrapAsync<T>(_ v: T?) async throws -> T { try XCTUnwrap(v) }
    /// The opening is never answered: the answer is lost, or the screen was open already. A tap on the pedal back to the old tempo is news all the
    /// same (an equal number doesn't say who sent it): the editor shows it, and an assistant's set_tempo sends.
    func testATapToTheOldTempoCountsAfterAnUnansweredOpening() async throws {
        for lost in [true, false] {
            try await StoreRig.with { rig in
                let s = rig.store, own = try XCTUnwrap(s.presetTempo), what = lost ? "the answer is lost" : "open already"
                if lost { await rig.pedal.setLostReplies([145]) } else { await rig.pedal.setTempoHooks(screenOpen: true) }
                let begun = await rig.sent(); s.setTempo(153, live: false)
                try await rig.until("set and closed: \(what)") { let p = await rig.pedal.state; return p.tempo == 153 && !p.tempoScreenOpen && s.tempoScreen.phase == .closed && s.tempoScreen.timers.isEmpty }
                // The read after the close, and any other, is over: one that comes after the tap would put the preset's tempo back.
                try await rig.until("the read after the close: \(what)") { await rig.types(since: begun).last == 1 && !s.live.refreshPending }
                try await rig.settled(); await rig.pedal.setLostReplies([]); let read = await s.refreshState(); XCTAssertTrue(read); XCTAssertEqual(s.presetTempo, 153, what)
                await rig.pedal.tapTempoOnPedal(bpm: own); try await rig.until("the tap on screen: \(what)") { s.presetTempo == own }
                let from = await rig.sent(); guard case .success = await rig.call("set_tempo", ["bpm": 153]) else { XCTFail(what); return }
                let sent = await rig.types(since: from), plays = await rig.pedal.state.liveTempo; XCTAssertTrue(sent.contains(145), "\(what): \(sent)"); XCTAssertEqual(plays, 153, what)
            }
        }
    }
    /// The link refuses the close again and again: the editor tries three times and leaves it until the next state.
    func testARefusedCloseIsTriedThreeTimes() async throws {
        try await StoreRig.with { rig in
            let s = rig.store, wanted = s.presetTempo! + 1; s.nudgeTempo(wanted); try await rig.until("the tempo") { await rig.pedal.state.tempo == wanted }
            let before = rig.gate.arrived(145), from = await rig.sent(); rig.gate.fail(145, 99)
            try await rig.until("three tries") { rig.gate.arrived(145) == before + 3 }; try await Task.sleep(for: .seconds(1)); try await rig.settled()
            let asked = await rig.types(since: from).filter { $0 == 1 }.count; XCTAssertEqual(rig.gate.arrived(145), before + 3); XCTAssertLessThanOrEqual(asked, 3)
            rig.gate.open(); let read = await s.refreshState(); XCTAssertTrue(read); try await rig.until("closed with the next state") { await !rig.pedal.state.tempoScreenOpen }; XCTAssertEqual(s.presetTempo, wanted)
        }
    }
}
