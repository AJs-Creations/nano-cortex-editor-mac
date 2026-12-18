import XCTest
import NanoCore
@testable import PedalTestKit

/// The owner's condition: after any writing test, however it ended, the pedal is as it was.
final class TrialTests: XCTestCase {
    /// The fake pedal answers a cab read with the loaded preset's cab whatever preset is named, and the test says so.
    private static let fakePedalSaysNo = ["not-loaded": "those of the LOADED preset"]
    private static let changing: Set<UInt32> = [3, 26, 28, 29, 31, 50, 62, 67, 99, 136]

    func testEveryTestRunsAndPutsThePedalBack() async throws {
        for test in HardwareTest.all {
            let b = try await Bench.ready(); defer { b.clean() }
            let before = await b.image(), link = TestLink(b.pedal), person = Script(b.pedal)
            let r = try await b.run(test.key, link, person)
            XCTAssertNil(r.stopped, "\(test.key)\n\(person.said.text)"); XCTAssertEqual(r.differences, [], test.key)
            let no = r.findings.filter { $0.ok == false }.map(\.text)
            if let known = Self.fakePedalSaysNo[test.key] { XCTAssertEqual(no.count, 1, "\(no)"); XCTAssertTrue(no.first?.contains(known) == true, "\(no)") } else { XCTAssertEqual(no, [], test.key) }
            XCTAssertFalse(r.findings.isEmpty, test.key)
            let after = await b.image(); XCTAssertEqual(after, before, test.key)
            let bad = await b.pedal.bypassedReads; XCTAssertEqual(bad, 0, test.key)
            XCTAssertFalse(try b.open(), test.key)
            XCTAssertTrue(link.packets.allSatisfy { KitMessage($0) != nil }, test.key)
        }
    }
    /// If emptying a preset leaves its expression assignments there, they are gone all the same.
    func testAssignmentsAreTakenBackEvenIfEmptyingDoesNotClearThem() async throws {
        for test in ["expression", "not-loaded"] {
            let b = try await Bench.ready(); defer { b.clean() }
            await b.pedal.letAssignmentsOutliveDelete()
            let before = await b.image(), r = try await b.run(test, TestLink(b.pedal), Script(b.pedal))
            XCTAssertEqual(r.differences, [], test); let after = await b.image(); XCTAssertEqual(after, before, test)
        }
    }
    func testAMuteThatWasOnStaysOn() async throws {
        var s = Bench.state(); s.muteOutputs = true; s.muteInput = true
        let b = try await Bench.ready(s); defer { b.clean() }
        let before = await b.image(), link = TestLink(b.pedal), r = try await b.run("empty", link, Script(b.pedal))
        XCTAssertTrue(r.restored); let after = await b.image(); XCTAssertEqual(after, before)
        XCTAssertFalse(link.types.contains(67), "no setting is written")
    }

    // MARK: before anything is changed

    func testWithoutAPassedReadOnlySessionNothingIsSent() async throws {
        for what in ["none", "failed", "failed last", "build", "shipped list"] {
            let b = what == "none" || what == "failed" ? await Bench(sounds: true) : try await Bench.ready(); defer { b.clean() }
            if what.hasPrefix("failed") { let l = TestLink(b.pedal); l.change = { $0 == 61 ? [] : $1 }; _ = try await b.look(l) }
            let link = TestLink(b.pedal), all = try b.build()
            let t = what == "shipped list" ? try Trial(link, RunFolder(b.root), Script(b.pedal), pace: 0) : try Trial(link, RunFolder(b.root), Script(b.pedal), reviewed: what == "build" ? ["9.9.9"] : [all], pace: 0)
            do { _ = try await t.run(HardwareTest.find("empty")!); XCTFail(what) } catch {}
            XCTAssertEqual(link.connections, 0, what)
        }
    }
    func testAnotherPedalGetsNoChange() async throws {
        for what in ["serial", "firmware"] {
            let b = try await Bench.ready(); defer { b.clean() }
            var s = Bench.state(); if what == "serial" { s.serial = "OTHER" } else { s.firmware = "9.9.9" }
            let other = await Bench(s, sounds: true), link = TestLink(other.pedal)
            let r = try await b.run("empty", link, Script(other.pedal))
            XCTAssertEqual(r.stopped, .anotherPedal, what); XCTAssertEqual(link.types, [91], what); XCTAssertFalse(try b.open())
        }
    }
    /// The owner walks off with the kit half done and another pedal answers: it is asked for its serial number, no more.
    func testAnotherPedalOnReconnectGetsNoChange() async throws {
        let b = try await Bench.ready(); defer { b.clean() }
        var s = Bench.state(); s.serial = "OTHER"
        let other = await Bench(s, sounds: true), untouched = await other.image(), before = await b.image()
        let link = TestLink(b.pedal, other.pedal); link.cutAt = 60
        let r = try await b.run("empty", link, Script(b.pedal))
        XCTAssertNil(r.differences); XCTAssertTrue(try b.open())
        let after = await other.image(); XCTAssertEqual(after, untouched)
        XCTAssertEqual(Set(link.packets.dropFirst(60)), [KitMessage.identity.bytes])
        let again = try await b.restore(TestLink(b.pedal), Script(b.pedal)); XCTAssertEqual(again?.restored, true)
        let back = await b.image(); XCTAssertEqual(back, before)
    }
    func testARefusalOrAnIncompleteAnswerLeavesThePedalAlone() async throws {
        for what in ["backup", "HP OUT", "May it", "edits", "gate", "expression", "presets", "taken", "footswitch", "two empty"] {
            let b = try await Bench.ready(); defer { b.clean() }
            let link = TestLink(b.pedal), person = Script(b.pedal); person.refuse = [what]
            var presets: [Int]?
            switch what {
            case "edits": await b.pedal.mutate { $0.dirty = true }
            case "gate": link.change = { $0 == 2 ? without(53, $1) : $1 }
            case "expression": link.change = { $0 == 61 ? [] : $1 }
            case "presets": link.change = { $0 == 2 ? without(18, $1) : $1 }
            case "taken": presets = [5, 6]
            case "two empty": await b.pedal.mutate { for i in $0.presetNames.indices where $0.presetNames[i].isEmpty && i < 62 { $0.presetNames[i] = "Mine" } }
            case "footswitch": await b.pedal.mutate { $0.footswitch[.ia] = 63 }; presets = [62, 63]
            default: break
            }
            let before = await b.image(), r = try await b.run("empty", link, person, presets: presets)
            XCTAssertNotNil(r.stopped, what); XCTAssertTrue(link.types.isDisjoint(with: Self.changing), "\(what): \(link.types)")
            let after = await b.image(); XCTAssertEqual(after, before, what); XCTAssertFalse(try b.open(), what)
        }
    }
    /// An entry without a name that holds a sound all the same.
    func testAPresetThatOnlyLooksEmptyIsNotUsed() async throws {
        // At one of the test presets, and at one that is only compared with them; a whole sound, or just another amp gain.
        for at in [63, 61] { for sound in [1, 60] {
            let b = await Bench(sounds: true); defer { b.clean() }
            for p in [Messages.presetChange(index: sound), Writes.amp(.gain, 33), Writes.save(index: at, name: ""), Messages.presetChange(index: 1)] { try await b.pedal.write(p); while await b.pedal.repliesInFlight > 0 { await Task.yield() } }
            let l = try await b.look(TestLink(b.pedal)); XCTAssertTrue(l.passed, b.lines.text)
            let before = await b.image(), link = TestLink(b.pedal), person = Script(b.pedal), r = try await b.run("empty", link, person)
            XCTAssertNotNil(r.stopped, "\(at)"); XCTAssertTrue(r.restored, person.said.text); XCTAssertTrue(link.types.isDisjoint(with: [3, 50, 26, 31, 99, 136]), "\(at)")
            let after = await b.image(); XCTAssertEqual(after, before)
        } }
    }

    // MARK: in the middle

    /// The mute goes off while the kit waits for the operator: not one more change but the way back.
    func testAMuteTurnedOffWhileWaitingStopsTheTest() async throws {
        let b = try await Bench.ready(); defer { b.clean() }
        let before = await b.image(), link = TestLink(b.pedal), person = Script(b.pedal), pedal = b.pedal, at = Lines()
        person.also = { [weak link] q in if q.contains("Start playing") { await pedal.mutate { $0.muteOutputs = false }; at.add("\(link?.packets.count ?? 0)") } }
        let r = try await b.run("off-effects", link, person)
        XCTAssertNotNil(r.stopped); XCTAssertTrue(r.restored, person.said.text)
        let n = try XCTUnwrap(at.all.first.flatMap(Int.init)), next = link.packets.dropFirst(n).first { p in KitMessage(p)?.isRead == false }
        XCTAssertEqual(next, KitMessage.mute(true).bytes, "the first change after it is the mute")
        let after = await b.image(); XCTAssertEqual(after, before)
    }
    /// Effects go off on the pedal without a word of it, at any question about the state: none of them is read.
    func testAnEffectThatWentOffUnnoticedIsNotRead() async throws {
        let counted = try await Bench.ready(); defer { counted.clean() }
        let l = TestLink(counted.pedal); _ = try await counted.run("off-effects", l, Script(counted.pedal))
        for n in l.packets.indices where l.packets[n] == KitMessage.state.bytes {
            let b = try await Bench.ready(); defer { b.clean() }
            let link = TestLink(b.pedal), pedal = b.pedal
            link.before = { i, _ in if i == n + 1 { await pedal.mutate { s in for slot in s.fxOn.keys { s.fxOn[slot] = false } } } }
            _ = try await b.run("off-effects", link, Script(b.pedal))
            let bad = await b.pedal.bypassedReads; XCTAssertEqual(bad, 0, "at \(n + 1)")
        }
    }
    /// Assignments are only written to a preset this run has saved, so `restore` finds them whatever the pedal keeps.
    func testAssignmentsOnlyGoWhereTheRunHasSaved() async throws {
        for test in HardwareTest.all {
            let b = try await Bench.ready(); defer { b.clean() }
            let link = TestLink(b.pedal); _ = try await b.run(test.key, link, Script(b.pedal))
            var saved: Set<Int> = []
            for p in link.packets { switch KitMessage(p) { case .save(let i, _): saved.insert(i); case .setExpression(let i, _): XCTAssertTrue(saved.contains(i), test.key); default: break } }
        }
    }
    /// Someone steps on a footswitch at any moment.
    func testAFootswitchPressAtAnyMomentIsSeen() async throws {
        let total = try await packets(of: "empty")
        for n in stride(from: 10, through: total, by: 3) {
            let b = try await Bench.ready(); defer { b.clean() }
            let before = await b.image(), link = TestLink(b.pedal), person = Script(b.pedal), pedal = b.pedal
            link.before = { i, _ in if i == n { let to = await pedal.state.footswitch[.iib]; await pedal.pressFootswitch(to: to) } }
            let r = try await b.run("empty", link, person)
            let open = try b.open()
            if open { let again = try await b.restore(TestLink(b.pedal), Script(b.pedal)); XCTAssertEqual(again?.restored, true, "at \(n): \(person.said.text)") }
            let after = await b.image()
            XCTAssertEqual(after.presets, before.presets, "at \(n)"); XCTAssertEqual(after.names, before.names, "at \(n)"); XCTAssertEqual(after.muteOutputs, before.muteOutputs, "at \(n)")
        }
    }
    func testCtrlCAtEveryQuestionAndInBetween() async throws {
        for test in HardwareTest.all {
            let counted = try await Bench.ready(); defer { counted.clean() }
            let p = Script(counted.pedal), l = TestLink(counted.pedal); _ = try await counted.run(test.key, l, p)
            let moments = p.asked.indices.map { ("question", $0) } + stride(from: 20, to: l.packets.count, by: max(7, l.packets.count / 12)).map { ("packet", $0) }
            for (what, n) in moments {
                let b = try await Bench.ready(); defer { b.clean() }
                let before = await b.image(), person = Script(b.pedal), link = TestLink(b.pedal), stop = Interrupt(), seen = Lines()
                if what == "question" { person.also = { _ in if seen.all.count == n { stop.request() }; seen.add("") } } else { link.before = { i, _ in if i == n { stop.request() } } }
                let r = try await b.run(test.key, link, person, stop)
                XCTAssertTrue(r.restored, "\(test.key), \(what) \(n)")
                let after = await b.image(); XCTAssertEqual(after, before, "\(test.key), \(what) \(n)"); XCTAssertFalse(try b.open())
            }
        }
    }
    private func packets(of test: String) async throws -> Int {
        let b = try await Bench.ready(); defer { b.clean() }
        let link = TestLink(b.pedal); _ = try await b.run(test, link, Script(b.pedal)); return link.packets.count
    }

    /// The link drops at packet 1, 2, 3, … of the whole run, the way back included. `back`: the pedal answers again at once;
    /// otherwise it stays away and a later `restore` finishes. The long tests take some of the places here;
    /// `KIT_EVERY_CUT=1` takes all of them, as done before the kit goes near a pedal.
    private func cutEverywhere(after: Bool, back: Bool) async throws {
        for test in HardwareTest.all {
            let total = try await packets(of: test.key), every = ProcessInfo.processInfo.environment["KIT_EVERY_CUT"] != nil, step = every ? 1 : max(1, total / 40), start = Date()
            try await withThrowingTaskGroup(of: Void.self) { group in
                for lane in 0..<4 { group.addTask {
                    for n in stride(from: lane * step + 1, through: total, by: 4 * step) {
                        let b = try await Bench.ready(); defer { b.clean() }
                        let before = await b.image(), link = TestLink(b.pedal), person = Script(b.pedal), label = "\(test.key), cut at \(n) of \(total) (pedal got it: \(after), back: \(back))"
                        link.cutAt = n; link.cutAfter = after; link.staysAway = !back
                        let r = try await b.run(test.key, link, person)
                        if back { XCTAssertTrue(r.restored, "\(label)\n\(person.said.all.suffix(12).joined(separator: "\n"))") } else {
                            link.backInReach()
                            if try b.open() { let p = Script(b.pedal), again = try await b.restore(link, p); XCTAssertEqual(again?.restored, true, "\(label)\n\(p.said.text)") }
                        }
                        let now = await b.image(); XCTAssertEqual(now, before, label); XCTAssertFalse(try b.open(), label)
                        let bad = await b.pedal.bypassedReads; XCTAssertEqual(bad, 0, label)
                    }
                } }
                try await group.waitForAll()
            }
            print("KIT cut \(test.key): \(total) places, every \(step), \(String(format: "%.1f", Date().timeIntervalSince(start))) s")
        }
    }
    func testACutAtEveryPacketThePedalGot() async throws { try await cutEverywhere(after: true, back: true) }
    func testACutAtEveryPacketThePedalMissed() async throws { try await cutEverywhere(after: false, back: true) }
    func testACutWithThePedalAwayAndALaterRestore() async throws { try await cutEverywhere(after: true, back: false) }

    // MARK: restore

    /// A run cut off after its first save, the pedal out of reach: what `restore` is for.
    private func cutOff(_ test: String = "empty") async throws -> (Bench, TestLink) {
        let b = try await Bench.ready(), link = TestLink(b.pedal), pedal = b.pedal
        link.staysAway = true
        link.before = { [weak link] n, p in if Frame.type(of: p) == 3, await pedal.state.muteOutputs { link?.cutAt = n + 8 } }
        _ = try await b.run(test, link, Script(b.pedal))
        XCTAssertTrue(try b.open()); let names = await pedal.state.presetNames; XCTAssertTrue(names.contains { $0.hasPrefix("KIT ") })
        link.before = nil; link.cutAt = nil; link.backInReach()
        return (b, link)
    }
    func testAFinishedRunIsNotPutBackAgain() async throws {
        let b = try await Bench.ready(); defer { b.clean() }
        _ = try await b.run("empty", TestLink(b.pedal), Script(b.pedal))
        let link = TestLink(b.pedal), r = try await b.restore(link, Script(b.pedal))
        XCTAssertNil(r); XCTAssertEqual(link.connections, 0)
    }
    func testWhileARunIsOpenNoOtherStarts() async throws {
        let (b, _) = try await cutOff(); defer { b.clean() }
        let link = TestLink(b.pedal)
        do { _ = try await b.run("empty", link, Script(b.pedal)); XCTFail() } catch {}
        XCTAssertEqual(link.connections, 0)
    }
    func testSayingNoChangesNothingNotEvenTheMute() async throws {
        let (b, _) = try await cutOff(); defer { b.clean() }
        await b.pedal.mutate { $0.muteOutputs = false }
        let link = TestLink(b.pedal), person = Script(b.pedal); person.refuse = ["Put the pedal back"]
        let before = await b.image(), r = try await b.restore(link, person)
        XCTAssertNil(r?.differences); XCTAssertTrue(link.types.isDisjoint(with: Self.changing), "\(link.types)"); XCTAssertTrue(try b.open())
        let after = await b.image(); XCTAssertEqual(after, before)
    }
    func testFilesThatDontBelongTogetherAreNotUsed() async throws {
        for what in ["another snapshot", "no snapshot", "no presets", "another name", "more presets"] {
            let (b, _) = try await cutOff(); defer { b.clean() }
            let run = try RunFolder(b.root).runs().first { try $0.record().isOpen }!, fm = FileManager.default
            switch what {
            case "another snapshot": var s = try run.snapshot(); s.takenAt = "other"; try run.save(s)
            case "no snapshot": try fm.removeItem(at: run.url("snapshot.json"))
            case "no presets": try fm.removeItem(at: run.url("presets.json"))
            case "another name": var r = try run.record(); r.changes!.names[r.changes!.names.keys.first!] = "Mine"; try run.save(r)
            default: var r = try run.record(); r.changes!.names[5] = RunRecord.name(r.id, 5); r.changes!.saved.insert(5); try run.save(r)
            }
            let link = TestLink(b.pedal)
            do { _ = try await b.restore(link, Script(b.pedal)); XCTFail(what) } catch {}
            XCTAssertEqual(link.connections, 0, what)
        }
    }
    /// What the owner has put there since is theirs: another name, the same name on a preset the kit never saved, a footswitch.
    func testWhatTheOwnerPutThereSinceStays() async throws {
        for what in ["renamed", "footswitch"] {
            let (b, _) = try await cutOff(); defer { b.clean() }
            let i = await b.pedal.state.presetNames.firstIndex { $0.hasPrefix("KIT ") }!
            await b.pedal.mutate { if what == "renamed" { $0.presetNames[i] = "Mine" } else { $0.footswitch[.ia] = i } }
            let stored = await b.pedal.storedPresets()[i], link = TestLink(b.pedal), person = Script(b.pedal); person.refuse = ["your own changes"]
            let r = try await b.restore(link, person)
            XCTAssertEqual(r?.restored, false, what); XCTAssertFalse(r?.differences?.isEmpty ?? true, what)
            XCTAssertFalse(link.packets.contains(KitMessage.empty(preset: i).bytes), what)
            let now = await b.pedal.storedPresets()[i]; XCTAssertEqual(now, stored, what)
            let muted = await b.pedal.state.muteOutputs; XCTAssertFalse(muted, what); XCTAssertTrue(try b.open())
            person.refuse = []; let closed = try await b.restore(TestLink(b.pedal), person); XCTAssertEqual(closed?.accepted, true); XCTAssertEqual(r?.accepted, false); XCTAssertFalse(try b.open(), "closed once the owner says the changes are theirs")
        }
    }
    /// Reading the test presets back fails every time: the sound still comes back on, with the original preset loaded.
    func testTheMuteGoesBackEvenWhenTheRestFails() async throws {
        let b = try await Bench.ready(); defer { b.clean() }
        let before = await b.image(), link = TestLink(b.pedal), sent = Lines()
        link.before = { _, p in switch KitMessage(p) { case .empty: sent.add("emptied"); case .load(let i, _): sent.add("load \(i)"); default: break } }
        link.change = { $0 == 30 && sent.all.contains("emptied") && sent.all.last != "load \(before.active)" ? ProtoWriter().int(1, 1).int(4, 0).build() : $1 }
        let person = Script(b.pedal), r = try await b.run("empty", link, person)
        XCTAssertNil(r.differences); XCTAssertTrue(try b.open()); XCTAssertFalse(person.said.text.contains("may still be on"), person.said.text)
        let after = await b.image(); XCTAssertEqual(after, before, "everything is back all the same; the kit just can't confirm it")
    }
}
