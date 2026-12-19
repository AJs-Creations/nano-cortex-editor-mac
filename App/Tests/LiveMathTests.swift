// The pure rules of live pedal sync, the unsaved-changes guard and preset moves (LiveMath.swift, compiled into this
// bundle). The Electron edition's UX-test checks for the same behaviour are quoted where they apply.
import XCTest
import NanoCore

final class ExpressionMathTests: XCTestCase {
    func testFullRangeFollowsThePedal() {
        XCTAssertEqual(ExpressionMath.travel(position: 0, min: 0, max: 255, inverted: false), 0)
        XCTAssertEqual(ExpressionMath.travel(position: 255, min: 0, max: 255, inverted: false), 1)
        XCTAssertEqual(ExpressionMath.travel(position: 51, min: 0, max: 255, inverted: false), 0.2, accuracy: 1e-9)
    }

    func testHeelAndToeLimitTheTravel() {
        // Heel 20 %, toe 80 % (raw 51 and 204).
        XCTAssertEqual(ExpressionMath.travel(position: 0, min: 51, max: 204, inverted: false), 0.2, accuracy: 1e-9)
        XCTAssertEqual(ExpressionMath.travel(position: 255, min: 51, max: 204, inverted: false), 0.8, accuracy: 1e-9)
        XCTAssertEqual(ExpressionMath.travel(position: 128, min: 51, max: 204, inverted: false), 0.2 + 0.6 * 128 / 255, accuracy: 1e-9)
        // A toe below the heel sweeps downwards.
        XCTAssertEqual(ExpressionMath.travel(position: 255, min: 204, max: 51, inverted: false), 0.2, accuracy: 1e-9)
    }

    func testInversionSwapsTheEnds() {
        XCTAssertEqual(ExpressionMath.travel(position: 0, min: 51, max: 204, inverted: true), 0.8, accuracy: 1e-9)
        XCTAssertEqual(ExpressionMath.travel(position: 255, min: 51, max: 204, inverted: true), 0.2, accuracy: 1e-9)
    }

    func testOutOfRangeValuesAreClamped() {
        XCTAssertEqual(ExpressionMath.travel(position: 400, min: 0, max: 255, inverted: false), 1)
        XCTAssertEqual(ExpressionMath.travel(position: -3, min: -10, max: 999, inverted: false), 0)
    }

    func testHeelToeSwitchesOnlyAtTheEnds() {
        XCTAssertEqual(ExpressionMath.heelToe(position: 0, inverted: false), false)
        XCTAssertEqual(ExpressionMath.heelToe(position: 2, inverted: false), false)
        XCTAssertNil(ExpressionMath.heelToe(position: 3, inverted: false), "a sweep doesn't flip it halfway")
        XCTAssertNil(ExpressionMath.heelToe(position: 128, inverted: false))
        XCTAssertNil(ExpressionMath.heelToe(position: 252, inverted: false))
        XCTAssertEqual(ExpressionMath.heelToe(position: 253, inverted: false), true)
        XCTAssertEqual(ExpressionMath.heelToe(position: 255, inverted: false), true)
        XCTAssertEqual(ExpressionMath.heelToe(position: 255, inverted: true), false)
        XCTAssertEqual(ExpressionMath.heelToe(position: 0, inverted: true), true)
    }

    /// Live reports and the expression amount go through NanoCore's `FXParams.value` (upstream's normalizedToParamValue).
    func testValuesLandOnTheParameterStep() {
        func range(_ lo: Double, _ hi: Double, _ step: Double, _ curve: ParamCurve = .linear) -> ParamMeta { .range(min: lo, max: hi, step: step, unit: "", decimals: nil, curve: curve) }
        // Electron: "pedal FX report updates a non-selected effect parameter" (raw 68 of 0–10 in 0.1 steps → 2.7).
        XCTAssertEqual(FXParams.value(68.0 / 255, meta: range(0, 10, 0.1)), 2.7)
        // Transpose's Semitones, −12…12 in steps of 1: heel −12, toe 12 ("expression heel/toe updates the assigned effect amount").
        XCTAssertEqual(FXParams.value(0, meta: range(-12, 12, 1)), -12)
        XCTAssertEqual(FXParams.value(1, meta: range(-12, 12, 1)), 12)
        XCTAssertEqual(FXParams.value(0.52, meta: range(-12, 12, 1)), 0)
        XCTAssertEqual(FXParams.value(184.0 / 255, meta: range(0, 100, 0.1)), 72.2)
        XCTAssertEqual(FXParams.value(0.333, meta: range(2, 10, 0.01)), 4.66)
        XCTAssertEqual(FXParams.value(0.5, meta: range(20, 800, 1)), 410)
        XCTAssertEqual(FXParams.value(2, meta: range(0, 10, 0.1)), 10, "clamped")
        // A frequency through the 10/3 curve (Electron #31): half travel of 20–800 Hz is 97 Hz, not 410.
        XCTAssertEqual(FXParams.value(0.5, meta: range(20, 800, 1, .power(10.0 / 3))), 97)
        XCTAssertEqual(FXParams.value(0.5, meta: .options(["A", "B", "C"])), 1)
        XCTAssertEqual(FXParams.value(1, meta: .options(Array(repeating: "x", count: 9))), 8)
    }

    func testTheAmountIsAnimatedOnlyWhereItIsCertain() {
        let transpose: [(name: String, isOptions: Bool)] = [("Mix", false), ("Semitones", false), ("Pitch Fine", false)]
        XCTAssertEqual(ExpressionMath.amountParam(model: "Transpose", params: transpose), 1, "Transpose → Semitones, checked on a pedal")
        let comp: [(name: String, isOptions: Bool)] = [("Threshold", false), ("Ratio", true), ("Mix", false)]
        XCTAssertEqual(ExpressionMath.amountParam(model: "VCA Comp (M)", params: comp), 2)
        XCTAssertEqual(ExpressionMath.amountParam(model: "X", params: [("Depth", false), (" amount ", false)]), 1, "names compare trimmed, any case")
        XCTAssertNil(ExpressionMath.amountParam(model: "Green 808", params: [("Overdrive", false), ("Tone", false), ("Level", false)]),
                     "no Mix or Amount: not animated, read back instead")
        XCTAssertNil(ExpressionMath.amountParam(model: "X", params: [("Mix", true)]), "a list of options is never the amount")
    }
}

final class EditRecordsTests: XCTestCase {
    let t0 = Date(timeIntervalSince1970: 1_000)

    func testAnEditOnItsWayCountsAsUnsaved() {
        // Electron: "an edit write that just went out counts as unsaved for the prompts, before any 115".
        var r = EditRecords()
        XCTAssertFalse(r.pending(now: t0))
        let e = r.began("amp:gain")
        XCTAssertTrue(r.pending(now: t0.addingTimeInterval(5)), "queued or in flight, however long it takes"); XCTAssertTrue(r.waiting("amp:gain")); XCTAssertFalse(r.waiting("amp:bass"))
        r.ended(e, ok: true, at: t0.addingTimeInterval(5))
        XCTAssertFalse(r.open)
        XCTAssertTrue(r.pending(now: t0.addingTimeInterval(5.2)), "sent under 300 ms ago, no report yet")
        XCTAssertFalse(r.pending(now: t0.addingTimeInterval(5.31)), "… and no longer once 300 ms pass without a 115")
    }
    func testThePedalsReportSettlesIt() {
        var r = EditRecords()
        r.ended(r.began("a"), ok: true, at: t0)
        r.pedalReported(at: t0.addingTimeInterval(0.05))
        XCTAssertFalse(r.pending(now: t0.addingTimeInterval(0.06)), "the pedal has spoken: its report is the truth")
        r.ended(r.began("a"), ok: true, at: t0.addingTimeInterval(1))
        XCTAssertTrue(r.pending(now: t0.addingTimeInterval(1.1)), "a report from before the write doesn't count")
    }
    func testAFailedEditStaysUntilTheSameIsWrittenOrRead() {
        var r = EditRecords()
        let before = r.asked()
        XCTAssertTrue(r.ended(r.began("a"), ok: false, at: t0))
        XCTAssertEqual(r.failed, ["a"]); XCTAssertEqual(r.failures, 1); XCTAssertTrue(r.pending(now: t0.addingTimeInterval(9)))
        r.seen(before) { _ in true }; XCTAssertEqual(r.failed, ["a"], "an answer to a question from before it")
        let after = r.asked()
        r.seen(after) { $0 == "b" }; XCTAssertEqual(r.failed, ["a"], "the answer doesn't show it")
        r.seen(after) { $0 == "a" }; XCTAssertFalse(r.open); XCTAssertEqual(r.failures, 1, "a save asked for before it still knows")
        r.ended(r.began("a"), ok: false, at: t0); r.ended(r.began("a"), ok: true, at: t0)
        XCTAssertFalse(r.open, "written again")
    }
    /// Two of the same kind on their way: the newer one decides, in whatever order they end.
    func testTheNewerOfTwoDecides() {
        for (first, second, fails) in [(true, false, true), (false, true, false)] {
            for newerEndsFirst in [false, true] {
                var r = EditRecords()
                let a = r.began("a"), b = r.began("a")
                if newerEndsFirst { r.ended(b, ok: second, at: t0); r.ended(a, ok: first, at: t0) } else { r.ended(a, ok: first, at: t0); XCTAssertTrue(r.waiting); r.ended(b, ok: second, at: t0) }
                XCTAssertEqual(r.failed.isEmpty, !fails, "\(first), \(second), \(newerEndsFirst)"); XCTAssertFalse(r.waiting)
            }
        }
    }
    func testALoadEndsThemAll() {
        var r = EditRecords()
        let a = r.began("a"); r.ended(r.began("b"), ok: false, at: t0)
        let n = r.sequence
        r.loaded()
        XCTAssertFalse(r.pending(now: t0)); XCTAssertGreaterThan(r.sequence, n, "no save from before covers what plays now")
        XCTAssertFalse(r.ended(a, ok: false, at: t0)); XCTAssertFalse(r.open, "the old preset's edit says nothing about this one"); XCTAssertEqual(r.failures, 1)
    }
    func testWhatASaveCoversAndAnAnswerKnows() {
        var r = EditRecords()
        let n = r.sequence, ask = r.asked()
        XCTAssertFalse(r.newer("a", than: ask))
        let e = r.began("a"); XCTAssertGreaterThan(r.sequence, n); XCTAssertTrue(r.newer("a", than: ask)); XCTAssertEqual(r.newer(than: ask), ["a"])
        r.ended(e, ok: true, at: t0); XCTAssertTrue(r.newer("a", than: ask), "asked before it was made")
        let f = r.began("b"), between = r.asked(); r.ended(f, ok: true, at: t0); XCTAssertTrue(r.newer("b", than: between), "asked before the pedal took it"); XCTAssertFalse(r.newer("a", than: r.asked()))
        let m = r.sequence; r.changedOnPedal(); XCTAssertGreaterThan(r.sequence, m); XCTAssertFalse(r.open)
    }
    func testNothingSentIsNoEdit() {
        var r = EditRecords()
        r.cancelled(r.began("a")); XCTAssertFalse(r.pending(now: t0))
    }
}

final class HoldTests: XCTestCase {
    let t0 = Date(timeIntervalSince1970: 1_000)

    func testReportsWaitWhileAKnobIsDragged() {
        var h = GestureHolds()
        h.moved("amp:gain", at: t0)
        XCTAssertTrue(h.holds("amp:gain", now: t0.addingTimeInterval(0.5)))
        XCTAssertFalse(h.holds("amp:bass", now: t0), "other controls apply at once")
        h.ended("amp:gain", at: t0.addingTimeInterval(1))
        XCTAssertTrue(h.holds("amp:gain", now: t0.addingTimeInterval(1.1)), "an older value still on its way")
        XCTAssertFalse(h.holds("amp:gain", now: t0.addingTimeInterval(1.3)))
        h.moved("amp:mid", at: t0)
        XCTAssertFalse(h.holds("amp:mid", now: t0.addingTimeInterval(2.5)), "a drag that never ended stops holding")
    }

    func testAnUnconfirmedBypassClickWins() {
        var b = BypassHolds()
        b.clicked("on:pre2", on: false, preset: 1)
        XCTAssertTrue(b.keepsLocal("on:pre2", reportedOn: true, preset: 1, now: t0), "an older report saying on is dropped")
        XCTAssertFalse(b.keepsLocal("on:pre2", reportedOn: false, preset: 1, now: t0), "the same state applies")
        XCTAssertFalse(b.keepsLocal("on:pre2", reportedOn: true, preset: 2, now: t0), "another preset: the report wins")
        XCTAssertFalse(b.keepsLocal("on:post1", reportedOn: true, preset: 1, now: t0))
        b.sent("on:pre2", on: false, at: t0)
        XCTAssertTrue(b.keepsLocal("on:pre2", reportedOn: true, preset: 1, now: t0.addingTimeInterval(0.2)))
        XCTAssertFalse(b.keepsLocal("on:pre2", reportedOn: true, preset: 1, now: t0.addingTimeInterval(0.4)), "a footswitch press after it is news")
    }
}

final class PresetOrderTests: XCTestCase {
    /// The demo pedal's names (24 presets, the rest empty), as the sidebar shows them.
    let names: [String] = (1...64).map { i in
        i <= 24 ? ["Princeton Clean", "JP2C Lead", "Jubilee Crunch", "5150 Rhythm", "VH4 Ambient Lead", "SVT Bass", "Tremolo Surf", "Funk Wah", "Fuzz Wall", "Octave Down Riff"][(i - 1) % 10] + (i > 10 ? " \((i - 1) / 10 + 1)" : "") : "Empty"
    }

    func testFilteredRowsKeepAbsoluteIndices() {
        let lead = PresetOrder.rows(names: names, filter: "Lead")
        XCTAssertEqual(lead, [1, 4, 11, 14, 21])
        XCTAssertEqual(PresetOrder.rows(names: names, filter: "  lead "), lead, "trimmed, any case")
        XCTAssertEqual(PresetOrder.rows(names: names, filter: "12"), [11], "a number is the preset's number")
        XCTAssertEqual(PresetOrder.rows(names: names, filter: "").count, 64)
    }

    func testADropWithTheFilterOnSendsAbsoluteIndices() {
        // Electron: "the drop sends 143 with absolute 0-based indices": the last "Lead" row onto the first.
        let lead = PresetOrder.rows(names: names, filter: "Lead")
        let move = PresetOrder.move(source: lead.last!, target: lead.first!)
        XCTAssertEqual(move?.from, 21)
        XCTAssertEqual(move?.to, 1)
        XCTAssertNil(PresetOrder.move(source: 5, target: 5), "onto itself: nothing")
        XCTAssertNil(PresetOrder.move(source: 70, target: 1), "out of range")
        // The pedal then lists "JP2C Lead 3" second and shifts 2…21 down by one.
        let after = PresetOrder.apply(names, from: 21, to: 1)
        XCTAssertEqual(after[1], "JP2C Lead 3")
        XCTAssertEqual(after[2], "JP2C Lead")
        XCTAssertEqual(after[21], names[20])
        XCTAssertEqual(after[22], names[22], "below the moved one nothing changes")
        XCTAssertEqual(PresetOrder.rows(names: after, filter: "Lead"), [1, 2, 5, 12, 15])
    }

    func testRefusals() {
        XCTAssertEqual(ReorderRefusal.check(connected: false, scanning: true, operationInFlight: true), .notConnected)
        XCTAssertEqual(ReorderRefusal.check(connected: true, scanning: true, operationInFlight: true), .scanning)
        XCTAssertEqual(ReorderRefusal.check(connected: true, scanning: false, operationInFlight: true), .busy)
        XCTAssertNil(ReorderRefusal.check(connected: true, scanning: false, operationInFlight: false))
        XCTAssertEqual(ReorderRefusal.scanning.message, "Wait for the slot usage scan to finish before reordering.")
    }

    func testUnknownPresetAfterAFailedRead() {
        // Electron: "a failed read after a move marks the current preset unknown (header, status bar, toast)".
        var k = PresetKnowledge()
        XCTAssertTrue(k.allowsCurrentPresetActions)
        XCTAssertEqual(k.header(number: 22, name: "JP2C Lead 3").number, "Preset 22")
        k.readFailed(); XCTAssertTrue(k.allowsCurrentPresetActions, "nothing was under way")
        k.changeBegins(); XCTAssertTrue(k.changing); XCTAssertFalse(k.unknown); XCTAssertFalse(k.allowsCurrentPresetActions); XCTAssertFalse(k.header(number: 5, name: "Clean").number.contains("5"))
        k.readFailed()
        XCTAssertTrue(k.unknown)
        XCTAssertFalse(k.allowsCurrentPresetActions, "Save, Save as, Discard and Rename stay off")
        XCTAssertEqual(k.header(number: 22, name: "JP2C Lead 3").number, "Preset ?")
        XCTAssertEqual(k.header(number: 22, name: "JP2C Lead 3").name, "Not known yet")
        XCTAssertEqual(PresetKnowledge.status, "Current preset unknown: Refresh to read it")
        k.stateRead()
        XCTAssertFalse(k.unknown, "a successful state read clears it")
        k.changeBegins(); k.readFailed(); k.reset()
        XCTAssertFalse(k.unknown, "disconnecting clears it")
    }
}

/// An edit belongs to the preset it was started on, and an untouched value field sends nothing (the review of the gate
/// fix, G1 and G2; the same rules in the Electron edition).
final class KnobEditTests: XCTestCase {
    /// G1: the field opens at "70%", the pedal reports raw 82, the field is left: nothing is sent.
    func testAnUntouchedFieldSendsNothingWhateverArrives() {
        var f = KnobEntry(text: "70%", scope: 1)
        XCTAssertNil(f.submitted(in: 1))
        f.type("70%")                       // SwiftUI writes the binding back on focus
        XCTAssertNil(f.submitted(in: 1))
        f.type("7"); f.type("70%")          // typed again, to the same value: that is a choice
        XCTAssertEqual(f.submitted(in: 1), "70%")
    }
    func testATypedValueDoesNotLandOnAnotherPreset() {
        var f = KnobEntry(text: "70%", scope: 1)
        f.type("40")
        XCTAssertEqual(f.submitted(in: 1), "40")
        XCTAssertNil(f.submitted(in: 2), "another preset was loaded while the field was open")
    }

    /// G2: the release of a drag repeats its last value only if that is still what is shown, on the same preset.
    func testAReleaseNeverPutsAnOlderValueBack() {
        var d = KnobDrag(y: 100, norm: 0.5, scope: 1)
        XCTAssertNil(d.released(shown: 50, in: 1, step: 1), "never moved")
        d.moved(to: 60)
        XCTAssertEqual(d.released(shown: 60, in: 1, step: 1), 60)
        XCTAssertNil(d.released(shown: 75, in: 1, step: 1), "a newer report is on screen")
        XCTAssertNil(d.released(shown: nil, in: 1, step: 1), "a newer report without a percentage: not 0 %")
        XCTAssertNil(d.released(shown: 60, in: 2, step: 1), "another preset")
        XCTAssertTrue(d.alive(in: 1)); XCTAssertFalse(d.alive(in: 2), "and its further moves do nothing")
    }

    func testAPresetLoadEndsEveryEditBeforeAndDuringIt() {
        var l = PresetLoads()
        let before = l.scope
        l.began(expecting: 4)
        XCTAssertTrue(l.loading); XCTAssertNotEqual(l.scope, before)
        let during = l.scope
        _ = l.stateApplied(preset: 2)
        XCTAssertTrue(l.loading, "an older read, of the preset that was loaded before")
        _ = l.stateApplied(preset: 4)
        XCTAssertFalse(l.loading); XCTAssertNotEqual(l.scope, during)
        let after = l.scope
        _ = l.stateApplied(preset: 4)
        XCTAssertEqual(l.scope, after, "a plain refresh ends no edit")
        _ = l.stateApplied(preset: 5)
        XCTAssertNotEqual(l.scope, after, "the pedal turns out to be on another preset")
    }

    /// A knob used after the switch and before the new state is read starts from the old preset's amount: it writes nothing.
    func testAKnobUsedWhileAPresetLoadsWritesNothing() {
        var l = PresetLoads()
        _ = l.stateApplied(preset: 0)
        l.began(expecting: 4)
        var drag = KnobDrag(y: 0, norm: 0.7, scope: l.scope)
        var field = KnobEntry(text: "70%", scope: l.scope)
        drag.moved(to: 71); field.type("71")
        XCTAssertTrue(l.loading, "every edit write is held back while this is true (editWrite)")
        _ = l.stateApplied(preset: 4)
        XCTAssertFalse(drag.alive(in: l.scope)); XCTAssertNil(drag.released(shown: 71, in: l.scope, step: 1))
        XCTAssertNil(field.submitted(in: l.scope))
    }

    /// An answer that was asked for before the load isn't put on screen: not its preset, not its gate (review).
    func testAnOlderReadIsNotApplied() {
        var l = PresetLoads()
        XCTAssertTrue(l.stateApplied(preset: 0), "the first read")
        XCTAssertTrue(l.stateApplied(preset: 0), "a plain refresh")
        let load = l.began(expecting: 4)
        XCTAssertFalse(l.stateApplied(preset: 0)); XCTAssertFalse(l.stateApplied(preset: 9))
        XCTAssertTrue(l.stateApplied(preset: 4))
        _ = load
        let failed = l.began(expecting: 6); _ = l.ended(failed)
        XCTAssertTrue(l.stateApplied(preset: 4), "read again after a load that failed: this is where the pedal is")
    }

    /// The old preset's amounts never count as the new one's because its state read failed.
    func testALoadWhoseStateNeverCameStaysUnread() {
        var l = PresetLoads()
        _ = l.stateApplied(preset: 0)
        let load = l.began(expecting: 4)
        XCTAssertTrue(l.ended(load)); XCTAssertTrue(l.loading, "nobody knows which preset is loaded")
        _ = l.stateApplied(preset: 0)
        XCTAssertFalse(l.loading, "the pedal had stayed where it was: the next read counts")
        XCTAssertFalse(l.ended(load), "read: nothing left to ask for")
        let first = l.began(expecting: 4), second = l.began(expecting: 6)
        XCTAssertFalse(l.ended(first), "a newer load is not ended by an older one")
        _ = l.stateApplied(preset: 0)
        XCTAssertTrue(l.loading, "still waiting for the newer one")
        XCTAssertTrue(l.ended(second))
        l.reset(); XCTAssertFalse(l.loading)
    }

    /// An assistant's call made while preset B loads is bound to B: not to C, whichever way the pedal gets there.
    func testALoadIsAnotherOneWhenThePedalMovesOn() {
        var l = PresetLoads()
        let connecting = l.began(expecting: nil)
        _ = l.stateApplied(preset: 0)
        XCTAssertEqual(l.load, connecting, "the first read after connecting")
        let b = l.began(expecting: 1)
        _ = l.stateApplied(preset: 1)
        XCTAssertEqual(l.load, b, "B has been read: the call may go on")
        _ = l.stateApplied(preset: 1)
        XCTAssertEqual(l.load, b, "a plain refresh")
        let again = l.began(expecting: 1)
        let c = l.began(expecting: 2)
        _ = l.stateApplied(preset: 2)
        XCTAssertNotEqual(again, c); XCTAssertEqual(l.load, c)
        let d = l.began(expecting: 3)
        _ = l.ended(d); _ = l.stateApplied(preset: 2)
        XCTAssertNotEqual(l.load, d, "asked for D, found on C")
        let before = l.load
        _ = l.stateApplied(preset: 5)
        XCTAssertNotEqual(l.load, before, "a change nobody reported")
    }
}
