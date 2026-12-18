// A writing test: the pedal's state stored first, the output muted, the test in presets that are certainly empty, and
// always the way back with a comparison. The tests themselves are in HardwareTests.swift.

import Foundation
import NanoCore

/// Firmware builds whose real answers (a passed read-only session, its shapes.txt) have been compared with what the fake
/// pedal assumes, and the differences settled. A writing test runs on no other. Adding one is a reviewed change.
public enum Reviewed { public static let builds: Set<String> = [] }

/// The person at the pedal (a script in the tests).
public protocol KitOperator: Sendable {
    func say(_ text: String)
    /// True only for a typed "yes".
    func confirm(_ question: String) async -> Bool
    func ask(_ question: String) async -> String
    /// Instructions to follow, then Return.
    func wait(_ instructions: String) async
}

/// Ctrl-C. A test stops at its next step; putting the pedal back finishes first.
public final class Interrupt: @unchecked Sendable {
    private let lock = NSLock()
    private var _requested = false, _restoring = false
    public init() {}
    public var requested: Bool { lock.withLock { _requested } }
    public var restoring: Bool { lock.withLock { _restoring } }
    public func request() { lock.withLock { _requested = true } }
    func setRestoring(_ on: Bool) { lock.withLock { _restoring = on } }
    var stopsTheTest: Bool { lock.withLock { _requested && !_restoring } }
}

public struct TrialResult: Sendable {
    public var folder: URL
    public var findings: [Finding]
    /// Why the test stopped early, if it did.
    public var stopped: KitError?
    /// What is not as it was; nil = the pedal could not be read back.
    public var differences: [Difference]?
    /// The differences are the operator's own changes; they said so.
    public var accepted = false
    public var restored: Bool { differences?.isEmpty == true }
}

public actor Trial {
    let connector: any KitConnector, folder: RunFolder, person: any KitOperator, interrupt: Interrupt
    let reviewed: Set<String>, wanted: [Int]?, pace: Double, scan: Int
    private let echo: (@Sendable (String) -> Void)?
    private let check = LastCheck(mayWrite: true)
    private var run: Run!, record: RunRecord!, log: PacketLog!
    private(set) var before: Snapshot!
    private(set) var states: [Int: PresetState] = [:]
    private(set) var tests: [Int] = []
    private(set) var wire: Wire!
    /// The preset the kit loaded last on this connection.
    private var loaded: Int?
    private var accepted = false
    private var findings: [Finding] = [], report: [String] = []

    /// `presets`: 0-based, instead of the last free ones. `pace` scales the pauses after edits (0 in the tests), `scan` is
    /// how many presets the timing test loads.
    public init(_ connector: any KitConnector, _ folder: RunFolder, _ person: any KitOperator, _ interrupt: Interrupt = Interrupt(), reviewed: Set<String> = Reviewed.builds,
                presets: [Int]? = nil, pace: Double = 1, scan: Int = Snapshot.presetCount, echo: (@Sendable (String) -> Void)? = nil) {
        self.connector = connector; self.folder = folder; self.person = person; self.interrupt = interrupt; self.reviewed = reviewed
        wanted = presets; self.pace = pace; self.scan = scan; self.echo = echo
    }

    func say(_ text: String) { person.say(text); report.append(text); log?.note(text) }
    func find(_ ok: Bool?, _ text: String) { let f = Finding(ok: ok, text: text); findings.append(f); say(f.line) }
    /// A comparison as findings: one line per difference, or that there is none.
    func find(_ differences: [Difference], same: String) { if differences.isEmpty { find(true, same) } else { differences.forEach { find(false, $0.description) } } }
    private static func kit(_ e: Error) -> KitError { e as? KitError ?? .stopped("\(e)") }
    private func store(_ change: (inout Changes) -> Void) throws { change(&record.changes!); try run.save(record) }

    // MARK: a run

    public func run(_ test: HardwareTest) async throws -> TrialResult {
        let runs = try folder.runs()
        if let open = try runs.first(where: { try $0.record().isOpen }) { throw KitError.stopped("An earlier run has not been put back: \(open.folder.lastPathComponent). Run \"restore\" first.") }
        guard let look = try runs.first(where: { try $0.record().what == "look" }), let seen = try look.record().pedal, try look.record().passed else {
            throw KitError.stopped("A writing test needs a read-only session of this pedal that passed, and the last one did not or there is none. Run \"look\" first.")
        }
        guard reviewed.contains(seen.build) else {
            throw KitError.stopped("The answers of firmware \(seen.build) have not been compared with what the kit assumes. Until they are, the kit writes nothing on it.")
        }
        run = try folder.create(test.key); record = try run.record(); log = try PacketLog(url: run.url("packets.log"), echo: echo)
        defer { try? run.save(report, as: "report.txt") }
        say("Test \(test.number): \(test.title)"); say("Folder: \(run.folder.path)")
        var stopped: KitError?
        do { try await prepare(test, seen); try await body(test); try await proceed() } catch { stopped = Self.kit(error); say("Stopped. \(stopped!)") }
        if record.changes == nil {   // nothing was changed
            await wire?.close(); record.finished = true; try run.save(record)
            return TrialResult(folder: run.folder, findings: findings, stopped: stopped, differences: [])
        }
        return TrialResult(folder: run.folder, findings: findings, stopped: stopped, differences: await putBack(asking: false))
    }

    /// Puts back a run that was cut off.
    public func restore() async throws -> TrialResult? {
        guard let open = try folder.runs().first(where: { try $0.record().isOpen }) else { return nil }
        run = open; record = try open.record(); before = try open.snapshot()
        states = record.changes!.presets == nil ? [:] : try open.presets()
        tests = record.changes!.names.keys.sorted(); log = try PacketLog(url: open.url("packets.log"), echo: echo)
        defer { try? open.save(report, as: "report-restore.txt") }
        say("Putting back the run \(open.folder.lastPathComponent).")
        let differences = await putBack(asking: true)
        return TrialResult(folder: open.folder, findings: [], stopped: nil, differences: differences, accepted: accepted)
    }

    // MARK: before the test

    private func prepare(_ test: HardwareTest, _ seen: PedalIdentity) async throws {
        if !test.byHand.isEmpty { say("By hand in this test:"); test.byHand.forEach { say("  - " + $0) } }
        wire = try await Wire.open(connector, expecting: seen, check: check, log: log)
        record.pedal = seen
        before = try await Look.read(wire)
        guard before.gaps.isEmpty else { throw KitError.stopped("The pedal's state is not complete: " + before.gaps.joined(separator: "; ")) }
        guard !before.preset.dump.dirty else { throw KitError.stopped("The loaded preset has unsaved edits, which this test would lose. Save or discard them first.") }
        // One more free preset than the test uses, at least, to see that they all hold the same nothing.
        let free = before.freePresets, chosen = wanted.map { Array($0.prefix(test.presets)) } ?? Array(free.suffix(test.presets))
        guard chosen.count == test.presets, Set(chosen).count == chosen.count, chosen.allSatisfy(free.contains), free.count >= max(3, test.presets + 1) else {
            throw KitError.stopped("This test needs \(max(3, test.presets + 1)) presets that are empty, not loaded and on no footswitch: \(test.presets) to use, the rest to compare them with. Free now: \(free.map { "\($0 + 1)" }.joined(separator: ", ")).")
        }
        tests = chosen
        guard await person.confirm("""
            Make a backup in the official app now if the last one is older than your last change (menu, Backups, Create new Cloud backup).
            It is the only way back if this kit fails, and it doesn't cover everything: see the run sheet.
            Does a fresh backup of the pedal "\(seen.name)", serial number \(seen.serial), exist?
            """) else { throw KitError.stopped("No backup, no test.") }
        guard await person.confirm("Mute Guitar Output covers Outputs 1L/2R only; headphones and USB may still play. Turn HP OUT all the way down, or unplug the headphones. Done?") else { throw KitError.stopped("Stopped before any change.") }
        guard await person.confirm("The test will use preset \(chosen.map { "\($0 + 1)" }.joined(separator: ", ")), empty now, and empty \(chosen.count == 1 ? "it" : "them") again afterwards. May it?") else { throw KitError.stopped("The test presets were not released.") }
        if interrupt.stopsTheTest { throw KitError.stopped("Stopped by the operator.") }

        try run.save(before)
        record.changes = Changes(before: try run.digest("snapshot.json"), names: Dictionary(uniqueKeysWithValues: chosen.map { ($0, RunRecord.name(record.id, $0)) }))
        try run.save(record)
        check.begin(before)
        try await mute()
        // An entry without a name is not proof: every free preset that is looked at must hold the same, and play nothing.
        let compared = chosen + free.filter { !chosen.contains($0) }.suffix(max(1, 3 - chosen.count))
        for i in compared {
            try await load(i)
            let s = try await read()
            guard s.isSilent, s.gaps.isEmpty else { throw KitError.stopped("Preset \(i + 1) has no name but is not empty. Choose others with --presets.") }
            if let first = states[compared[0]], let d = Compare.presets(first, s, "preset \(i + 1)", ignoring: Compare.place).first { throw KitError.stopped("The presets without a name don't all hold the same (\(d)), so the kit can't tell which are empty.") }
            states[i] = s
        }
        try run.save(states)
        try store { $0.presets = try? run.digest("presets.json") }
        guard record.changes?.presets != nil else { throw KitError.stopped("The state of the test presets could not be stored.") }
        try await load(before.activePreset)
        check.release(record.changes!.names, saved: [])
    }

    // MARK: steps. Each change is preceded by the pedal's word on what it depends on; LastCheck lets none go without.

    private func proceed() async throws {
        if let b = await wire.broken { throw b }
        if interrupt.stopsTheTest { throw KitError.stopped("Stopped by the operator.") }
    }
    func pause(_ ms: Double) async { if pace > 0 { try? await Task.sleep(for: .milliseconds(ms * pace)) } }

    /// The state, with the preset the kit loaded still loaded.
    @discardableResult
    func state() async throws -> StateDump {
        let d = StateDump.parse(try await wire.ask(.state))
        if let loaded, d.presetIndex != loaded { throw KitError.unexpected("preset \(d.presetIndex + 1) is loaded instead of preset \(loaded + 1)") }
        return d
    }
    private func stillMuted() async throws {
        guard DeviceSettings.parse(try await wire.ask(.settings)).muteOutputs else { throw KitError.unexpected("Mute Guitar Output is off") }
    }
    private func confirmed(_ m: KitMessage, status: Int = 4) async throws {
        guard ProtoFields.parse(try await wire.ask(m)).int(status) == 1 else { throw KitError.unexpected("the pedal did not confirm \"\(m.text)\"") }
    }
    func mute() async throws {
        if DeviceSettings.parse(try await wire.ask(.settings)).muteOutputs { return }
        try await confirmed(.mute(true), status: 3)
        try await stillMuted()
        say("Mute Guitar Output is on (read back).")
    }
    @discardableResult
    func load(_ preset: Int) async throws -> StateDump {
        try await proceed()
        let f = before.footswitches
        var footswitch = f.slot(holding: preset)?.rawValue ?? 4
        if preset == before.activePreset, let was = ProtoFields.parse(Hex.bytes(before.preset.state)).int(40).flatMap({ FootswitchSlot(rawValue: Int(min($0, 4))) }), f[was] == preset { footswitch = was.rawValue }
        try await stillMuted()
        try await confirmed(.load(preset: preset, footswitch: footswitch))
        loaded = preset
        let d = try await state()
        guard !d.dirty else { throw KitError.unexpected("preset \(preset + 1) has unsaved edits right after loading") }
        return d
    }
    /// A live edit of the loaded test preset.
    func change(_ m: KitMessage, pause ms: Double = 20) async throws {
        try await proceed()
        try await stillMuted(); try await state()
        try await wire.ask(m)
        await pause(ms)
    }
    func edit(_ t: Tone) async throws { for (m, ms) in t.messages { try await change(m, pause: ms) }; await pause(200) }
    /// Saves what plays into a test preset.
    func save(_ preset: Int) async throws {
        try await proceed()
        try store { $0.saved.insert(preset) }
        try await wire.ask(.lists); try await stillMuted(); try await state()
        try await confirmed(.save(preset: preset, name: record.changes!.names[preset] ?? ""))
    }
    func assign(_ set: ExpressionAssignments) async throws {
        // Whether the pedal keeps assignments without a save is one of the questions, so they only go where the way back
        // looks for them.
        guard let loaded, record.changes!.saved.contains(loaded) else { throw KitError.refused("expression assignments for a preset this run has not saved") }
        try await proceed()
        try store { $0.assigned.insert(loaded) }
        try await stillMuted(); try await state()
        try await confirmed(.setExpression(preset: loaded, set), status: 3)
    }
    func expression(of preset: Int) async throws -> String { Hex.text(try await wire.ask(.expression(preset: preset))) }
    /// Everything the pedal tells about the loaded preset. Effects that are off are not asked for.
    func read() async throws -> PresetState {
        let body = try await wire.ask(.state), d = StateDump.parse(body)
        if let loaded, d.presetIndex != loaded { throw KitError.unexpected("preset \(d.presetIndex + 1) is loaded instead of preset \(loaded + 1)") }
        var out = PresetState(state: Hex.text(body), expression: "", effects: [:])
        for slot in Slot.allCases where d.fx[slot.rawValue]?.on == true && (d.fx[slot.rawValue]?.modelIdHex ?? "00") != "00" {
            let now = try await state()
            guard now.fx[slot.rawValue]?.on == true else { throw KitError.unexpected("\(slot.title) was switched off") }
            out.effects![slot.rawValue] = Hex.text(try await wire.ask(.effect(slot)))
        }
        if d.cabOn, !d.cabFromLibrary { out.cab = Hex.text(try await wire.ask(.cab(preset: d.presetIndex, slot: d.cabSlot))) }
        out.expression = try await expression(of: d.presetIndex)
        return out
    }
    /// Lets go of the pedal, has something done by hand, and comes back to the same pedal, muted.
    func handOver(_ instructions: String) async throws {
        await wire.close()
        await person.wait(instructions)
        try await reconnect()
    }
    func reconnect() async throws {
        if interrupt.stopsTheTest { throw KitError.stopped("Stopped by the operator.") }
        loaded = nil
        wire = try await Wire.open(connector, expecting: record.pedal, check: check, log: log)
        try await mute()
    }

    // MARK: putting it back

    /// Puts the pedal back and compares everything. Tries again on a new connection when one fails; nil when it could not
    /// finish (the run stays open).
    private func putBack(asking: Bool) async -> [Difference]? {
        interrupt.setRestoring(true)
        defer { interrupt.setRestoring(false) }
        say("Putting the pedal back.")
        check.begin(before); check.release(record.changes!.presets == nil ? [:] : record.changes!.names, saved: record.changes!.saved)
        var last = "", asked = !asking
        for attempt in 1...5 {
            do {
                if wire == nil { wire = try await Wire.open(connector, expecting: record.pedal, check: check, log: log) }
                else if await wire.broken != nil || attempt > 1 { await wire.close(); wire = try await Wire.open(connector, expecting: record.pedal, check: check, log: log) }
                loaded = nil
                let differences = try await putBackOnce(&asked)
                await wire.close()
                record.finished = differences.isEmpty; try run.save(record)
                if differences.isEmpty { say("Read back and compared with the state before: no differences.") } else { say("Not as before (\(differences.count)):"); differences.forEach { say("  " + $0.description) } }
                if asking, !differences.isEmpty, await person.confirm("Are all of these your own changes since the run? Then it is closed, and the pedal stays as it is now.") { accepted = true; record.finished = true; try run.save(record) }
                say("Not compared, because the pedal doesn't tell: the values of effects that are off, the stored sound of presets the kit didn't use, IR phase, USB MIDI Out, the metronome.")
                return differences
            } catch {
                last = "\(error)"; say("Putting back, attempt \(attempt): \(error)")
                if error as? KitError == .anotherPedal || !asked { break }
            }
        }
        // The sound comes back on even when the rest could not be put back, once the original preset is loaded.
        let audible = asked ? await unmute() : false
        await wire?.close()
        say("The pedal is NOT confirmed as it was: \(last) " + (audible ? "" : "Mute Guitar Output may still be on (official app: Settings, Monitoring Options). ") + "Run \"restore\" when the pedal is reachable.")
        return nil
    }
    private func unmute() async -> Bool {
        do {
            await wire?.close()
            wire = try await Wire.open(connector, expecting: record.pedal, check: check, log: log)
            loaded = nil
            if DeviceSettings.parse(try await wire.ask(.settings)).muteOutputs == before.muted { return true }
            try await load(before.activePreset); try await state(); try await confirmed(.mute(false), status: 3)
            return true
        } catch { return false }
    }

    private func putBackOnce(_ asked: inout Bool) async throws -> [Difference] {
        let c = record.changes!
        // Everything that can end in a refusal comes before the first change, the mute included.
        let lists = Hex.text(try await wire.ask(.lists)), settings = Hex.text(try await wire.ask(.settings))
        let now = Snapshot(takenAt: "", pedal: record.pedal!, lists: lists, settings: settings, preset: before.preset)
        if !asked {
            say("Unsaved edits on the pedal will be dropped.")
            let changed = Compare.lists(before, now, except: c.saved)
            if !changed.isEmpty { say("Changed on the pedal since the run, not by the kit. It stays as it is:"); changed.forEach { say("  " + $0.description) } }
            guard await person.confirm("Turn your amp and headphones down. Put the pedal back now?") else { throw KitError.stopped("Nothing was changed.") }
            asked = true
        }
        // Only what carries this run's own name is this run's to empty.
        let names = now.presetNames, feet = StateDump.parse(Hex.bytes(lists)).footswitch
        let ours = c.saved.sorted().filter { i in names.indices.contains(i) && names[i] == c.names[i] && !FootswitchSlot.allCases.contains { feet[$0] == i } }
        for i in c.saved.sorted() where !ours.contains(i) && names.indices.contains(i) && !names[i].isEmpty { say("Preset \(i + 1) is \"\(names[i])\" now, or on a footswitch. That was not the kit, so it stays.") }
        try await mute()
        // Whether emptying clears expression assignments is not known, so they go first.
        for i in ours where c.assigned.contains(i) {
            try await load(i)
            if let was = states[i]?.expression, try await expression(of: i) != was { try await assign(ExpressionAssignments.parse(reply: Hex.bytes(was))); try await save(i) }
        }
        try await load(before.activePreset)   // drops every unsaved edit
        for i in ours {
            try await wire.ask(.lists); try await stillMuted(); try await state()
            try await confirmed(.empty(preset: i)); say("Preset \(i + 1) emptied.")
        }
        var after: [Int: PresetState] = [:]
        for i in tests where states[i] != nil { try await load(i); after[i] = try await read() }
        try await load(before.activePreset)
        if !before.muted { try await state(); try await confirmed(.mute(false), status: 3) }
        let end = try await Look.read(wire)
        var out = end.gaps.map { Difference(what: "reading it back", before: "complete", after: $0) } + Compare.all(before, end)
        for i in tests where states[i] != nil { out += Compare.presets(states[i]!, after[i]!, "preset \(i + 1)") }
        return out
    }
}
