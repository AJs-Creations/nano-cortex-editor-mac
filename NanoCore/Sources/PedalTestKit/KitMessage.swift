// Every message the kit can send, as a closed list. A packet goes out only as one of these: the last check reads the
// bytes back into this type and refuses whatever does not encode to the very same bytes (LastCheck.swift), so there is
// one reading of a packet and no room for a second one.
//
// Not on the list, so the kit can't send it: loading a capture or cab into a slot, a cab's mic and position, its level and
// filters (nobody knows whether they belong to the preset or to the slot that other presets share), tempo, tuner, renaming
// or moving a preset, footswitch assignments, every setting but Mute Guitar Output.

import Foundation
import NanoCore

public enum KitMessage: Equatable, Sendable {
    /// 91: the serial number, the firmware build and the pedal's name. The official app sends it all the time.
    case identity
    /// 1: the 64 presets, 25 capture slots and 5 cab slots, with the current state.
    case lists
    /// 1: the current state alone.
    case state
    /// 65: the global settings, both mutes included.
    case settings
    /// 76: the capture and cab library.
    case library
    /// 17, slot 1–25.
    case captureDetails(slot: Int)
    /// 60, preset 0–63.
    case expression(preset: Int)
    /// 95 as the official app sends it (TRACE-2026-10-09 §2.12): the preset's index and the cab slot, 1–5.
    case cab(preset: Int, slot: Int)
    /// 137: the values of the effect in a slot. Only of one that is on: this read crashed a pedal when it was off.
    case effect(Slot)

    // What follows changes something. Only a writing test may send it, under the rules of `LastCheck`.

    /// 67: Mute Guitar Output.
    case mute(Bool)
    /// 29, never an assignment. `footswitch`: the one the preset is on, 4 = none.
    case load(preset: Int, footswitch: Int)
    /// 3: the sound that plays, into `preset`.
    case save(preset: Int, name: String)
    /// 50.
    case empty(preset: Int)
    /// 26: 0–4 gain, level, bass, mid, treble, 10 capture volume, 11 gate amount; raw 0–255.
    case knob(Int, raw: Int)
    /// 31.
    case gateOn(Bool), effectOn(Slot, Bool)
    /// 28: which of the 25 capture or 5 cab slots the preset plays.
    case useCapture(slot: Int), useCab(slot: Int)
    /// 136: an effect of the editors' list, by its id.
    case effectModel(Slot, id: UInt64)
    /// 99: one value, 0–1, by its place on the wire.
    case effectValue(Slot, index: Int, value: Float)
    /// 62.
    case setExpression(preset: Int, ExpressionAssignments)

    static let knobs = [0, 1, 2, 3, 4, 10, 11]

    /// Nothing on the pedal is different after it.
    var isRead: Bool {
        switch self {
        case .identity, .lists, .state, .settings, .library, .captureDetails, .expression, .cab, .effect: true
        case .mute, .load, .save, .empty, .knob, .gateOn, .effectOn, .useCapture, .useCab, .effectModel, .effectValue, .setExpression: false
        }
    }

    public var bytes: [UInt8] {
        switch self {
        case .identity: Writes.keepAlive
        case .lists: Writes.metadataRequest
        case .state: Writes.stateRequest
        case .settings: Writes.settingsRequest
        case .library: Writes.libraryRequest
        case .captureDetails(let slot): Writes.captureDetails(slot: slot)
        case .expression(let preset): Writes.expressionRead(index: preset)
        case .cab(let preset, let slot): Frame.single(body: ProtoWriter().int(3, UInt64(preset)).int(4, UInt64(slot - 1)).build(), type: 95)
        case .effect(let slot): Writes.fxParamRefresh(slot)
        case .mute(let on): Writes.monitoring(.outputs, on: on)
        case .load(let preset, let footswitch): Messages.presetChange(index: preset, footswitchSlot: footswitch)
        case .save(let preset, let name): Writes.save(index: preset, name: name)
        case .empty(let preset): Writes.deletePreset(index: preset)
        case .knob(let id, let raw): Frame.single(body: ProtoWriter().int(3, UInt64(id)).int(4, UInt64(raw)).int(5, 0).build(), type: 26)
        case .gateOn(let on): Writes.gateEnabled(on)
        case .effectOn(let slot, let on): Writes.fxEnabled(slot, on)
        case .useCapture(let slot): Writes.captureSelect(slot: slot)
        case .useCab(let slot): Writes.cabSelect(slot: slot)
        case .effectModel(let slot, let id): Writes.fxModel(slot, id: Varint.encode(id))
        case .effectValue(let slot, let index, let value): Writes.fxParam(slot, index: index, normalized: value)
        case .setExpression(let preset, let set): Writes.expressionSave(index: preset, set)
        }
    }

    /// The message these bytes are; nil for anything that is not exactly one of the list.
    public init?(_ packet: [UInt8]) {
        guard let m = Frame.message(in: packet), let f = ProtoFields.whole(m.body) else { return nil }
        func number(_ field: Int, _ range: ClosedRange<Int>) -> Int? { f.int(field).flatMap { Int(exactly: $0) }.flatMap { range.contains($0) ? $0 : nil } }
        let read: KitMessage? = switch m.type {
        case 1: f.int(3) == nil ? .lists : .state
        case 3: number(3, 0...63).flatMap { p in f.string(5).map { .save(preset: p, name: $0) } }
        case 26: number(3, 0...11).flatMap { id in Self.knobs.contains(id) ? number(4, 0...255).map { .knob(id, raw: $0) } : nil }
        case 28: f.int(3) == 4 ? number(4, 0...24).map { .useCapture(slot: $0 + 1) } : f.int(3) == 3 ? number(4, 1...5).map { .useCab(slot: $0) } : nil
        case 29: number(4, 0...63).flatMap { p in number(9, 0...4).map { .load(preset: p, footswitch: $0) } }
        case 31: number(3, 4...9).flatMap { b in number(4, 0...1).map { b == 9 ? .gateOn($0 == 0) : .effectOn(Slot.allCases[b - 4], $0 == 0) } }
        case 50: number(3, 0...63).map { .empty(preset: $0) }
        case 62: number(3, 0...63).map { .setExpression(preset: $0, ExpressionAssignments.parse(save: m.body).set) }
        case 67: [true, false].map { KitMessage.mute($0) }.first { $0.bytes == packet }
        case 99: number(3, 0...4).flatMap { s in number(4, 0...31).flatMap { i in f.first(5)?.float32.flatMap { (0...1).contains($0) ? .effectValue(Slot.allCases[s], index: i, value: $0) : nil } } }
        case 136: number(3, 0...4).flatMap { s in
            f.int(4).flatMap { id in Models.byId(Varint.encode(id).map { String(format: "%02X", $0) }.joined(), in: Slot.allCases[s].rawValue) != nil ? .effectModel(Slot.allCases[s], id: id) : nil } }
        case 137: number(3, 0...4).map { .effect(Slot.allCases[$0]) }
        case 17: number(3, 0...24).map { .captureDetails(slot: $0 + 1) }
        case 60: number(3, 0...63).map { .expression(preset: $0) }
        case 65: .settings
        case 76: .library
        case 91: .identity
        case 95: number(3, 0...63).flatMap { p in number(4, 0...4).map { .cab(preset: p, slot: $0 + 1) } }
        default: nil
        }
        guard let read, read.bytes == packet else { return nil }
        self = read
    }

    /// The type of the answer; nil: the pedal doesn't answer it, a state read shows what became of it.
    public var reply: UInt32? {
        switch self {
        case .identity: 92
        case .lists, .state: 2
        case .settings: 66
        case .library: 77
        case .captureDetails: 18
        case .expression: 61
        case .cab: 96
        case .effect: 138
        case .mute: 68
        case .load: 30
        case .save: 4
        case .empty: 51
        case .setExpression: 63
        case .knob, .gateOn, .effectOn, .useCapture, .useCab, .effectModel, .effectValue: nil
        }
    }
    /// How long the pedal may take, the sending included.
    public var patience: Double { switch self { case .lists, .library, .save, .empty: 10; default: 5 } }

    public var text: String {
        switch self {
        case .identity: "read serial number and firmware"
        case .lists: "read presets, capture slots and cab slots"
        case .state: "read the loaded preset"
        case .settings: "read settings and mutes"
        case .library: "read the library"
        case .captureDetails(let slot): "read capture slot \(slot)"
        case .expression(let preset): "read expression of preset \(preset + 1)"
        case .cab(let preset, let slot): "read cab slot \(slot) of preset \(preset + 1)"
        case .effect(let slot): "read \(slot.title) values"
        case .mute(let on): "Mute Guitar Output \(on ? "ON" : "OFF")"
        case .load(let preset, _): "load preset \(preset + 1)"
        case .save(let preset, let name): "SAVE PRESET \(preset + 1) as \"\(name)\""
        case .empty(let preset): "EMPTY PRESET \(preset + 1)"
        case .knob(let id, let raw): "\(id < 5 ? "amp " + AmpKnob.allCases[id].rawValue : id == 10 ? "capture volume" : "gate amount") = raw \(raw)"
        case .gateOn(let on): "gate \(on ? "on" : "off")"
        case .effectOn(let slot, let on): "\(slot.title) \(on ? "on" : "off")"
        case .useCapture(let slot): "use capture slot \(slot)"
        case .useCab(let slot): "use cab slot \(slot)"
        case .effectModel(let slot, let id): "\(slot.title): effect \(id)"
        case .effectValue(let slot, let index, let value): "\(slot.title) value \(index) = \(value)"
        case .setExpression(let preset, let set): "set \(set.count) expression assignments of preset \(preset + 1)"
        }
    }
}

/// Names of what the pedal sends, for the log.
enum Incoming {
    static let names: [UInt32: String] = [
        2: "state", 4: "save reply", 18: "capture details", 26: "knob", 28: "slot select", 29: "PRESET CHANGED ON THE PEDAL", 30: "load reply", 31: "on/off",
        51: "empty reply", 61: "expression", 63: "expression reply", 64: "expression notice", 66: "settings", 68: "settings reply", 77: "library", 92: "serial number and firmware",
        94: "cab notice", 96: "cab", 99: "effect parameter", 115: "unsaved-edits mark", 138: "effect values",
    ]
    static func name(_ type: UInt32) -> String { names[type] ?? "type \(type)" }
    /// Answers: never sent by the pedal on its own.
    static let replies: Set<UInt32> = [2, 4, 18, 30, 51, 61, 63, 66, 68, 77, 92, 96, 138]
    /// Something was turned, switched, loaded or edited.
    static let follows: Set<UInt32> = [28, 31, 115]
    static let changes: Set<UInt32> = [26, 28, 29, 31, 94, 99, 115]
}

public enum Hex {
    public static func text(_ b: [UInt8]) -> String { SessionRecorder.hex(b) }
    public static func bytes(_ s: String) -> [UInt8] { s.split(separator: " ").compactMap { UInt8($0, radix: 16) } }
}
