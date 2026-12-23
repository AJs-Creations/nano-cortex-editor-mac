// A writing test: the pedal's state stored first, the output muted, the test in presets that are certainly empty, and
// always the way back with a comparison. The tests themselves are in HardwareTests.swift.

import Foundation
import NanoCore

/// One writing test on one firmware build.
public struct Approval: Hashable, Sendable {
    /// The full build, like "2.3.0+1a2b3c4d".
    public var build: String
    /// The test's key (`HardwareTest`).
    public var test: String
    public init(build: String, test: String) { self.build = build; self.test = test }
}
/// What may write: a test whose assumptions have been compared with the real answers of that build (a passed read-only
/// session, its shapes.txt, the results of the tests before it), and the differences settled. It covers putting that test's
/// runs back too. Nothing else writes. Adding one is a reviewed change.
public enum Reviewed { public static let tests: Set<Approval> = [] }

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
    /// The operator kept unsaved edits, so nothing was put back yet: the output may still be muted.
    public var keptEdits = false
    /// No preset was loaded or edited: whatever else is different on the pedal now was not the kit.
    public var loadedNothing = false
    /// What the test itself found, whatever became of the pedal: it ran to its end and every observation was as hoped.
    public var passed: Bool { stopped == nil && !findings.contains { $0.ok == false } }
    public var restored: Bool { differences?.isEmpty == true }
}

public actor Trial {
    let connector: any KitConnector, folder: RunFolder, person: any KitOperator, interrupt: Interrupt
    let reviewed: Set<Approval>, wanted: [Int]?, pace: Double, scan: Int
    private let echo: (@Sendable (String) -> Void)?
    private let check = LastCheck(mayWrite: true)
    private var run: Run!, record: RunRecord!, log: PacketLog!
    private(set) var before: Snapshot!
    private(set) var states: [Int: PresetState] = [:]
    private(set) var tests: [Int] = []
    private(set) var wire: Wire!
    /// The preset the kit loaded last on this connection.
    private var loaded: Int?
    /// Presets this run has saved, or compared, on this connection. Whatever it left on an earlier one may have been
    /// edited and saved since, under the same name.
    private var seen: Set<Int> = []
    /// The operator's answers for the others, on this connection.
    private var mayEmpty: [Int: Bool] = [:]
    /// The operator agreed to lose the unsaved edits on the pedal, on this connection; or wants to keep them.
    private var mayDrop = false, keeps = false
    /// Something was changed on the pedal by hand since the kit last loaded a preset.
    private var byOthers = false
    private var accepted = false
    private var findings: [Finding] = [], report: [String] = []

    /// `presets`: 0-based, instead of the last free ones. `pace` scales the pauses after edits (0 in the tests), `scan` is
    /// how many presets the timing test loads.
    public init(_ connector: any KitConnector, _ folder: RunFolder, _ person: any KitOperator, _ interrupt: Interrupt = Interrupt(), reviewed: Set<Approval> = Reviewed.tests,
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
    private func close() throws { try run.save(report, as: "report.txt"); record.phase = .closed; try run.save(record) }
    private func connect(_ who: PedalIdentity?) async throws {
        await noteHands()
        await wire?.close()
        loaded = nil; seen = []; mayEmpty = [:]; mayDrop = false   // what was proven or answered holds for one connection
        wire = try await Wire.open(connector, expecting: who, check: check, log: log)
    }
    private func noteHands() async { if await wire?.touched == true { byOthers = true } }
    private func requireReviewed(_ build: String, _ test: HardwareTest) throws {
        guard reviewed.contains(Approval(build: build, test: test.key)) else { throw KitError.stopped("Test \(test.number) (\(test.key)) is not approved on firmware \(build): what it assumes has not been compared with that firmware's answers. Until then it writes nothing there.") }
    }
    private func label(_ i: Int) -> String { "preset \(i + 1) \"\(record.changes?.names[i] ?? "")\"" }
    /// What is left to do without the kit. Loading a preset loses unsaved edits, so that never comes first.
    private var byHand: String {
        let c = record.changes!, mute = "set Mute Guitar Output to \(before.muted ? "ON" : "OFF") (official app: Settings, Monitoring Options)"
        if !c.loaded { return "By hand: load nothing, the kit has not loaded anything either. Only \(mute)." }
        return "By hand: first save any unsaved edits you want to keep, and load nothing before that. Then load preset \(before.activePreset + 1)" + (c.saved.isEmpty ? "" : ", delete " + c.saved.sorted().map(label).joined(separator: " and ") + " if you haven't put anything else there")
            + ", \(mute)."
    }
    /// After the operator said no to losing unsaved edits.
    private var keepTheEdits: String {
        let own = record.changes!.names.keys.sorted().map { "\($0 + 1)" }.joined(separator: " or ")
        return """
            YOUR UNSAVED EDITS ARE STILL ON THE PEDAL. This run is still open, and Mute Guitar Output may still be ON, so the amp may stay silent.
              1. Save your edits first, into a preset of your own (not \(own)). Load no preset before that: it would lose them.
              2. Keep the amp and the headphones turned down.
              3. Run "restore". It puts the rest back, and the mute.
              4. Before you turn up, check Mute Guitar Output in the official app (Settings, Monitoring Options). Before the run it was \(before.muted ? "ON" : "OFF").
            If "restore" can't finish: \(byHand)
            """
    }

    // MARK: a run

    public func run(_ test: HardwareTest) async throws -> TrialResult {
        let runs = try folder.runs()
        if let open = try runs.first(where: { try $0.record().isOpen }) { throw KitError.stopped("An earlier run has not been put back: \(open.folder.lastPathComponent). Run \"restore\" first.") }
        guard let look = try runs.first(where: { try $0.record().what == "look" }), let seen = try look.record().pedal, try look.record().passed else {
            throw KitError.stopped("A writing test needs a read-only session of this pedal that passed, and the last one did not or there is none. Run \"look\" first.")
        }
        guard try look.record().checks == Look.checks else { throw KitError.stopped("The last read-only session was made by a version of the kit that checked something else. Run \"look\" again with this one.") }
        try requireReviewed(seen.build, test)
        run = try folder.create(test.key); record = try run.record(); log = try folder.log(of: run, echo: echo)
        defer { try? run.save(report, as: "report.txt") }
        say("Test \(test.number): \(test.title)"); say("Folder: \(run.folder.path)")
        var stopped: KitError?
        do { try await prepare(test, seen); try await body(test); try await proceed() } catch { stopped = Self.kit(error); say("Stopped. \(stopped!)") }
        if record.changes == nil {   // nothing was changed
            await wire?.close(); try close()
            return TrialResult(folder: run.folder, findings: findings, stopped: stopped, differences: [], loadedNothing: true)
        }
        return TrialResult(folder: run.folder, findings: findings, stopped: stopped, differences: await putBack(asking: false, after: stopped), keptEdits: keeps, loadedNothing: !record.changes!.loaded)
    }

    /// Puts back a run that was cut off.
    public func restore() async throws -> TrialResult? {
        guard let open = try folder.runs().first(where: { try $0.record().isOpen }) else { return nil }
        run = open; record = try open.record(); before = try open.snapshot()
        states = record.changes!.presets == nil ? [:] : try open.presets()
        tests = record.changes!.names.keys.sorted(); log = try folder.log(of: open, echo: echo)
        do { try requireReviewed(record.pedal!.build, record.test!) } catch { throw KitError.stopped("\(error) The run stays open. \(byHand)") }
        defer { try? open.save(report, as: "report-restore.txt") }
        say("Putting back the run \(open.folder.lastPathComponent).")
        let differences = await putBack(asking: true, after: nil)
        return TrialResult(folder: open.folder, findings: [], stopped: nil, differences: differences, accepted: accepted, keptEdits: keeps, loadedNothing: !record.changes!.loaded)
    }

    // MARK: before the test

    private func prepare(_ test: HardwareTest, _ seen: PedalIdentity) async throws {
        if !test.byHand.isEmpty { say("By hand in this test:"); test.byHand.forEach { say("  - " + $0) } }
        try await connect(seen)
        record.pedal = seen
        before = try await Look.read(wire)
        guard before.gaps.isEmpty else { throw KitError.stopped("The pedal's state is not complete: " + before.gaps.joined(separator: "; ")) }
        guard before.leftOut.isEmpty else { throw KitError.stopped("Not everything in the pedal's answers is settled: " + before.leftOut.joined(separator: "; ")) }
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
        // The questions were open as long as they were. Nothing counts as changed before the pedal has said once more, on a
        // connection that is still good, that everything is as it was read; else the run ends here and sends nothing.
        try await proceed()
        let again = try await Look.read(wire)
        if let d = Compare.all(before, again).first { throw KitError.stopped("Something was changed on the pedal while the kit was asking (\(d)). It stays as it is now: the kit has changed nothing.") }
        try await proceed()

        try run.save(before)
        record.phase = .changing
        record.changes = Changes(before: try run.digest("snapshot.json"), names: Dictionary(uniqueKeysWithValues: chosen.map { ($0, RunRecord.name(record.id, $0)) }))
        try run.save(record)
        check.begin(before, loaded: false)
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
        if !interrupt.restoring, let why = log.failure { throw KitError.stopped("packets.log can't be written (\(why)), so the test stops here.") }
    }
    func pause(_ ms: Double) async { if pace > 0 { try? await Task.sleep(for: .milliseconds(ms * pace)) } }

    /// The state, with the preset the kit loaded still loaded.
    @discardableResult
    func state() async throws -> StateDump {
        let d = StateDump.parse(try await wire.ask(.state))
        if let loaded, d.presetIndex != loaded { throw KitError.unexpected("preset \(d.presetIndex + 1) is loaded instead of preset \(loaded + 1)") }
        return d
    }
    /// Mute Guitar Output, from an answer that is certainly whole.
    private func outputMuted() async throws -> Bool {
        guard let on = Snapshot.outputMuted(try await wire.ask(.settings)) else { throw KitError.unexpected("the pedal's settings did not come in full, so whether the output is muted is not known") }
        return on
    }
    private func stillMuted() async throws {
        guard try await outputMuted() else { throw KitError.unexpected("Mute Guitar Output is off") }
    }
    private func confirmed(_ m: KitMessage, status: Int = 4) async throws {
        let f = ProtoFields.parse(try await wire.ask(m))
        switch m {   // these answers name the preset
        case .save(let i, _), .empty(let i):
            let named = f.int(3) ?? 0
            if named != UInt64(i) { throw KitError.wrongPreset("asked to \"\(m.text)\", it confirmed preset \(named + 1)") }
        default: break
        }
        guard f.int(status) == 1 else { throw KitError.unexpected("the pedal did not confirm \"\(m.text)\"") }
    }
    func mute() async throws {
        if try await outputMuted() { return }
        try await confirmed(.mute(true), status: 3)
        try await stillMuted()
        say("Mute Guitar Output is on (read back).")
    }
    @discardableResult
    func load(_ preset: Int) async throws -> StateDump {
        try await proceed()
        let f = before.footswitches
        var footswitch = f.slot(holding: preset)?.presetChangeSlot ?? FootswitchSlot.onNone
        if preset == before.activePreset {   // as it was chosen before the run: state field 40, left out for the first footswitch
            let was = Int(min(ProtoFields.parse(Hex.bytes(before.preset.state)).int(40) ?? 0, 4))
            if was == 4 || FootswitchSlot(rawValue: was).map({ f[$0] == preset }) == true { footswitch = FootswitchSlot(rawValue: was)?.presetChangeSlot ?? was }
        }
        try await stillMuted()
        let now = try await state()
        guard !now.dirty || mayDrop || isOurs(now) else { throw KitError.unexpected("there are unsaved edits on the pedal that the kit did not make") }
        if !record.changes!.loaded { try store { $0.loaded = true } }
        try await confirmed(.load(preset: preset, footswitch: footswitch))
        loaded = preset; byOthers = false; mayDrop = false
        let d = try await state()
        guard !d.dirty else { throw KitError.unexpected("preset \(preset + 1) has unsaved edits right after loading") }
        return d
    }
    /// Unsaved edits that this run made, as far as the kit can tell.
    private func isOurs(_ d: StateDump) -> Bool { record.changes!.edited.contains(d.presetIndex) && !byOthers }
    /// A live edit of the loaded test preset.
    func change(_ m: KitMessage, pause ms: Double = 20) async throws {
        try await proceed()
        if let loaded, !record.changes!.edited.contains(loaded) { try store { $0.edited.insert(loaded) } }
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
        seen.insert(preset)
    }
    func assign(_ set: ExpressionAssignments) async throws {
        // Whether the pedal keeps assignments without a save is one of the questions, so they only go where the way back
        // looks for them.
        guard let loaded, record.changes!.saved.contains(loaded) else { throw KitError.refused("expression assignments for a preset this run has not saved") }
        try await proceed()
        try store { $0.assigned.insert(loaded); $0.edited.insert(loaded) }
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
    /// The same in a test, where something left out would pass for a zero.
    func readWhole() async throws -> PresetState {
        let p = try await read()
        guard p.gaps.isEmpty else { throw KitError.unexpected("an answer was not complete: " + p.gaps.joined(separator: "; ")) }
        return p
    }
    /// After the connection was lost: goes on only if the preset still holds what this run put there.
    func readUnchanged(_ i: Int, since p: PresetState) async throws {
        try await load(i)
        if let d = Compare.presets(p, try await readWhole(), label(i)).first { throw KitError.unexpected("something else is stored since the connection was lost: \(d)") }
        seen.insert(i)
    }
    /// Lets go of the pedal, has something done by hand, and comes back to the same pedal, muted.
    func handOver(_ instructions: String) async throws {
        await wire.close()
        await person.wait(instructions)
        try await reconnect()
    }
    func reconnect() async throws {
        if interrupt.stopsTheTest { throw KitError.stopped("Stopped by the operator.") }
        try await connect(record.pedal)
        try await mute()
    }

    // MARK: putting it back

    /// Puts the pedal back and compares everything. Tries again on a new connection when one fails; nil when it could not
    /// finish (the run stays open).
    private func putBack(asking: Bool, after stopped: KitError?) async -> [Difference]? {
        interrupt.setRestoring(true)
        defer { interrupt.setRestoring(false) }
        say("Putting the pedal back.")
        check.begin(before, loaded: record.changes!.loaded, mayLoad: record.changes!.loaded); check.release(record.changes!.presets == nil ? [:] : record.changes!.names, saved: record.changes!.saved)
        var last = "", asked = !asking, attempt = 0
        // After an answer for another preset nothing is saved or emptied until somebody has looked: only the mute goes back.
        if case .wrongPreset? = stopped { last = "\(stopped!) " ; attempt = 5 }
        while attempt < 5 {
            attempt += 1
            do {
                let good = wire == nil ? false : await wire.broken == nil
                if !good || attempt > 1 { try await connect(record.pedal) }
                loaded = nil; await noteHands()
                if !record.changes!.loaded {
                    try await putBackTheMute(&asked); await wire.close(); try close()
                    say("The kit had loaded and edited nothing yet. Mute Guitar Output is \(before.muted ? "on" : "off") as before (read back). Anything else that was changed on the pedal meanwhile stays.")
                    return []
                }
                let differences = try await putBackOnce(&asked)
                await wire.close()
                if differences.isEmpty { try close() }
                if differences.isEmpty { say("Read back and compared with the state before: no differences.") } else { say("Not as before (\(differences.count)):"); differences.forEach { say("  " + $0.description) } }
                if asking, !differences.isEmpty, await person.confirm("Are all of these your own changes since the run? Then it is closed, and the pedal stays as it is now.") { accepted = true; try close() }
                say("Not compared, because the pedal doesn't tell: the values of effects that are off, the stored sound of presets the kit didn't use, IR phase, USB MIDI Out, the metronome.")
                return differences
            } catch {
                last = "\(error)"; say("Putting back, attempt \(attempt): \(error)")
                if !asked || keeps { break }
                if case .anotherPedal? = error as? KitError { break }
                if case .wrongPreset? = error as? KitError { break }
            }
        }
        // The sound comes back on even when the rest could not be put back, once the original preset is loaded.
        let audible = asked && !keeps ? await muteAsBefore() : false
        await wire?.close()
        say("The pedal is NOT confirmed as it was: \(last) " + (audible ? "Mute Guitar Output is \(before.muted ? "on" : "off") again, as before (read back). " : asked ? "Mute Guitar Output may not be as before. " : "") + (keeps ? "\n" + keepTheEdits : "Run \"restore\" when the pedal is reachable. " + byHand))
        return nil
    }
    private func muteAsBefore() async -> Bool {
        do {
            try await connect(record.pedal)
            if !record.changes!.loaded { try await setMuteAsBefore(); return true }   // and load nothing
            if try await outputMuted() == before.muted { return true }
            if before.muted { try await mute(); return true }
            try await askBeforeDropping(try await state())
            try await load(before.activePreset); try await state(); try await confirmed(.mute(false), status: 3)
            return try await !outputMuted()
        } catch { return false }
    }

    /// No preset was loaded or edited, so none is loaded now: a load would drop what somebody has edited since.
    private func putBackTheMute(_ asked: inout Bool) async throws {
        if !asked {
            guard await person.confirm("The run was cut off before it loaded anything; only Mute Guitar Output may have changed. Turn your amp and headphones down. Set it as it was before?") else { throw KitError.stopped("Nothing was changed.") }
            asked = true
        }
        try await setMuteAsBefore()
    }
    private func setMuteAsBefore() async throws {
        if try await outputMuted() != before.muted { try await confirmed(.mute(before.muted), status: 3) }
        guard try await outputMuted() == before.muted else { throw KitError.unexpected("Mute Guitar Output is not as it was") }
    }
    /// Loading a preset drops unsaved edits. This run's own may go; about any others the person at the pedal decides.
    /// `always`: time has passed since the run, so nobody but them can tell whose they are.
    private func askBeforeDropping(_ d: StateDump, always: Bool = false) async throws {
        guard d.dirty, !mayDrop, always || !isOurs(d) else { return }
        guard await person.confirm("""
            Preset \(d.presetIndex + 1) is loaded and has unsaved edits\(isOurs(d) ? ", from this run or made since" : " that the kit did not make").
            Putting the pedal back loads preset \(before.activePreset + 1), and they are lost. To keep them answer no, save them before you load anything, then run "restore".
            Until then the output may stay muted.
            Drop them?
            """) else { keeps = true; throw KitError.stopped("The unsaved edits stay, so no preset was loaded.") }
        mayDrop = true; check.allowDrop()
    }

    private func putBackOnce(_ asked: inout Bool) async throws -> [Difference] {
        let c = record.changes!
        // Everything that can end in a refusal comes before the first change, the mute included.
        let lists = Hex.text(try await wire.ask(.lists)), settings = Hex.text(try await wire.ask(.settings))
        let now = Snapshot(takenAt: "", pedal: record.pedal!, lists: lists, settings: settings, preset: before.preset)
        guard now.listGaps.isEmpty else { throw KitError.stopped("The pedal's lists are not complete, so nothing was changed: " + now.listGaps.joined(separator: "; ")) }
        guard Snapshot.outputMuted(Hex.bytes(settings)) != nil else { throw KitError.stopped("The pedal's settings are not complete, so nothing was changed.") }
        if !asked {
            let changed = Compare.lists(before, now, except: c.saved)
            if !changed.isEmpty { say("Changed on the pedal since the run, not by the kit. It stays as it is:"); changed.forEach { say("  " + $0.description) } }
            guard await person.confirm("Turn your amp and headphones down. Put the pedal back now?") else { throw KitError.stopped("Nothing was changed.") }
            asked = true
            try await askBeforeDropping(StateDump.parse(Hex.bytes(lists)), always: true)
        }
        try await askBeforeDropping(StateDump.parse(Hex.bytes(lists)))
        // Only what carries this run's own name is this run's to empty.
        let entries = now.records(18), feet = StateDump.parse(Hex.bytes(lists)).footswitch
        var ours = c.saved.sorted().filter { i in Snapshot.name(in: entries[i]) == c.names[i] && !FootswitchSlot.allCases.contains { feet[$0] == i } }
        for i in c.saved.sorted() where !ours.contains(i) && !Snapshot.isEmpty(entries[i]) { say("Preset \(i + 1) is \"\(Snapshot.name(in: entries[i]) ?? "(damaged entry)")\" now, or on a footswitch. That was not the kit, so it stays.") }
        for i in ours where !seen.contains(i) && mayEmpty[i] == nil {
            mayEmpty[i] = await person.confirm("Empty \(label(i))? This run saved it, but the connection was gone since. If you have edited and saved it in the meantime, that work would be lost: then answer no.")
        }
        ours.removeAll { !seen.contains($0) && mayEmpty[$0] != true }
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
