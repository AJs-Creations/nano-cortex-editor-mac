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
        XCTAssertEqual(sent, [1], "the save was reported as failed, so it doesn't go out later")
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
        var slow = FakePedal.Hooks(); slow.writeDelayMs = 150; await pedal.setHooks(slow)
        async let first: Void = session.setAmp(.gain, 100)      // on its way when the footswitch is pressed
        while await !session.isBusy { await Task.yield() }
        async let gate: Void = session.setGateReduction(percent: 70)
        async let effect: Void = session.setFX(.pre1, on: false)
        try await Task.sleep(for: .milliseconds(40))
        await pedal.mutate { $0.presetIndex = 5 }
        await pedal.notifyAsPedal(type: 29, body: ProtoWriter().int(1, 1).int(4, 5).build())
        try await Task.sleep(for: .milliseconds(40))
        async let late: Void = session.setGate(on: false)       // made before the editor has read the new preset
        _ = await (first, gate, effect, late)
        await pedal.setHooks(.init())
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
