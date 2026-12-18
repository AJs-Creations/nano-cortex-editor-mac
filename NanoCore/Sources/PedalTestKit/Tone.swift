// A sound as the messages that build it: what an import will have to do. Device values only, so one read from the pedal
// goes back exactly.

import Foundation
import NanoCore

struct Tone: Equatable, Sendable {
    struct Effect: Equatable, Sendable { var id: UInt64; var values: [Float]; var on = true }
    var captureSlot: Int?
    var cabSlot: Int?
    /// Control id (KitMessage.knobs) → raw value.
    var knobs: [Int: Int] = [:]
    var gateOn = true
    var effects: [Slot: Effect] = [:]

    /// The messages in order, each with the pause (ms) the pedal gets after it.
    var messages: [(KitMessage, Double)] {
        var out = knobs.keys.sorted().map { (KitMessage.knob($0, raw: knobs[$0]!), 20.0) }
        if let n = captureSlot { out.append((.useCapture(slot: n), 300)) }
        if let n = cabSlot { out.append((.useCab(slot: n), 300)) }
        out.append((.gateOn(gateOn), 20))
        for slot in Slot.allCases {
            guard let fx = effects[slot] else { continue }
            out.append((.effectModel(slot, id: fx.id), 300)); out.append((.effectOn(slot, true), 200))
            out += fx.values.enumerated().map { (.effectValue(slot, index: $0.offset, value: $0.element), 20) }
            if !fx.on { out.append((.effectOn(slot, false), 100)) }
        }
        return out
    }

    /// What a preset read from the pedal takes to rebuild. `lost`: what these messages can't carry.
    static func from(_ p: PresetState) -> (tone: Tone, lost: [String]) {
        let d = p.dump, f = ProtoFields.parse(Hex.bytes(p.state))
        var t = Tone(captureSlot: d.captureSlot, cabSlot: d.cabOn && !d.cabFromLibrary ? d.cabSlot : nil), lost: [String] = []
        let gate = (f.first(53)?.float32 ?? 0) * 255
        t.knobs = [0: d.gain, 1: d.level, 2: d.bass, 3: d.mid, 4: d.treble, 10: d.captureVolumeRaw, 11: Int(gate.rounded())]
        t.gateOn = d.gateOn
        if abs(gate - gate.rounded()) > 0.01 { lost.append("the gate amount \(gate) lies between two steps") }
        if d.captureFromLibrary { lost.append("the capture plays from the library") }
        if d.cabFromLibrary { lost.append("the cab plays from the library") }
        for slot in Slot.allCases {
            guard let id = f.int(slot.stateField), id != 0, let on = d.fx[slot.rawValue]?.on else { continue }
            if on { t.effects[slot] = Effect(id: id, values: p.values(slot) ?? []) }
        }
        return (t, lost)
    }

    /// A different value on every parameter, so a swapped or lost one shows. Controls in dB stay at or below 0 dB.
    static func effect(_ name: String, in slot: Slot, shift: Float = 0) -> Effect {
        let model = Models.list(for: slot.rawValue).first { $0.name == name }!
        var values = [Float](repeating: 0, count: model.params.count)
        for p in model.params {
            if case .options(let o)? = p.meta { values[p.wireIndex] = o.count > 1 ? Float((p.wireIndex + (shift > 0 ? 1 : 0)) % o.count) / Float(o.count - 1) : 0; continue }
            var v = Float(0.12) + Float(p.wireIndex) * 0.03 + shift
            if case .range(_, let hi, _, let unit, _, _, _)? = p.meta, unit == "dB", hi > 0 { v = min(v, FXParams.normalized(0, meta: p.meta)) }
            values[p.wireIndex] = v
        }
        return Effect(id: Varint.read(model.id!, at: 0)!.0, values: values)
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
        let bump = Int(shift * 100)
        var t = Tone(captureSlot: captureSlot, cabSlot: cabSlot, knobs: [0: 90 + bump, 1: 50, 2: 100 + bump, 3: 110 + bump, 4: 120 + bump, 10: 64, 11: 128 + bump])
        for (slot, name) in rounds[round % rounds.count] { t.effects[slot] = effect(name, in: slot, shift: shift) }
        return t
    }
}
