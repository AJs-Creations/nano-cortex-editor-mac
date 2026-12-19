import XCTest
@testable import NanoCore

/// The answer to a save can be there before the Bluetooth write is reported as done, or reported as failed: the pedal has confirmed it.
final class EarlyAnswerTests: XCTestCase {
    /// Reports every save's write late, and as failed on request; its answer is on its way by then.
    private actor LateReport: NanoTransport {
        let pedal = FakePedal(remembersPresets: true); let fails: Bool; private(set) var reported = false
        init(fails: Bool) { self.fails = fails }
        nonisolated func subscribe() -> AsyncStream<[UInt8]> { pedal.subscribe() }
        func write(_ bytes: [UInt8]) async throws {
            try await pedal.write(bytes)
            guard Frame.type(of: bytes) == 3 else { return }
            while await pedal.repliesInFlight > 0 { try await Task.sleep(for: .milliseconds(2)) }
            try await Task.sleep(for: .milliseconds(100)); reported = true
            if fails { throw TransportError.notConnected }
        }
        func disconnect() async { await pedal.disconnect() }
    }
    func testASaveAnsweredBeforeItsWriteIsReportedIsConfirmed() async throws {
        for fails in [false, true] {
            let link = LateReport(fails: fails), session = Session(transport: link); _ = try await session.connect()
            let ok = try await session.save(index: 4, name: "Kept name"); XCTAssertTrue(ok, "write reported \(fails ? "failed" : "late")")
            let reported = await link.reported, name = await link.pedal.state.presetNames[4]
            XCTAssertFalse(reported, "the answer was there first"); XCTAssertEqual(name, "Kept name"); await session.disconnect()
        }
    }
}
