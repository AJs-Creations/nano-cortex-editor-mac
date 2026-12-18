import XCTest
import NanoCore
@testable import PedalTestKit

/// The last check of a writing test, message by message: what may go out, and on whose word.
final class LastCheckTests: XCTestCase {
    private final class Clock: @unchecked Sendable { var now = ContinuousClock.now }
    /// Presets 63 and 64 are the run's; preset 2 is the one that was loaded.
    private struct Desk {
        let check: LastCheck, clock = Clock(), before: Snapshot
        var d: StateDump { before.preset.dump }
        init(begun: Bool = true, released: Bool = true, saved: Set<Int> = [], mayWrite: Bool = true) async throws {
            let b = await Bench(sounds: true), log = try PacketLog(url: nil), clock = clock
            before = try await Look.read(Wire.open(TestLink(b.pedal), expecting: nil, check: LastCheck(mayWrite: false), log: log))
            check = LastCheck(mayWrite: mayWrite, now: { clock.now })
            if begun { check.begin(before, loaded: false) }
            if released { check.release([62: "KIT A 63", 63: "KIT A 64"], saved: saved) }
        }
        func mute(_ on: Bool = true) { check.heard(66, without(16, Hex.bytes(before.settings)) + (on ? ProtoWriter().int(16, 1).build() : [])) }
        func state(_ preset: Int, dirty: Bool = false, feet: Int? = nil, on: [UInt8] = [0, 1, 1, 1, 1], lists names: [Int: String]? = nil) {
            var body = without(13, without(31, without(41, Hex.bytes(before.preset.state))))
            if feet != nil { body = without(14, body) }
            body += ProtoWriter().int(13, UInt64(preset)).bytes(31, on).int(41, dirty ? 1 : 0).build()
            if let feet { body += ProtoWriter().int(14, UInt64(feet)).build() }
            if let names { for i in 0..<64 { body += ProtoWriter().message(18, names[i].map { ProtoWriter().string(1, $0) } ?? ProtoWriter().string(1, "").message(4, ProtoWriter().string(1, "").string(2, ""))).build() } }
            check.heard(2, body)
        }
        func goes(_ m: KitMessage) -> Bool { check.refusal(m.bytes) == nil }
    }
    private static let edits: [KitMessage] = [.knob(0, raw: 90), .gateOn(true), .effectOn(.pre1, true), .useCapture(slot: 2), .useCab(slot: 1), .effectModel(.pre1, id: 0x1B), .effectValue(.pre1, index: 0, value: 0.5), .setExpression(preset: 62, ExpressionAssignments())]

    func testTheFixturesAreWhatTheCheckReads() async throws {
        let k = try await Desk(); k.mute(); k.state(62); XCTAssertTrue(k.goes(.knob(0, raw: 1)), "or every refusal below proves nothing")
    }
    func testEveryMessageHasOneReading() throws {
        var all = Self.edits + [.mute(true), .mute(false), .load(preset: 63, footswitch: 4), .save(preset: 62, name: "KIT A 63"), .empty(preset: 62), .effect(.post3)]
        all += KitMessage.knobs.map { .knob($0, raw: 255) } + Slot.allCases.flatMap { s in Models.list(for: s.rawValue).compactMap { $0.id.map { .effectModel(s, id: Varint.read($0, at: 0)!.0) } } }
        for m in all {
            let good = m.bytes; XCTAssertEqual(KitMessage(good), m, m.text)
            for p in [good + [0], Array(good.dropLast()), Frame.single(body: Frame.body(of: good)! + [0x78, 1], type: Frame.type(of: good)!)] { XCTAssertNil(KitMessage(p), m.text) }
            for i in good.indices { for bit in 0..<8 { var p = good; p[i] ^= 1 << bit; if let other = KitMessage(p) { XCTAssertEqual(other.bytes, p) } } }
        }
        XCTAssertNil(KitMessage([0x08, 0xC0, 0x08, 0x02, 0x18, 0x3E, 0x32, 0, 0, 0, 0x41, 0, 0, 0]), "the review's packet")
    }
    func testNothingChangesBeforeTheStateIsStored() async throws {
        let none = try await Desk(begun: false), half = try await Desk(released: false), look = try await Desk(mayWrite: false)
        for m in Self.edits + [.mute(true), .load(preset: 62, footswitch: 4), .save(preset: 62, name: "KIT A 63"), .empty(preset: 62)] {
            for k in [none, look] { k.mute(); k.state(62, lists: [:]); XCTAssertFalse(k.goes(m), m.text) }
            half.mute(); half.state(62, lists: [:])
            let early: Bool = switch m { case .mute, .load: true; default: false }
            XCTAssertEqual(half.goes(m), early, m.text)
        }
    }
    func testAnEditNeedsTheMuteAndATestPresetJustConfirmed() async throws {
        let k = try await Desk()
        for m in Self.edits {
            k.mute(); k.state(62); XCTAssertTrue(k.goes(m), m.text)
            XCTAssertFalse(k.goes(m), "\(m.text): the pedal's word counts once")
            k.mute(false); k.state(62); XCTAssertFalse(k.goes(m), m.text)
            k.mute(); k.state(5); XCTAssertFalse(k.goes(m), m.text)
            k.mute(); XCTAssertFalse(k.goes(m), m.text)
            k.state(62); XCTAssertFalse(k.goes(m), m.text)
            k.mute(); k.state(62); k.clock.now += .seconds(3); XCTAssertFalse(k.goes(m), "\(m.text): too old")
            k.mute(); k.state(62); k.check.heard(29, []); XCTAssertFalse(k.goes(m), "\(m.text): a footswitch")
            k.mute(); k.state(62); k.check.forget(); XCTAssertFalse(k.goes(m), "\(m.text): another connection")
        }
        k.mute(); k.state(63); XCTAssertFalse(k.goes(.setExpression(preset: 62, ExpressionAssignments())), "not the loaded preset")
    }
    func testASaveNeedsAnEmptyPresetOfThisRun() async throws {
        let k = try await Desk()
        func save(_ p: Int, _ name: String, _ lists: [Int: String], feet: Int? = nil, on: Int = 62) -> Bool { k.mute(); k.state(on, feet: feet, lists: lists); return k.goes(.save(preset: p, name: name)) }
        XCTAssertFalse(save(62, "KIT A 63", [62: "Mine"])); XCTAssertFalse(save(62, "KIT A 63", [62: "KIT A 63"]), "the name alone is no proof")
        XCTAssertFalse(save(5, "KIT A 6", [:])); XCTAssertFalse(save(62, "Other", [:])); XCTAssertFalse(save(62, "KIT A 63", [:], feet: 62)); XCTAssertFalse(save(62, "KIT A 63", [:], on: 5))
        k.mute(); k.state(62); XCTAssertFalse(k.goes(.save(preset: 62, name: "KIT A 63")), "without the list")
        XCTAssertTrue(save(62, "KIT A 63", [:])); XCTAssertTrue(save(62, "KIT A 63", [62: "KIT A 63"]), "its own again")
    }
    func testOnlyWhatThisRunSavedIsEmptied() async throws {
        let k = try await Desk(saved: [62])
        func empty(_ p: Int, _ lists: [Int: String], on: Int = 1, feet: Int? = nil) -> Bool { k.mute(); k.state(on, feet: feet, lists: lists); return k.goes(.empty(preset: p)) }
        XCTAssertTrue(empty(62, [62: "KIT A 63"]))
        XCTAssertFalse(empty(62, [62: "Mine"])); XCTAssertFalse(empty(62, [:])); XCTAssertFalse(empty(63, [63: "KIT A 64"]), "never saved there"); XCTAssertFalse(empty(5, [5: "KIT A 6"]))
        XCTAssertFalse(empty(62, [62: "KIT A 63"], on: 62), "loaded"); XCTAssertFalse(empty(62, [62: "KIT A 63"], feet: 62), "on a footswitch")
    }
    func testLoadingAndTheMute() async throws {
        let k = try await Desk(), active = k.before.activePreset
        k.state(active, dirty: true); XCTAssertTrue(k.goes(.mute(false)), "nothing but the mute was touched, and the edits stay")
        k.state(active); XCTAssertFalse(k.goes(.load(preset: 3, footswitch: 4)), "not muted"); k.mute(false); k.state(active); XCTAssertFalse(k.goes(.load(preset: 3, footswitch: 4)))
        k.mute(); XCTAssertFalse(k.goes(.load(preset: 3, footswitch: 4)), "nothing said about unsaved edits")
        k.mute(); k.state(active, dirty: true); XCTAssertFalse(k.goes(.load(preset: 3, footswitch: 4)), "somebody's unsaved edits")
        k.mute(); k.state(active, dirty: true); k.check.allowDrop(); XCTAssertTrue(k.goes(.load(preset: 3, footswitch: 4)), "they may go")
        k.mute(); k.state(active, dirty: true); XCTAssertFalse(k.goes(.load(preset: 3, footswitch: 4)), "for that one load")
        k.check.allowDrop(); k.check.forget(); k.mute(); k.state(active, dirty: true); XCTAssertFalse(k.goes(.load(preset: 3, footswitch: 4)), "and that connection")
        k.mute(); k.state(62, dirty: true); XCTAssertTrue(k.goes(.load(preset: 3, footswitch: 4)), "the kit's own edits of a test preset")
        k.mute(); k.state(active); XCTAssertTrue(k.goes(.load(preset: 3, footswitch: 4))); k.mute(); k.state(active); XCTAssertTrue(k.goes(.load(preset: k.d.footswitch[.ia], footswitch: 0)))
        let other = (0..<64).first { $0 != k.d.footswitch[.ia] }!
        k.mute(); k.state(active); XCTAssertFalse(k.goes(.load(preset: other, footswitch: 0)), "would not be that footswitch's preset")
        k.state(active); XCTAssertTrue(k.goes(.mute(false))); XCTAssertFalse(k.goes(.mute(false)))
        k.state(active, dirty: true); XCTAssertFalse(k.goes(.mute(false))); k.state(62); XCTAssertFalse(k.goes(.mute(false)))
    }
    func testAnEffectIsReadOnlyRightAfterThePedalSaidItIsOn() async throws {
        let k = try await Desk(released: false)
        XCTAssertFalse(k.goes(.effect(.pre1)))
        k.state(5, on: [0, 1, 1, 1, 1]); XCTAssertFalse(k.goes(.effect(.pre2)), "off"); k.state(5, on: [0, 1, 1, 1, 1]); XCTAssertTrue(k.goes(.effect(.pre1)))
        XCTAssertFalse(k.goes(.effect(.pre1)), "each read needs its own")
        k.state(5); k.clock.now += .seconds(3); XCTAssertFalse(k.goes(.effect(.pre1)))
        k.state(5); k.check.heard(31, ProtoWriter().int(1, 1).int(3, 4).int(4, 1).build()); XCTAssertFalse(k.goes(.effect(.pre1)), "switched off since")
        k.state(5); XCTAssertTrue(k.goes(.effect(.pre1)), "and asked again")
        k.check.heard(2, without(31, Hex.bytes(k.before.preset.state))); XCTAssertFalse(k.goes(.effect(.pre1)), "an answer without the on/off list")
    }
}
