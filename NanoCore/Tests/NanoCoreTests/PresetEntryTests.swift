// Which presets are free, by the pedal's own list, and that every entry keeps its place (DECISIONS #58).
import XCTest
@testable import NanoCore

final class PresetEntryTests: XCTestCase {
    private func entry(_ name: [UInt8], author: String = "demo", playing: Bool = true) -> [UInt8] {
        let w = ProtoWriter().bytes(1, name).message(4, ProtoWriter().string(1, author).string(2, author))
        return playing ? w.int(5, 0).int(6, 1).string(7, "Demo Capture").string(8, String(repeating: "ab", count: 32)).string(9, "412 V30").string(10, "412 V30/Dynamic 57/0").build() : w.build()
    }
    private let empty: [UInt8] = [0x0A, 0x00, 0x22, 0x04, 0x0A, 0x00, 0x12, 0x00]

    /// The same cases as in the Electron edition's test.
    func testOnlyTheEmptyEntryIsFree() {
        let used: [(String, [UInt8], String)] = [
            ("called Empty", entry(Array("Empty".utf8)), "Empty"),
            ("a name that can't be read", entry([0xFF, 0xFE, 0x41]), ""),
            ("an entry that can't be read", [0x0A, 0x7F, 0x41], ""),
            ("a name that is too long", entry(Array(repeating: 0x78, count: 130)), ""),
            ("emptied, then named", entry(Array("Reborn".utf8), author: "", playing: false), "Reborn"),
            ("empty but for one byte", empty + [0x80], ""),
            ("no name and no author, but it plays", entry([], author: ""), ""),
            ("the name is missing, not empty", [0x22, 0x04, 0x0A, 0x00, 0x12, 0x00], ""),
            ("nothing at all", [], ""),
        ]
        var w = ProtoWriter()
        for _ in 0..<25 { w = w.message(17, ProtoWriter().string(2, "C")) }
        for (_, bytes, _) in used { w = w.bytes(18, bytes) }
        w = w.bytes(18, empty).int(18, 7)   // the last one isn't even a message
        for _ in used.count + 2..<64 { w = w.bytes(18, entry(Array("Anchor".utf8))) }
        for _ in 0..<5 { w = w.message(19, ProtoWriter().string(1, "I")) }
        guard let m = Metadata.complete(w.build()) else { return XCTFail("the list is complete") }
        XCTAssertEqual(m.emptyPresets, [used.count])
        for (i, (what, _, name)) in used.enumerated() { XCTAssertEqual(m.presetNames[i], name, what) }
        XCTAssertEqual(m.presetNames[used.count + 1], ""); XCTAssertEqual(m.presetNames.count, 64)
        XCTAssertEqual(Set(m.presetNames[(used.count + 2)...]), ["Anchor"], "nothing moved up")
    }
    /// What fills up a list that is too short is not free either.
    func testWhatThePedalDidNotListIsNotFree() { XCTAssertEqual(Metadata.parse([]).emptyPresets, []) }
    func testAnUnreadableSlotKeepsItsPlace() {
        let m = Metadata.parse(ProtoWriter().int(17, 3).message(17, ProtoWriter().string(2, "Second")).int(19, 3).message(19, ProtoWriter().string(1, "Cab 2")).build())
        XCTAssertEqual(m.captureNames[1], "Second"); XCTAssertEqual(m.irNames[1], "Cab 2")
    }
    /// Seen on a real pedal: the entry of an empty preset, and the names of an old capture and cab when it is loaded.
    func testAnEmptyPresetMayStillNameItsOldCaptureAndCab() async throws {
        let pedal = FakePedal(remembersPresets: true); await pedal.letDeletesLeaveNames()
        let session = Session(transport: pedal); _ = try await session.connect()
        let before = try await session.selectPreset(index: 5), deleted = try await session.deletePreset(index: 5)
        XCTAssertTrue(deleted); XCTAssertFalse(before.captureName.isEmpty)
        let lists = try await session.requestMetadata(); XCTAssertTrue(lists.emptyPresets.contains(5)); XCTAssertEqual(lists.presetNames[5], "")
        _ = try await session.selectPreset(index: 0); let after = try await session.selectPreset(index: 5)
        XCTAssertNil(after.captureSlot); XCTAssertFalse(after.captureFromLibrary); XCTAssertEqual(after.cabSlot, 0); XCTAssertFalse(after.cabFromLibrary)
        XCTAssertEqual(after.captureName, before.captureName); XCTAssertEqual(after.irShortName, before.irShortName); XCTAssertEqual(after.cabMicAndPosition?.mic, before.cabMicAndPosition?.mic)
        let never = try await session.selectPreset(index: 40); XCTAssertEqual(never.captureName, "", "one that was never used")
    }
}
