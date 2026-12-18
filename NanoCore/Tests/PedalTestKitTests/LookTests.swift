import XCTest
import NanoCore
@testable import PedalTestKit

/// The read-only session.
final class LookTests: XCTestCase {
    /// Every message the read-only session can send, by its bytes.
    private static let reads: Set<[UInt8]> = {
        var all: Set<[UInt8]> = [Writes.keepAlive, Writes.metadataRequest, Writes.stateRequest, Writes.settingsRequest, Writes.libraryRequest]
        for s in 1...25 { all.insert(Writes.captureDetails(slot: s)) }
        for p in 0..<64 {
            all.insert(Writes.expressionRead(index: p))
            for s in 0..<5 { all.insert(Frame.single(body: ProtoWriter().int(3, UInt64(p)).int(4, UInt64(s)).build(), type: 95)) }
        }
        return all
    }()

    func testItReadsEverythingSendsOnlyReadsAndChangesNothing() async throws {
        let b = await Bench(); defer { b.clean() }
        let before = await b.pedal.state, link = TestLink(b.pedal)
        let r = try await b.look(link)
        XCTAssertTrue(r.passed, b.lines.text); XCTAssertNil(r.stopped)
        XCTAssertTrue(Set(link.packets).isSubset(of: Self.reads))
        XCTAssertEqual(link.types, [1, 17, 60, 65, 76, 91, 95])
        let after = await b.pedal.state; XCTAssertEqual("\(after)", "\(before)")
        let reads = await b.pedal.bypassedReads; XCTAssertEqual(reads, 0)

        let run = try XCTUnwrap(RunFolder(b.root).runs().first), record = try run.record(), s = try run.snapshot()
        XCTAssertTrue(record.finished && record.passed)
        XCTAssertEqual(record.pedal, s.pedal); XCTAssertEqual(s.pedal.serial, before.serial); XCTAssertEqual(s.pedal.link, "LINK-A")
        XCTAssertEqual(s.gaps, []); XCTAssertEqual(s.presetNames, before.presetNames); XCTAssertEqual(s.activePreset, before.presetIndex)
        for name in ["packets.log", "report.txt", "shapes.txt", "snapshot.json", "run.json"] {
            XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: run.url(name).path)[.posixPermissions] as? Int, 0o600, name)
        }
    }

    // MARK: the last check

    func testOnlyTheListedReadsPassTheLastCheck() {
        for packet in Self.reads { XCTAssertNil(LastCheck(mayWrite: false).refusal(packet)); XCTAssertEqual(KitMessage(packet)?.bytes, packet) }
        let others: [(String, [UInt8])] = [
            ("mute", Writes.monitoring(.outputs, on: true)), ("unmute", Writes.monitoring(.outputs, on: false)), ("load", Messages.presetChange(index: 3)), ("acknowledge a load", Messages.presetChangeAck),
            ("save", Writes.save(index: 62, name: "X")), ("empty", Writes.deletePreset(index: 62)), ("rename", Messages.renamePreset(index: 62, name: "X")), ("move", PresetMove.frame(from: 62, to: 3)),
            ("footswitch", Writes.assignFootswitch(slot: .ia, presetIndex: 62)), ("knob", Writes.amp(.gain, 90)), ("gate", Writes.gateEnabled(true)), ("gate amount", Writes.gateReduction(percent: 20)),
            ("effect on", Writes.fxEnabled(.pre1, true)), ("effect", Writes.fxModel(.pre1, id: [0x1B])), ("effect value", Writes.fxParam(.pre1, index: 0, normalized: 0.5)), ("read effect values", Writes.fxParamRefresh(.pre1)),
            ("capture slot", Writes.captureSelect(slot: 3)), ("cab slot", Writes.cabSelect(slot: 2)), ("cab level", Writes.cabLevel(db: -10)), ("cab mic", Writes.cabMicPosition(libraryIndex: 0, cabName: "412 V30", mic: "Ribbon 160", position: 2)),
            ("expression", Writes.expressionSave(index: 62, ExpressionAssignments())), ("load a capture", Writes.loadLibraryCapture(slot: 1, factory: true, index: 0, name: "x")), ("load a cab", Writes.loadLibraryCab(slot: 1, factory: true, index: 0, name: "x")),
            ("LED and USB volume", Writes.deviceSettings(brightness: 10, usbVolumeDb: 0)), ("tempo", Writes.tempo(bpm: 120, live: true)), ("tuner", Messages.tunerMode(on: true)), ("part of an upload", [0xF2, 0x41] + [UInt8](repeating: 0, count: 242)),
        ]
        for (what, packet) in others { XCTAssertNotNil(LastCheck(mayWrite: false).refusal(packet), what) }
        // No type, whatever its body, gets through unless it is one of the reads.
        for type in UInt32(0)...300 { for body in [[], [0x08, 0x03], [0x08, 0x02, 0x18, 0x3E], [0x18, 0x01]] as [[UInt8]] {
            let packet = Frame.single(body: body, type: type)
            XCTAssertEqual(LastCheck(mayWrite: false).refusal(packet) == nil, Self.reads.contains(packet), "type \(type)")
        } }
    }
    /// The review's packet: a delete by its length, a settings read by its last bytes. And every way to bend a read.
    func testAPacketThatCanBeReadTwoWaysIsRefused() {
        XCTAssertNotNil(LastCheck(mayWrite: false).refusal([0x08, 0xC0, 0x08, 0x02, 0x18, 0x3E, 0x32, 0, 0, 0, 0x41, 0, 0, 0]))
        for good in [Writes.settingsRequest, Writes.stateRequest, Writes.expressionRead(index: 62), Writes.keepAlive, Writes.captureDetails(slot: 25)] {
            let body = Frame.body(of: good)!, type = Frame.type(of: good)!
            var bent = [good + [0], good + good, Array(good.dropLast()), Array(good.dropFirst()),
                        Frame.single(body: body + [0x20, 0x01], type: type), Frame.single(body: body + [0x80], type: type), Frame.single(body: body + body, type: type), Frame.single(body: [0x08, 0x83, 0x00] + body.dropFirst(2), type: type)]
            for i in good.indices { for bit in 0..<8 { var p = good; p[i] ^= 1 << bit; if !Self.reads.contains(p) { bent.append(p) } } }
            for p in bent { XCTAssertNotNil(LastCheck(mayWrite: false).refusal(p), Hex.text(p)) }
        }
        XCTAssertNil(Frame.type(of: Writes.settingsRequest + [0]), "NanoCore's own reading ends where the length says")
    }

    // MARK: what counts as complete

    func testAnAnswerWithAnythingMissingDoesNotPass() async throws {
        let cases: [(String, UInt32, @Sendable ([UInt8]) -> [UInt8], String)] = [
            ("no gate", 2, { without(53, $0) }, "gate amount"), ("no expression", 61, { _ in [] }, "expression"), ("no effects list", 2, { without(31, $0) }, "on/off list"),
            ("no presets", 2, { without(18, $0) }, "0 presets"), ("no captures", 2, { without(17, $0) }, "0 capture slots"), ("no cabs", 2, { without(19, $0) }, "0 cab slots"),
            ("a preset too many", 2, { ProtoFields.parse($0)[18].isEmpty ? $0 : $0 + ProtoWriter().message(18, ProtoWriter().string(1, "x")).build() }, "65 presets"),
            ("an empty entry", 2, { ProtoFields.parse($0)[18].isEmpty ? $0 : without(19, $0) + [0, 1, 2, 3, 4].flatMap { _ in ProtoWriter().bytes(19, []).build() } }, "entry 1 of the cab slots"),
            ("no settings", 66, { _ in [] }, "settings"), ("settings cut down", 66, { without(13, $0) }, "field 13"), ("no cab settings", 96, { without(8, $0) }, "cab's settings"), ("a state cut short", 2, { Array($0.dropLast()) }, "end"),
        ]
        for (what, type, change, reason) in cases {
            let b = await Bench(); defer { b.clean() }
            let link = TestLink(b.pedal); link.change = { $0 == type ? change($1) : $1 }
            let r = try await b.look(link)
            XCTAssertFalse(r.passed, what); XCTAssertTrue(b.lines.text.contains(reason), "\(what):\n\(b.lines.text)")
            XCTAssertFalse(try RunFolder(b.root).runs()[0].record().passed, what)
        }
    }
    func testUnsavedEditsAndNoCaptureDoNotPass() async throws {
        for what in ["edits", "capture"] {
            var s = Bench.state(); if what == "edits" { s.dirty = true } else { s.captureSlot = 0 }
            let b = await Bench(s); defer { b.clean() }
            let link = TestLink(b.pedal)
            if what == "capture" { link.change = { $0 == 2 ? without(32, $1) + ProtoWriter().message(32, ProtoWriter().int(1, 0).string(2, "").string(3, "")).build() : $1 } }   // as a real pedal says it
            let r = try await b.look(link)
            XCTAssertFalse(r.passed, what); XCTAssertTrue(b.lines.text.contains(what), b.lines.text)
        }
    }
    func testWhatReadsDifferentlyTheSecondTimeDoesNotPass() async throws {
        let b = await Bench(); defer { b.clean() }
        let link = TestLink(b.pedal), pedal = b.pedal
        link.before = { _, p in if Frame.type(of: p) == 76 { await pedal.mutate { $0.presetNames[4] = "Other"; $0.gateReduction = 3; $0.gateFraction = nil } } }
        let r = try await b.look(link)
        XCTAssertFalse(r.passed); XCTAssertTrue(b.lines.text.contains("preset 5") && b.lines.text.contains("gate amount"), b.lines.text)
    }

    // MARK: one pedal, one connection, one question at a time

    func testAPedalWithoutASerialNumberIsNotRead() async throws {
        for gone in [5, 6] {
            let b = await Bench(); defer { b.clean() }
            let link = TestLink(b.pedal); link.change = { $0 == 92 ? without(gone, $1) : $1 }
            let r = try await b.look(link)
            XCTAssertNotNil(r.stopped); XCTAssertEqual(link.types, [91], "nothing else was asked")
        }
    }
    func testAnotherPedalIsLetGoBeforeAnythingIsAsked() async throws {
        let b = await Bench(); defer { b.clean() }
        let log = try PacketLog(url: nil), mine = try await Wire.open(TestLink(b.pedal), expecting: nil, check: LastCheck(mayWrite: false), log: log).pedal!
        for what in ["serial", "firmware", "device"] {
            var s = Bench.state(); if what == "serial" { s.serial = "OTHER" }; if what == "firmware" { s.firmware = "9.9.9" }
            let other = await Bench(s), link = TestLink(other.pedal, ids: [what == "device" ? "LINK-B" : "LINK-A"])
            do { _ = try await Wire.open(link, expecting: mine, check: LastCheck(mayWrite: false), log: log); XCTFail(what) } catch { XCTAssertEqual(error as? KitError, .anotherPedal, what) }
            XCTAssertEqual(link.types, [91], what); XCTAssertEqual(link.restrictedTo, ["LINK-A"])
        }
    }
    func testTheFirstThingThatGoesWrongEndsTheConnection() async throws {
        let notes: [(String, UInt32, [UInt8])] = [("a footswitch press", 29, [0x08, 0x01, 0x20, 0x02]), ("a knob", 26, [0x08, 0x01, 0x18, 0x01, 0x20, 0x40]), ("an edit", 115, [0x08, 0x01, 0x18, 0x01]), ("an answer to nothing", 4, [0x20, 0x01])]
        for (what, type, body) in notes {
            let b = await Bench(); defer { b.clean() }
            let link = TestLink(b.pedal), pedal = b.pedal
            link.before = { n, _ in if n == 4 { await pedal.notifyAsPedal(type: type, body: body); while await pedal.repliesInFlight > 0 { await Task.yield() }; try? await Task.sleep(for: .milliseconds(20)) } }
            let r = try await b.look(link)
            guard case .unexpected? = r.stopped else { XCTFail("\(what): \(String(describing: r.stopped))"); continue }
            XCTAssertFalse(r.passed, what); XCTAssertLessThanOrEqual(link.packets.count, 5, what)
        }
    }
    func testALostLinkAndAStuckSendEndTheRun() async throws {
        for n in 1...8 {
            let b = await Bench(); defer { b.clean() }
            let link = TestLink(b.pedal); link.cutAt = n
            let r = try await b.look(link)
            XCTAssertEqual(r.stopped, .linkLost, "at \(n)"); XCTAssertFalse(r.passed); XCTAssertEqual(link.packets.count, n); XCTAssertEqual(link.connections, 1, "no second connection")
        }
        let b = await Bench(); defer { b.clean() }
        let link = TestLink(b.pedal); link.hangAt = 1
        let start = Date(), r = try await b.look(link)
        XCTAssertNotNil(r.stopped); XCTAssertLessThan(Date().timeIntervalSince(start), 8, "the time limit covers the sending")
    }
    func testALinkThatCameBackByItselfIsNotUsed() async throws {
        let b = await Bench(); defer { b.clean() }
        let link = OneLink(b.pedal); var packets = link.subscribe().makeAsyncIterator()
        try await link.write(Writes.keepAlive); let first = await packets.next(); XCTAssertNotNil(first)
        link.lose()
        do { try await link.write(Writes.keepAlive); XCTFail("sent") } catch {}
        let end = await packets.next(); XCTAssertNil(end)
        var late = link.subscribe().makeAsyncIterator(); let none = await late.next(); XCTAssertNil(none)
    }

    // MARK: the folder

    func testOneRunAtATime() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("kit-tests-\(UUID().uuidString)"); defer { try? FileManager.default.removeItem(at: root) }
        var first: RunFolder? = try RunFolder(root); _ = try first!.create("look")
        XCTAssertThrowsError(try RunFolder(root), "a second start")
        first = nil
        XCTAssertNoThrow(try RunFolder(root).create("look"))
    }
    func testAnythingMissingOrDamagedStopsTheNextRun() throws {
        let fm = FileManager.default
        for what in ["no record", "half a record", "another run's record", "a stray file"] {
            let root = fm.temporaryDirectory.appendingPathComponent("kit-tests-\(UUID().uuidString)"); defer { try? fm.removeItem(at: root) }
            let folder = try RunFolder(root), a = try folder.create("look"), b = try folder.create("look")
            XCTAssertEqual(try folder.runs().count, 2)
            switch what {
            case "no record": try fm.removeItem(at: a.url("run.json"))
            case "half a record": let d = try Data(contentsOf: a.url("run.json")); try d.prefix(d.count / 2).write(to: a.url("run.json"))
            case "another run's record": try Data(contentsOf: b.url("run.json")).write(to: a.url("run.json"))
            default: try Data().write(to: root.appendingPathComponent("notes.txt"))
            }
            XCTAssertThrowsError(try folder.create("look"), what)
        }
    }

    // MARK: shapes.txt

    func testTheShapesHoldNoPersonalData() async throws {
        let b = await Bench(); defer { b.clean() }
        await b.pedal.mutate { $0.serial = "SERIAL77"; $0.presetNames[0] = "My secret name"; $0.deviceName = "Somebody's pedal" }
        let link = TestLink(b.pedal); link.change = { $0 == 2 ? $1 + ProtoWriter().string(99, "SECRET99").build() : $1 }
        let r = try await b.look(link)
        let text = try String(contentsOf: r.folder.appendingPathComponent("shapes.txt"), encoding: .utf8), s = try Run(folder: r.folder).snapshot()
        for secret in ["SERIAL77", "SECRET99", "secret", "Somebody", "0123abcd"] + s.presetNames.filter({ !$0.isEmpty }) { XCTAssertFalse(text.contains(secret), secret) }
        XCTAssertTrue(text.contains("18: pedal 64 × message, fake 64 × message"), text)
        XCTAssertTrue(text.contains("+ 99: pedal 1 × text, fake -"), "a field only the real one has:\n\(text)")
    }
}
