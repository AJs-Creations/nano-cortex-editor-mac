// A preset as the messages that build it: what an import will have to do. Device values only, so a tone read from the
// pedal goes back exactly.

import Foundation
import NanoCore

struct Tone: Equatable, Sendable {
    struct Effect: Equatable, Sendable { var id: [UInt8]; var floats: [Float]; var on = true }
    var captureSlot: Int?
    var cabSlot: Int?
    var amp: [AmpKnob: Int] = [:]
    var captureVolume = 64
    var gate = 128, gateOn = true
    /// Level, high pass, low pass as on the wire.
    var cabTone: [Float] = []
    var effects: [Slot: Effect] = [:]

    /// The messages in order, each with the pause (ms) the pedal gets after it.
    func messages() -> [(bytes: [UInt8], pause: Double)] {
        var out: [(bytes: [UInt8], pause: Double)] = []
        for (i, k) in AmpKnob.allCases.enumerated() { if let v = amp[k] { out.append((KitFrames.control(id: UInt64(i), raw: v), 40)) } }
        out.append((KitFrames.control(id: KitFrames.captureVolumeId, raw: captureVolume), 40))
        if let n = captureSlot { out.append((Writes.captureSelect(slot: n), 300)) }
        if let n = cabSlot {
            out.append((Writes.cabSelect(slot: n), 300))
            for (i, v) in cabTone.enumerated() { out.append((KitFrames.cabTone(field: 5 + i, value: v), 40)) }
        }
        out.append((KitFrames.control(id: KitFrames.gateId, raw: gate), 40))
        out.append((Writes.gateEnabled(gateOn), 40))
        for slot in Slot.allCases {
            guard let fx = effects[slot] else { continue }
            out.append((Writes.fxModel(slot, id: fx.id), 300))
            out.append((Writes.fxEnabled(slot, true), 250))
            for (i, v) in fx.floats.enumerated() { out.append((Writes.fxParam(slot, index: i, normalized: v), 40)) }
            if !fx.on { out.append((Writes.fxEnabled(slot, false), 100)) }
        }
        return out
    }

    /// What a preset read from the pedal takes to rebuild. `lost`: what these messages can't carry.
    static func from(_ p: PresetState) -> (tone: Tone, lost: [String]) {
        let d = p.dump
        var t = Tone(), lost: [String] = []
        t.amp = [.gain: d.gain, .level: d.level, .bass: d.bass, .mid: d.mid, .treble: d.treble]
        t.captureVolume = d.captureVolumeRaw
        t.captureSlot = d.captureSlot
        if d.captureFromLibrary { lost.append("the capture plays from the library") }
        let gate = (p.fields.first(53)?.float32 ?? 0) * 255
        t.gate = Int(gate.rounded()); t.gateOn = d.gateOn
        if abs(gate - gate.rounded()) > 0.01 { lost.append("the gate value \(gate) lies between two steps") }
        if d.cabFromLibrary { lost.append("the cab plays from the library") }
        else if d.cabOn, let cab = p.cab {
            t.cabSlot = d.cabSlot
            let tone = ProtoFields.parse(Hex.bytes(cab)).message(8)
            t.cabTone = (1...3).map { tone?.first($0)?.float32 ?? 0 }
        }
        for slot in Slot.allCases {
            guard let fx = d.fx[slot.rawValue], let hex = fx.modelIdHex, hex != "00" else { continue }
            if !fx.on { lost.append("\(slot.title) is off, so its values are not known") }
            t.effects[slot] = Effect(id: stride(from: 0, to: hex.count, by: 2).compactMap { i in UInt8(hex.dropFirst(i).prefix(2), radix: 16) }, floats: p.floats(slot) ?? [], on: fx.on)
        }
        return (t, lost)
    }

    /// A different value on every parameter, so a swapped or lost one shows. Controls in dB stay at or below 0 dB.
    static func effect(_ name: String, in slot: Slot, shift: Float = 0) -> Effect {
        let model = Models.list(for: slot.rawValue).first { $0.name == name }!
        var floats = [Float](repeating: 0, count: model.params.count)
        for p in model.params {
            if case .options(let o)? = p.meta { floats[p.wireIndex] = o.count > 1 ? Float((p.wireIndex + (shift > 0 ? 1 : 0)) % o.count) / Float(o.count - 1) : 0; continue }
            var v = Float(0.12) + Float(p.wireIndex) * 0.03 + shift
            if case .range(_, let hi, _, let unit, _, _, _)? = p.meta, unit == "dB", hi > 0 { v = min(v, FXParams.normalized(0, meta: p.meta)) }
            floats[p.wireIndex] = v
        }
        return Effect(id: model.id!, floats: floats)
    }
    /// One effect per category over the three rounds, with the two models whose device order differs from the screen's
    /// (Graphic 9, Hall) in the first.
    static let rounds: [[Slot: String]] = [
        [.pre1: "Transpose", .pre2: "Graphic 9", .post1: "Chorus 229T", .post2: "Analog Delay", .post3: "Hall"],
        [.pre1: "Green 808", .pre2: "Envelope Filter", .post1: "Parametric 3", .post2: "Dual Delay", .post3: "Mind Hall"],
        [.pre1: "Solid State Comp (M)", .pre2: "Rodent Drive", .post1: "Tremolo", .post2: "Tape Delay", .post3: "Blossom (ST)"],
    ]
    /// Quiet on purpose: a low amp level and capture volume.
    static func sample(round: Int, captureSlot: Int?, cabSlot: Int?, shift: Float = 0) -> Tone {
        var t = Tone(captureSlot: captureSlot, cabSlot: cabSlot)
        let bump = Int(shift * 100)
        t.amp = [.gain: 90 + bump, .level: 50, .bass: 100 + bump, .mid: 110 + bump, .treble: 120 + bump]
        t.captureVolume = 64; t.gate = 128 + bump
        if cabSlot != nil { t.cabTone = [0.40 - shift, 0.30 + shift, 0.60 + shift] }
        for (slot, name) in rounds[round % rounds.count] { t.effects[slot] = effect(name, in: slot, shift: shift) }
        return t
    }
}
