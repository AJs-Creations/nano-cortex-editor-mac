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

    // MARK: Right after a delete (firmware 2.3.0, hardware 2026-12-23; all names here are made up)

    /// The fields a delete left in the entries of two presets: 139 bytes, the empty entry and then 7–10, without the slots (5, 6).
    private func deleted(_ extra: (ProtoWriter) -> ProtoWriter = { $0 }) -> [UInt8] {
        empty + extra(ProtoWriter().string(7, "Demo Capture 001").string(8, String(repeating: "ab", count: 32)).string(9, "412 Example Cab").string(10, "412 Example Cab/Dynamic 57/2")).build()
    }
    private func list(_ entries: [[UInt8]]) -> Metadata? {
        var w = ProtoWriter()
        for _ in 0..<25 { w = w.message(17, ProtoWriter().string(2, "C")) }
        for e in entries { w = w.bytes(18, e) }
        for _ in 0..<5 { w = w.message(19, ProtoWriter().string(1, "I")) }
        return Metadata.complete(w.build())
    }
    /// The list of that day: 29 used, 33 with the plain empty entry, 2 just deleted.
    func testAJustDeletedPresetIsFreeThoughItsEntryNamesOldThings() {
        XCTAssertEqual(deleted().count, 139, "as long as on the pedal")
        let used = entry(Array("In use".utf8))
        let entries = Array(repeating: used, count: 27) + Array(repeating: empty, count: 32) + [deleted(), deleted(), entry(Array("Empty".utf8), author: ""), used, empty]
        guard let m = list(entries) else { return XCTFail("the list is complete") }
        XCTAssertEqual(m.emptyPresets, Set(27...60).union([63])); XCTAssertEqual(m.presetNames.count - m.emptyPresets.count, 29)
        XCTAssertEqual(m.presetNames[59], ""); XCTAssertEqual(m.presetNames[61], "Empty")
        // Only a capture, or only a cab, before the delete.
        let capture = empty + ProtoWriter().string(7, "Demo").string(8, String(repeating: "0f", count: 32)).build(), cab = empty + ProtoWriter().string(9, "412").string(10, "412/Dynamic 57/0").build()
        for e in [capture, cab] { XCTAssertTrue(Metadata.isEmptyPresetEntryBytes(e)) }
    }
    /// One thing that a deleted preset doesn't have, or that can't be read, and it counts as used.
    func testAnythingElseBesideTheOldNamesIsInUse() {
        let none = Int32(-1)
        let tail = Array(deleted().dropFirst(empty.count))
        let used: [(String, [UInt8])] = [
            ("called Empty, with the old names", ProtoWriter().string(1, "Empty").message(4, ProtoWriter().string(1, "").string(2, "")).build() + tail),
            ("a space as its name", ProtoWriter().string(1, " ").message(4, ProtoWriter().string(1, "").string(2, "")).build() + tail),
            ("an author", ProtoWriter().string(1, "").message(4, ProtoWriter().string(1, "demo").string(2, "demo")).build() + tail),
            ("a capture slot, the first", deleted { $0.int(5, 0) }), ("a cab slot", deleted { $0.int(6, 1) }),
            ("both straight from the library", deleted { $0.int32(5, none).int32(6, none) }),
            ("the slots where the pedal puts them", empty + ProtoWriter().int(5, 0).int(6, 1).build() + tail),
            ("a second name", deleted { $0.string(1, "Named") }), ("a field nobody knows", deleted { $0.int(11, 1) }),
            ("a cut entry", Array(deleted().dropLast())), ("one byte more", deleted() + [0x80]),
            ("a number for a name", empty + ProtoWriter().int(7, 1).string(8, String(repeating: "ab", count: 32)).build()),
            ("the same field twice", empty + [0x3A, 0x00, 0x3A, 0x00]), ("not in order", empty + [0x42, 0x00, 0x3A, 0x00]),
            ("a text that can't be read", empty + [0x3A, 0x01, 0xFF]),
            ("the name is missing, not empty", Array(empty.dropFirst(2)) + tail),
            ("a used one without a name", entry([], author: "")),
        ]
        for (what, bytes) in used { XCTAssertFalse(Metadata.isEmptyPresetEntryBytes(bytes), what) }
        XCTAssertEqual(list(used.map(\.1) + Array(repeating: deleted(), count: 64 - used.count))?.emptyPresets, Set(used.count..<64))
    }
    /// What the rule rests on, in a real pedal's list: every preset in use that names a capture or a cab also says which slots
    /// they are in, slot 1 (a zero) too. The one without either has only its name.
    func testEveryUsedPresetOfARealPedalNamesItsSlots() {
        let entries = ProtoFields.parse(Fixtures.base64(Recorded.metadataDump))[18].compactMap(\.bytes).map { ($0, ProtoFields.parse($0)) }
        let used = entries.filter { $0.1.string(1)?.isEmpty == false }; XCTAssertGreaterThan(used.count, 20)
        for (bytes, _) in used { XCTAssertFalse(Metadata.isEmptyPresetEntryBytes(bytes)) }
        let playing = used.map(\.1).filter { f in (7...10).contains { !f[$0].isEmpty } }; XCTAssertEqual(playing.count, used.count - 1)
        for f in playing { XCTAssertNotNil(f.int(5)); XCTAssertNotNil(f.int(6)) }
        XCTAssertTrue(used.contains { $0.1.int(5) == 0 }, "a zero is written out")
    }
    func testTheFakePedalDeletesLikeThat() async throws {
        let pedal = FakePedal(remembersPresets: true); await pedal.letDeletesLeaveNames(inList: true)
        let session = Session(transport: pedal); _ = try await session.connect()
        let ok = try await session.deletePreset(index: 5); XCTAssertTrue(ok)
        let state = await pedal.state, leftover = DemoState.Leftover(capture: "Demo Capture 001", hash: String(repeating: "ab", count: 32), cab: "412 Example Cab", cabFull: "412 Example Cab/Dynamic 57/2")
        var gone = state.emptied(); gone.leftover = leftover; gone.leftoverInList = true
        XCTAssertEqual(StateEncoder.presetEntry("", gone).build(), deleted(), "the fields of the pedal's own entry")
        let lists = try await session.requestMetadata(); XCTAssertTrue(lists.emptyPresets.contains(5)); XCTAssertEqual(lists.presetNames.count - lists.emptyPresets.count, 23)
    }
}
