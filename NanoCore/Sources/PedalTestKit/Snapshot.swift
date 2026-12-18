// What the pedal held before the run, as the raw replies it gave, and the comparison with what it holds afterwards.
// Raw bytes, so nothing the kit can't decode is lost and every changed field shows up.

import Foundation
import NanoCore

/// One preset, read while it was loaded.
public struct PresetState: Codable, Equatable, Sendable {
    public var index: Int
    public var state: String                 // type 2 body
    /// Slot → type 138 body, only for effects that were on.
    public var effects: [String: String] = [:]
    /// Effects that are off: the pedal isn't asked for their values.
    public var unread: [String] = []
    public var cab: String?                  // type 96 body, when a cab is on
    public var expression: String            // type 61 body

    var dump: StateDump { StateDump.parse(Hex.bytes(state)) }
    var fields: ProtoFields { ProtoFields.parse(Hex.bytes(state)) }
    func floats(_ slot: Slot) -> [Float]? { effects[slot.rawValue].map { FXParams.parse(body: Hex.bytes($0)) } }
    /// No capture, no cab and no effects: what an empty preset loads as.
    var isEmptySound: Bool {
        let d = dump
        return !d.captureOn && !d.cabOn && d.fx.values.allSatisfy { ($0.modelIdHex ?? "00") == "00" }
    }
}

public struct Snapshot: Codable, Equatable, Sendable {
    public var takenAt: String
    public var firmware: String
    /// State field 25: an id of the pedal, so a restore never runs on another one.
    public var pedalId: String?
    public var activePreset: Int
    /// State field 40: which footswitch the active preset was on (4 = none).
    public var activeFootswitch: Int
    public var settings: String              // type 66 body: both mutes and the rest
    public var captureSlots: [String]        // records of fields 17, 18, 19: raw
    public var presets: [String]
    public var cabSlots: [String]
    /// Index → the preset as it was: the active one and every one a test uses.
    public var states: [Int: PresetState] = [:]

    var muted: Bool { DeviceSettings.parse(Hex.bytes(settings)).muteOutputs }
    var footswitch: Footswitches? { states[activePreset]?.dump.footswitch }
    func presetName(_ i: Int) -> String { presets.indices.contains(i) ? ProtoFields.parse(Hex.bytes(presets[i])).string(1) ?? "" : "" }
    var emptyPresets: [Int] { presets.indices.filter { presetName($0).isEmpty } }

    static func records(_ lists: ProtoFields, _ field: Int) -> [String] { lists[field].compactMap(\.bytes).map(Hex.text) }
}

public struct Difference: Equatable, Sendable, CustomStringConvertible {
    public var what: String, before: String, after: String
    public var description: String { "\(what): was \(before), is now \(after)" }
}

public enum Compare {
    static let stateNames: [Int: String] = [
        3: "amp gain", 4: "amp level", 5: "amp bass", 6: "amp mid", 7: "amp treble", 9: "capture bank", 10: "field 10 (capture bank)", 11: "capture position", 12: "cab slot",
        13: "active preset", 14: "footswitch IA", 15: "footswitch IB", 24: "firmware", 25: "pedal id", 31: "effects on/off", 32: "capture", 33: "cab/IR", 34: "capture details",
        35: "cab/IR details", 38: "footswitch IIA", 39: "footswitch IIB", 40: "current footswitch", 41: "unsaved edits", 44: "capture volume", 46: "tuner reference", 48: "Pre FX 1 effect", 49: "Pre FX 2 effect",
        50: "Post FX 1 effect", 51: "Post FX 2 effect", 52: "Post FX 3 effect", 53: "gate reduction", 54: "gate off", 55: "global tempo", 56: "tempo", 60: "tempo screen", 61: "MIDI clock", 63: "tuner mute",
    ]
    static let settingNames: [Int: String] = [5: "device name", 6: "LED brightness", 15: "Mute Guitar Input", 16: "Mute Guitar Output", 17: "USB volume"]

    static func text(_ v: [ProtoValue]) -> String {
        v.isEmpty ? "not set" : v.map { value in
            switch value {
            case .varint(let x): return "\(x)"
            case .fixed32: return "\(value.float32 ?? 0)"
            case .fixed64(let b): return Hex.text(b)
            case .bytes(let b):
                if let s = String(bytes: b, encoding: .utf8), !s.isEmpty, s.unicodeScalars.allSatisfy({ $0.value >= 32 }) { return "\"\(s)\"" }
                return "[" + Hex.text(b) + "]"
            }
        }.joined(separator: ", ")
    }
    /// Every field of two messages that differs; `ignoring` are field numbers.
    static func messages(_ a: [UInt8], _ b: [UInt8], _ what: String, names: [Int: String] = [:], ignoring: Set<Int> = []) -> [Difference] {
        let x = ProtoFields.parse(a), y = ProtoFields.parse(b)
        return Set(x.fields.keys).union(y.fields.keys).subtracting(ignoring).sorted().compactMap { n in
            x[n] == y[n] ? nil : Difference(what: "\(what), \(names[n] ?? "field \(n)")", before: text(x[n]), after: text(y[n]))
        }
    }
    static func presets(_ a: PresetState, _ b: PresetState, _ what: String, ignoring: Set<Int> = []) -> [Difference] {
        var out = messages(Hex.bytes(a.state), Hex.bytes(b.state), what, names: stateNames, ignoring: ignoring)
        for slot in Slot.allCases {
            let x = a.floats(slot), y = b.floats(slot)
            if x == y { continue }
            let id = b.dump.fx[slot.rawValue]?.modelIdHex ?? "", model = Models.byId(id, in: slot.rawValue)
            for i in 0..<max(x?.count ?? 0, y?.count ?? 0) {
                let p = x.flatMap { i < $0.count ? $0[i] : nil }, q = y.flatMap { i < $0.count ? $0[i] : nil }
                if p != q { out.append(Difference(what: "\(what), \(slot.title) \(model?.param(wire: i)?.def.name ?? "parameter \(i)")", before: p.map { "\($0)" } ?? "not read", after: q.map { "\($0)" } ?? "not read")) }
            }
        }
        out += messages(Hex.bytes(a.cab ?? ""), Hex.bytes(b.cab ?? ""), what + ", cab settings")
        out += messages(Hex.bytes(a.expression), Hex.bytes(b.expression), what + ", expression")
        return out
    }
    /// `ours`: presets the kit used; their list entries are compared too.
    static func lists(_ a: Snapshot, _ b: Snapshot, except ours: Set<Int> = []) -> [Difference] {
        func list(_ x: [String], _ y: [String], _ what: String, skip: Set<Int> = []) -> [Difference] {
            (0..<max(x.count, y.count)).filter { !skip.contains($0) }.flatMap { i in
                messages(i < x.count ? Hex.bytes(x[i]) : [], i < y.count ? Hex.bytes(y[i]) : [], "\(what) \(i + 1) (list)")
            }
        }
        return list(a.presets, b.presets, "preset", skip: ours) + list(a.captureSlots, b.captureSlots, "capture slot") + list(a.cabSlots, b.cabSlots, "cab slot")
            + messages(Hex.bytes(a.settings), Hex.bytes(b.settings), "global settings", names: settingNames)
    }
    static func all(_ a: Snapshot, _ b: Snapshot) -> [Difference] {
        var out = lists(a, b)
        if a.activePreset != b.activePreset { out.append(Difference(what: "active preset", before: "\(a.activePreset + 1)", after: "\(b.activePreset + 1)")) }
        for i in a.states.keys.sorted() {
            guard let x = a.states[i] else { continue }
            guard let y = b.states[i] else { out.append(Difference(what: "preset \(i + 1)", before: "read", after: "not read")); continue }
            // Fields 14, 15, 38–40 follow the loaded preset's footswitch; they count on the active preset only.
            out += presets(x, y, "preset \(i + 1)", ignoring: i == a.activePreset ? [] : [40])
        }
        return out
    }
}
