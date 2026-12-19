import XCTest
@testable import NanoCore

/// Which answer may tell where the presets are after something that can change the list: one that was asked for after it.
/// Answers carry no number, so one from before it can come later (DECISIONS #59).
final class ListAnswerTests: XCTestCase {
    /// `given` questions have been given up before the change; their answers come while the list is asked for again, or never.
    private static func listAfter(_ change: (FakePedal, Session) async throws -> Void, given: Int, oldAnswersCome: Bool) async throws -> (read: Metadata, pedal: [String], asked: Int) {
        let pedal = FakePedal(remembersPresets: true), session = Session(transport: pedal); _ = try await session.connect()
        if !oldAnswersCome { await pedal.setListAnswer { _ in nil } }
        await pedal.setReplyDelay(500)
        for _ in 0..<given { do { _ = try await session.requestMetadata(timeout: 0.05); XCTFail("answered") } catch {} }
        await pedal.setListAnswer(nil); await pedal.setReplyDelay(1); try await change(pedal, session); await pedal.setReplyDelay(900)
        let from = await pedal.writes.count, read = try await session.requestMetadata(), names = await pedal.state.presetNames, asked = await pedal.writes.count - from
        await session.disconnect(); return (read, names, asked)
    }
    func testAListFromBeforeAChangeDoesNotCount() async throws {
        let changes: [(String, @Sendable (FakePedal, Session) async throws -> Void)] = [
            ("move", { _, s in _ = try await s.movePreset(from: 4, to: 24) }), ("rename", { _, s in _ = try await s.rename(index: 24, name: "Named here") }),
            ("save", { _, s in _ = try await s.save(index: 24, name: "Saved here") }), ("delete", { _, s in _ = try await s.deletePreset(index: 4) })]
        try await withThrowingTaskGroup(of: Void.self) { all in
            for (what, change) in changes { for (given, comes) in [(0, true), (1, true), (1, false), (2, true), (2, false)] { all.addTask {
                let r = try await Self.listAfter(change, given: given, oldAnswersCome: comes), how = "\(what), \(given) given up, \(comes ? "late" : "lost")"
                XCTAssertEqual(r.read.presetNames, r.pedal, how); XCTAssertEqual(r.read.emptyPresets, Set(r.pedal.indices.filter { r.pedal[$0].isEmpty }), how)
                if given == 0 { XCTAssertEqual(r.asked, 1, "\(how): the ordinary case asks once") }
            } } }
            try await all.waitForAll()
        }
    }
    /// The same for the state: it tells the number of the loaded preset and the assignments. `lost`: an answer to an earlier
    /// question never came, so the answers since count for one question less.
    func testAStateFromBeforeAShiftDoesNotCount() async throws {
        for lost in [false, true] { for deleting in [false, true] {
            let pedal = FakePedal(remembersPresets: true), session = Session(transport: pedal), what = "lost \(lost), \(deleting ? "delete" : "move")"; _ = try await session.connect()
            let loaded = try await session.selectPreset(index: 4); XCTAssertEqual(loaded.presetIndex, 4)
            if lost { await pedal.setStateAnswer { _ in nil }; do { _ = try await session.requestState(timeout: 0.05); XCTFail("answered") } catch {}; await pedal.setStateAnswer(nil) }
            await pedal.holdStates(true); let from = await pedal.writes.count
            let early = Task { try await session.requestState() }
            while await pedal.writes.count == from { try await Task.sleep(for: .milliseconds(2)) }
            await pedal.mutate { $0.amp[.gain] = 33 }   // what plays is something else after it
            if deleting { let ok = try await session.deletePreset(index: 4); XCTAssertTrue(ok) } else { let r = try await session.movePreset(from: 4, to: 24); XCTAssertTrue(r.confirms(from: 4, to: 24)) }
            let told = await session.footswitch; XCTAssertNil(told, "\(what): what the footswitches play is not known")
            let late = Task { try await session.requestState() }
            while await pedal.writes.count < from + 3 { try await Task.sleep(for: .milliseconds(2)) }
            await pedal.holdStates(false)
            let a = try await early.value, b = try await late.value, now = await pedal.state
            for (name, got) in [("asked before", a), ("asked after", b)] {
                XCTAssertEqual(got.presetIndex, now.presetIndex, "\(what), \(name)"); XCTAssertEqual(got.footswitch, now.footswitch, "\(what), \(name)"); XCTAssertEqual(got.gain, 33, "\(what), \(name)")
            }
            let after = await session.footswitch; XCTAssertEqual(after, now.footswitch, what); await session.disconnect()
        } }
    }
}
