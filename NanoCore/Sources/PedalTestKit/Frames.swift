// The frames the kit builds itself. Each has the same layout as one the editors or the official app already send
// (PROTOCOL-NOTES §4, §8, §10; TRACE-2026-10-09 §2.12); they differ from `Writes` only in carrying the raw device value,
// so that a value read from the pedal can be put back without a conversion in between.

import Foundation
import NanoCore

enum KitFrames {
    static func frame(_ w: ProtoWriter, _ type: UInt32) -> [UInt8] { Frame.single(body: w.build(), type: type) }
    /// Type 26 with a raw 0–255 value. `id`: 0–4 gain, level, bass, mid, treble; 10 capture volume; 11 gate.
    static func control(id: UInt64, raw: Int) -> [UInt8] { frame(ProtoWriter().int(3, id).int(4, UInt64(max(0, min(255, raw)))).int(5, 0), 26) }
    static let captureVolumeId: UInt64 = 10, gateId: UInt64 = 11
    /// Type 94 with one tone value as it is on the wire: field 5 level, 6 high pass, 7 low pass. Never field 3 (mic and
    /// position), which changes the cab slot for every preset at once.
    static func cabTone(field: Int, value: Float) -> [UInt8] { frame(ProtoWriter().float32(field, value), 94) }
    /// Type 95 as the official app sends it: field 3 the preset's index, field 4 the cab slot − 1 (5 = the library cab).
    static func cabRead(preset: Int, slot: Int) -> [UInt8] { frame(ProtoWriter().int(3, UInt64(preset)).int(4, UInt64(max(1, slot) - 1)), 95) }
}

/// What a message type is, for the log and the dry run.
enum MessageNames {
    static let names: [UInt32: String] = [
        1: "read state or lists", 2: "state", 3: "SAVE PRESET", 4: "save reply", 17: "read capture details", 18: "capture details",
        26: "knob", 28: "slot select", 29: "load preset", 30: "load reply / ack", 31: "on/off", 50: "EMPTY PRESET", 51: "empty reply",
        60: "read expression", 61: "expression", 62: "write expression", 63: "expression reply", 64: "expression notice", 65: "read settings", 66: "settings",
        67: "write setting", 68: "settings reply", 76: "read library", 77: "library", 94: "cab tone", 95: "read cab", 96: "cab",
        99: "effect parameter", 115: "unsaved-edits mark", 136: "effect model", 137: "read effect", 138: "effect values",
    ]
    static func name(_ type: UInt32) -> String { names[type] ?? "unknown" }

    /// One line for a message the kit sends, e.g. "SAVE PRESET 62 as "KIT TEST 62"".
    static func describe(_ type: UInt32, _ body: [UInt8]) -> String {
        let f = ProtoFields.parse(body)
        let preset = { "\(Int(f.int(3) ?? 0) + 1)" }
        let slot = { (base: UInt64) -> String in Slot.allCases.first { $0.modelSlot + base == (f.int(3) ?? 0) }?.title ?? "block \(f.int(3) ?? 0)" }
        switch type {
        case 1: return f.int(3) == nil ? "read lists and state" : "read state"
        case 3: return "SAVE PRESET \(preset()) as \"\(f.string(5) ?? "")\""
        case 26:
            let id = Int(f.int(3) ?? 0), name = id < 5 ? "amp " + AmpKnob.allCases[id].rawValue : id == 10 ? "capture volume" : id == 11 ? "gate reduction" : "control \(id)"
            return "\(name) = raw \(f.int(4) ?? 0)"
        case 28: return (f.int(3) == 4 ? "select capture slot \((f.int(4) ?? 0) + 1)" : f.int(3) == 3 ? "select cab slot \(f.int(4) ?? 0)" : "capture off")
        case 29: return "load preset \(Int(f.int(4) ?? 0) + 1)"
        case 31: return (f.int(3) == 9 ? "gate" : slot(4)) + (f.int(4) == 0 ? " on" : " off")
        case 50: return "EMPTY PRESET \(preset())"
        case 60: return "read expression of preset \(preset())"
        case 62: return "write expression of preset \(preset())" + (f.fields.count == 1 ? " (none)" : "")
        case 67: return "Mute Guitar Output " + (f.int(13) == 1 ? "ON" : "OFF")
        case 94:
            let names = [5: "cab level", 6: "cab high pass", 7: "cab low pass"]
            return names.compactMap { n, name in f.first(n)?.float32.map { "\(name) = \($0)" } }.joined(separator: ", ")
        case 95: return "read cab slot \((f.int(4) ?? 0) + 1) of preset \(preset())"
        case 99: return "\(slot(0)) parameter \(f.int(4) ?? 0) = \(f.first(5)?.float32 ?? 0)"
        case 136: return "\(slot(0)) effect id \(f.int(4) ?? 0)"
        case 137: return "read \(slot(0)) parameters"
        default: return name(type)
        }
    }
}

public enum Hex {
    public static func text(_ b: [UInt8]) -> String { SessionRecorder.hex(b) }
    public static func bytes(_ s: String) -> [UInt8] { s.split(separator: " ").compactMap { UInt8($0, radix: 16) } }
}
