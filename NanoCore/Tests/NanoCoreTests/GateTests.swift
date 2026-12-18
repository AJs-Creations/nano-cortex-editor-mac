import XCTest
@testable import NanoCore

/// The gate value as the pedal holds it (state field 53, type-26 control 11). The official app writes values outside the
/// range we show as 0–100 % (it wrote 53–82, our range is 108–208); those keep their raw value and never show a percentage.
final class GateTests: XCTestCase {
    private func dump(field53: Float?) -> StateDump {
        var w = ProtoWriter().int(1, 1).int(13, 4)
        if let field53 { w = w.float32(53, field53) }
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

    /// Protobuf leaves a zero out, so a missing field is 0: never "nothing new, keep what was shown".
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
