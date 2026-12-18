// The hardware tests of the preset-format analysis (its numbers 1–8 and 10; 9 needs a missing capture or a full slot,
// which can't be made without changing slots). Each finds something out about the pedal, prints it and leaves the
// putting back to the runner.

import Foundation
import NanoCore

public struct HardwareTest: Sendable {
    public var number: Int, key: String, title: String
    /// Empty presets it writes to.
    public var testPresets: Int
    /// Loads presets or writes at all; false = reads only.
    public var writes = true
    public var byHand: [String] = []
    public var minutes: String

    public static let all: [HardwareTest] = [
        .init(number: 1, key: "gate", title: "Gate: which raw value the official app writes for each percentage", testPresets: 1,
              byHand: ["Turn the gate knob on the pedal to both ends.", "Set five gate percentages in the official app, closing the app after each one."], minutes: "10"),
        .init(number: 2, key: "roundtrip", title: "Round trip: read, change, write back, save, power-cycle, compare", testPresets: 3,
              byHand: ["Unplug the pedal's power once and plug it in again."], minutes: "6"),
        .init(number: 3, key: "off-effects", title: "Effects that are off: turn on, read, discard", testPresets: 1,
              byHand: ["Play while two effects switch on, and say whether you hear anything at the outputs and in the headphones."], minutes: "4"),
        .init(number: 4, key: "empty", title: "Empty preset: do unused slots stay empty when it is saved elsewhere", testPresets: 2, minutes: "2"),
        .init(number: 5, key: "not-loaded", title: "Expression and cab reads for a preset that is not loaded", testPresets: 2, minutes: "2"),
        .init(number: 6, key: "expression", title: "Does Save keep expression assignments", testPresets: 2, minutes: "2"),
        .init(number: 7, key: "capture-hash", title: "Is state field 32.3 the full capture hash (reads only)", testPresets: 0, writes: false, minutes: "1"),
        .init(number: 8, key: "phase-midi", title: "IR phase and USB MIDI Out when a preset that uses them is saved over", testPresets: 1,
              byHand: ["In the official app, on the test preset: invert the IR phase and add one USB MIDI Out message, save, and check both again later.", "Put the IR phase back and delete the MIDI message in the app at the end."], minutes: "10"),
        .init(number: 10, key: "timing", title: "Time for 1 and 64 presets, and a lost connection in the middle of a restore", testPresets: 1, minutes: "5"),
    ]
    public static func find(_ s: String) -> HardwareTest? { all.first { $0.key == s || "\($0.number)" == s } }
}

extension KitRunner {
    func body(_ test: HardwareTest) async throws {
        switch test.number {
        case 1: try await gate()
        case 2: try await roundTrip()
        case 3: try await offEffects()
        case 4: try await emptySlots()
        case 5: try await notLoaded()
        case 6: try await expressionSave()
        case 7: try await captureHash()
        case 8: try await phaseAndMidi()
        case 10: try await timing()
        default: throw KitError.stopped("There is no test \(test.number).")
        }
    }

    private var anyCapture: Int? { snapshot.captureSlots.prefix(25).firstIndex { !(ProtoFields.parse(Hex.bytes($0)).string(2) ?? "").isEmpty }.map { $0 + 1 } }
    private var anyCab: Int? { snapshot.cabSlots.prefix(5).firstIndex { !(ProtoFields.parse(Hex.bytes($0)).string(1) ?? "").isEmpty }.map { $0 + 1 } }
    /// State fields that say where a preset is and not what it holds.
    private static let placeFields: Set<Int> = [13, 40]

    // MARK: 1

    private func gate() async throws {
        let t = test(0)
        try await load(t)
        try await driver.send(Writes.gateEnabled(true))
        func raw() async throws -> Float {
            let body = try await driver.stateBody()
            guard StateDump.parse(body).presetIndex == t else { throw KitError.unexpected("another preset than \(t + 1) is loaded") }
            return (ProtoFields.parse(body).first(53)?.float32 ?? 0) * 255
        }
        safety.setHandsOn(true)
        await person.wait("On the pedal: hold CAPTURE for 2 seconds, then turn AMOUNT all the way DOWN (0 %). Don't touch anything else.")
        let low = try await raw()
        await person.wait("Now turn AMOUNT all the way UP (100 %).")
        let high = try await raw()
        find(nil, "knob on the pedal: 0 % = raw \(low), 100 % = raw \(high)")
        await person.wait("Press EXIT on the pedal once, to leave that mode.")
        await driver.pause(500)
        _ = try await raw()
        safety.setHandsOn(false)

        var points: [(Double, Double)] = []
        for wanted in [0, 25, 50, 75, 100] {
            try await handOver("In the official app: preset \(t + 1) should be open. Set the Input Gate to \(wanted) %. Do NOT press Save.")
            let value = try await raw()
            let shown = await person.ask("Which percentage did the app show? (a number, or Return if it didn't work)")
            try await driver.check()
            guard let pct = Double(shown.replacingOccurrences(of: "%", with: "").trimmingCharacters(in: .whitespaces)) else { find(nil, "app setting \(wanted) %: skipped"); continue }
            points.append((pct, Double(value)))
            find(nil, "app \(pct) % = raw \(value)")
        }
        if points.count >= 3, Set(points.map(\.1)).count == 1 {
            find(false, "every app setting read the same raw value: the app's unsaved edit did not survive closing it")
        } else if points.count >= 2 {
            let n = Double(points.count), mx = points.map(\.0).reduce(0, +) / n, my = points.map(\.1).reduce(0, +) / n
            let sxx = points.map { ($0.0 - mx) * ($0.0 - mx) }.reduce(0, +)
            if sxx > 0 {
                let slope = points.map { ($0.0 - mx) * ($0.1 - my) }.reduce(0, +) / sxx
                let worst = points.map { abs(my + slope * ($0.0 - mx) - $0.1) }.max() ?? 0
                find(nil, String(format: "straight line through them: raw = %.2f + %.3f × percent, off by at most %.2f (the editors assume 108 + 1 × percent)", my - slope * mx, slope, worst))
            }
        }
    }

    // MARK: 2

    private func roundTrip() async throws {
        var exported: [Int: PresetState] = [:]
        for round in 0..<3 {
            let t = test(round)
            say("Round \(round + 1), preset \(t + 1): " + Slot.allCases.compactMap { Tone.rounds[round][$0] }.joined(separator: ", "))
            try await load(t)
            let first = Tone.sample(round: round, captureSlot: anyCapture, cabSlot: anyCab)
            try await edit(first)
            compare(first, try await driver.readLoadedPreset(), "written and read back")
            try await saveTestPreset(t)
            try await load(t)
            let export = try await driver.readLoadedPreset()
            exported[t] = export

            try await edit(Tone.sample(round: round, captureSlot: anyCapture, cabSlot: anyCab, shift: 0.11))
            let changed = try await driver.readLoadedPreset()
            if Compare.presets(export, changed, "").isEmpty { find(false, "the change did not arrive at the pedal") }

            let (again, lost) = Tone.from(export)
            lost.forEach { find(false, "can't be written back: \($0)") }
            try await edit(again)
            try await saveTestPreset(t)
            try await load(t)
            find(Compare.presets(export, try await driver.readLoadedPreset(), "after writing it back"), same: "written back and saved: every field as exported")
        }
        try await powerCycle()
        for (t, export) in exported.sorted(by: { $0.key < $1.key }) {
            try await load(t)
            find(Compare.presets(export, try await driver.readLoadedPreset(), "preset \(t + 1) after the power cycle"), same: "preset \(t + 1) after the power cycle: every field as exported")
        }
        find(nil, "not covered: tempo (its message would reset the pedal's metronome, which can't be read back), cab mic and position, IR phase, USB MIDI Out")
    }

    /// What was sent against what the pedal holds.
    private func compare(_ tone: Tone, _ p: PresetState, _ what: String) {
        let got = Tone.from(p).tone
        var wrong: [String] = []
        for (k, v) in tone.amp where got.amp[k] != v { wrong.append("amp \(k.rawValue): sent \(v), reads \(got.amp[k] ?? -1)") }
        if got.captureVolume != tone.captureVolume { wrong.append("capture volume: sent \(tone.captureVolume), reads \(got.captureVolume)") }
        if got.gate != tone.gate { wrong.append("gate: sent raw \(tone.gate), reads \(got.gate)") }
        if got.captureSlot != tone.captureSlot { wrong.append("capture slot: sent \(tone.captureSlot ?? 0), reads \(got.captureSlot ?? 0)") }
        if got.cabSlot != tone.cabSlot { wrong.append("cab slot: sent \(tone.cabSlot ?? 0), reads \(got.cabSlot ?? 0)") }
        func far(_ a: [Float], _ b: [Float]) -> [Int] { a.indices.filter { !b.indices.contains($0) || abs(a[$0] - b[$0]) > 0.0005 } }
        for i in far(tone.cabTone, got.cabTone) { wrong.append("cab tone \(i): sent \(tone.cabTone[i]), reads \(got.cabTone.indices.contains(i) ? "\(got.cabTone[i])" : "nothing")") }
        for (slot, fx) in tone.effects.sorted(by: { $0.key.modelSlot < $1.key.modelSlot }) {
            guard let g = got.effects[slot], g.id == fx.id else { wrong.append("\(slot.title): another effect than the one sent"); continue }
            for i in far(fx.floats, g.floats) { wrong.append("\(slot.title) parameter \(i): sent \(fx.floats[i]), reads \(g.floats.indices.contains(i) ? "\(g.floats[i])" : "nothing")") }
        }
        if wrong.isEmpty { find(true, "\(what): every value as sent") } else { wrong.forEach { find(false, "\(what), \($0)") } }
    }

    // MARK: 3

    private func offEffects() async throws {
        let t = test(0)
        var tone = Tone.sample(round: 0, captureSlot: anyCapture, cabSlot: anyCab)
        tone.effects = [.pre1: Tone.effect("Green 808", in: .pre1), .post2: Tone.effect("Analog Delay", in: .post2)]
        for s in tone.effects.keys { tone.effects[s]!.on = false }
        try await load(t); try await edit(tone); try await saveTestPreset(t); try await load(t)
        let stored = try await driver.readLoadedPreset()
        guard Set(stored.unread) == ["pre1", "post2"] else { throw KitError.unexpected("the two effects of the test preset are not stored as off") }

        _ = await person.ask("The output is muted. Start playing and keep playing while two effects switch on (Return to begin).")
        func readBoth() async throws -> PresetState {
            for s in [Slot.pre1, .post2] { try await driver.send(Writes.fxEnabled(s, true), pause: 250) }
            return try await driver.readLoadedPreset()   // its state read confirms both are on before their values are read
        }
        let on = try await readBoth()
        for s in [Slot.pre1, .post2] {
            let sent = tone.effects[s]!.floats, got = on.floats(s) ?? []
            let same = sent.count == got.count && zip(sent, got).allSatisfy { abs($0 - $1) <= 0.0005 }
            find(same, "\(s.title): the values read after switching it on \(same ? "are" : "are not") the stored ones")
        }
        for (place, question) in [("Outputs 1L/2R", "Did you hear anything from Outputs 1L/2R? (y/n)"), ("the headphone output", "Turn HP OUT up a little and play: anything in the headphones? (y/n, Return if not tried)")] {
            let a = await person.ask(question).lowercased()
            find(nil, "Mute Guitar Output and \(place): " + (a.hasPrefix("y") ? "still audible" : a.hasPrefix("n") ? "silent" : "not tried"))
        }
        await person.wait("Turn HP OUT all the way down again.")
        try await load(t)   // discards
        find(Compare.presets(stored, try await driver.readLoadedPreset(), "stored preset after the discard"), same: "after discarding, the stored preset reads as before")
        find(Compare.presets(on, try await readBoth(), "values read a second time"), same: "the same values a second time: reading changed nothing")
        try await load(t)
        find(nil, "not tested: how audible it is without the mute (the output stays muted while effects switch)")
    }

    // MARK: 4

    private func emptySlots() async throws {
        let a = test(0), b = test(1)
        let empty = snapshot.states[a]!
        try await load(a)
        try await driver.send(KitFrames.control(id: 0, raw: 90))
        try await saveTestPreset(b)
        let d = try await load(b)
        let saved = try await driver.readLoadedPreset()
        find(d.gain == 90, "the one change arrived: amp gain reads \(d.gain), sent 90")
        find(Compare.presets(empty, saved, "saved from the empty preset", ignoring: Self.placeFields.union([3, 32, 33, 34, 35])), same: "every unused slot is still empty in the saved preset")
        find(saved.isEmptySound, saved.isEmptySound ? "no capture, cab or effect appeared" : "a capture, cab or effect appeared that was not there")
        find(Compare.presets(empty, try await readAgain(a), "preset \(a + 1), the one it was built on"), same: "the empty preset it was built on is untouched")
    }
    private func readAgain(_ i: Int) async throws -> PresetState { try await load(i); return try await driver.readLoadedPreset() }

    // MARK: 5

    private static let assignments = ExpressionAssignments(ranges: [.gain: .init(min: 20, max: 200)], bypasses: [.pre1: .heelToe(inverted: false, delayMs: 600)])

    private func notLoaded() async throws {
        let a = test(0), b = test(1)
        // Preset A: a cab with its own tone and an assignment. Preset B: the same cab with another tone, none assigned.
        var one = Tone.sample(round: 1, captureSlot: anyCapture, cabSlot: anyCab); one.effects = [.pre1: Tone.effect("Green 808", in: .pre1)]
        var two = one; two.cabTone = two.cabTone.isEmpty ? [] : [0.55, 0.10, 0.80]
        try await load(a); try await edit(one); try await writeExpression(a, Self.assignments); try await saveTestPreset(a)
        let whole = try await readAgain(a)
        try await load(b); try await edit(two); try await saveTestPreset(b)
        let other = try await readAgain(b)

        let expression = Hex.text(try await driver.requestExpression(a))
        if whole.expression == other.expression { find(nil, "expression: both presets read the same while loaded (Save may not keep assignments, see test 6), so this can't tell") }
        else { find(expression == whole.expression, "expression read for preset \(a + 1) while \(b + 1) is loaded: " + (expression == whole.expression ? "its own assignments" : expression == other.expression ? "those of the LOADED preset" : "something else (\(expression))")) }
        if let slot = anyCab, whole.cab != other.cab {
            let cab = Hex.text(try await driver.request(KitFrames.cabRead(preset: a, slot: slot), expecting: 96))
            find(cab == whole.cab, "cab read for preset \(a + 1) while \(b + 1) is loaded: " + (cab == whole.cab ? "its own settings" : cab == other.cab ? "those of the LOADED preset" : "something else (\(cab))"))
        } else { find(nil, "cab: no cab slot to compare with") }
    }

    // MARK: 6

    private func expressionSave() async throws {
        let a = test(0), b = test(1)
        var tone = Tone.sample(round: 1, captureSlot: anyCapture, cabSlot: anyCab); tone.effects = [.pre1: Tone.effect("Green 808", in: .pre1)]
        try await load(a); try await edit(tone); try await saveTestPreset(a); try await load(a)
        let none = Hex.text(try await driver.requestExpression(a))
        try await writeExpression(a, Self.assignments)
        let set = try await driver.requestExpression(a)
        find(ExpressionAssignments.parse(reply: set) == Self.assignments, "the assignments read back as written")
        try await load(b); try await load(a)
        let dropped = Hex.text(try await driver.requestExpression(a)) == none
        find(nil, dropped ? "without Save, a preset change drops them" : "WITHOUT Save, they survive a preset change")
        try await writeExpression(a, Self.assignments)
        try await saveTestPreset(a)
        try await load(b); try await load(a)
        let kept = try await driver.requestExpression(a) == set
        find(kept, kept ? "Save keeps them" : "Save does NOT keep them")
    }

    // MARK: 7

    private func captureHash() async throws {
        let p = snapshot.states[snapshot.activePreset]!, d = p.dump
        guard !d.captureName.isEmpty else { find(nil, "the loaded preset has no capture: load one that has and run this again"); return }
        find(nil, "field 32.3 is \(d.captureId.count) characters long")
        if let slot = d.captureSlot {
            let details = CaptureDetails.parse(try await driver.request(Writes.captureDetails(slot: slot), expecting: 18), slot: slot)
            judge(d.captureId, details.hash, "the hash in capture slot \(slot)'s details")
            if snapshot.captureSlots.indices.contains(slot - 1) { judge(d.captureId, ProtoFields.parse(Hex.bytes(snapshot.captureSlots[slot - 1])).string(1) ?? "", "the hash in the slot list") }
        } else { find(nil, "the capture plays from the library, so there is no slot to compare with") }
        judge(d.captureId, ProtoFields.parse(Hex.bytes(snapshot.presets[snapshot.activePreset])).string(8) ?? "", "the hash in the preset list")
        let library = Library.parse(try await driver.request(Writes.libraryRequest, expecting: 77, timeout: 10))
        let hits = (library.factoryCaptures + library.userCaptures).filter { $0.name == d.captureName }
        if hits.isEmpty { find(nil, "no library capture has this name") }
        for h in hits { judge(d.captureId, h.hash, "the library's hash") }
    }
    private func judge(_ id: String, _ hash: String, _ what: String) {
        guard !hash.isEmpty else { find(nil, "\(what) is not reported"); return }
        // The hashes themselves stay in the packet log.
        if id == hash { find(true, "the same as \(what) (\(hash.count) characters)") }
        else if !id.isEmpty, hash.hasPrefix(id) { find(false, "only the first \(id.count) of \(hash.count) characters of \(what)") }
        else { find(false, "not \(what)") }
    }

    // MARK: 8

    private func phaseAndMidi() async throws {
        guard let cab = anyCab else { throw KitError.stopped("No cab slot holds an IR, so there is no phase to invert.") }
        let t = test(0)
        var tone = Tone.sample(round: 1, captureSlot: anyCapture, cabSlot: cab); tone.effects = [:]
        try await load(t); try await edit(tone); try await saveTestPreset(t)
        let plain = try await readAgain(t)
        let phase = "Official app, preset using cab slot \(cab): IR PHASE back to how it was before this test"
        let midi = "Official app, preset \(t + 1): no USB MIDI Out message left on Preset Load"
        journal.byHand = [phase, midi]; try store.save(journal)
        try await handOver("""
            In the official app, preset \(t + 1) ("\(names[t] ?? "")"):
              1. Open the IR Loader and write down whether PHASE is on. Then switch it the other way.
              2. Menu, USB MIDI Out, Preset Load: add CC 20, value 1, channel 16.
              3. Press SAVE and keep the name.
            """)
        let used = try await readAgain(t)
        let seen = Compare.presets(plain, used, "with phase and MIDI set")
        if seen.isEmpty { find(nil, "neither shows up in anything the kit can read") } else { seen.forEach { find(nil, "shows up as " + $0.description) } }
        try await driver.send(KitFrames.control(id: 0, raw: 130))
        try await saveTestPreset(t)
        find(Compare.presets(used, try await readAgain(t), "after saving over it", ignoring: [3]), same: "after saving over it, everything the kit can read is the same but the gain")
        await driver.close()
        for (what, question) in [("IR phase", "Open the official app, preset \(t + 1). Is the IR phase still the way you switched it? (y/n)"), ("the USB MIDI Out message", "Is the USB MIDI Out message still there? (y/n)")] {
            let a = await person.ask(question).lowercased()
            find(a.hasPrefix("y") ? true : a.hasPrefix("n") ? false : nil, "\(what) after saving over the preset: " + (a.hasPrefix("y") ? "still there" : a.hasPrefix("n") ? "GONE" : "not checked"))
        }
        if interrupt.stopsTheRun { throw KitError.interrupted }
        driver = try await connect()
        try await handOver("Now in the official app: set the IR PHASE back to what you wrote down, delete the USB MIDI Out message, and press SAVE.")
    }

    // MARK: 10

    private func timing() async throws {
        func ms(_ d: Duration) -> Double { Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15 }
        let clock = ContinuousClock()
        var times: [Double] = [], notRead = 0
        for i in 0..<min(options.scanCount, snapshot.presets.count) {
            let start = clock.now
            try await load(i)
            notRead += try await driver.readLoadedPreset().unread.count
            times.append(ms(clock.now - start))
        }
        let sorted = times.sorted()
        find(nil, String(format: "one preset, loaded and fully read: %.0f ms (middle value), %.0f to %.0f", sorted[sorted.count / 2], sorted.first!, sorted.last!))
        find(nil, String(format: "%d presets: %.1f s; %d effects were off and not read", times.count, times.reduce(0, +) / 1000, notRead))

        let t = test(0)
        let first = Tone.sample(round: 0, captureSlot: anyCapture, cabSlot: anyCab), second = Tone.sample(round: 1, captureSlot: anyCapture, cabSlot: anyCab)
        try await load(t); try await edit(first); try await saveTestPreset(t)
        let stored = try await readAgain(t)
        let messages = second.messages()
        for m in messages.prefix(messages.count / 2) { try await driver.send(m.bytes, pause: m.pause) }
        say("Dropping the connection in the middle of writing a preset.")
        await driver.close(); await driver.pause(1000)
        driver = try await connect()
        try await muteOutput()
        let left = StateDump.parse(try await driver.stateBody())
        find(nil, "after reconnecting, preset \(left.presetIndex + 1) is loaded and the half-written edits are \(left.dirty ? "still there, unsaved" : "gone")")
        find(Compare.presets(stored, try await readAgain(t), "stored preset after the dropped connection"), same: "the stored preset is untouched by the half-written one")
        let start = clock.now, proving = await driver.proving
        try await edit(second); try await saveTestPreset(t)
        let written = ms(clock.now - start), checks = ms(await driver.proving - proving)
        compare(second, try await readAgain(t), "written again from the start")
        find(nil, String(format: "writing and saving one full preset: %.1f s, of which %.1f s is the kit asking which preset is loaded before every message", written / 1000, checks / 1000))
    }
}
