// The pure rules behind live pedal sync, the record of edits and preset moves: no NanoCore, no UI, so the app's
// unit tests compile this file on its own (project.yml). The Electron edition is the spec: pro/live-sync.js (from
// @itsbreaded's #14) and the matching parts of pro/ui.js.

import Foundation

// MARK: - expression pedal

/// The expression pedal's position (type 64, 0–255) mapped onto an assigned target, like Electron's travel().
enum ExpressionMath {
    /// The target's normalized value 0–1 between heel (`min`) and toe (`max`), both raw 0–255 as the assignment stores
    /// them. Inverted: the heel gives `max` and the toe `min`.
    static func travel(position: Int, min: Int, max: Int, inverted: Bool) -> Double {
        let pos = Double(Swift.max(0, Swift.min(255, position))) / 255
        let t = inverted ? 1 - pos : pos
        let lo = Double(Swift.max(0, Swift.min(255, min))) / 255, hi = Double(Swift.max(0, Swift.min(255, max))) / 255
        return Swift.max(0, Swift.min(1, lo + t * (hi - lo)))
    }

    /// A heel-toe switch acts only at the ends of the travel (≤ 2 heel, ≥ 253 toe), so a sweep doesn't flip it halfway:
    /// on at the toe (at the heel when inverted); nil in between.
    static func heelToe(position: Int, inverted: Bool) -> Bool? {
        guard position <= 2 || position >= 253 else { return nil }
        let atToe = position >= 253
        return inverted ? !atToe : atToe
    }

    /// The parameter an FX block's "Amount" drives when that is certain: Transpose's Semitones (checked on a pedal),
    /// otherwise one called Mix or else Amount that isn't a list of options. nil = not certain, so the editor doesn't
    /// animate it and reads the block's parameters back instead.
    static func amountParam(model: String, params: [(name: String, isOptions: Bool)]) -> Int? {
        let names = amountByModel[model].map { [$0] } ?? ["mix", "amount"]
        for name in names {
            if let i = params.firstIndex(where: { normalise($0.name) == name && !$0.isOptions }) { return i }
        }
        return nil
    }
    static let amountByModel = ["Transpose": "semitones"]
    private static func normalise(_ s: String) -> String { s.trimmingCharacters(in: .whitespaces).lowercased().split(separator: " ").joined(separator: " ") }

    /// At most one parameter read-back every 250 ms while the pedal moves.
    static let readbackInterval: TimeInterval = 0.25
}

// MARK: - edits

/// One record per edit, named after what it changes ("amp:gain", "switch:pre1", "param:post1:2", "cab:level", "mic",
/// "expression", "tempo", …). It opens when the edit shows on screen and closes when the pedal has taken it. Save, the
/// "Save changes to …?" questions and the assistants' answers all ask here (DECISIONS #54; Electron: NanoLive.edits).
/// An edit the pedal did not take stays `failed`: the screen shows what the pedal doesn't have, until the same thing is
/// written again or the pedal has reported it in a read asked for later (`seen`).
/// The pedal's own dirty report (115) is the unsaved-changes mark. It comes after an edit lands, so an edit sent less than
/// 300 ms ago with no report since counts as unsaved too, for the questions.
struct EditRecords: Equatable {
    static let settle: TimeInterval = 0.3
    struct Token: Equatable { let key: String; fileprivate let number: Int, epoch: Int }
    private struct Record: Equatable { var waiting = 0, begun = 0, endedAt = 0, taken = 0, failed = 0, failedAt = 0 }
    private var records: [String: Record] = [:]
    private var epoch = 0
    /// Orders edits, failures and reads.
    private var clock = 0
    /// Grows with every edit, here or on the pedal: whether a save covers the last one.
    private(set) var sequence = 0
    /// Grows with every edit the pedal did not take.
    private(set) var failures = 0
    private var lastSentAt: Date?, lastReportAt: Date?, reported = 0

    /// An edit shows on screen. `ended` (or `cancelled`) closes it.
    mutating func began(_ key: String) -> Token {
        clock += 1; sequence += 1
        records[key, default: Record()].waiting += 1
        records[key]!.begun = clock
        return Token(key: key, number: clock, epoch: epoch)
    }
    /// The pedal has taken it, or not. True when it failed and is still what the screen shows.
    @discardableResult
    mutating func ended(_ t: Token, ok: Bool, at: Date) -> Bool {
        guard t.epoch == epoch, var r = records[t.key] else { return false }   // of a preset that is gone
        clock += 1
        r.waiting = max(0, r.waiting - 1); r.endedAt = clock; lastSentAt = at
        if ok { r.taken = max(r.taken, t.number); if t.number > r.failed { r.failed = 0 } }
        else { failures += 1; if t.number > r.taken { r.failed = max(r.failed, t.number); r.failedAt = clock } }
        records[t.key] = r
        return !ok && r.failed > 0
    }
    /// Nothing was sent and the screen shows the old value again.
    mutating func cancelled(_ t: Token) { if t.epoch == epoch { records[t.key]?.waiting -= 1 } }
    /// Turned or switched on the pedal itself: nothing is under way, but a save that has gone out doesn't cover it.
    mutating func changedOnPedal() { sequence += 1 }
    /// The pedal reported its dirty state.
    mutating func pedalReported(at: Date) { clock += 1; reported = clock; lastReportAt = at }
    /// Another sound was loaded: what was edited before is gone.
    mutating func loaded() { epoch += 1; records = [:]; lastSentAt = nil; sequence += 1 }
    mutating func reset() { loaded(); lastReportAt = nil }

    /// Right before the pedal is asked what it has: the number to give to `seen` or `newer` with the answer.
    mutating func asked() -> Int { clock += 1; return clock }
    /// The answer to a question asked at `ask` is on screen, for the edits `covers` names.
    mutating func seen(_ ask: Int, _ covers: (String) -> Bool) { for (k, r) in records where r.failed > 0 && ask > r.failedAt && covers(k) { records[k]!.failed = 0 } }
    /// An answer to a question asked at `ask` may not know this edit: it was made, or the pedal took it, after that.
    func newer(_ key: String, than ask: Int) -> Bool { records[key].map { $0.waiting > 0 || $0.begun > ask || $0.endedAt > ask } ?? false }
    /// The pedal reported its dirty state after a question asked at `ask`.
    func reported(since ask: Int) -> Bool { reported > ask }
    /// The edits a question asked at `ask` can't know.
    func newer(than ask: Int) -> [String] { records.keys.filter { newer($0, than: ask) } }

    /// An edit is still on its way.
    var waiting: Bool { records.values.contains { $0.waiting > 0 } }
    func waiting(_ key: String) -> Bool { (records[key]?.waiting ?? 0) > 0 }
    /// What the screen shows and the pedal doesn't have.
    var failed: [String] { records.filter { $0.value.failed > 0 }.keys.sorted() }
    func open(_ key: String) -> Bool { waiting(key) || (records[key]?.failed ?? 0) > 0 }
    var open: Bool { waiting || !failed.isEmpty }

    /// For the questions: unsaved, whatever the pedal has reported so far.
    func pending(now: Date) -> Bool {
        if open { return true }
        guard let sent = lastSentAt else { return false }
        if let report = lastReportAt, report >= sent { return false }
        return now.timeIntervalSince(sent) < Self.settle
    }
}

// MARK: - reports vs. the user's own gestures

/// While a knob is dragged, reports for that control wait: the user's value is written when the gesture ends, so it
/// wins, and a report that comes in up to `settle` after (an older value still on its way) doesn't yank it back.
struct GestureHolds: Equatable {
    static let settle: TimeInterval = 0.25
    /// A drag whose release never arrived (the view went away) stops holding after this long without a move.
    static let stale: TimeInterval = 2
    private var moving: [String: Date] = [:]
    private var ended: [String: Date] = [:]

    mutating func moved(_ key: String, at: Date) { moving[key] = at }
    mutating func ended(_ key: String, at: Date) { moving[key] = nil; ended[key] = at }
    /// The value it ended on didn't reach the pedal, so a report may replace it.
    mutating func failed(_ key: String) { ended[key] = nil }
    mutating func reset() { self = GestureHolds() }

    func holds(_ key: String, now: Date) -> Bool {
        if let t = moving[key], now.timeIntervalSince(t) < Self.stale { return true }
        if let t = ended[key], now.timeIntervalSince(t) < Self.settle { return true }
        return false
    }
}

/// Which preset load the editor is in. `scope` changes whenever another sound is loaded: an edit begun in an earlier
/// scope is over and sends nothing. `loading`: the pedal is changing presets and its state hasn't been read yet, so what
/// is shown is the old preset's: no edit goes out and an assistant isn't given it (DECISIONS #51).
struct PresetLoads: Equatable {
    private(set) var scope = 0
    /// The preset the editor is on or is loading, as a running number: another one with every load, and when the pedal
    /// turns out to be on a preset nobody asked for. An assistant's call is good for the one it was made in.
    private(set) var load = 0
    /// The current preset hasn't been read yet: after a load, and from the moment a link is made or lost.
    private(set) var loading = false
    private var expected: Int?
    private var asked: Int?
    private var current: Int?

    /// A load was asked for, the pedal changed the preset itself, or the link is new. `preset`: the one to wait for
    /// (nil: any). Returns the load, for `ended`.
    @discardableResult
    mutating func began(expecting preset: Int?) -> Int {
        scope += 1; load += 1; loading = true; expected = preset; asked = preset
        return load
    }
    /// A state was read. False: while another preset loads, this is an older answer still on its way, and none of it may
    /// be used.
    mutating func stateApplied(preset: Int) -> Bool {
        if loading {
            guard expected == nil || expected == preset else { return false }
            if let asked, asked != preset { load += 1 }
        } else if current == preset { return true } else { load += 1 }
        scope += 1; loading = false; expected = nil; asked = nil; current = preset
        return true
    }
    /// The load `id` is over. True when its state never came: which preset is loaded is unknown then, so it still counts
    /// as loading, and the next read counts whatever preset it is.
    mutating func ended(_ id: Int) -> Bool {
        guard loading, load == id else { return false }
        expected = nil
        return true
    }
    /// Aborts an in-flight load without clearing the current dirty state or triggering a background `refreshState()`.
    mutating func cancelPreservingCurrent(_ id: Int) {
        guard loading, load == id else { return }
        loading = false; expected = nil; asked = nil
    }
    /// Disconnected.
    mutating func reset() { scope += 1; load += 1; loading = false; expected = nil; asked = nil; current = nil }
}

/// One drag of a knob.
struct KnobDrag: Equatable {
    let y: Double, norm: Double, scope: Int
    private(set) var last: Double?
    init(y: Double, norm: Double, scope: Int) { self.y = y; self.norm = norm; self.scope = scope }
    func alive(in scope: Int) -> Bool { scope == self.scope }
    mutating func moved(to value: Double) { last = value }
    /// What the release writes: the drag's last value, if that is still what is shown (`shown` nil: a value with no place
    /// on the knob) and no other preset was loaded. A newer report wins over an older drag.
    func released(shown: Double?, in scope: Int, step: Double) -> Double? {
        guard alive(in: scope), let last, let shown, abs(shown - last) <= max(step, 1e-6) / 2 else { return nil }
        return last
    }
}

/// A knob's value field while it is open. It sends only what was typed into it, and only to the preset it was opened on.
struct KnobEntry: Equatable {
    private(set) var text: String
    let scope: Int
    private var touched = false
    init(text: String, scope: Int) { self.text = text; self.scope = scope }
    mutating func type(_ new: String) { if new != text { text = new; touched = true } }
    func submitted(in scope: Int) -> String? { touched && scope == self.scope ? text : nil }
}

/// A bypass click the pedal hasn't confirmed yet wins over an older report for that block (Electron: keepLocalBypass).
struct BypassHolds: Equatable {
    static let grace: TimeInterval = 0.3
    struct Click: Equatable { var on: Bool; var preset: Int; var sentAt: Date? }
    private(set) var clicks: [String: Click] = [:]

    mutating func clicked(_ key: String, on: Bool, preset: Int) { clicks[key] = Click(on: on, preset: preset, sentAt: nil) }
    /// The pedal didn't take it, so its reports count again.
    mutating func failed(_ key: String) { clicks[key] = nil }
    mutating func sent(_ key: String, on: Bool, at: Date) { if clicks[key]?.on == on { clicks[key]?.sentAt = at } }
    mutating func reset() { clicks = [:] }

    /// True when a report saying `on` for `key` is older than the user's click and should be dropped.
    func keepsLocal(_ key: String, reportedOn on: Bool, preset: Int, now: Date) -> Bool {
        guard let c = clicks[key], c.preset == preset, c.on != on else { return false }
        guard let sent = c.sentAt else { return true }
        return now.timeIntervalSince(sent) < Self.grace
    }
}

// MARK: - preset moves

enum PresetOrder {
    /// The sidebar's rows for a filter: 0-based presets whose name contains the text (any case), or whose number it is.
    static func rows(names: [String], filter: String) -> [Int] {
        let q = filter.trimmingCharacters(in: .whitespaces).lowercased()
        return names.indices.filter { q.isEmpty || names[$0].lowercased().contains(q) || String($0 + 1) == q }
    }
    /// A drop of the row for preset `source` onto the row for preset `target`: the move to send. Rows carry absolute
    /// indices, so a filter changes nothing here. nil: nothing to move.
    static func move(source: Int, target: Int, count: Int = 64) -> (from: Int, to: Int)? {
        guard source != target, (0..<count).contains(source), (0..<count).contains(target) else { return nil }
        return (source, target)
    }
    /// The order an insertion gives (the presets in between shift by one): what the pedal's list should read after.
    static func apply<T>(_ items: [T], from: Int, to: Int) -> [T] {
        guard from != to, items.indices.contains(from), items.indices.contains(to) else { return items }
        var out = items
        out.insert(out.remove(at: from), at: to)
        return out
    }
}

/// Why a move can't start now (the toast says so), or nil.
enum ReorderRefusal: Equatable {
    case notConnected, scanning, busy
    var message: String {
        switch self {
        case .notConnected: "Connect your Nano Cortex first."
        case .scanning: "Wait for the slot usage scan to finish before reordering."
        case .busy: "Wait for the current pedal operation to finish before reordering."
        }
    }
    static func check(connected: Bool, scanning: Bool, operationInFlight: Bool) -> ReorderRefusal? {
        if !connected { return .notConnected }
        if scanning { return .scanning }
        if operationInFlight { return .busy }
        return nil
    }
}

/// Whether the editor knows which preset the pedal is on, and what is on the footswitches. A move can shift both, so from the
/// moment it goes out until a state asked for after it has been read, what acts on "the current preset" (Save, Save as,
/// Discard, Rename) stays off (DECISIONS #59).
struct PresetKnowledge: Equatable {
    static let message = "The editor doesn’t know which preset the pedal is on. Refresh (or pick a preset) to read it again."
    static let status = "Current preset unknown: Refresh to read it"
    /// `changing`: a move, or the delete of the loaded preset, went out, and no state asked for after it has been read yet.
    private enum Number { case known, changing, unknown }
    private var number = Number.known
    var unknown: Bool { number == .unknown }
    var changing: Bool { number == .changing }

    mutating func changeBegins() { number = .changing }
    mutating func readFailed() { if number == .changing { number = .unknown } }
    /// Any current-state read that completes (after the change, Refresh, a preset switch, reconnecting).
    mutating func stateRead() { number = .known }
    mutating func reset() { number = .known }

    var allowsCurrentPresetActions: Bool { number == .known }
    /// The header's "Preset N" and name.
    func header(number n: Int, name: String) -> (number: String, name: String) {
        switch number {
        case .known: ("Preset \(n)", name)
        case .changing: ("Preset …", "Reading")
        case .unknown: ("Preset ?", "Not known yet")
        }
    }
}
