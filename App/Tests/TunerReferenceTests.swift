// The tuner's reference pitch in the editor: read from the pedal, sent with every "tuner on", changed on the card.
import XCTest
import NanoCore

@MainActor
final class TunerReferenceTests: XCTestCase {
    private struct Sent: Equatable { var on: Bool, hz: Float?, muted: Bool }
    /// The tuner-mode frames (type 127) written since `from`, in order.
    private func tunerFrames(_ rig: StoreRig, since from: Int = 0) async -> [Sent] {
        await rig.pedal.writes.dropFirst(from).compactMap { bytes -> Sent? in
            guard Frame.type(of: bytes) == 127, let body = Frame.body(of: bytes) else { return nil }
            let f = ProtoFields.parse(body)
            return Sent(on: f.int(4) == 1, hz: f.first(5)?.float32, muted: f.int(7) == 1)
        }
    }
    private func frames(_ rig: StoreRig, since from: Int, _ n: Int, file: StaticString = #filePath, line: UInt = #line) async throws -> [Sent] {
        try await rig.until("\(n) tuner frames", file: file, line: line) { await self.tunerFrames(rig, since: from).count >= n }
        try await rig.settled(file: file, line: line)
        return await tunerFrames(rig, since: from)
    }

    func testTheTunerOpensWithThePedalsReference() async throws {
        try await StoreRig.with { rig in
            let s = rig.store
            XCTAssertEqual(s.tunerReference, 440, "the demo pedal's")
            await rig.pedal.mutate { $0.tunerReference = 442 }
            _ = await s.refreshState()
            XCTAssertEqual(s.tunerReference, 442)
            let from = await rig.sent()
            s.tuner(on: true)
            let sent = try await self.frames(rig, since: from, 1)
            XCTAssertEqual(sent, [Sent(on: true, hz: 442, muted: false)])
        }
    }

    func testAChangeGoesToThePedalAtOnceAndKeepsTheMute() async throws {
        try await StoreRig.with { rig in
            let s = rig.store, from = await rig.sent()
            s.tuner(on: true, muted: true)
            s.setTunerReference(432)
            var sent = try await self.frames(rig, since: from, 2)
            XCTAssertEqual(sent, [Sent(on: true, hz: 440, muted: true), Sent(on: true, hz: 432, muted: true)])
            XCTAssertEqual(s.tunerReference, 432); XCTAssertTrue(s.tunerMuted); XCTAssertTrue(s.tunerOn)
            let onPedal = await rig.pedal.state.tunerReference
            XCTAssertEqual(onPedal, 432)

            s.tuner(on: true, muted: false)   // the Mute output switch: the reference stays
            sent = try await self.frames(rig, since: from, 3)
            XCTAssertEqual(sent.last, Sent(on: true, hz: 432, muted: false))
            XCTAssertFalse(s.tunerMuted)
        }
    }

    func testAValueOutsideTheRangeIsKeptInside() async throws {
        try await StoreRig.with { rig in
            let s = rig.store, from = await rig.sent()
            s.tuner(on: true)
            s.setTunerReference(1000)
            var sent = try await self.frames(rig, since: from, 2)
            XCTAssertEqual(sent.last, Sent(on: true, hz: 480, muted: false)); XCTAssertEqual(s.tunerReference, 480)
            s.setTunerReference(999)   // 480 again: nothing to send
            s.setTunerReference(12)
            sent = try await self.frames(rig, since: from, 3)
            XCTAssertEqual(sent.map(\.hz), [440, 480, 400]); XCTAssertEqual(s.tunerReference, 400)
        }
    }

    func testWithTheTunerClosedItWaitsForTheNextOpen() async throws {
        try await StoreRig.with { rig in
            let s = rig.store, from = await rig.sent()
            s.setTunerReference(415)
            try await rig.settled()
            let none = await self.tunerFrames(rig, since: from)
            XCTAssertEqual(none, [], "nothing is sent for a tuner that is closed")
            XCTAssertEqual(s.tunerReference, 415); XCTAssertFalse(s.tunerOn)

            s.tuner(on: true, muted: true); s.tuner(on: false)
            let sent = try await self.frames(rig, since: from, 2)
            XCTAssertEqual(sent, [Sent(on: true, hz: 415, muted: true), Sent(on: false, hz: nil, muted: false)])
            XCTAssertFalse(s.tunerMuted, "a tuner that opens starts unmuted")
            _ = await s.refreshState()
            XCTAssertEqual(s.tunerReference, 415, "the pedal kept it")
        }
    }

    /// An answer from before the change must not put the field back while the tuner is open.
    func testAStateReadDoesNotTakeTheReferenceBackWhileTheTunerIsOpen() async throws {
        try await StoreRig.with { rig in
            let s = rig.store, from = await rig.sent()
            s.tuner(on: true); s.setTunerReference(432)
            _ = try await self.frames(rig, since: from, 2)
            await rig.pedal.mutate { $0.tunerReference = 450 }   // what an older answer would say
            _ = await s.refreshState()
            XCTAssertEqual(s.tunerReference, 432)
            s.tuner(on: false)
            _ = try await self.frames(rig, since: from, 3)
            _ = await s.refreshState()
            XCTAssertEqual(s.tunerReference, 450, "closed, the pedal's report counts again")
        }
    }
}
