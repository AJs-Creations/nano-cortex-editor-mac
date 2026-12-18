// The writing tests of the preset-format analysis, by its numbers. Test 7 is in the read-only session. Left out: 8 (IR phase
// and USB MIDI Out), because the kit can't put them back; 9 (missing captures, full slots), because that can't be made
// without changing slots; and the power cycle of test 2, because it resets metronome settings nobody can read.

import Foundation
import NanoCore

public struct HardwareTest: Sendable {
    public var number: Int, key: String, title: String
    /// Empty presets it writes to.
    public var presets: Int
    public var byHand: [String] = []
    public var minutes: String

    public static let all: [HardwareTest] = [
        .init(number: 4, key: "empty", title: "Empty preset: do unused slots stay empty when it is saved elsewhere", presets: 2, minutes: "2"),
        .init(number: 6, key: "expression", title: "Does Save keep expression assignments", presets: 2, minutes: "3"),
        .init(number: 5, key: "not-loaded", title: "Expression and cab reads for a preset that is not loaded", presets: 2, minutes: "3"),
        .init(number: 3, key: "off-effects", title: "Effects that are off: turn on, read, discard", presets: 1,
              byHand: ["Play while two effects switch on, and say whether you hear anything at the outputs and in the headphones."], minutes: "4"),
        .init(number: 10, key: "timing", title: "Time for 1 and 64 presets, and a lost connection in the middle of writing one", presets: 1, minutes: "6"),
        .init(number: 2, key: "roundtrip", title: "Round trip: read, change, write back, save, compare", presets: 3, minutes: "6"),
        .init(number: 1, key: "gate", title: "Gate: which raw value the official app writes for each percentage", presets: 1,
              byHand: ["Turn the gate knob on the pedal to both ends.", "Set five gate percentages in the official app, closing the app after each one."], minutes: "10"),
    ]
    public static func find(_ s: String) -> HardwareTest? { all.first { $0.key == s || "\($0.number)" == s } }
}

extension Trial {
    func body(_ test: HardwareTest) async throws {
        switch test.number {
        case 1: try await gate()
        case 2: try await roundTrip()
        case 3: try await offEffects()
        case 4: try await emptySlots()
        case 5: try await notLoaded()
        case 6: try await expressionSave()
        case 10: try await timing()
        default: break
        }
    }
    /// The first slot that holds something; the tests only point at it.
    private func slotInUse(_ field: Int, _ name: Int) -> Int? { before.records(field).firstIndex { !(ProtoFields.parse($0).string(name) ?? "").isEmpty }.map { $0 + 1 } }
    private var capture: Int? { slotInUse(17, 2) }
    private var cab: Int? { slotInUse(19, 1) }
    private func readAgain(_ i: Int) async throws -> PresetState { try await load(i); return try await readWhole() }

    // MARK: 1

    private func gate() async throws {
        let t = tests[0]
        try await load(t)
        try await change(.gateOn(true))
        /// nil: left out of the answer. The pedal leaves out zeros, so it may be one, but it is never taken for one.
        func raw() async throws -> Float? { ProtoFields.parse(Hex.bytes(try await readWhole().state)).first(53)?.float32.map { $0 * 255 } }
        func shown(_ v: Float?) -> String { v.map { "raw \($0)" } ?? "left out (a zero, or missing)" }
        await wire.setHandsOn(true)
        await person.wait("On the pedal: hold CAPTURE for 2 seconds, then turn AMOUNT all the way DOWN (0 %). Don't touch anything else.")
        let low = try await raw()
        await person.wait("Now turn AMOUNT all the way UP (100 %).")
        let high = try await raw()
        find(nil, "knob on the pedal: 0 % = \(shown(low)), 100 % = \(shown(high))")
        await person.wait("Press EXIT on the pedal once, to leave that mode.")
        try await state()
        await wire.setHandsOn(false)

        var points: [(Double, Double)] = []
        for wanted in [0, 25, 50, 75, 100] {
            try await handOver("In the official app: preset \(t + 1) should be open. Set the Input Gate to \(wanted) %. Do NOT press Save.\nThen close the app completely. On the pedal, hold EXIT + CAPTURE if the kit doesn't find it.")
            guard try await state().presetIndex == t else { throw KitError.unexpected("another preset than \(t + 1) is loaded") }
            let value = try await raw()
            let answer = await person.ask("Which percentage did the app show? (a number, or Return if it didn't work)")
            guard let pct = Double(answer.replacingOccurrences(of: "%", with: "").trimmingCharacters(in: .whitespaces)) else { find(nil, "app setting \(wanted) %: skipped"); continue }
            find(nil, "app \(pct) % = \(shown(value))" + (value == nil ? ", not used for the line below" : ""))
            if let value { points.append((pct, Double(value))) }
        }
        if points.count >= 3, Set(points.map(\.1)).count == 1 { find(false, "every app setting read the same raw value: the app's unsaved edit did not survive closing it"); return }
        let n = Double(points.count), mx = points.map(\.0).reduce(0, +) / max(n, 1), my = points.map(\.1).reduce(0, +) / max(n, 1)
        let sxx = points.map { ($0.0 - mx) * ($0.0 - mx) }.reduce(0, +)
        guard sxx > 0 else { return }
        let slope = points.map { ($0.0 - mx) * ($0.1 - my) }.reduce(0, +) / sxx, worst = points.map { abs(my + slope * ($0.0 - mx) - $0.1) }.max() ?? 0
        find(nil, String(format: "straight line through them: raw = %.2f + %.3f × percent, off by at most %.2f (the editors assume 108 + 1 × percent)", my - slope * mx, slope, worst))
    }

    // MARK: 2

    private func roundTrip() async throws {
        for round in 0..<3 {
            let t = tests[round]
            say("Round \(round + 1), preset \(t + 1): " + Slot.allCases.compactMap { Tone.rounds[round][$0] }.joined(separator: ", "))
            try await load(t)
            let first = Tone.sample(round: round, captureSlot: capture, cabSlot: cab)
            try await edit(first)
            compare(first, try await readWhole(), "written and read back")
            try await save(t)
            let export = try await readAgain(t)
            try await edit(Tone.sample(round: round, captureSlot: capture, cabSlot: cab, shift: 0.11))
            if Compare.presets(export, try await readWhole(), "").isEmpty { find(false, "the change did not arrive at the pedal") }
            let (again, lost) = Tone.from(export)
            lost.forEach { find(false, "can't be written back: \($0)") }
            try await edit(again)
            try await save(t)
            find(Compare.presets(export, try await readAgain(t), "after writing it back"), same: "written back and saved: every field as exported")
        }
        find(nil, "not covered: a power cycle, the cab's level, filters and mic, tempo, IR phase, USB MIDI Out")
    }

    /// What was sent against what the pedal holds.
    private func compare(_ tone: Tone, _ p: PresetState, _ what: String) {
        let got = Tone.from(p).tone
        var wrong = tone.knobs.keys.sorted().filter { got.knobs[$0] != tone.knobs[$0] }.map { "\(KitMessage.knob($0, raw: tone.knobs[$0]!).text) was sent, raw \(got.knobs[$0] ?? -1) is read" }
        if got.captureSlot != tone.captureSlot { wrong.append("capture slot: sent \(tone.captureSlot ?? 0), reads \(got.captureSlot ?? 0)") }
        if got.cabSlot != tone.cabSlot { wrong.append("cab slot: sent \(tone.cabSlot ?? 0), reads \(got.cabSlot ?? 0)") }
        for (slot, fx) in tone.effects.sorted(by: { $0.key.modelSlot < $1.key.modelSlot }) {
            guard let g = got.effects[slot], g.id == fx.id else { wrong.append("\(slot.title): another effect than the one sent"); continue }
            for i in fx.values.indices where !g.values.indices.contains(i) || abs(fx.values[i] - g.values[i]) > 0.0005 { wrong.append("\(slot.title) value \(i): sent \(fx.values[i]), reads \(g.values.indices.contains(i) ? "\(g.values[i])" : "nothing")") }
        }
        if wrong.isEmpty { find(true, "\(what): every value as sent") } else { wrong.forEach { find(false, "\(what), \($0)") } }
    }

    // MARK: 3

    private func offEffects() async throws {
        let t = tests[0], slots = [Slot.pre1, .post2]
        var tone = Tone.sample(round: 0, captureSlot: capture, cabSlot: cab)
        tone.effects = [.pre1: Tone.effect("Green 808", in: .pre1), .post2: Tone.effect("Analog Delay", in: .post2)]
        for s in slots { tone.effects[s]!.on = false }
        try await load(t); try await edit(tone); try await save(t)
        let stored = try await readAgain(t)
        guard stored.effects == [:] else { throw KitError.unexpected("the two effects of the test preset are not stored as off") }
        _ = await person.ask("The output is muted. Start playing and keep playing while two effects switch on (Return to begin).")
        func readBoth() async throws -> PresetState { for s in slots { try await change(.effectOn(s, true), pause: 250) }; return try await readWhole() }
        let on = try await readBoth()
        for s in slots {
            let sent = tone.effects[s]!.values, got = on.values(s) ?? [], same = sent.count == got.count && zip(sent, got).allSatisfy { abs($0 - $1) <= 0.0005 }
            find(same, "\(s.title): the values read after switching it on \(same ? "are" : "are not") the stored ones")
        }
        for (place, question) in [("Outputs 1L/2R", "Did you hear anything from Outputs 1L/2R? (y/n)"), ("the headphone output", "Turn HP OUT up a little and play: anything in the headphones? (y/n, Return if not tried)")] {
            let a = await person.ask(question).lowercased()
            find(nil, "Mute Guitar Output and \(place): " + (a.hasPrefix("y") ? "still audible" : a.hasPrefix("n") ? "silent" : "not tried"))
        }
        await person.wait("Turn HP OUT all the way down again.")
        find(Compare.presets(stored, try await readAgain(t), "stored preset after the discard"), same: "after discarding, the stored preset reads as before")
        find(Compare.presets(on, try await readBoth(), "values read a second time"), same: "the same values a second time: reading changed nothing")
        find(nil, "not tested: how audible it is without the mute")
    }

    // MARK: 4

    private func emptySlots() async throws {
        let a = tests[0], b = tests[1], empty = states[a]!
        try await load(a)
        try await change(.knob(0, raw: 90))
        try await save(b)
        let saved = try await readAgain(b), gain = saved.dump.gain
        find(gain == 90, "the one change arrived: amp gain reads \(gain), sent 90")
        find(Compare.presets(empty, saved, "saved from the empty preset", ignoring: Compare.place.union([3, 32, 33, 34, 35])), same: "every unused slot is still empty in the saved preset")
        find(saved.isSilent, saved.isSilent ? "no capture, cab or effect appeared" : "a capture, cab or effect appeared that was not there")
        find(Compare.presets(empty, try await readAgain(a), "preset \(a + 1), the one it was built on"), same: "the empty preset it was built on is untouched")
    }

    // MARK: 5

    private static let assignments = ExpressionAssignments(ranges: [.gain: .init(min: 20, max: 200)], bypasses: [.pre1: .heelToe(inverted: false, delayMs: 600)])

    private func notLoaded() async throws {
        let a = tests[0], b = tests[1]
        // Preset A plays one cab slot and has an assignment; preset B plays another cab slot, or none, and has none.
        let cabs = before.records(19).indices.filter { !(ProtoFields.parse(before.records(19)[$0]).string(1) ?? "").isEmpty }.map { $0 + 1 }
        var one = Tone.sample(round: 1, captureSlot: capture, cabSlot: cabs.first); one.effects = [.pre1: Tone.effect("Green 808", in: .pre1)]
        var two = one; two.cabSlot = cabs.dropFirst().first
        try await load(a); try await edit(one); try await save(a); try await load(a); try await assign(Self.assignments); try await save(a)
        let whole = try await readAgain(a)
        try await load(b); try await edit(two); try await save(b)
        let other = try await readAgain(b)
        let read = try await expression(of: a)
        if whole.expression == other.expression { find(nil, "expression: both presets read the same while loaded (Save may not keep assignments, see test 6), so this can't tell") }
        else { find(read == whole.expression, "expression read for preset \(a + 1) while \(b + 1) is loaded: " + (read == whole.expression ? "its own assignments" : read == other.expression ? "those of the LOADED preset" : "something else (\(read))")) }
        guard let slot = cabs.first, whole.cab != nil else { find(nil, "cab: no cab slot to compare with"); return }
        let cab = Hex.text(try await wire.ask(.cab(preset: a, slot: slot)))
        find(cab == whole.cab, "cab read for preset \(a + 1) while \(b + 1) is loaded: " + (cab == whole.cab ? "its own settings" : cab == other.cab ? "those of the LOADED preset" : "something else (\(cab))"))
    }

    // MARK: 6

    private func expressionSave() async throws {
        let a = tests[0], b = tests[1]
        var tone = Tone.sample(round: 1, captureSlot: capture, cabSlot: cab); tone.effects = [.pre1: Tone.effect("Green 808", in: .pre1)]
        try await load(a); try await edit(tone); try await save(a); try await load(a)
        let none = try await expression(of: a)
        try await assign(Self.assignments)
        let set = try await expression(of: a)
        find(ExpressionAssignments.parse(reply: Hex.bytes(set)) == Self.assignments, "the assignments read back as written")
        try await load(b); try await load(a)
        let dropped = try await expression(of: a) == none
        find(nil, dropped ? "without Save, a preset change drops them" : "WITHOUT Save, they survive a preset change")
        try await assign(Self.assignments); try await save(a)
        try await load(b); try await load(a)
        let kept = try await expression(of: a) == set
        find(kept, kept ? "Save keeps them" : "Save does NOT keep them")
    }

    // MARK: 10

    private func timing() async throws {
        let clock = ContinuousClock()
        func ms(_ start: ContinuousClock.Instant) -> Double { let d = clock.now - start; return Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15 }
        var times: [Double] = []
        for i in 0..<scan { let start = clock.now; try await load(i); _ = try await read(); times.append(ms(start)) }
        let sorted = times.sorted()
        find(nil, String(format: "one preset, loaded and read: %.0f ms (middle value), %.0f to %.0f", sorted[sorted.count / 2], sorted.first!, sorted.last!))
        find(nil, String(format: "%d presets: %.1f s", times.count, times.reduce(0, +) / 1000))

        let t = tests[0], first = Tone.sample(round: 0, captureSlot: capture, cabSlot: cab), second = Tone.sample(round: 1, captureSlot: capture, cabSlot: cab)
        try await load(t); try await edit(first); try await save(t)
        let stored = try await readAgain(t)
        for (m, p) in second.messages.prefix(second.messages.count / 2) { try await change(m, pause: p) }
        say("Dropping the connection in the middle of writing a preset.")
        await wire.close(); await pause(1000)
        try await reconnect()
        let left = try await state()
        find(nil, "after reconnecting, preset \(left.presetIndex + 1) is loaded and the half-written edits are \(left.dirty ? "still there, unsaved" : "gone")")
        try await readUnchanged(t, since: stored)
        find(true, "the stored preset is untouched by the half-written one")
        let start = clock.now
        try await edit(second); try await save(t)
        find(nil, String(format: "writing and saving one full preset: %.1f s, with the kit asking for the state and the mute before every message", ms(start) / 1000))
        compare(second, try await readAgain(t), "written again from the start")
    }
}
