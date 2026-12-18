// What the pedal holds, as the answers it gave: raw bytes, so nothing the kit can't decode is lost. A snapshot counts
// only when everything the kit relies on is in it (`gaps`); a left-out field is never taken for a zero.

import Foundation
import NanoCore

/// The loaded preset.
public struct PresetState: Codable, Equatable, Sendable {
    /// Type 2.
    public var state: String
    /// Type 96, when a cab slot plays.
    public var cab: String?
    /// Type 61.
    public var expression: String

    public var dump: StateDump { StateDump.parse(Hex.bytes(state)) }

    /// What is missing or can't be read in full.
    var gaps: [String] {
        guard let f = ProtoFields.whole(Hex.bytes(state)) else { return ["the state can't be read to its end"] }
        var out: [String] = []
        for (field, what) in [(24, "firmware"), (32, "capture"), (33, "cab"), (53, "gate amount")] where f.first(field) == nil { out.append("the state has no \(what) (field \(field))") }
        if f.first(53) != nil, f.first(53)?.float32 == nil { out.append("the gate amount is not a number (field 53)") }
        if f.first(31)?.bytes?.count != Slot.allCases.count { out.append("the state has no on/off list of the 5 effects (field 31)") }
        let d = dump
        if d.cabOn, !d.cabFromLibrary {
            let tone = cab.flatMap { ProtoFields.whole(Hex.bytes($0)) }?.message(8)
            if tone == nil { out.append("the cab's settings are missing") }
        }
        if ProtoFields.whole(Hex.bytes(expression))?.int(1) != 1 { out.append("the expression assignments are missing") }
        return out
    }
}

public struct Snapshot: Codable, Equatable, Sendable {
    public static let presetCount = 64, captureCount = 25, cabCount = 5

    public var takenAt: String
    public var pedal: PedalIdentity
    /// Type 2 with the lists: fields 17 captures, 18 presets, 19 cabs.
    public var lists: String
    /// Type 66: both mutes and the rest.
    public var settings: String
    public var preset: PresetState

    public var activePreset: Int { preset.dump.presetIndex }
    public var muted: Bool { DeviceSettings.parse(Hex.bytes(settings)).muteOutputs }
    func records(_ field: Int) -> [[UInt8]] { ProtoFields.parse(Hex.bytes(lists))[field].compactMap(\.bytes) }
    public var presetNames: [String] { records(18).map { ProtoFields.parse($0).string(1) ?? "" } }

    /// Why this snapshot can't be relied on; empty = complete.
    public var gaps: [String] {
        guard let l = ProtoFields.whole(Hex.bytes(lists)) else { return ["the lists can't be read to their end"] }
        var out: [String] = []
        for (field, count, what) in [(18, Self.presetCount, "presets"), (17, Self.captureCount, "capture slots"), (19, Self.cabCount, "cab slots")] {
            if l[field].count != count { out.append("the lists have \(l[field].count) \(what) instead of \(count)") }
            for (i, r) in l[field].enumerated() where (r.bytes.flatMap(ProtoFields.whole)?.fields.isEmpty ?? true) { out.append("entry \(i + 1) of the \(what) is empty or damaged") }
        }
        let s = ProtoFields.whole(Hex.bytes(settings))
        if s?.int(1) != 1 || s?.string(5) == nil { out.append("the settings are missing") }
        if StateDump.parse(Hex.bytes(lists)).presetIndex != activePreset { out.append("the lists and the state name different loaded presets") }
        if pedal.serial.isEmpty || !pedal.build.hasPrefix(preset.dump.firmware ?? "?") { out.append("the firmware in the state is not the one the pedal gave with its serial number") }
        return out + preset.gaps
    }
}

public struct Difference: Equatable, Sendable, CustomStringConvertible {
    public var what: String, before: String, after: String
    public var description: String { "\(what): \(before), then \(after)" }
}

public enum Compare {
    static let stateNames: [Int: String] = [
        3: "amp gain", 4: "amp level", 5: "amp bass", 6: "amp mid", 7: "amp treble", 9: "capture bank", 10: "field 10 (capture bank)", 11: "capture position", 12: "cab slot",
        13: "active preset", 14: "footswitch IA", 15: "footswitch IB", 17: "capture slots", 18: "presets", 19: "cab slots", 24: "firmware", 25: "field 25 (id)", 31: "effects on/off", 32: "capture", 33: "cab/IR",
        34: "capture details", 35: "cab/IR details", 38: "footswitch IIA", 39: "footswitch IIB", 40: "current footswitch", 41: "unsaved edits", 44: "capture volume", 46: "tuner reference",
        48: "Pre FX 1 effect", 49: "Pre FX 2 effect", 50: "Post FX 1 effect", 51: "Post FX 2 effect", 52: "Post FX 3 effect", 53: "gate amount", 54: "gate off", 55: "global tempo", 56: "tempo", 60: "tempo screen",
        61: "MIDI clock", 63: "tuner mute",
    ]
    static let settingNames: [Int: String] = [5: "device name", 6: "LED brightness", 15: "Mute Guitar Input", 16: "Mute Guitar Output", 17: "USB volume"]
    static let lists: [Int: String] = [17: "capture slot", 18: "preset", 19: "cab slot"]

    static func text(_ v: ProtoValue?) -> String {
        switch v {
        case nil: "not set"
        case .varint(let x)?: "\(x)"
        case .fixed32?: "\(v?.float32 ?? 0)"
        case .fixed64(let b)?: Hex.text(b)
        case .bytes(let b)?:
            if let s = String(bytes: b, encoding: .utf8), !s.isEmpty, s.unicodeScalars.allSatisfy({ $0.value >= 32 }) { "\"\(s)\"" } else { "[" + Hex.text(b) + "]" }
        }
    }
    /// Every field of two answers that differs; repeated fields are compared place by place.
    static func messages(_ a: String?, _ b: String?, _ what: String, names: [Int: String] = [:]) -> [Difference] {
        if a == b { return [] }
        let x = ProtoFields.parse(Hex.bytes(a ?? "")), y = ProtoFields.parse(Hex.bytes(b ?? ""))
        let out = Set(x.fields.keys).union(y.fields.keys).sorted().flatMap { n in
            (0..<max(x[n].count, y[n].count)).compactMap { i -> Difference? in
                let p = i < x[n].count ? x[n][i] : nil, q = i < y[n].count ? y[n][i] : nil
                if p == q { return nil }
                return Difference(what: "\(what), \(lists[n].map { "\($0) \(i + 1)" } ?? names[n] ?? "field \(n)")", before: text(p), after: text(q))
            }
        }
        return out.isEmpty ? [Difference(what: what, before: a ?? "not read", after: b ?? "not read")] : out   // the same fields in another form
    }
    public static func all(_ a: Snapshot, _ b: Snapshot) -> [Difference] {
        var out = a.pedal == b.pedal ? [] : [Difference(what: "the pedal", before: "\(a.pedal.serial) on \(a.pedal.build)", after: "\(b.pedal.serial) on \(b.pedal.build)")]
        out += messages(a.lists, b.lists, "lists", names: stateNames) + messages(a.settings, b.settings, "settings", names: settingNames)
        out += messages(a.preset.state, b.preset.state, "loaded preset", names: stateNames)
        return out + messages(a.preset.cab, b.preset.cab, "cab settings") + messages(a.preset.expression, b.preset.expression, "expression assignments")
    }
}
