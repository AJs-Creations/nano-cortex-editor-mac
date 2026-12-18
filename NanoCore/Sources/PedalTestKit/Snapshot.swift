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
    /// Effect slot → type 138, for the effects that are on. Only a writing test reads them; the ones that are off can't be
    /// read at all. nil: not asked for (a read-only session).
    public var effects: [String: String]?

    public var dump: StateDump { StateDump.parse(Hex.bytes(state)) }

    func values(_ slot: Slot) -> [Float]? { effects?[slot.rawValue].map { FXParams.parse(body: Hex.bytes($0)) } }
    /// What an empty preset plays: no capture, no cab, no effect that is on.
    var isSilent: Bool { let d = dump; return !d.captureOn && !d.cabOn && !d.fx.values.contains { $0.on && ($0.modelIdHex ?? "00") != "00" } }

    /// The gate amount is a zero, or missing: the answer alone doesn't tell.
    var gateLeftOut: Bool { ProtoFields.parse(Hex.bytes(state)).first(53) == nil }
    /// What is missing or can't be read in full.
    var gaps: [String] {
        guard let f = ProtoFields.whole(Hex.bytes(state)) else { return ["the state can't be read to its end"] }
        var out: [String] = []
        for (field, what) in [(24, "firmware"), (32, "capture"), (33, "cab")] where f.first(field) == nil { out.append("the state has no \(what) (field \(field))") }
        if f.first(53) == nil, f.first(56) == nil { out.append("the state ends before the gate amount (field 53)") }   // in a whole one a zero is left out: `gateLeftOut`
        if f.first(53) != nil, f.first(53)?.float32 == nil { out.append("the gate amount is not a number (field 53)") }
        if f.first(31)?.bytes?.count != Slot.allCases.count { out.append("the state has no on/off list of the 5 effects (field 31)") }
        let d = dump
        if d.cabOn, !d.cabFromLibrary {
            let reply = cab.flatMap { ProtoFields.whole(Hex.bytes($0)) }, tone = reply?.message(8)
            if ![1, 2, 3].contains(where: { tone?.first($0)?.float32 != nil }) { out.append("the cab's settings are missing") }
            if (reply?.message(5)?.string(2) ?? "").isEmpty { out.append("the answer about the cab doesn't say which cab it is") }
        }
        if let effects {
            for slot in Slot.allCases {
                guard let fx = d.fx[slot.rawValue], fx.on, let id = fx.modelIdHex, id != "00" else { continue }
                guard let body = effects[slot.rawValue].map(Hex.bytes), ProtoFields.whole(body) != nil else { out.append("\(slot.title) is on and its values are missing"); continue }
                let count = FXParams.parse(body: body).count, model = Models.byId(id, in: slot.rawValue)
                if let model, count != model.params.count { out.append("\(slot.title) (\(model.name)) has \(count) values instead of \(model.params.count)") }
                if model == nil { out.append("\(slot.title) holds an effect the kit doesn't know (\(id))") }
            }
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
    /// Expected fields that the pedal left out. It leaves out zeros, so each may be a zero, or missing.
    public var leftOut: [String] {
        let s = ProtoFields.parse(Hex.bytes(settings))
        return Self.settingsFields.filter { s.first($0) == nil }.map { "the settings have no field \($0)" + (Compare.settingNames[$0].map { " (\($0))" } ?? "") }
            + (preset.gateLeftOut ? ["the state has no gate amount (field 53)"] : [])
    }
    /// What both recorded answers to 65 hold besides their status and name. Not the two mutes and field 12: those are left
    /// out when off (PROTOCOL-NOTES, "Global settings").
    static let settingsFields = [6, 7, 8, 13, 14, 17]
    /// Mute Guitar Output as an answer to 65 has it; nil when the answer is not certainly whole. The pedal leaves the field out
    /// when the mute is off, so a missing one says "off" only with everything else in its place.
    static func outputMuted(_ body: [UInt8]) -> Bool? {
        guard let s = ProtoFields.whole(body), s.int(1) == 1, s.int(3) == 1, !(s.string(5) ?? "").isEmpty, settingsFields.allSatisfy({ s.first($0) != nil }),
              s.first(17)?.float32 != nil, s[16].isEmpty || s.int(16) != nil else { return nil }
        return DeviceSettings.parse(body).muteOutputs
    }
    public var footswitches: Footswitches { preset.dump.footswitch }
    /// The list entry of a preset nobody has saved to, byte for byte as in two real lists (38 of them on firmware 2.2.1, 35 on
    /// 2.3.0): an empty name, an empty author, nothing else.
    static let emptyRecord: [UInt8] = [0x0A, 0x00, 0x22, 0x04, 0x0A, 0x00, 0x12, 0x00]
    static func isEmpty(_ entry: [UInt8]) -> Bool { entry == emptyRecord }
    /// The name in a list entry that can be read to its end; nil for a damaged one and one without a name.
    static func name(in entry: [UInt8]) -> String? { ProtoFields.whole(entry)?.string(1).flatMap { $0.isEmpty ? nil : $0 } }
    /// Presets that are certainly empty by their entry, not loaded and on no footswitch.
    var freePresets: [Int] {
        records(18).enumerated().filter { Self.isEmpty($0.element) }.map(\.offset).filter { i in i != activePreset && !FootswitchSlot.allCases.contains { footswitches[$0] == i } }
    }
    func records(_ field: Int) -> [[UInt8]] { ProtoFields.parse(Hex.bytes(lists))[field].compactMap(\.bytes) }
    public var presetNames: [String] { records(18).map { ProtoFields.parse($0).string(1) ?? "" } }

    /// Why this snapshot can't be relied on; empty = complete.
    public var gaps: [String] {
        var out = listGaps
        if StateDump.parse(Hex.bytes(lists)).presetIndex != activePreset { out.append("the lists and the state name different loaded presets") }
        if pedal.serial.isEmpty || !pedal.build.hasPrefix(preset.dump.firmware ?? "?") { out.append("the firmware in the state is not the one the pedal gave with its serial number") }
        return out + preset.gaps
    }
    /// The same for the lists and the settings alone.
    var listGaps: [String] {
        guard let l = ProtoFields.whole(Hex.bytes(lists)) else { return ["the lists can't be read to their end"] }
        var out: [String] = []
        for (field, count, what) in [(18, Self.presetCount, "presets"), (17, Self.captureCount, "capture slots"), (19, Self.cabCount, "cab slots")] {
            if l[field].count != count { out.append("the lists have \(l[field].count) \(what) instead of \(count)") }
            for (i, r) in l[field].enumerated() where (r.bytes.flatMap(ProtoFields.whole)?.fields.isEmpty ?? true) { out.append("entry \(i + 1) of the \(what) is empty or damaged") }
        }
        let s = ProtoFields.whole(Hex.bytes(settings))
        if s?.int(1) != 1 || s?.int(3) != 1 || (s?.string(5) ?? "").isEmpty { out.append("the settings are missing") }
        return out
    }
}

public struct Difference: Equatable, Sendable, CustomStringConvertible {
    public var what: String, before: String, after: String
    public var description: String { "\(what): \(before), then \(after)" }
}

public enum Compare {
    static let stateNames: [Int: String] = [
        3: "amp gain", 4: "amp level", 5: "amp bass", 6: "amp mid", 7: "amp treble", 9: "capture bank", 10: "field 10 (capture bank)", 11: "capture position", 12: "cab slot",
        13: "active preset", 14: "footswitch IA", 15: "footswitch IB", 17: "capture slots", 18: "presets", 19: "cab slots", 24: "firmware", 25: "field 25 (unknown)", 31: "effects on/off", 32: "capture", 33: "cab/IR",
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
    static func messages(_ a: String?, _ b: String?, _ what: String, names: [Int: String] = [:], ignoring: Set<Int> = []) -> [Difference] {
        if a == b { return [] }
        let x = ProtoFields.parse(Hex.bytes(a ?? "")), y = ProtoFields.parse(Hex.bytes(b ?? ""))
        let out = Set(x.fields.keys).union(y.fields.keys).subtracting(ignoring).sorted().flatMap { n in
            (0..<max(x[n].count, y[n].count)).compactMap { i -> Difference? in
                let p = i < x[n].count ? x[n][i] : nil, q = i < y[n].count ? y[n][i] : nil
                if p == q { return nil }
                return Difference(what: "\(what), \(lists[n].map { "\($0) \(i + 1)" } ?? names[n] ?? "field \(n)")", before: text(p), after: text(q))
            }
        }
        return out.isEmpty && ignoring.isEmpty ? [Difference(what: what, before: a ?? "not read", after: b ?? "not read")] : out   // the same fields in another form
    }
    public static func all(_ a: Snapshot, _ b: Snapshot) -> [Difference] {
        var out = a.pedal == b.pedal ? [] : [Difference(what: "the pedal", before: "\(a.pedal.serial) on \(a.pedal.build)", after: "\(b.pedal.serial) on \(b.pedal.build)")]
        out += messages(a.lists, b.lists, "lists", names: stateNames) + messages(a.settings, b.settings, "settings", names: settingNames)
        return out + presets(a.preset, b.preset, "loaded preset")
    }
    /// Where a preset sits, not what it holds: its number and the footswitches.
    static let place: Set<Int> = [13, 14, 15, 38, 39, 40]
    static func presets(_ a: PresetState, _ b: PresetState, _ what: String, ignoring: Set<Int> = []) -> [Difference] {
        var out = messages(a.state, b.state, what, names: stateNames, ignoring: ignoring)
        for slot in Slot.allCases {
            let x = a.values(slot), y = b.values(slot)
            let model = Models.byId(b.dump.fx[slot.rawValue]?.modelIdHex ?? "", in: slot.rawValue)
            for i in 0..<max(x?.count ?? 0, y?.count ?? 0) {
                let p = x.flatMap { i < $0.count ? $0[i] : nil }, q = y.flatMap { i < $0.count ? $0[i] : nil }
                if p != q { out.append(Difference(what: "\(what), \(slot.title) \(model?.param(wire: i)?.def.name ?? "value \(i)")", before: p.map { "\($0)" } ?? "not read", after: q.map { "\($0)" } ?? "not read")) }
            }
        }
        return out + messages(a.cab, b.cab, what + ", cab settings") + messages(a.expression, b.expression, what + ", expression assignments")
    }
    /// The lists and settings only: what can be compared before anything is loaded. `except`: presets the kit has used.
    static func lists(_ a: Snapshot, _ b: Snapshot, except ours: Set<Int>) -> [Difference] {
        lists.sorted { $0.key < $1.key }.flatMap { field, what -> [Difference] in
            let x = a.records(field), y = b.records(field)
            return (0..<max(x.count, y.count)).filter { !(field == 18 && ours.contains($0)) && (x.indices.contains($0) ? x[$0] : []) != (y.indices.contains($0) ? y[$0] : []) }
                .map { Difference(what: "\(what) \($0 + 1)", before: entry(x, $0, field), after: entry(y, $0, field)) }
        }
    }
    private static func entry(_ r: [[UInt8]], _ i: Int, _ field: Int) -> String { r.indices.contains(i) ? ProtoFields.parse(r[i]).string(field == 17 ? 2 : 1).map { "\"\($0)\"" } ?? "empty" : "missing" }
}
