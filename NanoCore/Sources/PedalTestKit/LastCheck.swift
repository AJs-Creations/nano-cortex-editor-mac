// The last thing a packet passes before it leaves the Mac, whatever the code above it does. It reads the bytes itself and
// lets them go only as one of the messages of `KitMessage`. A read-only session can't send one that changes anything. In a
// writing test each change needs the pedal's own word, just given, that the conditions for it hold; the word is used up by
// the change. docs/PEDAL-TEST-KIT.md lists the rules.

import Foundation
import NanoCore

public final class LastCheck: @unchecked Sendable {
    /// How long the pedal's word counts. The lists take longer to read, and the mute and the state are asked for after them.
    static let fresh: Duration = .seconds(2), freshLists: Duration = .seconds(5)

    private let mayWrite: Bool, now: @Sendable () -> ContinuousClock.Instant
    private let lock = NSLock()
    /// How the pedal was before the run; until it is known and stored nothing is changed.
    private var before: Snapshot?
    /// The presets this run may use and the one name it saves in each; none until their own state is stored too.
    private var names: [Int: String] = [:]
    /// Where this run has saved.
    private var saved: Set<Int> = []
    private var state: (dump: StateDump, at: ContinuousClock.Instant)?
    /// Something was switched off after that state.
    private var switchedOff = false
    private var muted: (on: Bool, at: ContinuousClock.Instant)?
    /// A preset has been loaded, or may have been, since the run began.
    private var hasLoaded = false
    /// False while a run that has loaded nothing is put back: then only the mute may change.
    private var mayLoad = true
    /// The person at the pedal agreed to lose the unsaved edits there are.
    private var mayDrop = false
    private var listed: (entries: [[UInt8]], at: ContinuousClock.Instant)?

    /// `mayWrite` false: a read-only session, for as long as this object lives.
    public init(mayWrite: Bool, now: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock().now }) { self.mayWrite = mayWrite; self.now = now }

    /// The pedal's state before the run is on disk: muting and loading presets may begin.
    func begin(_ s: Snapshot, loaded: Bool, mayLoad load: Bool = true) { lock.withLock { if mayWrite { before = s; hasLoaded = loaded; mayLoad = load } } }
    /// They said yes to losing the unsaved edits. Good for one load.
    func allowDrop() { lock.withLock { mayDrop = true } }
    /// The state of the test presets is on disk too: they may be edited, saved and emptied.
    func release(_ n: [Int: String], saved s: Set<Int>) { lock.withLock { if before != nil { names = n; saved = s } } }
    /// The run has begun to change things, so the pedal reports changes of its own accord.
    var changing: Bool { lock.withLock { before != nil } }
    /// A new connection: the pedal has said nothing yet.
    func forget() { lock.withLock { state = nil; muted = nil; listed = nil; mayDrop = false } }

    /// nil: the packet may go. Otherwise why it may not.
    func refusal(_ packet: [UInt8]) -> String? {
        guard let message = KitMessage(packet) else { return "this is not one of the messages the kit sends" }
        return lock.withLock {
            let why = refusal(message)
            if message.isRead { if case .effect = message { state = nil } } else { state = nil; muted = nil; listed = nil }   // used up
            if why == nil, case .save(let preset, _) = message { saved.insert(preset) }
            if why == nil, case .load = message { hasLoaded = true; mayDrop = false }
            return why
        }
    }
    private func refusal(_ m: KitMessage) -> String? {
        if m.isRead {
            guard case .effect(let slot) = m else { return nil }
            guard mayWrite else { return "the read-only session doesn't read effect values" }
            return !switchedOff && current?.fx[slot.rawValue].map { $0.on && ($0.modelIdHex ?? "00") != "00" } == true ? nil : "the pedal has not just said that \(slot.title) is on; reading an effect that is off can crash it"
        }
        guard mayWrite else { return "the read-only session changes nothing" }
        guard let before else { return "nothing is changed before the pedal's state is stored" }
        switch m {
        case .mute(true): return nil
        case .mute(false):
            if before.muted { return "the output was muted before the run" }
            if !hasLoaded { return nil }   // nothing but the mute was touched
            return current.map { $0.presetIndex == before.activePreset && !$0.dirty } == true ? nil : "the mute only goes off with the original preset loaded again"
        case .load(let preset, let footswitch):
            guard mayLoad else { return "this run has loaded no preset, so none is loaded to put it back" }
            if let why = notMuted { return why }
            guard let now = current, !now.dirty || names[now.presetIndex] != nil || mayDrop else { return "the pedal has not just said that there are no unsaved edits to lose" }
            return footswitch == 4 || before.preset.dump.footswitch[FootswitchSlot(rawValue: footswitch)!] == preset ? nil : "preset \(preset + 1) is not on that footswitch"
        case .knob, .gateOn, .effectOn, .useCapture, .useCab, .effectModel, .effectValue: return notMuted ?? notOnTestPreset
        case .setExpression(let preset, _): return notMuted ?? notOnTestPreset ?? (current?.presetIndex == preset ? nil : "expression is only set for the loaded preset")
        case .save(let preset, let name):
            if let why = notMuted ?? notOnTestPreset ?? notOurs(preset) { return why }
            guard name == names[preset] else { return "this run saves preset \(preset + 1) under its own name only" }
            return entry(preset).map(Snapshot.isEmpty) == true || holdsOurs(preset) ? nil : "preset \(preset + 1) is not certainly empty"
        case .empty(let preset):
            if let why = notMuted ?? notOurs(preset) { return why }
            if current?.presetIndex == preset { return "a preset is only emptied while another one is loaded" }
            return holdsOurs(preset) ? nil : "preset \(preset + 1) does not hold what this run saved"
        case .identity, .lists, .state, .settings, .library, .captureDetails, .expression, .cab, .effect: return nil
        }
    }
    private var current: StateDump? { state.flatMap { now() - $0.at <= Self.fresh ? $0.dump : nil } }
    private var notMuted: String? { muted.map { $0.on && now() - $0.at <= Self.fresh } == true ? nil : "the pedal has not just said that the output is muted" }
    private var notOnTestPreset: String? { current.map { names[$0.presetIndex] != nil } == true ? nil : "the pedal has not just said that a test preset is loaded" }
    private func entry(_ i: Int) -> [UInt8]? { listed.flatMap { now() - $0.at <= Self.freshLists && $0.entries.indices.contains(i) ? $0.entries[i] : nil } }
    /// This run saved there, and the entry is whole and carries the name that only this run uses.
    private func holdsOurs(_ i: Int) -> Bool { saved.contains(i) && entry(i).flatMap(Snapshot.name) == names[i] && names[i] != nil }
    /// Not a preset this run may use, or one that a footswitch has been put on since.
    private func notOurs(_ i: Int) -> String? {
        guard names[i] != nil else { return "preset \(i + 1) is not a test preset of this run" }
        guard let f = current?.footswitch, !FootswitchSlot.allCases.contains(where: { f[$0] == i }) else { return "preset \(i + 1) may be on a footswitch" }
        return nil
    }

    /// Takes in what the pedal says.
    func heard(_ type: UInt32, _ body: [UInt8]) {
        lock.withLock {
            switch type {
            case 2:
                guard let f = ProtoFields.whole(body), f.first(31)?.bytes?.count == Slot.allCases.count else { state = nil; listed = nil; return }
                state = (StateDump.parse(body), now()); switchedOff = false
                let entries = f[18].compactMap(\.bytes)
                if entries.count == Snapshot.presetCount { listed = (entries, now()) } else if !f[18].isEmpty { listed = nil }
            case 66: muted = Snapshot.outputMuted(body).map { ($0, now()) }
            case 31: if let f = ProtoFields.whole(body), f.int(3) != nil, f.int(4) ?? 0 != 0 { switchedOff = true }
            case 29: state = nil; muted = nil; listed = nil
            default: break
            }
        }
    }
}
