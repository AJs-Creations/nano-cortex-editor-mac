// Runs one hardware test: snapshot, backup question, mute, the test, and always the restore with its comparison.
// The tests themselves are in HardwareTests.swift.

import Foundation
import NanoCore

/// The person at the pedal (a script in the tests).
public protocol KitOperator: Sendable {
    func say(_ text: String)
    /// True only for a typed "yes".
    func confirm(_ question: String) async -> Bool
    /// A line of text.
    func ask(_ question: String) async -> String
    /// Instructions to follow, then Return.
    func wait(_ instructions: String) async
}

public struct KitOptions: Sendable {
    public var root: URL
    /// 0-based; nil = the last empty presets.
    public var testPresets: [Int]?
    public var pace = 1.0
    /// The timing test loads this many presets (64 on a pedal).
    public var scanCount = 64
    public init(root: URL) { self.root = root }
}

public struct Finding: Equatable, Sendable {
    /// nil: something to know, neither good nor bad.
    public var ok: Bool?
    public var text: String
    public var line: String { (ok == nil ? "  NOTE  " : ok! ? "  OK    " : "  DIFF  ") + text }
}

public struct RunResult: Sendable {
    public var folder: URL
    public var findings: [Finding]
    /// Why the test stopped early, if it did.
    public var stopped: KitError?
    /// What is not as it was; nil = the pedal could not be read back.
    public var differences: [Difference]?
    /// What only the operator can put back.
    public var byHand: [String]
    /// The pedal was read back and everything is as it was.
    public var restored: Bool { differences?.isEmpty == true && byHand.isEmpty }
}

public actor KitRunner {
    let connector: any KitConnector, person: any KitOperator, options: KitOptions, interrupt: Interrupt
    let echo: (@Sendable (String) -> Void)?
    let safety = SafetyGuard()
    var store: RunStore!
    var log: PacketLog!
    var snapshot: Snapshot!
    var journal: Journal!
    var driver: PedalDriver!
    var findings: [Finding] = []
    private var report: [String] = []

    public init(connector: any KitConnector, person: any KitOperator, options: KitOptions, interrupt: Interrupt = Interrupt(), echo: (@Sendable (String) -> Void)? = nil) {
        self.connector = connector; self.person = person; self.options = options; self.interrupt = interrupt; self.echo = echo
    }

    // MARK: output

    func say(_ text: String) { person.say(text); report.append(text); log?.note(text) }
    func find(_ ok: Bool?, _ text: String) { let f = Finding(ok: ok, text: text); findings.append(f); say(f.line) }
    /// A comparison as findings: one line per difference, or that there is none.
    func find(_ differences: [Difference], same: String) { if differences.isEmpty { find(true, same) } else { differences.forEach { find(false, $0.description) } } }
    private func writeReport() { try? Data((report.joined(separator: "\n") + "\n").utf8).write(to: store.url("report.txt"), options: .atomic) }

    // MARK: a run

    public func run(_ test: HardwareTest) async throws -> RunResult {
        if let old = RunStore.unfinished(in: options.root).first {
            throw KitError.stopped("An earlier run has not been put back: \(old.folder.lastPathComponent). Run \"restore\" first.")
        }
        store = try RunStore.create(in: options.root, test: test.key, now: Date())
        log = try PacketLog(url: store.url("packets.log"), echo: echo)
        defer { writeReport() }
        say("Test \(test.number): \(test.title)")
        say("Run folder: \(store.folder.path)")
        do { try await prepare(test) }
        catch {
            let e = Self.kit(error)
            say("Not started. \(e)")
            guard let journal, journal.touched else {
                await driver?.close(); driver = nil
                if var j = journal { j.finished = true; journal = j; try store.save(j) }   // nothing to put back
                return RunResult(folder: store.folder, findings: [], stopped: e, differences: [], byHand: [])
            }
            return await finish(stopped: e)
        }
        var stopped: KitError?
        do { try await body(test); try await driver.check() } catch { stopped = Self.kit(error); say("Stopped. \(stopped!)") }
        return await finish(stopped: stopped)
    }

    private static func kit(_ e: Error) -> KitError { e as? KitError ?? .stopped("\(e)") }

    private func finish(stopped: KitError?) async -> RunResult {
        let differences = await restore(resumed: false, afterFailure: stopped != nil)
        return RunResult(folder: store.folder, findings: findings, stopped: stopped, differences: differences, byHand: journal.byHand)
    }

    /// Puts back an unfinished run from its folder.
    public func resumeRestore(_ run: RunStore) async throws -> RunResult {
        store = run
        snapshot = try run.snapshot(); journal = try run.journal()
        log = try PacketLog(url: run.url("packets.log"), echo: echo)
        defer { writeReport() }
        say("Putting back the run \(run.folder.lastPathComponent) (test \"\(journal.test)\", started \(journal.startedAt)).")
        guard await person.confirm("Unsaved edits on the pedal will be dropped. Turn your amp and headphones down. Go on?") else { throw KitError.stopped("Nothing was changed.") }
        let differences = await restore(resumed: true, afterFailure: false)
        return RunResult(folder: run.folder, findings: [], stopped: nil, differences: differences, byHand: journal.byHand)
    }

    // MARK: before the test

    private func prepare(_ test: HardwareTest) async throws {
        if !test.byHand.isEmpty { say("By hand in this test:"); test.byHand.forEach { say("  - " + $0) } }
        driver = try await connect()
        let first = StateDump.parse(try await driver.stateBody())
        guard !first.dirty else { throw KitError.stopped("The loaded preset has unsaved edits, which this test would lose. Save or discard them first (EXIT on the pedal discards).") }
        if let fw = first.firmware, Compatibility.isNewerThanTested(fw) {
            guard await person.confirm("The pedal's firmware \(fw) is newer than \(Compatibility.testedFirmware), which the messages were checked against. Go on anyway?") else { throw KitError.stopped("Stopped because of the firmware.") }
        }
        snapshot = try await takeSnapshot()
        try store.save(snapshot)
        say("Snapshot saved: \(snapshot.presets.count) presets (\(snapshot.presets.count - snapshot.emptyPresets.count) in use), \(snapshot.captureSlots.count) capture slots, \(snapshot.cabSlots.count) cab slots; preset \(snapshot.activePreset + 1) loaded, output mute \(snapshot.muted ? "on" : "off").")
        journal = Journal(test: test.key, startedAt: snapshot.takenAt)
        guard test.writes else { try store.save(journal); return }   // reads only: nothing is confirmed, muted or loaded

        let chosen = try chooseTestPresets(test.testPresets)
        journal.testPresets = chosen.map { .init(index: $0, name: "KIT TEST \($0 + 1)") }
        try store.save(journal)
        guard await person.confirm("""
            Make a backup in the official app now if the last one is older than your last change (menu, Backups, Create new Cloud backup).
            The kit's snapshot can't hold IR phase, USB MIDI Out, or the capture and IR files; only that backup can.
            Does a fresh backup exist?
            """) else { throw KitError.stopped("No backup, no test.") }
        guard await person.confirm("Mute Guitar Output covers Outputs 1L/2R only; headphones and USB may still play. Turn HP OUT all the way down, or unplug the headphones. Done?") else { throw KitError.stopped("Stopped before any change.") }
        if !chosen.isEmpty {
            let list = chosen.map { "\($0 + 1)" }.joined(separator: ", ")
            guard await person.confirm("The test will use preset \(list), empty now, and empty \(chosen.count == 1 ? "it" : "them") again afterwards. May it?") else { throw KitError.stopped("The operator did not release the test presets.") }
        }
        safety.arm(testPresets: names)
        journal.touched = true; try store.save(journal)
        try await muteOutput()
        // The rest of the snapshot: every preset the test writes to, as it loads now.
        for i in chosen {
            try await load(i)
            let state = try await driver.readLoadedPreset()
            guard state.isEmptySound else { throw KitError.stopped("Preset \(i + 1) has no name but holds a sound. Choose other test presets with --presets.") }
            snapshot.states[i] = state
        }
        try store.save(snapshot)
        try await load(snapshot.activePreset)
    }

    var names: [Int: String] { Dictionary(uniqueKeysWithValues: journal.testPresets.map { ($0.index, $0.name) }) }

    private func chooseTestPresets(_ count: Int) throws -> [Int] {
        guard count > 0 else { return [] }
        // Not the loaded one, and none a footswitch points at: the operator could load it by foot.
        let onFoot = snapshot.footswitch.map { f in Set(FootswitchSlot.allCases.map { f[$0] }) } ?? []
        let free = snapshot.emptyPresets.filter { $0 != snapshot.activePreset && !onFoot.contains($0) }
        if let wanted = options.testPresets {
            guard Set(wanted).count >= count else { throw KitError.stopped("This test needs \(count) test presets; \(Set(wanted).count) given.") }
            for i in wanted where !free.contains(i) { throw KitError.stopped("Preset \(i + 1) can't be a test preset: it is in use, loaded, or on a footswitch.") }
            return Array(wanted.prefix(count))
        }
        guard free.count >= count else { throw KitError.stopped("This test needs \(count) empty presets and the pedal has \(free.count).") }
        return Array(free.suffix(count))
    }

    private func takeSnapshot() async throws -> Snapshot {
        let lists = ProtoFields.parse(try await driver.lists())
        let settings = try await driver.settings()
        let active = try await driver.readLoadedPreset()
        let f = active.fields
        return Snapshot(takenAt: SessionRecorder.iso(Date()), firmware: f.string(24) ?? "", pedalId: f.string(25), activePreset: active.index, activeFootswitch: Int(f.int(40) ?? 0),
                        settings: Hex.text(settings), captureSlots: Snapshot.records(lists, 17), presets: Snapshot.records(lists, 18), cabSlots: Snapshot.records(lists, 19), states: [active.index: active])
    }

    // MARK: what the tests use

    func connect() async throws -> PedalDriver { try await PedalDriver.open(connector, safety: safety, log: log, interrupt: interrupt, pace: options.pace) }

    /// Mutes Outputs 1L/2R and reads it back; nothing that makes a sound happens before this has worked.
    func muteOutput() async throws {
        if DeviceSettings.parse(try await driver.settings()).muteOutputs { return }
        try await driver.setOutputMute(true)
        say("Mute Guitar Output is on (read back).")
    }
    /// The active preset goes back onto the footswitch it was on; the others take the first one that holds them.
    @discardableResult
    func load(_ index: Int) async throws -> StateDump {
        var slot = snapshot.footswitch?.slot(holding: index)?.rawValue ?? 4
        if index == snapshot.activePreset, let f = snapshot.footswitch, let was = FootswitchSlot(rawValue: snapshot.activeFootswitch), f[was] == index { slot = was.rawValue }
        return try await driver.load(index, footswitch: slot)
    }
    func edit(_ tone: Tone) async throws { for m in tone.messages() { try await driver.send(m.bytes, pause: m.pause) }; await driver.pause(200) }
    func saveTestPreset(_ index: Int) async throws {
        guard let i = journal.testPresets.firstIndex(where: { $0.index == index }) else { throw KitError.stopped("Preset \(index + 1) is not a test preset.") }
        journal.testPresets[i].saved = true; try store.save(journal)
        try await driver.save(index, name: journal.testPresets[i].name)
    }
    func writeExpression(_ index: Int, _ set: ExpressionAssignments) async throws {
        if let i = journal.testPresets.firstIndex(where: { $0.index == index }) { journal.testPresets[i].expressionWritten = true; try store.save(journal) }
        try await driver.writeExpression(index, set)
    }
    func test(_ n: Int) -> Int { journal.testPresets[n].index }

    /// The official app and the kit can't be connected at once: the kit lets go, the operator works in the app, and the
    /// kit comes back, muted again before anything else.
    func handOver(_ instructions: String) async throws {
        await driver.close()
        await person.wait(instructions + "\nThen close the app completely. On the pedal, hold EXIT + CAPTURE if the kit doesn't find it. Press Return to reconnect.")
        if interrupt.stopsTheRun { throw KitError.interrupted }
        driver = try await connect()
        try await muteOutput()
    }
    func powerCycle() async throws {
        await driver.close()
        await person.wait("Turn your amp down. Unplug the pedal's power, wait 5 seconds, plug it in again, wait until it has started, and hold EXIT + CAPTURE. Press Return.")
        if interrupt.stopsTheRun { throw KitError.interrupted }
        driver = try await connect()
        let still = DeviceSettings.parse(try await driver.settings()).muteOutputs
        find(nil, "Mute Guitar Output \(still ? "survived" : "did not survive") the power cycle")
        try await muteOutput()
    }

    // MARK: putting it back

    /// Puts the pedal back and compares everything with the snapshot. Tries again on a new connection when the link
    /// drops on the way; nil when it could not finish (the journal stays open for `restore`).
    private func restore(resumed: Bool, afterFailure: Bool) async -> [Difference]? {
        interrupt.setRestoring(true)
        defer { interrupt.setRestoring(false) }
        say("Putting the pedal back.")
        var last = "", asked = resumed
        for attempt in 1...5 {
            do {
                if driver == nil { driver = try await connect() }
                else if await driver.lost { driver = nil; driver = try await connect() }
                else if attempt > 1 || afterFailure { try await driver.renew() }
                let differences = try await restoreOnce(ask: asked)
                asked = false
                await driver.close(); driver = nil
                await settleByHand()
                journal.finished = differences.isEmpty && journal.byHand.isEmpty
                try store.save(journal)
                if differences.isEmpty { say("Read back and compared with the snapshot: no differences.") }
                else { say("Not as before (\(differences.count)):"); differences.forEach { say("  " + $0.description) } }
                if !journal.byHand.isEmpty { say("Still to do by hand:"); journal.byHand.forEach { say("  - " + $0) } }
                return differences
            } catch let KitError.stopped(why) { last = why; break }
            catch { last = "\(error)"; say("Putting back, attempt \(attempt): \(error)"); if attempt > 2 { await driver?.close(); driver = nil } }
        }
        await driver?.close(); driver = nil
        say("The pedal is NOT fully put back: \(last) Run \"restore\" when the pedal is reachable; the snapshot is in \(store.folder.path).")
        return nil
    }

    private func restoreOnce(ask: Bool) async throws -> [Difference] {
        let lists = ProtoFields.parse(try await driver.lists())
        guard lists.string(25) == snapshot.pedalId else { throw KitError.stopped("This is another pedal than the one in the snapshot. Nothing was changed.") }
        guard journal.touched else { return Compare.all(snapshot, try await takeSnapshot()) }   // the test only read
        safety.arm(testPresets: names)
        do { try await muteOutput() } catch let e as KitError where e != .linkLost {
            guard await person.confirm("The output mute can't be confirmed (\(e)). Turn your amp and headphones all the way down. Put the presets back without the mute?") else { throw KitError.stopped("Stopped: the output is not muted.") }
            safety.allowUnmuted()
            try await driver.renew()
        }
        if ask {
            let now = Snapshot(takenAt: "", firmware: "", activePreset: 0, activeFootswitch: 0, settings: snapshot.settings, captureSlots: Snapshot.records(lists, 17), presets: Snapshot.records(lists, 18), cabSlots: Snapshot.records(lists, 19))
            let changed = Compare.lists(snapshot, now, except: Set(names.keys))
            if !changed.isEmpty {
                say("Changed on the pedal since the snapshot, not by the kit:"); changed.forEach { say("  " + $0.description) }
                guard await person.confirm("The kit leaves those as they are and only puts back its own test presets and the mute. Go on?") else { throw KitError.stopped("Nothing was changed.") }
            }
        }
        // Presets the kit may have filled. Another name than the kit's is someone else's work: ask.
        func presetName(_ records: ProtoFields, _ i: Int) -> String { records[18].indices.contains(i) ? records[18][i].bytes.flatMap { ProtoFields.parse($0).string(1) } ?? "" : "" }
        var toEmpty: [Journal.TestPreset] = []
        for t in journal.testPresets where !presetName(lists, t.index).isEmpty {
            let name = presetName(lists, t.index)
            if name != t.name {
                guard await person.confirm("Preset \(t.index + 1) was empty and is now called \"\(name)\", not a name the kit gave it. Empty it?") else { continue }
            }
            toEmpty.append(t)
        }
        // Expression assignments go first: whether emptying a preset clears them is not known.
        for t in toEmpty where t.expressionWritten {
            guard let before = snapshot.states[t.index] else { continue }
            try await load(t.index)
            if Hex.text(try await driver.requestExpression(t.index)) != before.expression {
                try await driver.writeExpression(t.index, ExpressionAssignments.parse(reply: Hex.bytes(before.expression)))
                try await driver.save(t.index, name: t.name)
            }
        }
        try await load(snapshot.activePreset)   // drops every unsaved edit, and no preset is emptied while it is loaded
        for t in toEmpty { try await driver.empty(t.index); say("Preset \(t.index + 1) emptied.") }
        var after = [Int: PresetState]()
        for i in snapshot.states.keys.sorted() where i != snapshot.activePreset { try await load(i); after[i] = try await driver.readLoadedPreset() }
        try await load(snapshot.activePreset)
        if DeviceSettings.parse(try await driver.settings()).muteOutputs != snapshot.muted { try await driver.setOutputMute(snapshot.muted) }
        var now = try await takeSnapshot()
        now.states.merge(after) { active, _ in active }
        try await driver.check()
        return Compare.all(snapshot, now)
    }

    private func settleByHand() async {
        guard !journal.byHand.isEmpty else { return }
        say("The kit has let go of the pedal, so the official app can connect.")
        for item in journal.byHand where await person.confirm("\(item)\nIs that done?") { journal.byHand.removeAll { $0 == item } }
    }
}
