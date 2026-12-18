import XCTest
import NanoCore
@testable import PedalTestKit

/// The owner's condition: after any run, however it ended, the pedal is as it was.
final class RestoreTests: XCTestCase {
    /// Where the fake pedal is not like the editors' idea of a real one, and the test says so: it answers a cab read with
    /// the loaded preset's cab whatever preset is named, and its state carries a made-up capture id.
    static let fakePedalSaysNo = ["not-loaded": ["cab read for preset 63 while 64 is loaded: those of the LOADED preset"],
                                  "capture-hash": ["not the hash in capture slot 2's details", "not the library's hash"]]

    func testEveryTestRunsAndPutsThePedalBack() async throws {
        for test in HardwareTest.all {
            let bench = Bench(); await bench.quick(); defer { bench.clean() }
            let before = await bench.image(), link = TestLink(bench.pedal)
            let result = try await bench.runner(link).run(test)
            XCTAssertNil(result.stopped, test.key)
            XCTAssertEqual(result.differences, [], test.key)
            XCTAssertTrue(result.restored, test.key)
            XCTAssertFalse(result.findings.isEmpty, test.key)
            XCTAssertEqual(result.findings.filter { $0.ok == false }.map(\.text), Self.fakePedalSaysNo[test.key] ?? [], test.key)
            let after = await bench.image()
            XCTAssertEqual(after, before, test.key)
            let bad = await bench.pedal.bypassedReads
            XCTAssertEqual(bad, 0, "\(test.key): never read an effect that is off")
            XCTAssertTrue(link.types.isSubset(of: [1, 3, 17, 26, 28, 29, 31, 50, 60, 62, 65, 67, 76, 94, 95, 99, 136, 137]), "\(test.key): \(link.types.sorted())")
            XCTAssertTrue(RunStore.unfinished(in: bench.root).isEmpty, test.key)
        }
    }

    func testAMuteThatWasOnStaysOn() async throws {
        var s = Bench.state(); s.muteOutputs = true; s.muteInput = true
        let bench = Bench(s); await bench.quick(); defer { bench.clean() }
        let before = await bench.image(), link = TestLink(bench.pedal)
        let result = try await bench.runner(link).run(HardwareTest.find("empty")!)
        XCTAssertTrue(result.restored)
        let after = await bench.image()
        XCTAssertEqual(after, before)
        XCTAssertFalse(link.types.contains(67), "already muted: no setting is written")
    }

    /// The link drops at write 1, 2, 3, … of the whole run, the restore included. `back`: the pedal answers again at
    /// once, and the same run puts it back; otherwise it stays away and a later `restore` does.
    /// The two long tests (1502 and 490 writes, mostly the same message over and over) take every 9th place here; set
    /// `KIT_EVERY_CUT=1` for all of them, as done before the kit goes near a pedal.
    private func cutEverywhere(_ test: HardwareTest, how: TestLink.Cut, back: Bool) async throws -> Int {
        let total: Int = try await {
            let bench = Bench(); await bench.quick(); defer { bench.clean() }
            let link = TestLink(bench.pedal)
            _ = try await bench.runner(link).run(test)
            return link.writes
        }()
        let step = total > 200 && ProcessInfo.processInfo.environment["KIT_EVERY_CUT"] == nil ? 9 : 1
        try await withThrowingTaskGroup(of: Void.self) { group in
            let lanes = 4
            for lane in 0..<lanes {
                group.addTask {
                    for n in stride(from: lane * step + 1, through: total, by: lanes * step) {
                        let bench = Bench(); await bench.quick(); defer { bench.clean() }
                        let before = await bench.image()
                        let link = TestLink(bench.pedal, cuts: [n], how: how, staysAway: !back)
                        let result = try await bench.runner(link).run(test)
                        let label = "\(test.key), cut at write \(n) of \(total) (\(how), back: \(back))"
                        if !back {
                            link.backInReach()
                            for run in RunStore.unfinished(in: bench.root) {
                                let again = try await bench.runner(link).resumeRestore(run)
                                XCTAssertTrue(again.restored, label)
                            }
                        } else { XCTAssertTrue(result.restored, "\(label): \(result.differences?.map(\.description) ?? bench.person.said.suffix(8))") }
                        let after = await bench.image()
                        XCTAssertEqual(after, before, label)
                        XCTAssertTrue(RunStore.unfinished(in: bench.root).isEmpty, label)
                        let bad = await bench.pedal.bypassedReads
                        XCTAssertEqual(bad, 0, label)
                    }
                }
            }
            try await group.waitForAll()
        }
        return total
    }
    private func cutEverywhere(how: TestLink.Cut, back: Bool) async throws {
        for test in HardwareTest.all {
            let start = Date(), n = try await cutEverywhere(test, how: how, back: back)
            print("KIT cut \(test.key): \(n) places, \(how), back \(back), \(String(format: "%.1f", Date().timeIntervalSince(start))) s")
        }
    }
    func testACutAtEveryWriteThatThePedalGot() async throws { try await cutEverywhere(how: .afterThePedalGotIt, back: true) }
    func testACutAtEveryWriteThatThePedalMissed() async throws { try await cutEverywhere(how: .beforeThePedalGotIt, back: true) }
    func testACutAtEveryWriteWithThePedalAwayAndALaterRestore() async throws { try await cutEverywhere(how: .afterThePedalGotIt, back: false) }
}
