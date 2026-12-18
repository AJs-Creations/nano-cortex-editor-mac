import XCTest
import NanoCore
@testable import PedalTestKit

/// What the second safety review found, each as it could have happened.
final class SecondReviewTests: XCTestCase {
    private static let changing: Set<UInt32> = [3, 26, 28, 29, 31, 50, 62, 67, 99, 136]
    private func json(_ run: Run, _ change: (inout [String: Any]) -> Void) throws {
        var o = try JSONSerialization.jsonObject(with: Data(contentsOf: run.url("run.json"))) as! [String: Any]
        change(&o); try JSONSerialization.data(withJSONObject: o).write(to: run.url("run.json"))
    }
    private func open(_ b: Bench) throws -> Run { try RunFolder(b.root).runs().first { try $0.record().isOpen }! }

    // MARK: 1, the lock

    func testRestoreWritesOnlyOnAReviewedFirmware() async throws {
        let (b, _) = try await Bench.cutOff(); defer { b.clean() }
        let before = await b.image()
        for reviewed in [[], Bench.approved("9.9.9")] {
            let link = TestLink(b.pedal)
            do { _ = try await Trial(link, RunFolder(b.root), Script(b.pedal), reviewed: reviewed, pace: 0).restore(); XCTFail("restored") } catch {}
            XCTAssertEqual(link.connections, 0)
        }
        let after = await b.image(); XCTAssertEqual(after, before); XCTAssertTrue(try b.open())
    }
    /// A folder that says it changed something, but is not from a writing test.
    func testOnlyAWritingTestsRunIsPutBack() async throws {
        let b = try await Bench.ready(); defer { b.clean() }
        let run = try RunFolder(b.root).runs()[0], digest = try run.digest("snapshot.json")
        for what in ["look", "something"] {
            try json(run) { $0["finished"] = false; $0["phase"] = "changing"; $0["what"] = what; $0["changes"] = ["before": digest, "names": [String: String](), "saved": [], "assigned": [], "loaded": false, "edited": []] as [String: Any] }
            let link = TestLink(b.pedal)
            do { _ = try await b.restore(link, Script(b.pedal)); XCTFail(what) } catch {}
            XCTAssertTrue(link.types.isDisjoint(with: Self.changing), "\(what): \(link.types)")
        }
    }

    // MARK: 2, the owner's work under the kit's name

    func testAPresetEditedUnderTheKitsNameIsAskedAboutByNumberAndName() async throws {
        let (b, _) = try await Bench.cutOff(); defer { b.clean() }
        let names = await b.pedal.state.presetNames, i = names.firstIndex { $0.hasPrefix("KIT ") }!
        for p in [Messages.presetChange(index: i), Writes.amp(.gain, 199), Writes.save(index: i, name: names[i]), Messages.presetChange(index: 1)] { try await b.pedal.write(p) }
        while await b.pedal.repliesInFlight > 0 { await Task.yield() }
        let mine = await b.pedal.storedPresets()[i], link = TestLink(b.pedal), person = Script(b.pedal); person.refuse = ["Empty preset \(i + 1) ", "your own changes"]
        let r = try await b.restore(link, person)
        XCTAssertTrue(person.asked.contains { $0.contains("preset \(i + 1) ") && $0.contains(names[i]) }, "\(person.asked)")
        XCTAssertFalse(link.packets.contains(KitMessage.empty(preset: i).bytes)); XCTAssertEqual(r?.restored, false)
        let now = await b.pedal.storedPresets()[i]; XCTAssertEqual(now, mine)
    }
    /// The same while the kit is away in the middle of a test: it neither saves over it nor empties it unasked.
    func testAPresetEditedWhileTheLinkWasDownIsNotSavedOver() async throws {
        let b = try await Bench.ready(); defer { b.clean() }
        let pedal = b.pedal, link = TestLink(pedal), person = Script(pedal), edited = Lines(); person.refuse = ["Empty preset "]
        link.connecting = { n in
            guard n == 2 else { return }
            let names = await pedal.state.presetNames, i = names.firstIndex { $0.hasPrefix("KIT ") }!, back = await pedal.state.presetIndex
            for p in [Messages.presetChange(index: i), Writes.amp(.gain, 199), Writes.save(index: i, name: names[i]), Messages.presetChange(index: back)] { try? await pedal.write(p) }
            while await pedal.repliesInFlight > 0 { await Task.yield() }
            edited.add("\(i)"); edited.add(Hex.text(await pedal.storedPresets()[i]))
        }
        let r = try await b.run("timing", link, person)
        let i = try XCTUnwrap(Int(edited.all[0])), now = await pedal.storedPresets()[i]
        XCTAssertEqual(Hex.text(now), edited.all[1], person.said.text); XCTAssertNotNil(r.stopped)
    }

    /// A yes is good for the connection it was given on.
    func testAYesDoesNotOutliveTheConnection() async throws {
        let (b, _) = try await Bench.cutOff(); defer { b.clean() }
        let link = TestLink(b.pedal), person = Script(b.pedal)
        link.before = { [weak link] n, p in if link?.cutAt == nil, KitMessage(p)?.isRead == false { link?.cutAt = n } }   // the first change after the questions
        let r = try await b.restore(link, person)
        XCTAssertEqual(r?.restored, true); XCTAssertEqual(link.connections, 2); XCTAssertEqual(person.asked.filter { $0.hasPrefix("Empty preset ") }.count, 2, "\(person.asked)")
    }

    // MARK: 3, an answer for another preset

    func testAnAnswerForAnotherPresetStopsTheKit() async throws {
        for (type, what) in [(UInt32(4), "save"), (51, "empty")] {
            let b = try await Bench.ready(); defer { b.clean() }
            let link = TestLink(b.pedal); link.change = { $0 == type ? without(3, $1) + ProtoWriter().int(3, 7).build() : $1 }
            let r = try await b.run("empty", link, Script(b.pedal))
            let sent = link.packets.compactMap { KitMessage($0) }.filter { switch $0 { case .save, .empty: true; default: false } }
            XCTAssertEqual(sent.count, what == "save" ? 1 : 2, "\(what): \(sent.map(\.text))")
            XCTAssertNil(r.differences, what); XCTAssertTrue(try b.open(), what)
            let muted = await b.pedal.state.muteOutputs; XCTAssertFalse(muted, what)
        }
    }

    // MARK: 4, a damaged list entry

    func testADamagedOrIncompleteEntryIsNotEmpty() async throws {
        let exact: [UInt8] = [0x0A, 0x00, 0x22, 0x04, 0x0A, 0x00, 0x12, 0x00]   // from the real lists
        XCTAssertTrue(Snapshot.isEmpty(exact))
        for (what, entry) in [("cut short", Array(exact.dropLast())), ("without the empty name", without(1, exact)), ("nothing", []), ("no name, but a capture", exact + ProtoWriter().string(8, "abc").build()), ("a name that is cut", [0x0A, 0x09, 0x41])] as [(String, [UInt8])] {
            let b = try await Bench.ready(); defer { b.clean() }
            let link = TestLink(b.pedal), changed = Lines()
            link.before = { _, p in if Frame.type(of: p) == 26 { changed.add("edited") } }
            link.change = { type, body in   // the last two entries, once the test is under way
                guard type == 2, !changed.all.isEmpty else { return body }
                let records = ProtoFields.parse(body)[18].compactMap(\.bytes); guard records.count == 64 else { return body }
                return without(18, body) + records.enumerated().flatMap { ProtoWriter().bytes(18, $0.offset >= 62 ? entry : $0.element).build() }
            }
            let r = try await b.run("empty", link, Script(b.pedal))
            XCTAssertFalse(link.types.contains(3), what); XCTAssertNotNil(r.stopped, what)
        }
    }
    func testRestoreNeedsWholeListsBeforeItChangesAnything() async throws {
        let (b, _) = try await Bench.cutOff(); defer { b.clean() }
        for (what, field) in [("presets", 18), ("cab slots", 19)] {
            let link = TestLink(b.pedal); link.change = { $0 == 2 && ProtoFields.parse($1)[18].count == 64 ? without(field, $1) : $1 }
            let r = try await b.restore(link, Script(b.pedal))
            XCTAssertNil(r?.differences, what); XCTAssertTrue(link.types.isDisjoint(with: Self.changing), "\(what): \(link.types)")
        }
    }

    // MARK: 5, a record that lost something

    func testARecordThatLostItsChangesStopsEverything() async throws {
        for what in ["changes", "pedal", "phase", "changes, and no presets.json"] {
            let (b, _) = try await Bench.cutOff(); defer { b.clean() }
            let run = try open(b)
            try json(run) { $0[String(what.prefix { $0 != "," })] = nil }
            if what.contains("presets.json") { try FileManager.default.removeItem(at: run.url("presets.json")) }
            let link = TestLink(b.pedal)
            do { _ = try await b.restore(link, Script(b.pedal)); XCTFail("\(what): nothing to put back?") } catch {}
            do { _ = try await b.run("empty", link, Script(b.pedal)); XCTFail("\(what): another run started") } catch {}
            XCTAssertEqual(link.connections, 0, what)
        }
    }
    func testARunWithoutItsLogIsNotWhole() async throws {
        for name in ["packets.log", "report.txt", "shapes.txt"] {
            let b = try await Bench.ready(); defer { b.clean() }
            try FileManager.default.removeItem(at: RunFolder(b.root).runs()[0].url(name))
            XCTAssertThrowsError(try RunFolder(b.root).runs(), name)
        }
    }

    // MARK: 6, the mute that was on

    func testAMuteThatWasOnComesBackOnWhenTheRestFails() async throws {
        var s = Bench.state(); s.muteOutputs = true
        let b = try await Bench.ready(s); defer { b.clean() }
        let link = TestLink(b.pedal), pedal = b.pedal, emptied = Lines()
        link.before = { _, p in if Frame.type(of: p) == 50 { emptied.add("") }; if !emptied.all.isEmpty, Frame.type(of: p) == 29 { await pedal.mutate { $0.muteOutputs = false } } }
        link.change = { $0 == 30 && !emptied.all.isEmpty ? ProtoWriter().int(4, 0).build() : $1 }
        let person = Script(b.pedal), r = try await b.run("empty", link, person)
        XCTAssertNil(r.differences); let muted = await b.pedal.state.muteOutputs; XCTAssertTrue(muted, person.said.text)
    }

    // MARK: 7, a missing sample

    /// The pedal leaves out a zero, so a left-out sample may be one; it is said, and never used as a value.
    func testAMissingGateSampleIsNotZero() async throws {
        let b = try await Bench.ready(); defer { b.clean() }
        let link = TestLink(b.pedal), person = Script(b.pedal), r = try await b.run("gate", link, person), text = r.findings.map(\.text).joined(separator: "\n")
        XCTAssertNil(r.stopped); XCTAssertTrue(r.restored, person.said.text)
        XCTAssertTrue(text.contains("app 0.0 % = left out"), text); XCTAssertFalse(text.contains("raw 0.0"), text)
        XCTAssertTrue(text.contains("raw = -1.00 + 2.560 × percent"), "the line goes through the four that are there:\n" + text)
        // An answer that ends before the gate tells nothing at all.
        let cut = try await Bench.ready(); defer { cut.clean() }
        let l = TestLink(cut.pedal), p = Script(cut.pedal), turned = Lines()
        p.also = { if $0.contains("all the way DOWN") { turned.add("") } }
        l.change = { if $0 == 2, turned.all.count == 1 { turned.add(""); return without(56, without(53, $1)) }; return $1 }   // once
        let s = try await cut.run("gate", l, p); XCTAssertNotNil(s.stopped); XCTAssertTrue(s.restored)
    }

    // MARK: 8, two identical answers that say too little

    func testTwoIdenticalIncompleteAnswersDoNotPass() async throws {
        let cases: [(String, UInt32, @Sendable ([UInt8]) -> [UInt8])] = [
            ("settings with a name only", 66, { _ in ProtoWriter().int(1, 1).string(5, "Nano").build() }),
            ("settings that were refused", 66, { without(3, $0) }),
            ("a cab without values", 96, { without(8, $0) + ProtoWriter().bytes(8, []).build() }),
            ("a cab without a name", 96, { without(5, $0) }),
            ("a capture without a hash anywhere", 0, { $0 }),
        ]
        for (what, type, change) in cases {
            let b = await Bench(); defer { b.clean() }
            let link = TestLink(b.pedal)
            link.change = { t, body in
                if type != 0 { return t == type ? change(body) : body }
                switch t {   // only the state names one
                case 18: return ProtoWriter().int(1, 1).build()
                case 77: return []
                case 2:
                    let f = ProtoFields.parse(body); guard f[18].count == 64 else { return body }
                    return without(17, without(18, body)) + f[17].compactMap(\.bytes).flatMap { ProtoWriter().bytes(17, without(1, $0)).build() } + f[18].compactMap(\.bytes).flatMap { ProtoWriter().bytes(18, without(8, $0)).build() }
                default: return body
                }
            }
            let r = try await b.look(link)
            XCTAssertFalse(r.passed, "\(what)\n\(b.lines.text)")
        }
    }
    func testTheIdentityIsReadTwice() async throws {
        let b = await Bench(); defer { b.clean() }
        let link = TestLink(b.pedal); _ = try await b.look(link)
        XCTAssertEqual(link.packets.filter { $0 == Writes.keepAlive }.count, 2)
        let other = await Bench(); defer { other.clean() }
        let l = TestLink(other.pedal), n = Lines(); l.change = { if $0 == 92 { n.add(""); if n.all.count == 2 { return without(6, $1) + ProtoWriter().string(6, "OTHER").build() } }; return $1 }
        let r = try await other.look(l); XCTAssertFalse(r.passed)
    }
}

/// And what only the new code can say.
extension SecondReviewTests {
    /// The first real session counted no empty preset, because an empty name was taken for a name.
    func testEmptyPresetsAreCounted() async throws {
        let b = await Bench(); defer { b.clean() }
        let r = try await b.look(TestLink(b.pedal)), s = try Run(folder: r.folder).snapshot()
        XCTAssertTrue(b.lines.text.contains("24 presets have a name; the 40 without one all have the same list entry"), b.lines.text); XCTAssertEqual(s.freePresets.count, 40)
    }
    /// A used preset as the real lists have it (made-up names): from slots, from the library (-1), and with a name only.
    func testAUsedEntryInTheRealFormIsNeverEmpty() {
        let author = ProtoWriter().string(1, "somebody").string(2, "Somebody"), library = UInt64(bitPattern: -1), hash = String(repeating: "ab", count: 32)
        func entry(_ capture: UInt64, _ cab: UInt64) -> [UInt8] {
            ProtoWriter().string(1, "Made up").message(4, author).int(5, capture).int(6, cab).string(7, "A capture").string(8, hash).string(9, "A cab").string(10, "A cab/Dynamic 57/0").build()
        }
        for e in [entry(0, 5), entry(24, 1), entry(library, 5), entry(11, library), entry(library, library), ProtoWriter().string(1, "Made up").message(4, author).build()] {
            XCTAssertFalse(Snapshot.isEmpty(e)); XCTAssertEqual(Snapshot.name(in: e), "Made up")
        }
        let nameless = without(1, entry(0, 5)); XCTAssertFalse(Snapshot.isEmpty([0x0A, 0x00] + nameless), "no name, but a sound"); XCTAssertNil(Snapshot.name(in: [0x0A, 0x00] + nameless))
    }
    /// A gate amount of zero is left out by the pedal: the session is complete, but the review has to look at it.
    func testAGateAmountThatIsLeftOutIsOpen() async throws {
        var s = Bench.state(); s.gateFraction = 0
        let b = await Bench(s); defer { b.clean() }
        let r = try await b.look(TestLink(b.pedal)); XCTAssertTrue(r.collected, b.lines.text); XCTAssertEqual(r.open.count, 1); XCTAssertTrue(r.open.first?.contains("gate amount") == true)
    }
    /// The original preset comes back the way it was chosen: from no footswitch although it is on one, or from that one.
    func testTheFootswitchInUseIsPutBack() async throws {
        for was in [4, 1] {
            var s = Bench.state(); s.currentFootswitch = was; s.footswitch[.ib] = s.presetIndex
            let b = try await Bench.ready(s); defer { b.clean() }
            let r = try await b.run("empty", TestLink(b.pedal), Script(b.pedal)); XCTAssertEqual(r.differences, [], "\(was)")
            let now = await b.pedal.state.currentFootswitch; XCTAssertEqual(now, was)
        }
    }
    func testCollectedIsNotVerified() async throws {
        let b = await Bench(); defer { b.clean() }
        let link = TestLink(b.pedal); link.change = { $0 == 66 ? without(13, $1) : $1 }
        let r = try await b.look(link)
        XCTAssertTrue(r.collected); XCTAssertFalse(r.passed); XCTAssertEqual(r.open.count, 1); XCTAssertTrue(b.lines.text.contains("Collected: yes") && b.lines.text.contains("Verified: NO"), b.lines.text)
        // A setting that is off is left out by a real pedal (the second recording, PROTOCOL-NOTES): that is settled.
        let off = await Bench(); defer { off.clean() }
        let l = TestLink(off.pedal); l.change = { $0 == 66 ? without(12, $1) : $1 }
        let fine = try await off.look(l); XCTAssertTrue(fine.passed, off.lines.text)
    }
    private struct Full: Error {}
    func testALogThatCantBeWrittenStopsAWritingTest() async throws {
        let b = try await Bench.ready(); defer { b.clean() }
        let n = Lines(), build = try b.build(), before = await b.image(), link = TestLink(b.pedal), folder = try RunFolder(b.root)
        folder.logWrite = { h, d in if !n.all.isEmpty || String(decoding: d, as: UTF8.self).contains("amp gain") { n.add(""); throw Full() }; try h.write(contentsOf: d) }
        let t = try await Trial(link, folder, Script(b.pedal), reviewed: Bench.approved(build), pace: 0).run(HardwareTest.find("empty")!)
        XCTAssertNotNil(t.stopped); XCTAssertTrue(t.restored); let after = await b.image(); XCTAssertEqual(after, before)
        XCTAssertFalse(link.types.contains(3), "it stopped before the first save")
    }
    func testALogThatCantBeWrittenIsSaid() async throws {
        let b = await Bench(); defer { b.clean() }
        let f = try RunFolder(b.root), lines = b.lines; f.logWrite = { _, _ in throw Full() }
        let r = try await Look(TestLink(b.pedal), f, show: { lines.add($0) }).run()
        XCTAssertFalse(r.collected); XCTAssertTrue(lines.text.contains("packets.log is not complete"), lines.text)
    }
    func testTheTestAndThePedalAreReportedApart() async throws {
        let b = try await Bench.ready(); defer { b.clean() }
        let r = try await b.run("not-loaded", TestLink(b.pedal), Script(b.pedal))
        XCTAssertTrue(r.restored); XCTAssertFalse(r.passed, "one observation was not as hoped")
    }
    /// A session made with the first version stays readable and unlocks nothing.
    func testASessionOfTheFirstVersionDoesNotUnlockWriting() async throws {
        let b = try await Bench.ready(); defer { b.clean() }
        let run = try RunFolder(b.root).runs()[0], url = run.url("run.json"), build = try b.build()
        var o = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
        o["phase"] = nil; o["finished"] = true; try JSONSerialization.data(withJSONObject: o).write(to: url)
        XCTAssertFalse(try RunFolder(b.root).runs()[0].record().passed)
        let link = TestLink(b.pedal)
        do { _ = try await Trial(link, RunFolder(b.root), Script(b.pedal), reviewed: Bench.approved(build), pace: 0).run(HardwareTest.find("empty")!); XCTFail() } catch {}
        XCTAssertEqual(link.connections, 0)
    }
    /// After a refusal the operator has the exact presets to look after.
    func testTheStepsByHandNameThisRunsPresets() async throws {
        let (b, _) = try await Bench.cutOff(); defer { b.clean() }
        let names = await b.pedal.state.presetNames, i = names.firstIndex { $0.hasPrefix("KIT ") }!
        do { _ = try await Trial(TestLink(b.pedal), RunFolder(b.root), Script(b.pedal), reviewed: [], pace: 0).restore(); XCTFail() } catch { XCTAssertTrue("\(error)".contains("delete preset \(i + 1) \"\(names[i])\""), "\(error)") }
    }
}
