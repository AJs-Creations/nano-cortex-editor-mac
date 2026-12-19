// What asks to save first, and what becomes of it when the pedal moves on meanwhile (DECISIONS #54).
import XCTest
import NanoCore

@MainActor
final class SaveQuestionTests: XCTestCase {
    private func edited(_ rig: StoreRig) async throws { rig.store.setAmp(.gain, 77, commit: true); try await rig.settled() }

    /// The pedal goes to another preset, or away and back, at each point of a Save: nothing is saved over either.
    func testASaveIsOnlyForThePresetItWasAskedFor() async throws {
        for back in [false, true] { for when in ["while the question is open", "while a preview stops", "while an edit waits", "while the save waits"] {
            try await StoreRig.with { rig in
                let store = rig.store, was = store.presetIndex, what = "\(when), back \(back)"
                @MainActor func press(held: Bool = false) async throws {   // while a write is held back nothing is read
                    await rig.footswitch(9); if back, held { await rig.footswitch(was) } else if back { try await rig.until("preset 10") { await MainActor.run { store.presetIndex == 9 && !store.loads.loading } }; await rig.footswitch(was) }
                }
                try await edited(rig)
                let saved: PedalStore.SaveResult
                switch when {
                case "while the question is open":
                    let sound = store.currentSound; try await press(); try await rig.until("the footswitch") { store.presetIndex == (back ? was : 9) && !store.loads.loading && store.loads.load != sound.load }; saved = await store.save(sound)
                case "while a preview stops":
                    let ir = await store.ensureLibrary()!.factoryIRs[0]; _ = await store.startIRPreview(IRRef(factory: true, index: ir.index, name: ir.name))
                    rig.gate.hold(148); async let s = store.save(); try await rig.until("the stop") { rig.gate.arrived(148) == 1 }
                    try await press(held: true); try await Task.sleep(for: .milliseconds(30)); rig.gate.open(); saved = await s
                case "while an edit waits":
                    rig.gate.hold(26); store.setAmp(.mid, 3, commit: true); async let s = store.save(); try await rig.until("the knob") { rig.gate.arrived(26) >= 2 }
                    try await press(held: true)
                    try await Task.sleep(for: .milliseconds(30)); rig.gate.open(); saved = await s
                default:   // queued behind a write that doesn't come back
                    rig.gate.hold(95); store.refreshCab(); try await rig.until("the cab question") { rig.gate.arrived(95) == 1 }
                    async let s = store.save(); try await Task.sleep(for: .milliseconds(40))
                    try await press(held: true)
                    try await Task.sleep(for: .milliseconds(30)); rig.gate.open(); saved = await s
                }
                let n = await rig.saves(); XCTAssertFalse(saved.ok, what); XCTAssertEqual(n, 0, what)
                XCTAssertEqual(saved.text, "The pedal went to another preset, so preset \(was + 1) was not saved.", what)
            }
        } }
    }
    func testARefreshIsNoPresetChange() async throws {
        try await StoreRig.with { rig in
            try await edited(rig)
            let sound = rig.store.currentSound, from = await rig.sent(); rig.store.refresh()
            try await rig.until("the refresh") { await rig.types(since: from).contains(1) }; try await rig.settled()
            let r = await rig.store.save(sound); XCTAssertTrue(r.ok, r.text)
        }
    }
    func testSaveAndSaveAsExcludeEachOther() async throws {
        for first in ["save", "save as"] {
            try await StoreRig.with { rig in
                let store = rig.store; try await edited(rig); rig.gate.hold(3)
                let running = Task { if first == "save" { return await store.save().ok } else { return await store.saveAs(index: 30, name: "First one") == nil } }
                try await rig.until("the first") { rig.gate.arrived(3) == 1 }
                let r = await store.save(); XCTAssertFalse(r.ok); XCTAssertEqual(r.text, PedalStore.saveRunning)
                let why = await store.saveAs(index: 31, name: "Second one"); XCTAssertEqual(why, PedalStore.saveRunning)
                rig.gate.open(); let ok = await running.value; XCTAssertTrue(ok)
                let n = await rig.saves(); XCTAssertEqual(n, 1); try await rig.settled()
            }
        }
    }
    /// "Not saved" only when that is certain.
    func testALostAnswerIsNotCalledUnsaved() async throws {
        try await StoreRig.with { rig in
            try await edited(rig); await rig.pedal.setLostReplies([4])
            let r = await rig.store.save(); XCTAssertFalse(r.ok); XCTAssertTrue(r.text.contains("could not confirm the save of preset 2"), r.text)
            await rig.pedal.setLostReplies([]); rig.store.dirty = true
            let again = await rig.store.save(); XCTAssertTrue(again.ok, again.text)
        }
        try await StoreRig.with { rig in   // never sent: certain
            try await edited(rig); rig.gate.hold(95); rig.store.refreshCab(); try await rig.until("the cab question") { rig.gate.arrived(95) == 1 }
            let r = await rig.store.save(); XCTAssertFalse(r.ok); XCTAssertEqual(r.text, "The save did not go out, so nothing was saved.")
            rig.gate.open(); try await rig.settled(); let n = await rig.saves(); XCTAssertEqual(n, 0)
        }
    }

    // MARK: Save as

    func testSaveAsIsForTheSoundItsSheetWasOpenedFor() async throws {
        for back in [false, true] {
            try await StoreRig.with { rig in
                let store = rig.store, was = store.presetIndex; try await edited(rig)
                store.saveAsOpen = true
                await rig.footswitch(9); try await rig.until("preset 10") { store.presetIndex == 9 && !store.loads.loading }
                if back { await rig.footswitch(was); try await rig.until("back") { store.presetIndex == was && !store.loads.loading } }
                let why = await store.saveAs(index: 30, name: "Other sound"), n = await rig.saves()
                XCTAssertEqual(why, "The pedal went to another preset, so preset \(was + 1) was not saved."); XCTAssertEqual(n, 0)
            }
        }
    }
    func testSaveAsStaysWhenSomethingChangedMeanwhile() async throws {
        for change in ["nothing", "an edit", "a knob on the pedal", "a footswitch"] {
            try await StoreRig.with { rig in
                let store = rig.store, was = store.presetIndex; try await edited(rig); rig.gate.hold(3)
                async let saving = store.saveAs(index: 30, name: "New sound"); try await rig.until("the save") { rig.gate.arrived(3) == 1 }
                switch change {
                case "an edit": store.setAmp(.bass, 12, commit: true)
                case "a knob on the pedal": await rig.pedal.turnOnPedal(.amp(.bass), raw: 12); try await rig.until("the knob") { store.amp[.bass] == 12 }
                case "a footswitch": await rig.footswitch(9); try await rig.until("seen") { store.loads.loading }
                default: break
                }
                rig.gate.open(); let why = await saving; XCTAssertNil(why, change)
                try await Task.sleep(for: .milliseconds(50)); try await rig.settled()
                XCTAssertEqual(store.presetIndex, change == "nothing" ? 30 : change == "a footswitch" ? 9 : was, change)
                if change.contains("edit") || change.contains("knob") { let s = await rig.pedal.state; XCTAssertEqual(s.amp[.bass], 12, change); if change == "an edit" { XCTAssertTrue(store.dirtyForPrompt, change) } }
                XCTAssertEqual(store.presetName(30), "New sound", change)
            }
        }
    }

    // MARK: save, then …

    /// Turned on the pedal after the save went out: the same as an edit here.
    func testAChangeOnThePedalAfterTheSaveStopsWhatFollows() async throws {
        let changes: [(String, @Sendable (FakePedal) async -> Void, (PedalStore) -> Bool)] = [
            ("an amp knob", { await $0.turnOnPedal(.amp(.bass), raw: 12) }, { $0.amp[.bass] == 12 }),
            ("the capture volume", { await $0.turnOnPedal(.captureVolume, raw: 12) }, { $0.captureVolumeDb < -20 }),
            ("the gate amount", { await $0.turnOnPedal(.gateReduction, raw: 120) }, { $0.gateReduction == 12 }),
            ("an effect's value", { await $0.turnFXOnPedal(.pre1, index: 0, raw: 12) }, { ($0.blocks[.pre1]?.values[0] ?? 9) < 1 }),
            ("an effect's switch", { await $0.bypassOnPedal(.pre2, on: true) }, { $0.blocks[.pre2]?.on == true }),
            ("the gate's switch", { p in await p.mutate { $0.gateOn.toggle() }; let on = await p.state.gateOn; await p.notifyAsPedal(type: 31, body: ProtoWriter().int(1, 1).int(3, 9).int(4, on ? 0 : 1).build()) }, { $0.live.refreshPending }),
            ("the tempo", { await $0.tapTempoOnPedal(bpm: 77) }, { $0.presetTempo == 77 }),
        ]
        for (what, change, seen) in changes {
            try await StoreRig.with { rig in
                let store = rig.store, was = store.presetIndex; try await edited(rig); store.selectPreset(4); rig.gate.hold(3)
                store.saveAndSwitch(4); try await rig.until("the save") { rig.gate.arrived(3) == 1 }
                await change(rig.pedal); try await rig.until(what) { seen(store) }
                rig.gate.open(); try await rig.until("the result") { !store.saving && store.pendingPreset == nil }
                try await Task.sleep(for: .milliseconds(50)); XCTAssertEqual(store.presetIndex, was, what); XCTAssertTrue(store.notice?.contains("without what you changed after that") == true, "\(what): \(store.notice ?? "")")
            }
        }
    }
    /// The pedal says back what the editor wrote: no change, so the switch goes on.
    func testAnEchoOfOurOwnWriteIsNoChange() async throws {
        try await StoreRig.with { rig in
            let store = rig.store; try await edited(rig); store.selectPreset(4); rig.gate.hold(3)
            store.saveAndSwitch(4); try await rig.until("the save") { rig.gate.arrived(3) == 1 }
            await rig.pedal.turnOnPedal(.amp(.gain), raw: 77); try await Task.sleep(for: .milliseconds(40)); rig.gate.open()
            try await rig.until("preset 5") { store.presetIndex == 4 && !store.loads.loading }
        }
    }
    /// The very control that was just edited, turned on the pedal while the editor still holds reports for it back: another value
    /// is a change that came after the save, the same one is not. The screen then shows what the pedal has.
    func testTheSameControlTurnedRightAfterTheSave() async throws {
        struct Case { let name: String; let edit: (PedalStore) -> Void; let turn: @Sendable (FakePedal, Bool) async -> Void; let shows: (PedalStore) -> Bool }
        let cases = [
            Case(name: "an amp knob", edit: { $0.setAmp(.gain, 77, commit: true) }, turn: { await $0.turnOnPedal(.amp(.gain), raw: $1 ? 12 : 77) }, shows: { $0.amp[.gain] == 12 }),
            Case(name: "the capture volume", edit: { $0.setCaptureVolume(Capture.rawToDb(77), commit: true) }, turn: { await $0.turnOnPedal(.captureVolume, raw: $1 ? 12 : 77) }, shows: { Capture.dbToRaw($0.captureVolumeDb) == 12 }),
            Case(name: "the gate amount", edit: { $0.setGateReduction(60, commit: true) }, turn: { await $0.turnOnPedal(.gateReduction, raw: $1 ? 120 : 168) }, shows: { $0.gateReduction == 12 }),
            Case(name: "an effect's value", edit: { $0.setFXParam(.pre1, index: 0, value: 5, commit: true) }, turn: { await $0.turnFXOnPedal(.pre1, index: 0, raw: $1 ? 12 : 127.5) }, shows: { ($0.blocks[.pre1]?.values[0] ?? 9) < 1 }),
            Case(name: "an effect's switch", edit: { $0.setFX(.pre2, on: true) }, turn: { await $0.bypassOnPedal(.pre2, on: !$1) }, shows: { $0.blocks[.pre2]?.on == false }),
        ]
        for c in cases { for differs in [true, false] {
            try await StoreRig.with { rig in
                let store = rig.store, was = store.presetIndex, what = "\(c.name), \(differs ? "another value" : "the same value")"
                await rig.pedal.setReplyDelay(1); c.edit(store); let saved = await store.save(); XCTAssertTrue(saved.ok, "\(what): \(saved.text)")
                let heard = store.live.applied.values.reduce(0, +); await c.turn(rig.pedal, differs)
                try await rig.until("the report") { store.live.applied.values.reduce(0, +) > heard }
                let went = await store.switchPreset(4, after: saved)?.value ?? false; XCTAssertEqual(went, !differs, what)
                if differs { XCTAssertEqual(store.presetIndex, was, what); try? await rig.until("the pedal's value: \(what)", seconds: 3) { c.shows(store) } }
                try await rig.settled()
            }
        } }
    }
    func testAssignAndMoveSaveTheRightSoundFirst() async throws {
        for action in ["assign", "move"] { for change in ["nothing", "an edit after the save", "a footswitch before the answer", "a failed edit"] {
            try await StoreRig.with { rig in
                let store = rig.store, what = "\(action), \(change)", was = store.presetIndex; try await edited(rig)
                if change == "a failed edit" { rig.gate.fail(26); store.setAmp(.bass, 12, commit: true); try await rig.until("the failure") { !store.live.edits.waiting } }
                var moving: Task<Bool, Never>?
                if action == "assign" { store.requestAssignment(.iib, index: 12); XCTAssertNotNil(store.pendingAssignment) } else { moving = Task { await store.movePreset(from: 20, to: 22) }; try await rig.until("the question") { store.reorder.prompt != nil } }
                if change.hasPrefix("a footswitch") { await rig.footswitch(9); try await rig.until("preset 10") { store.presetIndex == 9 && !store.loads.loading } }
                let held = change == "an edit after the save"; if held { rig.gate.hold(3) }
                if action == "assign" { store.resolveAssignment("save") } else { store.reorder.resolve("save") }
                if held { try await rig.until("the save") { rig.gate.arrived(3) == 1 }; store.setAmp(.bass, 12, commit: true); rig.gate.open() }
                let done = action == "assign" ? await store.assignmentTask!.value : await moving!.value
                let sent = await rig.types(), n = await rig.saves()
                XCTAssertEqual(done, change == "nothing", what)
                XCTAssertEqual(n, change == "nothing" || held ? 1 : 0, what)
                XCTAssertEqual(sent.contains(action == "assign" ? 29 : 143), change == "nothing", what)
                if held { let s = await rig.pedal.state; XCTAssertEqual(s.amp[.bass], 12, what); XCTAssertEqual(store.presetIndex, was) }
                try await rig.until("quiet") { !store.live.edits.waiting && !store.loads.loading }
            }
        } }
    }
    /// The save is confirmed, and before the next step begins something is changed: that step doesn't happen.
    func testAnEditBetweenTheSaveAndTheNextStepStopsIt() async throws {
        for (step, edit) in [("switch", true), ("assign", true), ("switch", false), ("assign", false)] {
            try await StoreRig.with { rig in
                let store = rig.store, was = store.presetIndex; try await edited(rig); let saved = await store.save(); XCTAssertTrue(saved.ok)
                if edit { store.setAmp(.bass, 12, commit: true) }
                let done = step == "switch" ? await store.switchPreset(4, after: saved)?.value ?? false : await store.assignFootswitch(.iib, index: 12, after: saved)
                XCTAssertEqual(done, !edit, step); try await rig.settled(); let sent = await rig.types(); XCTAssertEqual(sent.contains(29), !edit, step)
                if edit { let now = await rig.pedal.state; XCTAssertEqual(now.amp[.bass], 12); XCTAssertEqual(store.presetIndex, was) }
            }
        }
    }
    func testASaveThePedalRefusesIsNoSave() async throws {
        try await StoreRig.with { rig in
            try await edited(rig); var h = FakePedal.Hooks(); h.refuseSaves = true; await rig.pedal.setHooks(h)
            let r = await rig.store.save(); XCTAssertFalse(r.ok); XCTAssertEqual(r.text, "The pedal refused the save."); XCTAssertTrue(rig.store.dirtyForPrompt)
            let why = await rig.store.saveAs(index: 30, name: "Refused one"); XCTAssertEqual(why, "The pedal refused the save."); XCTAssertNotEqual(rig.store.presetIndex, 30)
            await rig.pedal.setHooks(.init())
        }
    }
    /// The pedal names another preset than the one asked for: not a confirmation.
    func testAConfirmationOfAnotherPresetIsNone() async throws {
        try await StoreRig.with { rig in
            try await edited(rig); var h = FakePedal.Hooks(); h.confirmsAnotherSave = true; await rig.pedal.setHooks(h)
            let r = await rig.store.save(); XCTAssertFalse(r.ok); XCTAssertTrue(r.text.contains("could not confirm"), r.text); await rig.pedal.setHooks(.init())
        }
    }
    /// An answer that is older than an edit never shows its value, not even for a moment.
    func testAnOlderAnswerNeverFlashesUp() async throws {
        try await StoreRig.with { rig in
            let store = rig.store, from = await rig.sent(); await rig.pedal.setReplyDelay(1200); store.requestState()
            try await rig.until("the question") { await rig.types(since: from).contains(1) }; await rig.pedal.setReplyDelay(2); store.setAmp(.gain, 77, commit: true)
            let end = Date() + 1.6; while Date() < end { XCTAssertEqual(store.amp[.gain], 77); if store.amp[.gain] != 77 { break }; try await Task.sleep(for: .milliseconds(2)) }
            try await rig.settled()
        }
    }
    /// Nor does it say "saved" again once the pedal has reported the edit, also with the lists (Refresh).
    func testAnOlderAnswerDoesNotTakeTheMarkAway() async throws {
        for refresh in [false, true] {
            try await StoreRig.with { rig in
                let store = rig.store, from = await rig.sent(); XCTAssertFalse(store.dirty); await rig.pedal.setReplyDelay(700)
                let read = store.log.count; if refresh { store.refresh() } else { store.requestState() }
                try await rig.until("the question") { await rig.types(since: from).contains(1) }; await rig.pedal.setReplyDelay(2)
                store.setAmp(.gain, 77, commit: true); try await rig.until("the pedal's report") { store.dirty }
                let end = Date() + 1.2; while Date() < end { XCTAssertTrue(store.dirty, "refresh \(refresh)"); if !store.dirty { break }; try await Task.sleep(for: .milliseconds(2)) }
                try await rig.settled(); XCTAssertTrue(store.dirtyForPrompt, "refresh \(refresh)"); XCTAssertGreaterThan(store.log.count, read)
                store.dirty = false; store.setAmp(.gain, 78, commit: true); try await rig.settled(); _ = await store.refreshState(); XCTAssertTrue(store.dirty, "an answer to a later question counts")
                let saved = await store.save(); XCTAssertTrue(saved.ok); _ = await store.refreshState(); XCTAssertFalse(store.dirty)
            }
        }
    }
    /// The save's answer doesn't take the mark off an edit that isn't in it, also when the pedal's own report is missing.
    func testTheMarkStaysForAnEditAfterTheSave() async throws {
        for late in [false, true] {
            try await StoreRig.with { rig in
                let store = rig.store; try await edited(rig); await rig.pedal.setLostReplies([115]); store.dirty = true
                rig.gate.hold(3); async let saved = store.save(); try await rig.until("the save") { rig.gate.arrived(3) == 1 }
                if late { store.setAmp(.bass, 12, commit: true) }
                rig.gate.open(); let r = await saved; XCTAssertTrue(r.ok, r.text); XCTAssertEqual(store.dirty, late)
                try await rig.settled(); await rig.pedal.setLostReplies([])
            }
        }
    }
    func testWhySomethingWasNotDoneIsToldRight() async throws {
        try await StoreRig.with { rig in
            let store = rig.store; try await edited(rig); let saved = await store.save(); XCTAssertTrue(saved.ok)
            await rig.footswitch(9); try await rig.until("preset 10") { store.presetIndex == 9 && !store.loads.loading }
            XCTAssertFalse(store.covers(saved, "nothing was assigned")); XCTAssertEqual(store.notice, "The pedal went to another preset, so nothing was assigned.")
        }
    }
    /// A switch the pedal did not take no longer wins over what it reports afterwards.
    func testAFailedSwitchLetsTheReportsThrough() async throws {
        try await StoreRig.with { rig in
            let store = rig.store; XCTAssertEqual(store.blocks[.pre1]?.on, true)
            rig.gate.fail(31); store.setFX(.pre1, on: false); try await rig.until("the failure") { !store.live.edits.failed.isEmpty }
            for on in [false, true] {
                await rig.pedal.mutate { $0.fxOn[.pre1] = on }
                await rig.pedal.notifyAsPedal(type: 31, body: ProtoWriter().int(1, 1).int(3, Slot.pre1.enableSlot).int(4, on ? 0 : 1).build())
                try await rig.until("on \(on)") { store.blocks[.pre1]?.on == on }
            }
        }
    }
    /// An answer about the expression pedal's assignments that is older than one just made.
    func testAnOlderAnswerKeepsANewAssignment() async throws {
        try await StoreRig.with { rig in
            let store = rig.store, from = await rig.sent(); await rig.pedal.setReplyDelay(150); let reading = Task { await store.readExpression() }
            try await rig.until("the question") { await rig.types(since: from).contains(60) }; await rig.pedal.setReplyDelay(2)
            var e = ExpressionAssignments(); e.ranges[.bass] = .init(inverted: false, min: 9, max: 99); store.setExpression(e)
            _ = await reading.value; try await rig.settled(); XCTAssertEqual(store.expression?.ranges[.bass]?.min, 9)
        }
    }
    /// A question about unsaved edits also comes for what hasn't reached the pedal yet.
    func testEveryEditOnItsWayCountsAsUnsaved() async throws {
        for kind in EditKind.all {
            try await StoreRig.with(firmware: kind.firmware) { rig in
                rig.gate.hold(kind.type); kind.make(rig.store)
                try await Task.sleep(for: .milliseconds(500))   // past the 300 ms after a write
                XCTAssertTrue(rig.store.dirtyForPrompt, kind.name); rig.store.selectPreset(4); XCTAssertEqual(rig.store.pendingPreset, 4, kind.name); rig.store.pendingPreset = nil
                rig.gate.open(); try await rig.settled()
            }
        }
    }
    /// A state asked for before a click and answered after it: the screen ends up with what the pedal has.
    func testAnAnswerFromBeforeAClickDoesNotStayOnScreen() async throws {
        for kind in EditKind.all where !kind.name.contains("cab'") && !kind.name.contains("cab level") && !kind.name.contains("expression") {
            try await StoreRig.with(firmware: kind.firmware) { rig in
                let store = rig.store, from = await rig.sent(); await rig.pedal.setReplyDelay(120); store.requestState()
                try await rig.until("the question") { await rig.types(since: from).contains(1) }
                await rig.pedal.setReplyDelay(2); kind.make(store)
                try await Task.sleep(for: .milliseconds(400)); try await rig.until("quiet") { !store.live.refreshPending }; try await rig.settled()
                let s = await rig.pedal.state; XCTAssertTrue(kind.on(s), kind.name)
                try await rig.until("\(kind.name) on screen, not the value from before") { kind.shown(store) }   // the fresh answer may be in and not drawn yet
            }
        }
    }
}
