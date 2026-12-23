// Live pedal sync and the unsaved-changes guard, ported from the Electron edition's pro/live-sync.js and pro/ui.js
// (contributed by @itsbreaded in its #14). Reports the pedal sends unasked (NanoCore LiveReports.swift) update the
// editor at once: knobs (26), effect parameters (99), bypasses from a footswitch, the expression pedal's switch or USB
// MIDI CC (31), and the expression pedal (64). A report without enough context asks for one coalesced state read.
// The pedal's dirty report (115) is the unsaved-changes mark; an edit still on its way counts too, for the prompts only.
// The pure rules live in LiveMath.swift (unit-tested); DECISIONS #26.

import Foundation
import Observation
import NanoCore

/// Transient live-sync state. Nothing here survives a disconnect (`PedalStore.resetLive`).
@MainActor @Observable
final class LiveSync {
    @ObservationIgnored var edits = EditRecords()
    /// The newest question for the cab's settings: its number (EditRecords.asked), the preset load and the cab slot it is about.
    @ObservationIgnored var cabAsk: (asked: Int, load: Int, slot: Int)?
    /// The preset load whose values are being read again after a failed edit.
    @ObservationIgnored var recovering: Int?
    @ObservationIgnored var gestures = GestureHolds()
    @ObservationIgnored var bypass = BypassHolds()
    /// One coalesced state read for reports the editor can't apply on the spot.
    @ObservationIgnored var refreshTask: Task<Void, Never>?
    @ObservationIgnored var refreshPending = false
    @ObservationIgnored var refreshKeepModels = true
    /// The expression pedal's last reported position (nil until it moves; a preset load forgets it).
    var expressionPosition: Int?
    /// Expression targets edited here since the pedal last moved: a state read doesn't put the pedal's position back on them.
    @ObservationIgnored var expressionOverrides: Set<String> = []
    @ObservationIgnored var readbackTask: Task<Void, Never>?
    @ObservationIgnored var readbackAt = Date.distantPast
    /// A type-99 report comes with a type-26 control 6 carrying the same raw value.
    @ObservationIgnored var recentFXParam: (raw: Float, at: Date)?
    /// Reports applied since connecting, by kind (dev remote).
    @ObservationIgnored var applied: [String: Int] = [:]
    @ObservationIgnored var refreshes = 0

    func cancelRefresh() { refreshTask?.cancel(); refreshTask = nil; refreshPending = false; refreshKeepModels = true }
    func cancelExpression() { readbackTask?.cancel(); readbackTask = nil; readbackAt = .distantPast; expressionPosition = nil; expressionOverrides = [] }
    func reset() {
        cancelRefresh(); cancelExpression()
        edits.reset(); gestures.reset(); bypass.reset(); cabAsk = nil; recovering = nil
        recentFXParam = nil; applied = [:]; refreshes = 0
    }
}

extension PedalStore {
    // MARK: unsaved changes

    /// For the "Save changes to …?" prompts: the pedal's report, or an edit the pedal hasn't got yet (EditRecords).
    /// The header's mark, Save and Discard follow `dirty` alone.
    var dirtyForPrompt: Bool { dirty || live.edits.pending(now: Date()) }

    /// The pedal's 115. Ignored while a preset move runs (the pedal reports dirty, then clean, around one); the state
    /// read after the move says what it is.
    func applyDirtyReport(_ d: Bool) {
        live.edits.pedalReported(at: Date())
        if reorder.awaitingMove { append("Ignoring transient preset-dirty notification during preset reorder."); return }
        if restore.running {
            // Never let any type-115(false) wipe a detected external dirty edit during restore!
            if restore.flags.isExternalDirtyEdit {
                dirty = true
                return
            }
            if !restore.applyingPreset && d {
                // Delta Fix 2: Standalone `type-115(true)` outside `applyPresetPlanOnMain` MUST advance
                // `live.edits.sequence` AND latch `isExternalDirtyEdit` so held Save cancels immediately
                // and Save can NEVER clear `dirty`!
                live.edits.changedOnPedal()
                restore.flags.markExternalDirtyEdit()
                dirty = true
                return
            }
        }
        dirty = d
    }

    /// False while another preset loads: an edit made now would show, and then be gone when the new preset's values come in.
    /// So it isn't made, and the user is told (review).
    func mayEdit() -> Bool {
        if let why = firstReadRefusal {
            if notice != why { append("Edit not made: " + why) }
            toast(why)
            return false
        }
        guard loads.loading else { return true }
        if notice != Self.loadingNotice { append("Edit not made: another preset is loading") }
        toast(Self.loadingNotice)
        return false
    }
    static let loadingNotice = "The preset is still loading. Nothing was changed."

    /// Sends an edit write under its record `key` (EditRecords), which stays open until the pedal has taken it.
    /// The write belongs to the preset it was made for: if another one is loaded before its turn comes, it doesn't go out.
    /// `sent` runs once the pedal has it.
    func editWrite(_ key: String, _ op: @escaping @Sendable (Session) async -> Bool, sent: (@MainActor () -> Void)? = nil) {
        guard let session else { return }
        // The last line behind `mayEdit`: nothing meant for the old preset goes to the new one.
        guard !loads.loading else { append("Edit dropped: another preset is loading"); return }
        let edit = live.edits.began(key), load = loads.load
        Task {
            #if DEBUG
            if let editPause { try? await Task.sleep(for: editPause) }
            #endif
            var ok = false
            if loads.load == load, !loads.loading { ok = await op(session) } else { await session.editNotSent() }
            if live.edits.ended(edit, ok: ok, at: Date()) { editFailed(key) }
            if ok { sent?() }
        }
    }
    /// The pedal didn't take it, so what it reports counts again, and a cab value that isn't there isn't known either.
    func editFailed(_ key: String) {
        append("Edit failed: \(key)")
        let part = key.split(separator: ":").map(String.init)
        live.gestures.failed(part[0] == "param" ? "fx:\(part[1]):\(part[2])" : key)
        if part[0] == "switch" { live.bypass.failed("on:\(part[1])") }
        if let v = CabValue.allCases.first(where: { $0.key == key }) { cab.known.remove(v) }
        live.expressionOverrides = []
    }

    // MARK: after a failed edit

    /// After a failed edit the screen shows what the pedal doesn't have: read it again. The records close when the answers are
    /// on screen (EditRecords.seen), so until then nothing is saved; every further try asks again. What the pedal can't
    /// tell (a value of an effect that is off, the tone of a cab that is off or from the library) is shown as not read.
    func recoverEdits() {
        let failed = live.edits.failed, load = loads.load
        guard !failed.isEmpty, live.recovering != load, let session else { return }
        live.recovering = load
        Task {
            defer { if live.recovering == load { live.recovering = nil } }
            let asked = live.edits.asked()
            if failed.contains("expression") { await readExpression() }
            let plays = failed.contains("tempo") && !tempo23 ? try? await session.requestTempo() : nil   // before 2.3 a state names only the preset's
            guard await refreshState(), loads.load == load else { return }
            if let plays, !live.edits.newer("tempo", than: asked) { pedalPlays(plays) }
            var effects: [Slot] = [], unreadable: Set<String> = []
            for key in failed where key.hasPrefix("param:") {
                guard let slot = Slot(rawValue: String(key.split(separator: ":")[1])), var b = blocks[slot] else { continue }
                if b.on, b.model != nil, b.unknownId == nil { effects.append(slot) } else { b.fromSaved = b.model != nil; blocks[slot] = b; unreadable.insert(key) }
            }
            if failed.contains(where: { $0.hasPrefix("cab:") }) {
                if cab.on, cab.slot > 0, !cab.fromLibrary { askForCab() } else { unreadable.formUnion(CabValue.allCases.map(\.key)) }
            }
            live.edits.seen(asked) { unreadable.contains($0) }
            if !effects.isEmpty { await session.readFXParams(effects, replacing: true, asked: live.edits.asked()) }
        }
    }
    /// A state asked for at `asked` is on screen: what it shows closes the failed edits. An edit it can't know yet had its old
    /// value put on screen: what is drawn then is wrong until the next read, so there is one.
    func stateShown(_ asked: Int, held: [String: Double], keepModels: Bool) {
        let elsewhere = { (key: String) in key.hasPrefix("param:") || key.hasPrefix("cab:") || key == "expression" }
        live.edits.seen(asked) { !elsewhere($0) && held[$0] == nil && !(keepModels && $0.hasPrefix("model:")) && !($0 == "tempo" && tempoIsOurs) }
        if live.edits.newer(than: asked).contains(where: { !elsewhere($0) && held[$0] == nil && $0 != "tempo" }) { scheduleStateRefresh(keepModels: false) }
    }

    /// A knob moved here (`commit` false while dragging, true at the end): reports for it wait, and the pedal's
    /// expression position no longer overrides it until the pedal moves again.
    func noteGesture(_ key: String, commit: Bool) {
        let now = Date()
        if commit { live.gestures.ended(key, at: now) } else { live.gestures.moved(key, at: now) }
        live.expressionOverrides.insert(key)
    }
    /// A bypass clicked here: an older report for that block doesn't undo it.
    func noteBypassClick(_ slot: Slot, on: Bool) {
        live.bypass.clicked("on:\(slot.rawValue)", on: on, preset: presetIndex)
        live.expressionOverrides.insert("on:\(slot.rawValue)")
    }
    func noteBypassSent(_ slot: Slot, on: Bool) { live.bypass.sent("on:\(slot.rawValue)", on: on, at: Date()) }
    private func held(_ key: String) -> Bool { live.gestures.holds(key, now: Date()) }

    // MARK: state reads

    /// Called by `applyState` with the dump just applied: any read means the editor knows the current preset again;
    /// a preset load makes the expression position and a pending refresh stale.
    func liveStateApplied(presetLoad: Bool) {
        reorder.knowledge.stateRead()
        if presetLoad { live.cancelRefresh(); live.cancelExpression(); live.bypass.reset() }
    }
    /// The values a held gesture owns, so a state read in the middle of a drag doesn't yank the knob, and those set after the
    /// question that is answered now (`newerThan`).
    func heldValues(newerThan asked: Int?) -> [String: Double] {
        func held(_ key: String) -> Bool {
            if self.held(key) { return true }
            let parts = key.split(separator: ":").map(String.init), record = parts[0] == "fx" ? "param:\(parts[1]):\(parts[2])" : key
            return asked.map { live.edits.newer(record, than: $0) } ?? false
        }
        var out: [String: Double] = [:]
        for k in AmpKnob.allCases where held("amp:\(k.rawValue)") { out["amp:\(k.rawValue)"] = Double(amp[k] ?? 0) }
        if held("capture-volume") { out["capture-volume"] = captureVolumeDb }
        if held("gate-reduction"), let v = gate.value { out["gate-reduction"] = Double(v) }
        for (slot, b) in blocks { for i in b.values.indices where held("fx:\(slot.rawValue):\(i)") { out["fx:\(slot.rawValue):\(i)"] = b.values[i] } }
        return out
    }
    func restoreHeld(_ values: [String: Double]) {
        for (key, v) in values {
            let parts = key.split(separator: ":").map(String.init)
            switch parts[0] {
            case "amp": if let k = AmpKnob(rawValue: parts[1]) { amp[k] = Int(v) }
            case "capture-volume": captureVolumeDb = v
            case "gate-reduction": gate = GateReduction(value: Float(v))
            case "fx": if let s = Slot(rawValue: parts[1]), let i = Int(parts[2]), var b = blocks[s], i < b.values.count { b.set(v, at: i, preset: b.preset ?? presetIndex); blocks[s] = b }   // set here after the question: the float that was read is older
            default: break
            }
        }
    }

    // MARK: reports

    func applyLive(_ report: LiveReport) {
        guard connected, state != nil else { return }
        switch report {
        case .control(let c, let raw): applyControl(c, raw: raw)
        case .otherControl(let id, let raw):
            if id == 6, let r = live.recentFXParam, Date().timeIntervalSince(r.at) < 0.25, raw == Int(r.raw.rounded()) { live.recentFXParam = nil; return }
            scheduleStateRefresh(keepModels: false)
        case .fxParam(let slot, let index, let raw):
            if !applyFXParam(slot, index: index, raw: raw) { scheduleStateRefresh(keepModels: false) }
        case .fxEnabled(let slot, let on): applyEnable(slot, on: on)
        case .expression(let position): applyExpressionReport(position)
        case .gateEnabled(let on):
            if gateOn != on, !live.edits.open("switch:gate") { live.edits.changedOnPedal() }
            scheduleStateRefresh(keepModels: true)
        case .stateChanged(let keepModels): scheduleStateRefresh(keepModels: keepModels)
        case .settings(let s): applyMonitoringReport(s)
        }
    }

    private func count(_ kind: String) { live.applied[kind, default: 0] += 1 }

    /// A report for a control. `differs` from what is shown: turned on the pedal, because it doesn't say back what the editor
    /// wrote (PROTOCOL-NOTES, the write table), so a save that has gone out doesn't cover it. That counts also while the
    /// control is held, when the report isn't shown yet: it is read again (`read`) once the control is let go. True when it is held.
    private func turned(_ key: String, differs: Bool, read: (() -> Void)? = nil) -> Bool { turned(differs: differs, held: { self.held(key) }, read: read) }
    private func turned(differs: Bool, held: @escaping () -> Bool, read: (() -> Void)? = nil) -> Bool {
        if differs {
            live.edits.changedOnPedal()
            // Hardware knob turns on the pedal are NEVER echoes of editor writes: immediately latch
            // external dirty edit during restore so held switches, deletes, or saves cancel BEFORE delivery!
            if restore.running {
                restore.flags.markExternalDirtyEdit()
                dirty = true
            }
        }
        guard held() else { return false }
        if differs { Task { while held() { try? await Task.sleep(for: .milliseconds(50)) }; if let read { read() } else { scheduleStateRefresh(keepModels: true) } } }
        return true
    }
    private func applyControl(_ c: LiveControl, raw: Int) {
        count("control")
        switch c {
        case .amp(let k):
            if turned("amp:\(k.rawValue)", differs: amp[k] != raw) { return }
            amp[k] = raw
            switch k { case .gain: state?.gain = raw; case .level: state?.level = raw; case .bass: state?.bass = raw; case .mid: state?.mid = raw; case .treble: state?.treble = raw }
        case .captureVolume:
            if turned("capture-volume", differs: Capture.dbToRaw(captureVolumeDb) != raw) { return }
            captureVolumeDb = Capture.rawToDb(raw); state?.captureVolumeRaw = raw
        case .gateReduction:
            if turned("gate-reduction", differs: gate != GateReduction(raw: raw)) { return }
            gate = GateReduction(raw: raw); state?.gate = gate
        }
    }

    /// The parameter's new value, or false when the block or parameter isn't known (then the state is read again).
    /// The report's index is the wire index (Graphic 9's HPF is 0, its 65 Hz band 1).
    private func applyFXParam(_ slot: Slot, index wire: Int, raw: Float) -> Bool {
        guard var b = blocks[slot], b.unknownId == nil, let m = b.model, let (index, p) = m.param(wire: wire) else { return false }
        count("fxParam")
        live.recentFXParam = (raw, Date())
        let value = Self.paramValue(Double(raw) / 255, meta: p.meta)
        // Half a step of the pedal's counts as the same value, rounded: it is no edit. The float is taken over all the same.
        let moved = b.float(at: index).map { abs(Double($0) * 255 - Double(raw)) > 0.5 } ?? true
        let differs = index >= b.values.count || b.values[index] != value && moved
        if turned("fx:\(slot.rawValue):\(index)", differs: differs, read: { self.readAfterEnable(slot) }) { return true }   // the state doesn't have it
        guard index >= b.values.count || b.values[index] != value || b.float(at: index) != raw / 255 else { return true }
        b.set(value, at: index, preset: presetIndex, float: raw / 255)
        blocks[slot] = b
        saveCurrentValues(slot)   // only this value is now known: a saved set stays marked as saved
        return true
    }
    /// Normalized → a parameter's value through its curve, on its step (NanoCore `FXParams.value`, upstream's
    /// `normalizedToParamValue`; options by index).
    static func paramValue(_ n: Double, meta: ParamMeta?) -> Double { FXParams.value(n, meta: meta) }

    private func applyEnable(_ slot: Slot, on: Bool) {
        count("enable")
        guard var b = blocks[slot] else { return }
        if turned(differs: b.on != on, held: { self.live.bypass.keepsLocal("on:\(slot.rawValue)", reportedOn: on, preset: self.presetIndex, now: Date()) }) { return }
        let turnedOn = on && !b.on
        if b.on != on { b.on = on; blocks[slot] = b }
        state?.fx[slot.rawValue]?.on = on
        if turnedOn, b.model != nil, b.unknownId == nil { readAfterEnable(slot) }   // the pedal reports an effect only while it is on
    }

    // MARK: expression pedal

    private func applyExpressionReport(_ position: Int) {
        count("expression")
        live.expressionPosition = position
        live.expressionOverrides = []   // the pedal moved: local edits of its targets give way
        applyExpressionPosition(position)
        scheduleExpressionReadback()
    }

    /// The pedal has applied the position already; this only updates what the editor shows. Amp knobs, capture volume
    /// and gate reduction follow their ranges; an FX Amount only where its parameter is certain; heel-toe switches at
    /// the ends of the travel.
    func applyExpressionPosition(_ position: Int) {
        guard let set = expression, expressionPreset == presetIndex else { return }
        let skip = { (key: String) in self.live.expressionOverrides.contains(key) || self.held(key) }
        for (target, range) in set.ranges {
            let n = ExpressionMath.travel(position: position, min: range.min, max: range.max, inverted: range.inverted)
            switch target {
            case .gain, .bass, .mid, .treble:
                guard let k = AmpKnob(rawValue: target.key), !skip("amp:\(k.rawValue)") else { continue }
                amp[k] = Int((n * 255).rounded())
            case .level:
                if !skip("capture-volume") { captureVolumeDb = Capture.rawToDb(Int((n * 255).rounded())) }
            case .gate:
                if !skip("gate-reduction") { gate = GateReduction(percent: Int((n * 100).rounded())) }
            default:
                guard let slot = target.slot, var b = blocks[slot], let i = expressionAmountIndex(slot), let m = b.model, !skip("fx:\(slot.rawValue):\(i)") else { continue }
                if b.values.count < m.params.count { b.values = m.params.map(\.defaultValue) }
                b.values[i] = Self.paramValue(n, meta: m.params[i].meta)
                blocks[slot] = b
            }
        }
        for (target, bypass) in set.bypasses {
            guard case .heelToe(let inverted, _) = bypass, let on = ExpressionMath.heelToe(position: position, inverted: inverted), !skip("on:\(target.key)") else { continue }
            switch target {
            case .capture: captureOn = on
            case .cab: cab.on = on
            case .gate: gateOn = on
            default: if let slot = target.slot, var b = blocks[slot] { b.on = on; blocks[slot] = b }
            }
        }
    }
    /// After a state read the dump shows the stored values: put the last reported position back on top.
    func reapplyExpression() { if let p = live.expressionPosition { applyExpressionPosition(p) } }

    /// The parameter an FX block's Amount drives, when certain (ExpressionMath.amountParam).
    func expressionAmountIndex(_ slot: Slot) -> Int? {
        guard let b = blocks[slot], b.unknownId == nil, let m = b.model else { return nil }
        return ExpressionMath.amountParam(model: m.name, params: m.params.map { (name: $0.name, isOptions: { if case .options = $0.meta { true } else { false } }($0)) })
    }
    /// The FX blocks the expression pedal drives that are on (reading a bypassed block crashed the Nano), known and
    /// have parameters. Nothing assigned → nothing to read.
    func expressionReadbackSlots() -> [Slot] {
        guard let set = expression, expressionPreset == presetIndex else { return [] }
        return Slot.allCases.filter { slot in
            guard let t = ExpressionAssignments.RangeTarget.allCases.first(where: { $0.slot == slot }), set.ranges[t] != nil, let b = blocks[slot] else { return false }
            return b.on && b.unknownId == nil && !(b.model?.params.isEmpty ?? true)
        }
    }
    /// Expression events come faster than a parameter read: at most one read-back every 250 ms while the pedal moves,
    /// never on top of other traffic.
    func scheduleExpressionReadback() {
        guard connected, live.readbackTask == nil, !expressionReadbackSlots().isEmpty else { return }
        let wait = max(0, ExpressionMath.readbackInterval - Date().timeIntervalSince(live.readbackAt))
        live.readbackTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(wait))
            guard let self, !Task.isCancelled else { return }
            self.live.readbackTask = nil
            guard self.connected, let session = self.rawSession else { return }
            if await session.isBusy || self.reorder.moving { self.scheduleExpressionReadback(); return }
            let slots = self.expressionReadbackSlots()
            guard !slots.isEmpty else { return }
            self.live.readbackAt = Date()
            await session.readFXParams(slots, replacing: true)
        }
    }

    // MARK: one coalesced state read

    /// Several reports in a row make one read; it waits for reads and writes in flight, and a preset load (which reads
    /// the state anyway) drops it.
    func scheduleStateRefresh(keepModels: Bool) {
        guard connected, rawSession != nil else { return }
        live.refreshKeepModels = live.refreshPending ? (live.refreshKeepModels && keepModels) : keepModels
        live.refreshPending = true
        live.refreshTask?.cancel()
        live.refreshTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            await self?.runStateRefresh()
        }
    }
    private func runStateRefresh() async {
        guard let session = rawSession, connected, live.refreshPending else { return }
        while await session.isBusy || reorder.moving || scanning != nil {
            try? await Task.sleep(for: .milliseconds(100))
            if Task.isCancelled || !connected || !live.refreshPending { return }
        }
        guard !Task.isCancelled, live.refreshPending else { return }
        let keepModels = live.refreshKeepModels
        live.refreshPending = false; live.refreshTask = nil; live.refreshKeepModels = true
        live.refreshes += 1
        append("Pedal state changed; refreshing the current preset")
        let asked = live.edits.asked()
        do { let st = try await session.requestState(); await applyState(st, presetLoad: false, keepModels: keepModels, asked: asked) }
        catch { append("Refreshing after a pedal change failed: \(error)") }
    }

    /// The pedal switched presets itself (footswitch): what was reported and clicked belongs to the old one.
    func livePresetChangedOnDevice() { live.cancelRefresh(); live.cancelExpression(); live.bypass.reset(); live.gestures.reset() }

    /// Disconnect (or demo exit): every timer and everything reported goes.
    func resetLive() {
        live.reset(); effectReadsStopped = false
        resetMonitoring()
        resetReorder()
    }
}
