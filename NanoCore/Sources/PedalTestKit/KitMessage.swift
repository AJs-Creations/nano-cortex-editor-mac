// Every message the kit can send, as a closed list. A packet goes out only as one of these: the last check reads the
// bytes back into this type and refuses whatever does not encode to the very same bytes (LastCheck.swift), so there is
// one reading of a packet and no room for a second one.
//
// This list holds reads only. The kit has no code that builds a message which changes something on the pedal. Reading
// the values of an effect (type 137) is not on it either: that read crashed a pedal when the effect was off.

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
        }
    }

    /// The message these bytes are; nil for anything that is not exactly one of the list.
    public init?(_ packet: [UInt8]) {
        guard let m = Frame.message(in: packet), let f = ProtoFields.whole(m.body) else { return nil }
        func number(_ field: Int, _ range: ClosedRange<Int>) -> Int? { f.int(field).flatMap { Int(exactly: $0) }.flatMap { range.contains($0) ? $0 : nil } }
        let read: KitMessage? = switch m.type {
        case 1: f.int(3) == nil ? .lists : .state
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

    /// The type of the answer.
    public var reply: UInt32 {
        switch self {
        case .identity: 92
        case .lists, .state: 2
        case .settings: 66
        case .library: 77
        case .captureDetails: 18
        case .expression: 61
        case .cab: 96
        }
    }
    /// How long the pedal may take, the sending included.
    public var patience: Double { switch self { case .lists, .library: 10; default: 5 } }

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
    /// Something was turned, switched, loaded or edited. The kit only reads, so it wasn't the kit.
    static let changes: Set<UInt32> = [26, 28, 29, 31, 94, 99, 115]
}

public enum Hex {
    public static func text(_ b: [UInt8]) -> String { SessionRecorder.hex(b) }
    public static func bytes(_ s: String) -> [UInt8] { s.split(separator: " ").compactMap { UInt8($0, radix: 16) } }
}
