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
}
