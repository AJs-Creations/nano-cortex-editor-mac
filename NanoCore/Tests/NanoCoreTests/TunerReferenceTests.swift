// The tuner's reference pitch (A4 in Hz): the range, what a state dump's value becomes, the frame, and the fake pedal
// that keeps it as the real one does.
import XCTest
@testable import NanoCore

final class TunerReferenceTests: XCTestCase {
    func testAValueStaysInsideTheRange() {
        XCTAssertEqual(TunerReference.standard, 440)
        XCTAssertEqual(TunerReference.clamp(432), 432)
        XCTAssertEqual(TunerReference.clamp(400), 400)
        XCTAssertEqual(TunerReference.clamp(399), 400)
        XCTAssertEqual(TunerReference.clamp(480), 480)
        XCTAssertEqual(TunerReference.clamp(4400), 480)
        XCTAssertEqual(TunerReference.clamp(-3), 400)
    }

    func testWhatTheStateDumpReports() {
        XCTAssertEqual(TunerReference.reported(440), 440)
        XCTAssertEqual(TunerReference.reported(432), 432)
        XCTAssertEqual(TunerReference.reported(441.6), 442, "whole hertz")
        XCTAssertEqual(TunerReference.reported(390), 400, "what the editor would send")
        XCTAssertEqual(TunerReference.reported(1e30), 480)
        XCTAssertNil(TunerReference.reported(0), "no frequency: the value shown stays")
        XCTAssertNil(TunerReference.reported(-440))
        XCTAssertNil(TunerReference.reported(.nan))
        XCTAssertNil(TunerReference.reported(.infinity))
    }

    /// The recorded "Tuner on" carries 440 Hz (00 00 DC 43); another reference changes those four bytes and nothing else.
    func testTheFrameCarriesTheReference() throws {
        var expected = Fixtures.bytes(try XCTUnwrap(Recorded.electronWrites["Tuner on"]))
        XCTAssertEqual(Array(expected[5..<9]), [0x00, 0x00, 0xDC, 0x43])
        expected.replaceSubrange(5..<9, with: [0x00, 0x00, 0xD8, 0x43])   // 432.0 as a little-endian float
        XCTAssertEqual(Messages.tunerMode(on: true, baseFrequency: 432, live: true, muted: true), expected)
        let body = try XCTUnwrap(Frame.body(of: Messages.tunerMode(on: true, baseFrequency: 415, muted: false)))
        XCTAssertEqual(ProtoFields.parse(body).first(5)?.float32, 415)
    }

    func testTheFakePedalKeepsTheReference() async throws {
        let pedal = FakePedal(), session = Session(transport: pedal)
        _ = try await session.connect()
        let before = try await session.requestState()
        XCTAssertEqual(before.tunerReference, 440)

        await session.tuner(on: true, baseFrequency: 432)
        let open = try await session.requestState()
        XCTAssertEqual(open.tunerReference, 432)
        let on = await pedal.state.tunerOn
        XCTAssertTrue(on)

        await session.tuner(on: false)   // "off" names no frequency: the pedal keeps the last one
        let closed = try await session.requestState()
        XCTAssertEqual(closed.tunerReference, 432)
        await session.disconnect()
    }
}
