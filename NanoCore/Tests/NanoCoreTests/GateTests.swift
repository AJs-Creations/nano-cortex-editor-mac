import XCTest
@testable import NanoCore

/// The gate value as the pedal holds it (state field 53, type-26 control 11). The official app writes values outside the
/// range we show as 0–100 % (it wrote 53–82, our range is 108–208); those keep their raw value and never show a percentage.
final class GateTests: XCTestCase {
    private func dump(field53: Float?) -> StateDump {
        var w = ProtoWriter().int(1, 1).int(13, 4)
        if let field53 { w = w.float32(53, field53) }
        w = w.float32(56, 120)   // a later field, as in every whole dump
        return StateDump.parse(w.build())
    }

    func testInsideTheKnownRangeIsAPercentage() {
        for pct in [0, 1, 50, 70, 100] {
            let gate = dump(field53: Float(pct + 108) / 255).gate
            XCTAssertEqual(gate.percent, pct)
            XCTAssertEqual(gate, GateReduction(percent: pct), "the raw value we would write for it")
            XCTAssertEqual(gate.text, "\(pct)%")
            XCTAssertEqual(gate.cardText, "Reduction \(pct)%")
        }
    }

    /// 82/255 is what the phone-app trace ended on; 107 and 209 are one step outside our range.
    func testOutsideTheKnownRangeKeepsTheRawValue() {
        for raw in [0, 53, 82, 107, 209, 255] {
            let gate = dump(field53: Float(raw) / 255).gate
            XCTAssertNil(gate.percent, "raw \(raw) is no percentage we know")
            XCTAssertEqual(gate.value, Float(raw) / 255, "kept exactly as the pedal sent it")
            XCTAssertEqual(gate.text, "raw \(raw)")
            XCTAssertEqual(gate.cardText, "Raw value \(raw)")
        }
    }

    /// The same trace started at 0.1, which is no whole step of 255: the float is kept, not a rounded step.
    func testAValueBetweenTwoStepsIsKept() {
        let gate = dump(field53: 0.1).gate
        XCTAssertEqual(gate.value, 0.1)
        XCTAssertEqual(gate.text, "raw 25.5")
    }

    /// A dump that ends before field 53 says nothing about the gate: not 0, and not what was shown before.
    func testADumpThatEndsBeforeTheGateReportsNone() {
        let gate = StateDump.parse(ProtoWriter().int(1, 1).int(13, 4).int(52, 8011).build()).gate
        XCTAssertNil(gate.value); XCTAssertNil(gate.percent)
        XCTAssertEqual(gate.cardText, "Not reported"); XCTAssertEqual(gate.text, "unknown")
        XCTAssertTrue(gate.outsideRangeNote?.contains("didn't report") == true)
    }

    /// The value field opens on the shown text. Leaving it as it is sends nothing; a typed number does.
    func testOnlyATypedNumberIsSent() {
        for untouched in [GateReduction(raw: 82).text, GateReduction(raw: 0).text, GateReduction(value: nil).text, "", "nan"] { XCTAssertNil(GateReduction.typedPercent(untouched), untouched) }
        XCTAssertEqual(GateReduction.typedPercent("40"), 40); XCTAssertEqual(GateReduction.typedPercent(" 40 % "), 40)
        XCTAssertEqual(GateReduction.typedPercent("0"), 0, "also the value the knob happens to rest on")
    }

    /// Protobuf leaves a zero out, so a missing field is 0 in a whole dump: never "nothing new, keep what was shown".
    func testAMissingFieldIsZero() {
        XCTAssertEqual(dump(field53: nil).gate, GateReduction(raw: 0))
        XCTAssertNil(dump(field53: nil).gate.percent)
    }

    func testGarbageIsNoPercentageAndDoesNotCrash() {
        for v in [Float.nan, .infinity, -.infinity, 1e30] {
            XCTAssertNil(GateReduction(value: v).percent)
            XCTAssertFalse(GateReduction(value: v).text.contains("%"))
        }
    }

    /// The bug: after a preset at 50 %, a preset the official app saved with raw 82 still read as 50 %.
    func testAnOutOfRangeGateNeverReadsAsThePreviousOne() async throws {
        let pedal = FakePedal()
        let session = Session(transport: pedal)
        let (_, before) = try await session.connect()
        XCTAssertEqual(before.gate.percent, 50)
        await pedal.turnOnPedal(.gateReduction, raw: 82)
        let after = try await session.requestState()
        XCTAssertNil(after.gate.percent)
        XCTAssertEqual(after.gate, GateReduction(raw: 82), "the fake pedal keeps what was written too")
    }
}

/// Holds a write on its way until `open`.
private actor HeldWrite {
    private(set) var arrived = false
    private var held = true
    func open() { held = false }
    func pass() async { arrived = true; while held { try? await Task.sleep(for: .milliseconds(2)) } }
}

/// Edits still waiting in the queue when the preset changes on the pedal belong to the old preset (review G2).
final class PresetChangeQueueTests: XCTestCase {
    /// A write that never comes back (no completion, no disconnect) doesn't hang whoever asked, and what was still waiting
    /// behind it isn't sent after its asker has been told that it failed.
    func testARequestsTimeLimitCoversTheWaitingAndTheSending() async throws {
        let pedal = FakePedal(); await pedal.setReplyDelay(1)
        let session = Session(transport: pedal); _ = try await session.connect()
        var stuck = FakePedal.Hooks(); stuck.writeDelayMs = 1500; await pedal.setHooks(stuck)
        let start = Date(), before = await pedal.writes.count
        async let first = session.request(Writes.stateRequest, label: "stuck", expecting: 2, timeout: 0.3)
        async let second = session.request(Writes.save(index: 5, name: "Late"), label: "behind it", expecting: 4, timeout: 0.3)
        do { _ = try await first; XCTFail("answered") } catch {}
        do { _ = try await second; XCTFail("answered") } catch {}
        XCTAssertLessThan(Date().timeIntervalSince(start), 1)
        await pedal.setHooks(.init())
        while await session.isBusy { try await Task.sleep(for: .milliseconds(20)) }
        let sent = await pedal.writes.dropFirst(before).compactMap { Frame.type(of: $0) }
        XCTAssertFalse(sent.contains(3), "the save was reported as failed, so it doesn't go out later")
    }
    private func connected() async throws -> (FakePedal, Session) {
        let pedal = FakePedal(); await pedal.setReplyDelay(1)
        let session = Session(transport: pedal); _ = try await session.connect()
        return (pedal, session)
    }
    private func slow(_ pedal: FakePedal, _ ms: UInt64) async { var h = FakePedal.Hooks(); h.writeDelayMs = ms; await pedal.setHooks(h) }

    /// State questions that have reached the pedal.
    private func asked(_ pedal: FakePedal) async -> Int { await pedal.writes.filter { $0 == Writes.stateRequest }.count }
    private func held(_ pedal: FakePedal) async -> HeldWrite { let w = HeldWrite(); await pedal.setWriteGate { if $0 == Writes.stateRequest { await w.pass() } }; return w }
    private func wait(_ what: String, _ ok: () async -> Bool) async throws {
        let end = Date() + 4; while !(await ok()) { guard Date() < end else { XCTFail("never came: \(what)"); return }; try await Task.sleep(for: .milliseconds(2)) }
    }
    private actor Seen { private(set) var yes = false; func mark() { yes = true } }
    /// The pedal reports that an effect was switched there, and the session has heard it.
    private func switchedThere(_ pedal: FakePedal, _ session: Session, _ slot: Slot, on: Bool) async throws {
        let seen = Seen(), listening = Task { for await e in session.events { if case .live(.fxEnabled(slot, _)) = e { await seen.mark(); return } } }
        await pedal.notifyAsPedal(type: 31, body: ProtoWriter().int(1, 1).int(3, slot.enableSlot).int(4, on ? 0 : 1).build())
        try await wait("the report about \(slot)") { await seen.yes }; listening.cancel()
    }
    /// An answer to an earlier question is on its way while a later one still waits in the queue: each gets its own.
    func testAnAnswerGoesToTheQuestionItAnswers() async throws {
        let (pedal, session) = try await connected()
        await pedal.mutate { $0.amp[.gain] = 10 }
        await pedal.holdStates(true); let before = await asked(pedal)
        async let first = session.requestState()
        try await wait("the first question") { await asked(pedal) > before }
        let write = await held(pedal)
        async let second = session.requestState()
        try await wait("the second, on its way") { await write.arrived }
        await pedal.holdStates(false); let a = try await first
        await pedal.mutate { $0.amp[.gain] = 20 }; await write.open()
        let b = try await second
        XCTAssertEqual(a.gain, 10); XCTAssertEqual(b.gain, 20, "read after the change, not the answer from before it")
    }
    /// The session's own question after a preset change on the pedal has its own answer too.
    func testTheSessionsOwnQuestionDoesNotAnswerAnother() async throws {
        let (pedal, session) = try await connected()
        let events = Task { () -> Int? in for await e in session.events { if case .state(let s) = e { return s.gain } }; return nil }
        await pedal.mutate { $0.amp[.gain] = 10; $0.presetIndex = 5 }
        await pedal.holdStates(true); let before = await asked(pedal)
        await pedal.notifyAsPedal(type: 29, body: ProtoWriter().int(1, 1).int(4, 5).build())
        try await wait("the session's question") { await asked(pedal) > before }
        let write = await held(pedal)
        async let later = session.requestState()
        try await wait("the later one, on its way") { await write.arrived }
        await pedal.holdStates(false); let own = await events.value
        await pedal.mutate { $0.amp[.gain] = 20 }; await write.open()
        let b = try await later
        XCTAssertEqual(own, 10); XCTAssertEqual(b.gain, 20)
    }
    func testAnAssistantsEditTheUserReplacedIsCounted() async throws {
        for (assistantFirst, assistantSecond, replaced) in [(true, false, 1), (false, true, 0), (true, true, 0), (false, false, 0)] {
            let (pedal, session) = try await connected()
            // The knob's write is held until the other two have been asked for.
            let (open, opening) = AsyncStream<Void>.makeStream()
            await pedal.setWriteGate { if Frame.type(of: $0) == 26, $0 == Writes.amp(.gain, 100) { for await _ in open { break } } }
            let until: (String) async throws -> Void = { label in
                let end = Date() + 8
                while await session.waiting != [label] { guard Date() < end else { XCTFail("never waited: \(label)"); opening.finish(); throw CancellationError() }; try await Task.sleep(for: .milliseconds(2)) }
            }
            async let ahead: Bool = session.setAmp(.gain, 100)
            while await !session.isBusy { await Task.yield() }
            while await !session.waiting.isEmpty { await Task.yield() }   // it is on its way
            async let one: Void = Session.$forAssistant.withValue(assistantFirst) { await session.setGateReduction(percent: 40) }
            try await until("Gate reduction 40%")
            async let two: Void = Session.$forAssistant.withValue(assistantSecond) { await session.setGateReduction(percent: 60) }
            try await until("Gate reduction 60%"); opening.finish()
            _ = await (ahead, one, two)
            let l = await session.editLosses, sent = await pedal.writes
            XCTAssertEqual(l.replaced, replaced, "\(assistantFirst), \(assistantSecond)"); XCTAssertEqual(l.unsent, 0)
            XCTAssertTrue(sent.contains(Writes.gateReduction(percent: 60))); XCTAssertFalse(sent.contains(Writes.gateReduction(percent: 40)))
        }
    }
    /// From the moment the editor asks for another preset until that has been read, an edit has nowhere to go.
    func testAnEditMadeWhileTheEditorSwitchesPresetsIsNotSent() async throws {
        let (pedal, session) = try await connected()
        await slow(pedal, 100)
        async let switched = session.selectPreset(index: 5)
        while await !session.isBusy { await Task.yield() }
        await session.setGateReduction(percent: 70)
        _ = try await switched
        let sent = await pedal.writes, unsent = await session.unsentEdits
        XCTAssertFalse(sent.contains(Writes.gateReduction(percent: 70))); XCTAssertEqual(unsent, 1)
        await session.setGateReduction(percent: 30)
        let last = await pedal.writes.last; XCTAssertEqual(last, Writes.gateReduction(percent: 30), "and again once it has been read")
    }
    func testAskingForTheCabDoesNotWaitForTheWrite() async throws {
        let (pedal, session) = try await connected()
        var h = FakePedal.Hooks(); h.stallCabReads = true; await pedal.setHooks(h)
        // Not awaited here: a refresh that waits for the stalled write would hang the test instead of failing it.
        let back = expectation(description: "refreshCab came back"), asking = Task { await session.refreshCab(slot: 1); back.fulfill() }
        await fulfillment(of: [back], timeout: 2)
        asking.cancel(); await pedal.setHooks(.init())
    }
    // MARK: reads of an effect's values (137): one of an effect that was off crashed a pedal

    /// A read of Pre FX 1, which is on, waits behind a write that doesn't come back; then something happens, and the write does.
    private func waitingRead(_ happens: (FakePedal, Session) async throws -> Void) async throws -> (reads: Int, ofEffectsThatWereOff: Int) {
        let (pedal, session) = try await connected()
        var h = FakePedal.Hooks(); h.stallCabReads = true; await pedal.setHooks(h)
        await session.refreshCab(slot: 1); await session.readFXParams([.pre1])
        try await happens(pedal, session)
        await pedal.setHooks(.init())
        while await session.isBusy { try await Task.sleep(for: .milliseconds(5)) }
        return (await pedal.writes.filter { Frame.type(of: $0) == 137 }.count, await pedal.bypassedReads)
    }
    private func pressed(_ pedal: FakePedal, _ index: Int) async {
        await pedal.mutate { $0.presetIndex = index; $0.fxOn[.pre1] = false }
        await pedal.notifyAsPedal(type: 29, body: ProtoWriter().int(1, 1).int(4, UInt64(index)).build())
    }
    func testAWaitingEffectReadEndsWithItsPreset() async throws {
        let r = try await waitingRead { pedal, session in
            await self.pressed(pedal, 5)
            while await session.fxReads.pending != nil { await Task.yield() }
        }
        XCTAssertEqual(r.ofEffectsThatWereOff, 0); XCTAssertEqual(r.reads, 0)
    }
    func testACancelledOrTimedOutEffectReadNeverGoesOut() async throws {
        let cancelled = try await waitingRead { _, session in await session.cancelFXParamReads() }
        XCTAssertEqual(cancelled.reads, 0)
        let late = try await waitingRead { _, session in while await session.fxReads.pending != nil { try await Task.sleep(for: .milliseconds(20)) } }
        XCTAssertEqual(late.reads, 0)
    }
    func testAnEffectSwitchedOffIsNotRead() async throws {
        let here = try await waitingRead { _, session in Task { await session.setFX(.pre1, on: false) }; try await self.wait("the switch, queued") { await session.waiting.contains { $0.hasSuffix("OFF") } } }
        XCTAssertEqual(here.ofEffectsThatWereOff, 0); XCTAssertEqual(here.reads, 0)
        let onThePedal = try await waitingRead { pedal, session in
            await pedal.mutate { $0.fxOn[.pre1] = false }
            try await self.switchedThere(pedal, session, .pre1, on: false)
        }
        XCTAssertEqual(onThePedal.ofEffectsThatWereOff, 0); XCTAssertEqual(onThePedal.reads, 0)
    }
    /// Asked for between the editor's own preset change and the state that says what is on there.
    func testNoEffectIsReadBeforeTheNewPresetsStateIsIn() async throws {
        let (pedal, session) = try await connected()
        await session.setFX(.pre2, on: true)   // not saved, so loading a preset switches it off again
        await slow(pedal, 60)
        async let switched = session.selectPreset(index: 5)
        while await !session.isBusy { await Task.yield() }
        await session.readFXParams([.pre2])
        _ = try await switched
        while await session.isBusy { try await Task.sleep(for: .milliseconds(5)) }
        let bad = await pedal.bypassedReads; XCTAssertEqual(bad, 0)
    }
    /// The answer to a question from before the preset change doesn't say what is on in the new one, whatever number it names.
    func testAnOlderStateDoesNotAllowARead() async throws {
        for index in [5, nil] {   // another preset, and the same one loaded again
            let (pedal, session) = try await connected(), same = await pedal.state.presetIndex
            await pedal.setReplyDelay(150)
            async let old = session.requestState()
            while await pedal.writes.last != Writes.stateRequest { await Task.yield() }
            await pedal.setReplyDelay(1)
            var h = FakePedal.Hooks(); h.dropStateReads = true; await pedal.setHooks(h)
            await pressed(pedal, index ?? same)
            _ = try await old
            await session.readFXParams([.pre1])
            while await session.fxReads.pending != nil { try await Task.sleep(for: .milliseconds(5)) }
            let bad = await pedal.bypassedReads; XCTAssertEqual(bad, 0, "\(String(describing: index))")
        }
    }
    /// An answer that comes after its time limit is taken for the answer to the next question; the preset it names gives it away.
    func testALateStateOfThePresetBeforeDoesNotAllowARead() async throws {
        let (pedal, session) = try await connected()
        await pedal.setReplyDelay(300)
        do { _ = try await session.requestState(timeout: 0.1); XCTFail("answered in time") } catch {}
        var h = FakePedal.Hooks(); h.dropStateReads = true; await pedal.setHooks(h)
        await pedal.setReplyDelay(1); await pressed(pedal, 5)
        while await pedal.writes.filter({ $0 == Writes.stateRequest }).count < 2 { try await Task.sleep(for: .milliseconds(5)) }   // the session asks about the new one
        while await session.isBusy { try await Task.sleep(for: .milliseconds(5)) }   // the late answer took the place of the one that never comes
        await session.readFXParams([.pre1])
        while await session.fxReads.pending != nil { try await Task.sleep(for: .milliseconds(5)) }
        let bad = await pedal.bypassedReads; XCTAssertEqual(bad, 0)
    }
    /// The same preset loaded again, with the effect off now: the late answer from before names the right number and still lies.
    func testAnOverdueStateAllowsNoReadUntilItHasCome() async throws {
        let (pedal, session) = try await connected()
        let same = await pedal.state.presetIndex
        func quiet() async throws { while await session.isBusy { try await Task.sleep(for: .milliseconds(5)) } }
        func reads() async -> Int { await pedal.writes.filter { Frame.type(of: $0) == 137 }.count }
        await pedal.setReplyDelay(300)
        do { _ = try await session.requestState(timeout: 0.1); XCTFail("answered in time") } catch {}
        var h = FakePedal.Hooks(); h.dropStateReads = true; await pedal.setHooks(h)
        await pedal.setReplyDelay(1); await pressed(pedal, same)
        while await pedal.writes.filter({ $0 == Writes.stateRequest }).count < 2 { try await Task.sleep(for: .milliseconds(5)) }
        try await quiet()   // the late answer took the place of the session's own question
        await session.readFXParams([.pre1]); try await quiet()
        var bad = await pedal.bypassedReads; XCTAssertEqual(bad, 0)
        // An answer is still missing, so nothing is read, also not what is on, until the link is made again.
        await pedal.setHooks(.init())
        _ = try await session.requestState(); await session.setFX(.pre2, on: true)
        await session.readFXParams([.pre2]); try await quiet()
        var n = await reads(); XCTAssertEqual(n, 0)
        await session.linkLost()
        let again = Session(transport: pedal); _ = try await again.connect()
        await again.readFXParams([.pre2])
        while await again.isBusy { try await Task.sleep(for: .milliseconds(5)) }
        n = await reads(); XCTAssertEqual(n, 1)
        bad = await pedal.bypassedReads; XCTAssertEqual(bad, 0)
    }
    /// Two answers about the same preset, loaded again in between with the effect off now, in either order, the older one
    /// overdue or not: neither allows a read. The state asked for once more after both does, for what is on.
    func testTwoStateAnswersInEitherOrderAllowNoRead() async throws {
        for (older, newer, limit) in [(500, 1, 0.1), (500, 900, 0.1), (500, 1, 5), (500, 900, 5)] as [(UInt64, UInt64, Double)] {
            let how = "\(older) ms, then \(newer) ms, limit \(limit) s"
            let (pedal, session) = try await connected()
            let same = await pedal.state.presetIndex
            func asked() async -> Int { await pedal.writes.filter { $0 == Writes.stateRequest }.count }
            func reads() async -> Int { await pedal.writes.filter { Frame.type(of: $0) == 137 }.count }
            func quiet() async throws { while await session.isBusy { try await Task.sleep(for: .milliseconds(5)) } }
            await pedal.setReplyDelay(older)
            let first = Task { try? await session.requestState(timeout: limit) }
            while await asked() < 1 { try await Task.sleep(for: .milliseconds(2)) }
            if limit < 1 { _ = await first.value }
            await pedal.setReplyDelay(20); await pressed(pedal, same); await pedal.setReplyDelay(newer)   // only the answer is late
            while await asked() < 2 { try await Task.sleep(for: .milliseconds(2)) }
            await pedal.setReplyDelay(30)
            let end = Date() + 5
            while await asked() < 3, Date() < end {   // an effect that is off is asked for again and again until both are in
                await session.readFXParams([.pre1]); try await Task.sleep(for: .milliseconds(10))
            }
            await session.readFXParams([.pre1])   // and before the third answer
            var n = await reads(); XCTAssertEqual(n, 0, how)
            try await quiet()
            await session.setFX(.pre2, on: true); await session.readFXParams([.pre1, .pre2]); try await quiet()
            n = await reads(); XCTAssertEqual(n, 1, how)
            let bad = await pedal.bypassedReads; XCTAssertEqual(bad, 0, how)
            let questions = await asked(); XCTAssertEqual(questions, 3, how)
        }
    }
    /// The answer with the lists and one with only the state have the same type: each goes to its own question, in whatever
    /// order they come, or a Refresh would end with 64 presets without a name.
    func testTheListsGoToTheQuestionForTheLists() async throws {
        for (when, full, plain) in [("with the extra state question", 5, 360), ("with the extra state question", 600, 200), ("with a footswitch's state read", 5, 300), ("with a footswitch's state read", 300, 5)] as [(String, UInt64, UInt64)] {
            let what = "\(when), lists after \(full) ms, state after \(plain) ms", extra = when.contains("extra")
            let (pedal, session) = try await connected()
            let names = await pedal.state.presetNames, captures = await pedal.state.captureNames
            func asked() async -> Int { await pedal.writes.filter { $0 == Writes.stateRequest }.count }
            func quiet() async throws { while await session.isBusy { try await Task.sleep(for: .milliseconds(5)) } }
            if extra {
                await pedal.setReplyDelay(150); await pedal.holdStates(true)   // both asked before either is answered
                async let one = session.requestState(); async let two = session.requestState()
                try await wait("both questions") { await asked() >= 2 }
                await pedal.holdStates(false); await pedal.setReplyDelay(plain); _ = try await (one, two)
                try await wait("the extra question") { await asked() >= 3 }
            }
            await pedal.setReplyDelay(full)
            async let refresh = session.readAll()
            while await pedal.writes.filter({ $0 == Writes.metadataRequest }).count < 2 { try await Task.sleep(for: .milliseconds(2)) }
            if !extra {
                await pedal.setReplyDelay(1); await pressed(pedal, await pedal.state.presetIndex); await pedal.setReplyDelay(plain)
                while await asked() < 1 { try await Task.sleep(for: .milliseconds(2)) }
            }
            await session.readFXParams([.pre1])
            let (lists, _) = try await refresh
            XCTAssertEqual(lists.presetNames, names, what); XCTAssertEqual(Array(lists.captureNames.prefix(captures.count)), captures, what)
            try await quiet()
            await session.setFX(.pre2, on: true); await session.readFXParams([.pre2]); try await quiet()
            let bad = await pedal.bypassedReads, n = await pedal.writes.filter { Frame.type(of: $0) == 137 }.count
            XCTAssertEqual(bad, 0, what); XCTAssertGreaterThan(n, 0, "reading goes on, \(what)")
        }
    }
    /// Lists that aren't all there never take the place of the ones read before.
    func testIncompleteListsAreRefused() async throws {
        let cuts: [(String, @Sendable (inout DemoState) -> Void)] = [("presets", { $0.presetNames.removeLast() }), ("captures", { $0.captureNames.removeLast($0.captureNames.count - 24) }), ("IRs", { $0.irNames.removeLast($0.irNames.count - 4) })]
        for (what, cut) in cuts {
            let (pedal, session) = try await connected()
            let before = await pedal.state; _ = try await session.readAll()
            await pedal.mutate(cut)
            do { _ = try await session.readAll(); XCTFail("accepted without all \(what)") } catch TransportError.refused(let why) { XCTAssertTrue(why.contains("not complete")) }
            await pedal.mutate { $0 = before }
            _ = try await session.readAll()
        }
    }
    /// The state asked for once more is overdue itself, or crossed by another load: it is asked for again.
    func testTheStateAskedForOnceMoreCanBeLateToo() async throws {
        let (pedal, session) = try await connected()
        let same = await pedal.state.presetIndex
        func asked() async -> Int { await pedal.writes.filter { $0 == Writes.stateRequest }.count }
        await pedal.setReplyDelay(150)
        do { _ = try await session.requestState(timeout: 0.05); XCTFail("answered in time") } catch {}
        await pedal.setReplyDelay(300)
        let end = Date() + 5
        while await asked() < 2, Date() < end { try await Task.sleep(for: .milliseconds(2)) }
        await pedal.setReplyDelay(1); await pressed(pedal, same)
        while await asked() < 4, Date() < end { await session.readFXParams([.pre1]); try await Task.sleep(for: .milliseconds(10)) }
        while await session.isBusy { try await Task.sleep(for: .milliseconds(5)) }
        await session.readFXParams([.pre1]); while await session.isBusy { try await Task.sleep(for: .milliseconds(5)) }
        let n = await pedal.writes.filter { Frame.type(of: $0) == 137 }.count; XCTAssertEqual(n, 0)
        await session.setFX(.pre1, on: true); await session.readFXParams([.pre1])
        while await session.isBusy { try await Task.sleep(for: .milliseconds(5)) }
        let bad = await pedal.bypassedReads, once = await pedal.writes.filter { Frame.type(of: $0) == 137 }.count, questions = await asked()
        XCTAssertEqual(bad, 0); XCTAssertEqual(once, 1); XCTAssertEqual(questions, 4)
    }
    /// Nothing is read while one is overdue; once it is in and the state was asked for once more, reading goes on.
    func testEffectsAreReadAgainOnceTheOverdueStateIsIn() async throws {
        let (pedal, session) = try await connected()
        await pedal.setReplyDelay(300)
        do { _ = try await session.requestState(timeout: 0.1); XCTFail("answered in time") } catch {}
        await session.readFXParams([.pre1])
        while await session.fxReads.pending != nil { await Task.yield() }
        var n = await pedal.writes.filter { Frame.type(of: $0) == 137 }.count; XCTAssertEqual(n, 0, "overdue")
        await pedal.setReplyDelay(1)
        try await Task.sleep(for: .milliseconds(500))
        await session.readFXParams([.pre1])
        while await session.isBusy { try await Task.sleep(for: .milliseconds(5)) }
        n = await pedal.writes.filter { Frame.type(of: $0) == 137 }.count; XCTAssertEqual(n, 1)
    }
    /// Switched on here; before that write is through, the pedal says off, or loads another preset.
    func testAnEnableThatEndsAfterNewerNewsDoesNotAllowARead() async throws {
        for load in [false, true] {
            let (pedal, session) = try await connected(), write = HeldWrite()
            while await session.isBusy { try await Task.sleep(for: .milliseconds(5)) }
            await pedal.setWriteGate { if Frame.type(of: $0) == 31 { await write.pass() } }
            async let on: Bool = session.setFX(.pre2, on: true)
            try await wait("the write") { await write.arrived }
            var h = FakePedal.Hooks(); h.dropStateReads = true; await pedal.setHooks(h)
            if load {
                let seen = Seen(), listening = Task { for await e in session.events { if case .presetChangedOnDevice = e { await seen.mark(); return } } }
                await pressed(pedal, 5); try await wait("the new preset") { await seen.yes }; listening.cancel()
            } else { try await switchedThere(pedal, session, .pre2, on: false) }
            await write.open()
            await on
            await pedal.mutate { $0.fxOn[.pre2] = false }
            await session.readFXParams([.pre2])
            while await session.fxReads.pending != nil { try await Task.sleep(for: .milliseconds(5)) }
            let bad = await pedal.bypassedReads; XCTAssertEqual(bad, 0, load ? "a load" : "a switch")
        }
    }
    private func quiet(_ session: Session) async throws { while await session.isBusy { try await Task.sleep(for: .milliseconds(5)) } }
    private func reads(_ pedal: FakePedal) async -> Int { await pedal.writes.filter { Frame.type(of: $0) == 137 }.count }
    /// An assignment makes the pedal load the preset as it is stored: an effect that was only switched on live is off then. It
    /// is not read, neither behind the assignment, nor before the new state is in, nor when the pedal says nothing about it.
    func testAFootswitchAssignmentIsALoadForTheEffects() async throws {
        for silent in [false, true] {
            let (pedal, session) = try await connected()
            await session.setFX(.pre2, on: true); await session.readFXParams([.pre2]); try await quiet(session)
            var n = await reads(pedal), bad = await pedal.bypassedReads; XCTAssertEqual(n, 1); XCTAssertEqual(bad, 0)
            var h = FakePedal.Hooks(); h.stallCabReads = true; h.silentAssignment = silent; await pedal.setHooks(h); await pedal.setReplyDelay(150)
            await session.refreshCab(slot: 1)
            let assigning = Task { try? await session.assignFootswitch(slot: .iib, presetIndex: 12) }; try await wait("the assignment, queued") { await !session.waiting.isEmpty }
            await session.readFXParams([.pre2])   // waits behind the assignment
            h.stallCabReads = false; await pedal.setHooks(h)
            let end = Date() + 3; while await pedal.state.footswitch[.iib] != 12, Date() < end { try await Task.sleep(for: .milliseconds(2)) }
            for _ in 0..<40 { await session.readFXParams([.pre2]); try await Task.sleep(for: .milliseconds(5)) }
            let answer = await assigning.value; XCTAssertEqual(answer?.footswitch[.iib], 12, "what the pedal has, also without its word, silent \(silent)"); try await quiet(session)
            await session.readFXParams([.pre2, .pre1]); try await quiet(session)
            n = await reads(pedal); bad = await pedal.bypassedReads
            XCTAssertEqual(bad, 0, "silent \(silent)"); XCTAssertEqual(n, 2, "what is on in the stored preset is read again, silent \(silent)")
        }
    }
    /// A state question the link refused is not awaited: effects are read again without a new connection.
    func testARefusedStateQuestionIsNotAwaited() async throws {
        for ownToo in [false, true] {
            let (pedal, session) = try await connected()
            func read() async throws { await session.readFXParams([.pre1]); while await session.fxReads.pending != nil { try await Task.sleep(for: .milliseconds(2)) } }
            var h = FakePedal.Hooks(); h.stateWrites = .refused; await pedal.setHooks(h)
            do { _ = try await session.requestState(); XCTFail("answered") } catch {}
            if ownToo {   // the session's own question is refused as well: the next one that comes through will do
                try await Task.sleep(for: Session.stateRetry + .milliseconds(150)); try await read()
                let none = await reads(pedal); XCTAssertEqual(none, 0, "nothing came through yet")
                await pedal.setHooks(.init()); _ = try await session.requestState()
            } else { await pedal.setHooks(.init()) }
            let end = Date() + 3; while await reads(pedal) == 0, Date() < end { try await read(); try await Task.sleep(for: .milliseconds(20)) }
            let n = await reads(pedal), bad = await pedal.bypassedReads; XCTAssertEqual(n, 1, "own too \(ownToo)"); XCTAssertEqual(bad, 0)
        }
    }
    /// An answer that never comes: effect values stay unread, and the session says so, once; also when they are read again.
    func testALostAnswerIsTold() async throws {
        let pedal = FakePedal(), session = Session(transport: pedal, doubtPatience: .milliseconds(1500))
        let told = Told(), listening = Task { for await e in session.events { if case .effectReadsStopped(let s) = e { await told.add(s) } } }
        _ = try await session.connect(); var h = FakePedal.Hooks(); h.dropStateReads = true; await pedal.setHooks(h)
        do { _ = try await session.requestState(timeout: 0.05); XCTFail("answered") } catch {}
        try await Task.sleep(for: .milliseconds(60)); let early = await told.all; XCTAssertEqual(early, [], "it may only be late")
        let end = Date() + 5; while await told.all.isEmpty, Date() < end { try await Task.sleep(for: .milliseconds(5)) }
        await pedal.setHooks(.init()); _ = try await session.requestState(); try await Task.sleep(for: .milliseconds(300))
        let once = await told.all, n = await reads(pedal); XCTAssertEqual(once, [true]); XCTAssertEqual(n, 0)
        await pedal.notifyAsPedal(type: 2, body: StateEncoder.dump(await pedal.state, withLists: false))   // it comes after all
        while await told.all.count < 2, Date() < end + 5 { try await Task.sleep(for: .milliseconds(5)) }
        let both = await told.all; XCTAssertEqual(both, [true, false]); await session.disconnect(); listening.cancel()
    }
    private actor Told { var all: [Bool] = []; func add(_ b: Bool) { all.append(b) } }
    func testTheNoteOfAnEffectThatCannotBeRead() {
        var b = FXSlotState(model: Models.byId("1B", in: "pre1"), on: true); XCTAssertNotNil(b.model)
        XCTAssertEqual(b.readNote(stopped: true), FXSlotState.stoppedNote); XCTAssertEqual(b.readNote(stopped: false), b.readNote)
        b.on = false; XCTAssertEqual(b.readNote(stopped: true), b.readNote, "an effect that is off is never read")
        b.on = true; b.applyRead([0.5, 0.5, 0.5], preset: 0); XCTAssertNil(b.readNote(stopped: true), "its values are known")
    }
    /// The link said it failed, and the pedal got it all the same: that answer is from before the same preset was loaded again.
    func testTheAnswerToARefusedQuestionAllowsNoRead() async throws {
        for (old, new) in [(300, 1), (150, 400)] as [(UInt64, UInt64)] {
            let (pedal, session) = try await connected(); let same = await pedal.state.presetIndex
            var h = FakePedal.Hooks(); h.stateWrites = .delivered; await pedal.setHooks(h); await pedal.setReplyDelay(old)
            let asking = Task { try? await session.requestState() }
            while await pedal.writes.filter({ $0 == Writes.stateRequest }).isEmpty { await Task.yield() }
            await pedal.setHooks(.init()); await pedal.setReplyDelay(5); await pressed(pedal, same); await pedal.setReplyDelay(new); _ = await asking.value
            for _ in 0..<120 { await session.readFXParams([.pre1]); try await Task.sleep(for: .milliseconds(8)) }
            let bad = await pedal.bypassedReads; XCTAssertEqual(bad, 0, "\(old), \(new)")
        }
    }
    /// And an effect that is on is still read: right after the pedal or the editor switched it on, and after a preset change.
    func testAnEffectThatIsOnIsStillRead() async throws {
        let (pedal, session) = try await connected()
        func read(_ slot: Slot, _ n: Int, _ what: String) async throws {
            await session.readFXParams([slot])
            while await session.isBusy { try await Task.sleep(for: .milliseconds(5)) }
            let sent = await pedal.writes.filter { $0 == Writes.fxParamRefresh(slot) }.count; XCTAssertEqual(sent, n, what)
        }
        try await read(.pre1, 1, "after connecting")
        await pedal.setReplyDelay(100)
        async let state = session.requestState()   // asked before the switch, so its "off" is not news
        while await pedal.writes.last != Writes.stateRequest { await Task.yield() }
        await pedal.setReplyDelay(1)
        await session.setFX(.pre2, on: true); _ = try await state
        try await read(.pre2, 1, "switched on here")
        await pedal.mutate { $0.fxOn[.post1] = true }
        try await switchedThere(pedal, session, .post1, on: true)
        try await read(.post1, 1, "switched on on the pedal")
        _ = try await session.selectPreset(index: 5); try await read(.pre1, 2, "after a preset change here")
        await pedal.mutate { $0.presetIndex = 7 }
        await pedal.notifyAsPedal(type: 29, body: ProtoWriter().int(1, 1).int(4, 7).build())
        while await pedal.writes.last != Writes.stateRequest { await Task.yield() }
        while await session.isBusy { try await Task.sleep(for: .milliseconds(5)) }
        try await read(.pre1, 3, "after one on the pedal")
        _ = try await session.selectPreset(index: 5); try await read(.pre1, 4, "and back")
        _ = try await session.assignFootswitch(slot: .ia, presetIndex: 5); try await read(.pre1, 5, "after a footswitch assignment")
        _ = try await session.request(PresetMove.frame(from: 5, to: 9), label: "move", expecting: PresetMove.reply); _ = try await session.requestState(); try await read(.pre1, 6, "after it was moved")
        _ = try await session.deletePreset(index: 30); try await read(.pre1, 7, "after another preset was emptied")
        let loaded = try await session.requestState().presetIndex
        _ = try await session.deletePreset(index: loaded); try await read(.pre1, 7, "the loaded one was emptied: not before its state is in")
        let bad = await pedal.bypassedReads; XCTAssertEqual(bad, 0)
    }

    func testAnEditWhoseWriteFailsIsCounted() async throws {
        let pedal = FakePedal(); await pedal.setReplyDelay(1)
        let session = Session(transport: pedal); _ = try await session.connect()
        var h = FakePedal.Hooks(); h.failEdits = true; await pedal.setHooks(h)
        await session.setGateReduction(percent: 40)
        let unsent = await session.unsentEdits; XCTAssertEqual(unsent, 1)
    }

    func testWaitingEditsDoNotLandOnAnotherPreset() async throws {
        let pedal = FakePedal()
        await pedal.setReplyDelay(1)
        let session = Session(transport: pedal)
        _ = try await session.connect()
        while await session.isBusy { try await Task.sleep(for: .milliseconds(5)) }
        let first = HeldWrite(); await pedal.setWriteGate { if Frame.type(of: $0) == 26 { await first.pass() } }
        func unsent(_ n: Int) async throws { let end = Date() + 8; while await session.unsentEdits < n, Date() < end { try await Task.sleep(for: .milliseconds(2)) } }
        async let gain: Bool = session.setAmp(.gain, 100)      // on its way when the footswitch is pressed
        while await !first.arrived { try await Task.sleep(for: .milliseconds(2)) }
        async let gate: Bool = session.setGateReduction(percent: 70)
        async let effect: Bool = session.setFX(.pre1, on: false)
        try await Task.sleep(for: .milliseconds(40))           // into the queue; one that comes later is refused, and counted too
        await pedal.mutate { $0.presetIndex = 5 }
        await pedal.notifyAsPedal(type: 29, body: ProtoWriter().int(1, 1).int(4, 5).build())
        try await unsent(2)                                    // the report is in: the two that waited are dropped
        async let late: Bool = session.setGate(on: false)      // made before the editor has read the new preset
        try await unsent(3); await first.open()
        _ = await (gain, gate, effect, late)
        while await session.isBusy { try await Task.sleep(for: .milliseconds(5)) }
        let sent = await pedal.writes.compactMap { Frame.type(of: $0) }
        XCTAssertFalse(sent.contains(31), "neither the effect nor the gate switch")
        XCTAssertEqual(sent.filter { $0 == 26 }.count, 1, "only the one already on its way")
        XCTAssertTrue(sent.contains(30), "the change is acknowledged")
        let unsent = await session.unsentEdits
        XCTAssertEqual(unsent, 3, "and counted, so apply_tone doesn't report success")
        // Once the new preset has been read, edits go out again.
        _ = try await session.requestState()
        await session.setGateReduction(percent: 30)
        let last = await pedal.writes.last
        XCTAssertEqual(last, Writes.gateReduction(percent: 30))
    }
}
