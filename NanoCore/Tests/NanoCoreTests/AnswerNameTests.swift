import XCTest
@testable import NanoCore

/// An answer that names no preset, or another one, is not a yes (DECISIONS #60).
final class AnswerNameTests: XCTestCase {
    func testOnlyAnAnswerThatNamesThePresetIsAYes() async throws {
        func body(_ fields: (Int, UInt64)...) -> [UInt8] { fields.reduce(ProtoWriter().int(1, 6)) { $0.int($1.0, $1.1) }.build() }
        let acts: [(String, UInt32, UInt32, @Sendable (Session) async throws -> Bool)] = [
            ("save", 3, 4, { try await $0.save(index: 0, name: "Some name") }), ("delete", 50, 51, { try await $0.deletePreset(index: 0) }),
            ("rename", 111, 112, { try await $0.rename(index: 0, name: "Some name") })]
        for (what, request, reply, act) in acts {
            for (answer, yes) in [(body((3, 0), (4, 1)), true), (body((4, 1)), false), (body((3, 6), (4, 1)), false), (body((3, 0), (4, 0)), false), (body((3, 0)), false)] {
                let pedal = FakePedal(), session = Session(transport: pedal); _ = try await session.connect(); await pedal.setOddAnswer(to: request, answer, type: reply, done: false)
                let said = (try? await act(session)) == true; XCTAssertEqual(said, yes, "\(what) \(answer)"); await session.disconnect()
            }
        }
    }
}
