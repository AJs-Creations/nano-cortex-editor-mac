import CryptoKit
import XCTest
import NanoCore
@testable import PedalTestKit

/// What the fourth safety review found, each as it could have happened.
final class FourthReviewTests: XCTestCase {
    private static func settled(_ p: FakePedal) async { while await p.repliesInFlight > 0 { await Task.yield() } }
    private static func edit(_ p: FakePedal) async { await p.mutate { $0.gateReduction = 42; $0.gateFraction = nil; $0.dirty = true } }
    private static func kept(_ p: FakePedal) async -> Bool { let s = await p.state; return s.dirty && s.gateReduction == 42 }
    /// The first mute reaches the pedal and its write fails; the answer is in by then, the order in which the kit once went on. The settings the kit reads after that are
    /// changed by `settings` (nil: no answer).
    private static func cutAtTheMute(_ b: Bench, settings: @escaping @Sendable (_ connection: Int, [UInt8]) -> [UInt8]?) -> TestLink {
        let link = TestLink(b.pedal); link.cutAfter = true; link.answerFirst = true
        link.before = { [weak link] n, p in if link?.cutAt == nil, Frame.type(of: p) == 67 { link?.cutAt = n } }
        link.change = { [weak link] type, body in
            guard type == 66, let link, link.cutAt != nil else { return body }
            return settings(link.connections, body)
        }
        return link
    }

    // MARK: 2. the mute is only off when a whole answer says so

    func testAnIncompleteAnswerNeverCountsAsMuteOff() async throws {
        let bent: [(String, @Sendable ([UInt8]) -> [UInt8])] = [
            ("empty", { _ in [] }), ("only the status", { _ in ProtoWriter().int(1, 1).int(3, 1).build() }), ("refused", { without(16, without(3, $0)) }), ("no name", { without(16, without(5, $0)) }),
            ("cut short", { Array(without(16, $0).dropLast()) }), ("ends before the mutes", { without(17, without(16, $0)) }), ("no brightness", { without(16, without(6, $0)) }),
            ("the mute is no number", { without(16, $0) + ProtoWriter().string(16, "x").build() }), ("the volume is no number", { without(17, without(16, $0)) + ProtoWriter().int(17, 1).build() }),
        ]
        for (what, bend) in bent {
            let b = try await Bench.ready(); defer { b.clean() }
            let link = Self.cutAtTheMute(b) { _, body in bend(body) }, person = Script(b.pedal)
            let r = try await b.run("empty", link, person), muted = await b.pedal.state.muteOutputs
            XCTAssertTrue(muted, what); XCTAssertFalse(r.restored, what); XCTAssertTrue(try b.open(), what)
            XCTAssertFalse(link.types.contains(29), what); XCTAssertFalse(person.said.text.contains("as before (read back)"), "\(what): \(person.said.text)")
            // With whole answers again `restore` puts it back.
            let back = try await b.restore(TestLink(b.pedal), person), after = await b.pedal.state.muteOutputs
            XCTAssertEqual(back?.restored, true, what); XCTAssertFalse(after, what); XCTAssertFalse(try b.open(), what)
        }
    }
    /// Left out in an answer that is otherwise whole: off, as the pedal says it.
    func testAWholeAnswerWithoutTheMuteMeansOff() async throws {
        let b = try await Bench.ready(); defer { b.clean() }
        let r = try await b.run("empty", Self.cutAtTheMute(b) { $1 }, Script(b.pedal)), muted = await b.pedal.state.muteOutputs
        XCTAssertTrue(r.restored); XCTAssertTrue(r.loadedNothing); XCTAssertFalse(muted); XCTAssertFalse(try b.open())
    }
    /// The same after presets were loaded: the settings are bad only while the pedal is put back.
    func testAnIncompleteAnswerStopsTheWholeWayBack() async throws {
        let (b, _) = try await Bench.cutOff(); defer { b.clean() }
        let bent: [@Sendable ([UInt8]) -> [UInt8]] = [{ _ in [] }, { without(17, without(16, $0)) }]
        for bend in bent {
            let link = TestLink(b.pedal), before = await b.image(); link.change = { $0 == 66 ? bend($1) : $1 }
            let r = try await b.restore(link, Script(b.pedal)), after = await b.image()
            XCTAssertNil(r?.differences); XCTAssertTrue(try b.open()); XCTAssertEqual(after, before, "nothing was changed")
        }
    }

    // MARK: 3. a run that loaded nothing loads nothing

    func testNoPresetIsEverLoadedWhenOnlyTheMuteMayHaveChanged() async throws {
        let cases: [(ClosedRange<Int>, Bool)] = [(2...6, false), (2...6, true), (2...7, false), (2...99, false)]
        // The settings can't be read: the link drops, or the answer is empty. Meanwhile the owner has chosen another preset, and may have edited it.
        for (bad, muted) in cases { for (drops, edited) in [(true, false), (true, true), (false, false), (false, true)] {
            var s = Bench.state(); s.muteOutputs = muted
            let b = try await Bench.ready(s); defer { b.clean() }
            let pedal = b.pedal, person = Script(pedal); person.refuse = ["Drop them"]
            let link = Self.cutAtTheMute(b) { bad.contains($0) && !drops ? [] : $1 }
            let first = link.before!
            link.before = { [weak link] n, p in
                if !muted { await first(n, p) }
                if drops, Frame.type(of: p) == 65, let c = link?.connections, bad.contains(c) { link?.cutAt = n }
                if muted, link?.cutAt == nil, Frame.type(of: p) == 65, link?.packets.filter({ Frame.type(of: $0) == 65 }).count == 3 { link?.cutAt = n }   // muted already: nothing is sent, the run is cut at its first look
            }
            link.connecting = { n in guard n == 2 else { return }; try? await pedal.write(Messages.presetChange(index: 5)); await Self.settled(pedal); if edited { await Self.edit(pedal) } }
            let r = try await b.run("empty", link, person), what = "\(bad), muted \(muted), drops \(drops), edited \(edited)"
            XCTAssertTrue(r.loadedNothing, what)
            XCTAssertFalse(link.types.contains(29), what); let stays = await Self.kept(pedal), at = await pedal.state.presetIndex; XCTAssertEqual(stays, edited, what); XCTAssertEqual(at, 5, what)
            if try b.open() {
                let again = try await b.restore(TestLink(pedal), person), still = await Self.kept(pedal), on = await pedal.state.muteOutputs
                XCTAssertEqual(again?.restored, true, what); XCTAssertEqual(still, edited, what); XCTAssertEqual(on, muted, what)
            }
        } }
    }
    /// The answer to the mute can be in before the Mac hears that the write failed (a busy machine). The connection ends all the same:
    /// the run goes on with nothing, and what follows is as above.
    func testAnAnswerDoesNotMakeUpForAFailedWrite() async throws {
        for answerFirst in [true, false] {
            let b = try await Bench.ready(); defer { b.clean() }
            let link = Self.cutAtTheMute(b) { $0 <= 7 ? [] : $1 }, person = Script(b.pedal); link.answerFirst = answerFirst
            let r = try await b.run("empty", link, person), types = link.packets.compactMap { Frame.type(of: $0) }
            let mute = try XCTUnwrap(types.firstIndex(of: 67)); XCTAssertEqual(types[mute + 1], 91, "the next thing sent is a new connection's question")
            XCTAssertTrue(r.loadedNothing); XCTAssertFalse(types.contains(29)); XCTAssertNotNil(r.stopped)
        }
    }
    /// A question of which only one half is done stays open, whichever half that is.
    func testAQuestionNeedsItsWriteAndItsAnswer() async throws {
        for lost in ["the write never comes back, its answer does", "the answer never comes"] {
            let b = await Bench(), link = TestLink(b.pedal); defer { b.clean() }
            let wire = try await Wire.open(link, expecting: nil, check: LastCheck(mayWrite: false), log: try PacketLog(url: nil))
            if lost.hasPrefix("the write") { link.hangAt = link.packets.count + 1; link.cutAfter = true } else { link.change = { $0 == 2 ? nil : $1 } }
            do { _ = try await wire.ask(.state); XCTFail(lost) } catch { XCTAssertEqual(error as? KitError, .unexpected("no answer to \"\(KitMessage.state.text)\" within \(Int(KitMessage.state.patience)) s"), lost) }
            await wire.close()
        }
    }
    /// And the last check lets no load through then, whatever the code above it does.
    func testTheLastCheckRefusesALoadForSuchARun() async throws {
        let b = try await Bench.ready(); defer { b.clean() }
        let s = try RunFolder(b.root).runs()[0].snapshot(), check = LastCheck(mayWrite: true)
        for load in [false, true] {
            check.begin(s, loaded: load, mayLoad: load)
            check.heard(66, StateEncoder.settings({ var d = Bench.state(); d.muteOutputs = true; return d }())); check.heard(2, Hex.bytes(s.preset.state))
            XCTAssertEqual(check.refusal(KitMessage.load(preset: s.activePreset, footswitch: 4).bytes) == nil, load)
        }
    }

    // MARK: 4. after "no, keep my edits"

    func testTheInstructionsNeverStartWithALoadThatLosesTheEdits() async throws {
        let b = try await Bench.ready(); defer { b.clean() }
        let pedal = b.pedal, link = TestLink(pedal), person = Script(pedal); person.refuse = ["Drop them"]
        link.before = { [weak link] n, p in if link?.cutAt == nil, Frame.type(of: p) == 3 { link?.cutAt = n } }
        link.connecting = { n in guard n == 2 else { return }; try? await pedal.write(Messages.presetChange(index: 5)); await Self.settled(pedal); await Self.edit(pedal) }
        let r = try await b.run("empty", link, person)
        XCTAssertTrue(r.keptEdits); XCTAssertTrue(try b.open()); let muted = await pedal.state.muteOutputs; XCTAssertTrue(muted, "what the text has to warn of")
        let report = try String(contentsOf: r.folder.appendingPathComponent("report.txt"), encoding: .utf8)
        for text in [person.said.all.last!, report] {
            let after = String(text[try XCTUnwrap(text.range(of: "YOUR UNSAVED EDITS")).lowerBound...])
            var from = after.startIndex
            for next in ["still open", "may still be ON", "Save your edits first", "Load no preset before that", "turned down", "Run \"restore\"", "check Mute Guitar Output", "it was OFF", "can't finish", "first save any unsaved edits", "load preset"] {
                from = try XCTUnwrap(after.range(of: next, range: from..<after.endIndex), "\"\(next)\" is missing or in the wrong place:\n\(after)").upperBound
            }
        }
        XCTAssertTrue(person.asked.contains { $0.contains("the output may stay muted") })
    }

    // MARK: which checks made a read-only session

    func testOnlyASessionOfTheSameChecksAllowsAWritingTest() async throws {
        for other in [nil, Look.checks - 1, Look.checks + 1] {
            let b = try await Bench.ready(); defer { b.clean() }
            do {   // the folder is locked for as long as it is open
                let run = try RunFolder(b.root).runs()[0]; var r = try run.record()
                XCTAssertEqual(r.checks, Look.checks); r.checks = other; try run.save(r); XCTAssertEqual(try run.record().checks, other)
            }
            let link = TestLink(b.pedal)
            do { _ = try await b.run("empty", link, Script(b.pedal)); XCTFail("ran on \(String(describing: other))") } catch { XCTAssertTrue("\(error)".contains("checked something else"), "\(error)") }
            XCTAssertEqual(link.connections, 0)
        }
    }
    /// Whoever changes what a session checks has to count it: then this digest changes, and with it `Look.checks` must.
    func testAChangeToTheChecksIsCounted() throws {
        let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/PedalTestKit")
        var all = Data(); for f in ["Look", "Snapshot", "Wire", "KitMessage"] { all += try Data(contentsOf: dir.appendingPathComponent(f + ".swift")) }
        let digest = SHA256.hash(data: all).prefix(6).map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual("\(Look.checks) \(digest)", "4 6bde116285db", "The code of the read-only session has changed. If it checks anything else now, give Look.checks a new number; then put the new digest here.")
    }
}
