import XCTest
import NanoCore
@testable import PedalTestKit

/// What the third safety review found, each as it could have happened.
final class ThirdReviewTests: XCTestCase {
    private static let changing: Set<UInt32> = [3, 26, 28, 29, 31, 50, 62, 67, 99, 136]
    private static func settled(_ p: FakePedal) async { while await p.repliesInFlight > 0 { await Task.yield() } }
    /// The owner turns the gate knob; with `quietly` the pedal's word of it gets lost.
    private static func turnTheGate(_ p: FakePedal, quietly: Bool = false) async {
        if quietly { await p.mutate { $0.gateReduction = 42; $0.gateFraction = nil; $0.dirty = true } } else { await p.turnOnPedal(.gateReduction, raw: 150); await settled(p) }
    }
    private static func kept(_ p: FakePedal) async -> Bool { let s = await p.state; return s.dirty && s.gateReduction == 42 && s.gateFraction == nil }

    // MARK: an edit by the owner is never lost unasked

    func testAnEditDuringTheLastQuestionsStaysAndNothingIsSent() async throws {
        for question in ["backup", "HP OUT", "May it"] { for quietly in [false, true] {
            let b = try await Bench.ready(); defer { b.clean() }
            let pedal = b.pedal, link = TestLink(pedal), person = Script(pedal), what = "\(question), quietly \(quietly)"
            person.also = { q in if q.contains(question) { await Self.turnTheGate(pedal, quietly: quietly) } }
            let r = try await b.run("empty", link, person)
            XCTAssertNotNil(r.stopped, what); XCTAssertTrue(link.types.isDisjoint(with: Self.changing), "\(what): \(link.types)")
            let stays = await Self.kept(pedal); XCTAssertTrue(stays, what); XCTAssertFalse(try b.open(), what)
        } }
    }
    /// The same at every packet from there to the first load: while only the mute is in question no preset is loaded, and the mute goes back.
    func testAnEditBeforeTheFirstLoadStays() async throws {
        let counted = try await Bench.ready(); defer { counted.clean() }
        let l = TestLink(counted.pedal), p = Script(counted.pedal), at = Lines()
        p.also = { [weak l] q in if q.contains("May it") { at.add("\(l?.packets.count ?? 0)") } }
        _ = try await counted.run("empty", l, p)
        let first = try XCTUnwrap(at.all.first.flatMap(Int.init)) + 1, load = l.packets.firstIndex { Frame.type(of: $0) == 29 }! + 1
        for n in first..<load { for quietly in [false, true] {
            let b = try await Bench.ready(); defer { b.clean() }
            let pedal = b.pedal, link = TestLink(pedal), person = Script(pedal), what = "packet \(n), quietly \(quietly)"; person.refuse = ["Drop them"]
            link.before = { i, _ in if i == n { await Self.turnTheGate(pedal, quietly: quietly) } }
            let r = try await b.run("empty", link, person)
            XCTAssertNotNil(r.stopped, what); XCTAssertFalse(link.types.contains(29), what)
            let stays = await Self.kept(pedal), muted = await pedal.state.muteOutputs; XCTAssertTrue(stays, what); XCTAssertFalse(muted, what); XCTAssertFalse(try b.open(), what)
        } }
    }
    /// The connection drops in the middle; before it is back the owner has loaded a preset of theirs and edited it.
    func testEditsTheKitDidNotMakeAreAskedAboutAfterAReconnect() async throws {
        let b = try await Bench.ready(); defer { b.clean() }
        let before = await b.image(), pedal = b.pedal, link = TestLink(pedal), person = Script(pedal); person.refuse = ["Drop them"]
        link.before = { [weak link] n, p in if link?.cutAt == nil, Frame.type(of: p) == 3 { link?.cutAt = n } }
        link.connecting = { n in guard n == 2 else { return }; try? await pedal.write(Messages.presetChange(index: 5)); await Self.settled(pedal); await Self.turnTheGate(pedal) }
        let r = try await b.run("empty", link, person), sent = link.packets.dropFirst(link.cutAt!)
        XCTAssertNil(r.differences); XCTAssertTrue(try b.open()); XCTAssertTrue(Set(sent.compactMap { Frame.type(of: $0) }).isDisjoint(with: Self.changing), person.said.text)
        let stays = await Self.kept(pedal), at = await pedal.state.presetIndex; XCTAssertTrue(stays); XCTAssertEqual(at, 5)
        XCTAssertTrue(person.asked.contains { $0.contains("Preset 6 is loaded and has unsaved edits") }, "\(person.asked)")
        // `restore` asks again, and goes on once they may go.
        let no = try await b.restore(TestLink(pedal), person); XCTAssertNil(no?.differences); let still = await Self.kept(pedal); XCTAssertTrue(still)
        person.refuse = []; let yes = try await b.restore(TestLink(pedal), person); XCTAssertEqual(yes?.restored, true, person.said.text)
        let after = await b.image(); XCTAssertEqual(after, before)
    }
    /// A knob turned while the kit works on a test preset: also an edit it did not make. Its own edits need no question.
    func testAKnobTurnedDuringTheTestIsAskedAboutAndTheKitsOwnEditsAreNot() async throws {
        for hand in [true, false] {
            let b = try await Bench.ready(); defer { b.clean() }
            let before = await b.image(), pedal = b.pedal, link = TestLink(pedal), person = Script(pedal), edits = Lines()
            link.before = { [weak link] n, p in
                guard Frame.type(of: p) == 26 else { return }
                edits.add(""); if edits.all.count == 3 { if hand { await Self.turnTheGate(pedal) } else { link?.cutAt = n } }
            }
            let r = try await b.run("off-effects", link, person)
            XCTAssertNotNil(r.stopped); XCTAssertTrue(r.restored, person.said.text); XCTAssertEqual(person.asked.contains { $0.contains("Drop them") }, hand)
            let after = await b.image(); XCTAssertEqual(after, before)
        }
    }

    /// A knob turned at any packet of a whole run, the way back included. Only a load or a save that is already on its way takes it along.
    func testAKnobTurnedAtAnyMomentIsNeverLostUnasked() async throws {
        let counted = try await Bench.ready(); defer { counted.clean() }
        let l = TestLink(counted.pedal); _ = try await counted.run("empty", l, Script(counted.pedal))
        for (i, packet) in l.packets.enumerated() where ![3, 29].contains(Frame.type(of: packet)!) {
            let b = try await Bench.ready(); defer { b.clean() }
            let pedal = b.pedal, link = TestLink(pedal), person = Script(pedal); person.refuse = ["Drop them", "your own changes"]
            link.before = { n, _ in if n == i + 1 { await Self.turnTheGate(pedal) } }
            _ = try await b.run("empty", link, person)
            let stays = await Self.kept(pedal); XCTAssertTrue(stays, "packet \(i + 1) of \(l.packets.count), \(KitMessage(packet)?.text ?? "")\n\(person.said.text)")
        }
    }

    // MARK: every answer of the read-only session by itself

    func testAnAnswerThatSaysNothingIsNotMadeGoodByAnother() async throws {
        let cases: [(String, UInt32, @Sendable ([UInt8]) -> [UInt8])] = [
            ("no details", 18, { _ in [] }), ("refused details", 18, { without(3, $0) }), ("details without a hash", 18, { without(9, $0) }), ("details without a record", 18, { without(11, $0) }), ("details cut short", 18, { Array($0.dropLast()) }),
            ("no library", 77, { _ in [] }), ("a library without captures", 77, { without(3, $0) }), ("a library without cabs", 77, { without(4, $0) }), ("a library cut short", 77, { Array($0.dropLast()) }),
            ("a capture without a hash", 77, { $0 + ProtoWriter().message(3, ProtoWriter().string(2, "x")).build() }),
        ]
        for (what, type, change) in cases {
            let b = await Bench(); defer { b.clean() }
            let link = TestLink(b.pedal); link.change = { $0 == type ? change($1) : $1 }
            let r = try await b.look(link); XCTAssertFalse(r.collected, "\(what)\n\(b.lines.text)"); XCTAssertFalse(r.passed, what)
        }
        // Nobody else has the hash: open, not wrong.
        let lists: [(String, @Sendable ([UInt8]) -> [UInt8])] = [("slot list", { b in without(17, b) + ProtoFields.parse(b)[17].compactMap(\.bytes).flatMap { ProtoWriter().bytes(17, without(1, $0)).build() } }),
                               ("preset list", { b in without(18, b) + ProtoFields.parse(b)[18].compactMap(\.bytes).flatMap { ProtoWriter().bytes(18, without(8, $0)).build() } })]
        for (what, change) in lists {
            let b = await Bench(); defer { b.clean() }
            let link = TestLink(b.pedal); link.change = { $0 == 2 && ProtoFields.parse($1)[18].count == 64 ? change($1) : $1 }
            let r = try await b.look(link); XCTAssertTrue(r.collected, b.lines.text); XCTAssertTrue(r.open.contains { $0.contains(what) }, "\(what): \(r.open)")
        }
    }
    func testTheDetailsAndTheLibraryAreReadTwice() async throws {
        for type in [UInt32(0), 18, 77] {
            let b = await Bench(); defer { b.clean() }
            let link = TestLink(b.pedal), seen = Lines()
            link.change = { if $0 == type { seen.add(""); if seen.all.count == 2 { return $1 + ProtoWriter().int(90, 1).build() } }; return $1 }
            let r = try await b.look(link)
            for t in [UInt32(17), 76] { XCTAssertEqual(link.packets.filter { Frame.type(of: $0) == t }.count, 2) }
            XCTAssertEqual(r.passed, type == 0, b.lines.text)
        }
    }
    /// Another hash is an answer too: the session reports it and is whole.
    func testHashesThatDifferAreReportedNotRefused() async throws {
        let b = await Bench(); defer { b.clean() }
        let link = TestLink(b.pedal); link.change = { $0 == 18 ? without(9, $1) + ProtoWriter().string(9, String(repeating: "f", count: 64)).build() : $1 }
        let r = try await b.look(link); XCTAssertTrue(r.passed, b.lines.text); XCTAssertTrue(b.lines.text.contains("NOT the hash in the details"), b.lines.text)
    }
    /// Without a capture and a cab from a slot, two of the answers are never asked for.
    func testACaptureAndACabFromASlotAreNeeded() async throws {
        for what in ["capture", "cab"] {
            var s = Bench.state(); if what == "cab" { s.cabSlot = 0 }
            let b = await Bench(s); defer { b.clean() }
            let link = TestLink(b.pedal)
            if what == "capture" { link.change = { $0 == 2 ? without(11, $1) + ProtoWriter().int(11, 6).build() : $1 } }   // position 6: straight from the library
            let r = try await b.look(link); XCTAssertFalse(r.passed, what); XCTAssertTrue(r.open.contains { $0.contains("both play from a slot") }, "\(what): \(r.open)\n\(b.lines.text)")
        }
    }
}

/// And what only the new code can say.
extension ThirdReviewTests {
    /// An approval is for one test on one build, and for putting that test's runs back.
    func testAnApprovalIsForOneTest() async throws {
        let b = try await Bench.ready(); defer { b.clean() }
        let build = try b.build(), before = await b.image(), only = Approval(build: build, test: "empty")
        for (test, approved) in HardwareTest.all.map({ ($0.key, only) }) + [("empty", Approval(build: "9.9.9", test: "empty")), ("empty", Approval(build: build, test: "gate"))] where test != "empty" || approved != only {
            let link = TestLink(b.pedal)
            do { _ = try await Trial(link, RunFolder(b.root), Script(b.pedal), reviewed: [approved], pace: 0).run(HardwareTest.find(test)!); XCTFail(test) } catch { XCTAssertTrue("\(error)".contains("not approved"), "\(error)") }
            XCTAssertEqual(link.connections, 0, test)
        }
        let r = try await Trial(TestLink(b.pedal), RunFolder(b.root), Script(b.pedal), reviewed: [only], pace: 0).run(HardwareTest.find("empty")!)
        XCTAssertTrue(r.passed && r.restored); let after = await b.image(); XCTAssertEqual(after, before)

        for test in ["empty", "expression"] {
            let (c, link) = try await Bench.cutOff(test); defer { c.clean() }
            let approved: Set<Approval> = [Approval(build: try c.build(), test: "empty")]
            do { let r = try await Trial(link, RunFolder(c.root), Script(c.pedal), reviewed: approved, pace: 0).restore(); XCTAssertEqual(test, "empty"); XCTAssertEqual(r?.restored, true) } catch { XCTAssertEqual(test, "expression", "\(error)") }
        }
        XCTAssertTrue(Reviewed.tests.isEmpty, "nothing is approved yet")
    }
}
