// AI assistants (MCP), the editor's side (mcp/PROTOCOL.md §4): every tool of mcp/tools.json mapped onto PedalStore's
// existing actions, the same ones the UI and the dev remote's /amp, /fxmodel, /fxparam, /capture, /cab, /gate, /preset,
// /save, /rename, /footswitch, /pick, /scan, /audition, /cloud, /send … routes use, so every write goes through the real
// packet builders. NanoCore decides (validation, loudness limits, the tone plan, the result shapes: MCP*.swift); this
// file runs it. Calls arrive one at a time (AgentServer's queue). Confirmation tools open the editor's own dialogs and
// wait for the click; the confirming click runs exactly what the user's own click would. No tool runs code, sends raw
// packets, touches files or reaches the dev remote (DECISIONS #45).

import AppKit
import NanoCore

/// A confirmation in the editor's style for an assistant's call (AgentPromptSheet, ContentView).
struct AgentPrompt: Identifiable, Equatable {
    let id = UUID()
    let tool: String
    let askedBy: String
    let title: String
    let lines: [String]
    let confirm: String
}

enum AgentWaitKind: Equatable { case prompt, saveAs, rename, send }
enum AgentOutcome: Equatable { case confirmed, cancelled, saved(Int, String), renamed(Int, String), sent(String), failed(String) }
/// The one dialog an assistant's call is waiting on.
struct AgentWait {
    var id = UUID()
    let kind: AgentWaitKind
    var confirmed = false
    let answer: CheckedContinuation<AgentOutcome, Never>
}

extension PedalStore {
    /// Waits for the dialog of `kind` (opened by the caller) to be answered.
    /// After `AgentBridge.dialogDeadline` (9 minutes; the helper gives up at 10) it closes by itself as cancelled, with
    /// the `messages.dialogExpired` toast, so a late click never acts on a request the assistant was told failed.
    func waitForAgent(_ kind: AgentWaitKind) async -> AgentOutcome {
        if let old = agentWait { agentWait = nil; old.answer.resume(returning: .cancelled) }
        let id = UUID()
        let deadline = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(AgentBridge.dialogDeadline))
            guard !Task.isCancelled, let self, self.agentWait?.id == id, !self.agentSaveRuns else { return }
            self.expireAgentDialog()
        }
        defer { deadline.cancel() }
        return await withCheckedContinuation { agentWait = AgentWait(id: id, kind: kind, answer: $0) }
    }
    /// The deadline passed: the dialog closes as cancelled and the user is told nothing was done.
    func expireAgentDialog() {
        endAgentDialogs(.cancelled)
        toast(AgentBridge.messages?.dialogExpired ?? "")
        append("Assistant: a dialog expired before it was answered")
    }
    /// The answer (only for the dialog an assistant is waiting on). The sheet is marked closed before the waiting call
    /// goes on, so the next call in the queue never finds it still open (review #4).
    func resolveAgent(_ kind: AgentWaitKind, _ outcome: AgentOutcome) {
        guard let w = agentWait, w.kind == kind else { return }
        agentWait = nil
        switch kind {
        case .prompt: agentPrompt = nil
        case .saveAs: saveAsOpen = false
        case .rename: renameOpen = false; renameRequested = false
        case .send: break
        }
        agentAskedBy = nil
        w.answer.resume(returning: outcome)
    }
    /// AI assistants turned off, or the pedal gone: the dialog an assistant's call waits on closes and the call ends
    /// with `outcome`, so no click on a stale dialog can still write, and the queue never waits for one that can't be
    /// answered. Also an unsaved-edits prompt that an assignment waits on (review #5). The user's own sheets stay.
    /// A save_as whose save has begun ends by itself, with what the pedal said to it.
    func endAgentDialogs(_ outcome: AgentOutcome, pedalGone: Bool = false) {
        if let w = agentWait, !agentSaveRuns {
            switch w.kind {
            case .prompt: break
            case .saveAs: saveAsOpen = false
            case .rename: renameOpen = false; renameRequested = false
            case .send: if !w.confirmed { pendingSend = nil }
            }
            agentWait = nil
            agentPrompt = nil; agentAskedBy = nil; agentSaveAs = nil; saveAsPrefill = nil; renamePrefill = nil
            w.answer.resume(returning: outcome)
        }
        if pendingAssignment != nil, pedalGone || agentAssigning { lastAssignmentChoice = "cancel"; pendingAssignment = nil }
    }
    var agentSaveRuns: Bool { agentWait?.kind == .saveAs && agentWait?.confirmed == true }
    /// A sheet closed: Cancel, Escape or closing it is a cancel, unless its confirming click already went through.
    func agentSheetClosed(_ kind: AgentWaitKind) {
        guard let w = agentWait, w.kind == kind, !w.confirmed else { return }
        resolveAgent(kind, .cancelled)
    }
    func answerAgentPrompt(_ confirm: Bool) { resolveAgent(.prompt, confirm ? .confirmed : .cancelled) }
}

@MainActor
final class AgentBridge {
    let store: PedalStore
    let cloud: CloudController
    let contract: MCPContract?
    let library: LibraryStore
    weak var server: AgentServer?

    init(store: PedalStore, cloud: CloudController, contract: MCPContract? = AgentBridge.bundledContract, library: LibraryStore = LibraryStore()) {
        self.store = store; self.cloud = cloud
        self.contract = contract
        self.library = library
    }

    /// How long an assistant's dialog waits for the user (PROTOCOL.md §4: 9 minutes; the helper gives up at 10). Debug
    /// builds take a shorter one from `-ai.dialogDeadline <seconds>` or the dev remote's `/agent?deadline=` (tests).
    static var dialogDeadline: Double = {
        #if DEBUG
        let s = UserDefaults.standard.double(forKey: "ai.dialogDeadline"); if s > 0 { return s }
        #endif
        return 9 * 60
    }()

    /// Loaded once: the bridge, the socket and the views (Settings, the pill, the "Asked by" line) read their texts from it.
    static let bundledContract: MCPContract? = loadContract()
    /// tools.json → messages (nil only when the app lost its contract file; the socket doesn't listen then).
    static var messages: MCPContract.Messages? { bundledContract?.messages }

    /// The copy the app bundles (Contents/Resources/mcp/tools.json), the same file its helper serves.
    static func loadContract() -> MCPContract? {
        guard let url = Bundle.main.url(forResource: "tools", withExtension: "json", subdirectory: "mcp"), let data = try? Data(contentsOf: url) else { return nil }
        return try? MCPContract(data: data)
    }
    static var version: String { Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.0.0" }

    typealias Outcome = Result<JSONValue, MCPRefusal>

    // MARK: - one call

    /// Validates, checks the link and the busy state, runs the tool and logs one Activity line.
    func call(_ name: String, args: JSONValue, client raw: String) async -> Outcome {
        guard let contract else { return .failure(MCPRefusal("The editor's tool list is missing from the app; reinstall Nano Cortex Editor.")) }
        let client = MCPClientNames.display(raw, clients: contract.clients)
        let outcome: Outcome
        do {
            guard let tool = contract.tool(name) else { throw MCPRefusal("Unknown tool: \(name).") }
            if let why = MCPValidator.validate(args, schema: tool.schema) { throw MCPRefusal(why) }
            let a = args.objectValue ?? [:]
            let load = store.loads.load, pedal = MCPRules.needsPedal(name, args: a)
            // Nothing is told or done before this connection's first read is complete: what is still shown is the last one's.
            if pedal { try await firstRead() }
            if Self.byPosition.contains(name) { try await positionsRead() }
            let list = store.firstRead.number
            let acts = pedal && (tool.kind == .live || tool.kind == .confirm || (name == "get_slot_usage" && a["scan"]?.boolValue == true))
            let needsPreset = pedal && (acts || name == "get_current_preset" || name == "export_current_preset" || name == "cloud_preview")
            if pedal, !store.connected || (store.state == nil && !needsPreset) { throw MCPRefusal(contract.errors.notConnected) }
            if acts, await userBusy() { throw MCPRefusal(contract.errors.busy) }
            let picks = { name == "select_preset" && self.store.reorder.knowledge.unknown }   // like the user's click, it settles that
            if needsPreset, !picks() { try await presetRead(acts ? load : nil) }
            if pedal, acts || name == "get_current_preset" || name == "export_current_preset" { try await editsRead() }
            let edits = Self.presetEdits.contains(name), before = edits ? await losses() : .init()
            #if DEBUG
            if let callPause { try? await Task.sleep(for: callPause) }
            #endif
            if acts {
                if await userBusy() { throw MCPRefusal(contract.errors.busy) }
                if !picks() { try stillOn(load) }   // the last thing before the tool: nothing is waited for in between
            }
            let (result, summary) = try await Session.$forAssistant.withValue(true) { try await run(name, a, client: client, tool: tool, load: load) }
            if edits { try await allSent(since: before, load) }
            if pedal, tool.kind == .read, let why = store.firstReadRefusal(since: list) { throw MCPRefusal(why) }   // it waited for something
            store.append("Assistant: \(summary)")
            outcome = .success(result)
        } catch let r as MCPRefusal {
            outcome = .failure(r)
            if r.message == contract.errors.cancelled { store.append("Assistant: \(name) cancelled in the editor's dialog") }
            else { store.append("Assistant: refused \(name): \(r.message)") }
        } catch {
            outcome = .failure(MCPRefusal("\(error)"))
            store.append("Assistant: refused \(name): \(error)")
        }
        return outcome
    }

    /// The live tools that edit the preset. One whose preset is gone by the end has changed nothing that lasts.
    static let presetEdits: Set<String> = ["apply_tone", "set_amp", "set_effect", "set_effect_param", "set_gate", "set_cab_tone",
                                           "use_capture_slot", "use_cab_slot", "set_tempo"]

    /// After a footswitch assignment the old mapping is not told: waits for the state that says what the pedal has now.
    private func assignmentsRead() async throws {
        guard store.assignments != .known else { return }
        let end = Date() + Self.assignmentLimit
        while store.connected, store.assignments != .known, Date() < end, !Task.isCancelled {
            // The editor has given up after a few tries of its own: asks again, one question at a time.
            if store.assignments == .unknown, let session = store.session, await !session.isBusy { store.requestState() }
            _ = await until(seconds: 0.5) { !self.store.connected || self.store.assignments == .known }
        }
        guard store.connected else { throw MCPRefusal(errors.notConnected) }
        guard store.assignments == .known else {
            throw MCPRefusal("What the footswitches play is not known: the pedal has not said it since the last assignment. Call list_presets again in a moment. If that does not help, the user can disconnect the pedal and connect it again.")
        }
    }
    /// More than the 5 s after which a question that is not answered is given up, so it is asked again at least once.
    private static let assignmentLimit = 8.0

    /// The tools that go by the place of a preset, or tell it. While a change is on its way they wait for its end; without a list
    /// after it they say that it is not known.
    static let byPosition: Set<String> = ["list_presets", "select_preset", "save", "save_as", "rename", "assign_footswitch", "get_slot_usage"]
    private func positionsRead() async throws {
        await store.changeEnds(within: 8)
        if let why = store.positionsRefusal { throw MCPRefusal(why) }
    }
    /// The name of the current preset goes by its place as well; its sound doesn't.
    private var currentName: JSONValue { store.positions == .known ? .string(store.presetName(store.presetIndex)) : .null }

    /// nil while the number of the loaded preset is not known.
    private var current: Int? { store.reorder.knowledge.allowsCurrentPresetActions ? store.state?.presetIndex : nil }

    private func firstRead() async throws {
        _ = await until(seconds: 5) { !self.store.connected || self.store.firstRead != .reading }
        guard store.connected else { throw MCPRefusal(errors.notConnected) }
        if let why = store.firstReadRefusal { throw MCPRefusal(why) }
    }
    /// While a preset loads, the editor still holds the last one's amounts, and right after connecting it has none: waits
    /// until the current preset has been read. A call that acts stays bound to the preset that was current or loading
    /// when it was made (`load`): if the pedal moves on to another one, the answer is busy, never an edit there.
    private func presetRead(_ load: Int?) async throws {
        let read = await until(seconds: 5) { !self.store.connected || (load != nil && self.store.loads.load != load) || (self.store.state != nil && !self.store.loads.loading) }
        guard store.connected else { throw MCPRefusal(errors.notConnected) }
        guard read else { throw MCPRefusal(errors.busy) }
        if let load { try stillOn(load) }
    }
    /// After an edit the pedal didn't take, the editor shows what the pedal doesn't have: read it again first.
    private func editsRead() async throws {
        guard !store.live.edits.failed.isEmpty else { return }
        store.recoverEdits()
        guard await until(seconds: 5, { self.store.live.edits.failed.isEmpty || !self.store.connected }), store.connected else { throw MCPRefusal(store.connected ? errors.busy : errors.notConnected) }
    }
    /// Success is only reported once every write of the call has gone out, to the preset it was made for.
    private func allSent(since before: Session.EditLosses, _ load: Int) async throws {
        let out = await until(seconds: 5) { !self.store.live.edits.waiting }
        try stillOn(load)
        let now = await losses()
        guard out, store.session != nil, now.unsent == before.unsent else {
            throw MCPRefusal("Not every change reached the pedal. Read the preset again (get_current_preset) and repeat what is missing.")
        }
        guard now.replaced == before.replaced else {
            throw MCPRefusal("The user changed the same setting in the editor before this change went out, so theirs was sent instead. Read the preset again (get_current_preset).")
        }
        try stillOn(load)
    }
    private func losses() async -> Session.EditLosses { await store.session?.editLosses ?? .init() }
    func stillOn(_ load: Int) throws {
        if Task.isCancelled { throw MCPRefusal(Self.tooLate) }   // the tool's time is up: it has been answered, so it changes nothing more
        guard store.loads.load == load, !store.loads.loading else { throw MCPRefusal(errors.busy) }
    }

    /// A transfer, a scan, an audition starting or stopping, a preset move, or one of the user's own dialogs (the
    /// Settings window is not one: a confirmation closes it, PROTOCOL.md §4).
    func userBusy() async -> Bool {
        let s = store
        if s.uploading || s.scanning != nil || s.auditions.capture.busy || s.auditions.ir.busy || s.reorder.moving || s.importingPreset || s.backup.running || s.restore.running { return true }
        if s.saveAsOpen || s.renameOpen || s.slotChooser != nil || s.pendingSend != nil || s.pendingPreset != nil || s.pendingAssignment != nil
            || s.discardRequested || s.deleteTarget != nil || s.offerSlot != nil || s.auditions.irSend != nil || s.auditions.irDelete != nil
            || s.confirmSignOut || s.reorder.prompt != nil || s.agentPrompt != nil || s.shortcutsOpen || s.renameRequested || s.agentWait != nil
            || s.presetImportReport != nil || s.backup.preflightOpen || s.backup.blockedMessage != nil || s.backup.result != nil
            || s.restore.pickerOpen || s.restore.reviewSession != nil || s.restore.blockedMessage != nil || s.restore.result != nil || s.restore.unexpectedChangesPrompt != nil { return true }
        if let session = s.session, await session.streamBusy != nil { return true }
        return false
    }

    /// Answers within `seconds`, whatever `body` is stuck in. It is cancelled then, and ends at its next `stillOn`.
    private func within<T: Sendable>(_ seconds: Double, _ body: @escaping @MainActor () async throws -> T) async throws -> T {
        let task = Task { try await body() }
        return try await withCheckedThrowingContinuation { c in
            var open: CheckedContinuation<T, Error>? = c
            let timer = Task {
                try await Task.sleep(for: .seconds(seconds))
                task.cancel()
                open?.resume(throwing: MCPRefusal(Self.tooLate)); open = nil
            }
            Task {
                let r = await task.result
                timer.cancel()
                open?.resume(with: r); open = nil
            }
        }
    }
    private static let tooLate = "The pedal took too long. Some of the changes may have reached it: read the preset again (get_current_preset)."
    /// apply_tone's time limit, all of it: about the sum of what its steps may take.
    #if DEBUG
    static var applyToneLimit = 15.0   // dev remote `/agent?tonelimit=`
    #else
    static let applyToneLimit = 15.0
    #endif
    #if DEBUG
    /// Holds a call this long just before its last check (dev remote `/agent?pause=`).
    var callPause: Duration?
    #endif

    var errors: MCPContract.Errors { contract!.errors }
    var safety: MCPContract.Safety { contract!.safety }
    var messages: MCPContract.Messages { contract!.messages }

    // swiftlint:disable:next cyclomatic_complexity
    private func run(_ name: String, _ a: [String: JSONValue], client: String, tool: MCPContract.Tool, load: Int) async throws -> (JSONValue, String) {
        switch name {
        // MARK: read
        case "get_status": return (status(), "read the status")
        case "get_current_preset":
            await loadCabLevel()   // until the cab is read, the editor still holds the last one's level and filters
            let c = store.cab
            guard !store.loads.loading, c.loaded || !c.on || c.slot == 0 || c.fromLibrary else { throw MCPRefusal(errors.busy) }
            return (currentPreset(), "read the current preset")
        case "list_presets":
            let connection = store.firstRead.number
            try await assignmentsRead()
            if let why = store.firstReadRefusal(since: connection) ?? store.positionsRefusal { throw MCPRefusal(why) }   // right before the answer
            return (MCPResults.listPresets(names: store.presetNames, empty: store.metadata?.emptyPresets ?? [], current: current, footswitch: store.footswitch), "listed the presets")
        case "list_library":
            let kind = a["kind"]?.stringValue ?? "capture"
            guard let lib = await store.ensureLibrary() else { throw MCPRefusal("The pedal did not send its library. Try again in a moment.") }
            let names = kind == "cab" ? Array((store.metadata?.irNames ?? []).prefix(store.cabSlotCount)) : Array((store.metadata?.captureNames ?? []).prefix(store.captureSlotCount))
            return (MCPResults.library(kind: kind, slotNames: names, library: lib, instrument: a["instrument"]?.stringValue, type: a["type"]?.stringValue, query: a["query"]?.stringValue),
                    "listed the \(kind) library")
        case "list_effects":
            return (MCPResults.listEffects(slot: a["slot"]?.stringValue.flatMap(Slot.init(rawValue:))), "listed the effects")
        case "get_slot_usage":
            if a["scan"]?.boolValue == true {
                if store.dirtyForPrompt { throw MCPRefusal(errors.unsavedEdits) }
                guard await store.scanSlotUsage() else { throw MCPRefusal("The scan stopped before the end (see the editor's message), so the slot usage is incomplete. Try again.") }
            }
            let u = store.usage
            return (MCPResults.slotUsage(captures: u?.captures, cabs: u?.cabs), a["scan"]?.boolValue == true ? "scanned which presets use which slots" : "read the slot usage")

        // MARK: live
        case "apply_tone": return try await within(Self.applyToneLimit) { try await self.applyTone(a, load: load) }
        case "set_amp":
            var p = MCPTonePlan()
            try MCPTone.planAmp(a, state: toneState(), safety: safety, into: &p)
            guard !p.isEmpty else { throw MCPRefusal("Give at least one of gain, bass, mid, treble, level, volume_db.") }
            execute(p)
            return (["summary": .string(p.lines.joined(separator: "; ")), "amp": ampJSON()], p.lines.joined(separator: "; "))
        case "set_effect":
            guard let slot = a["slot"]?.stringValue.flatMap(Slot.init(rawValue:)) else { throw MCPRefusal("slot is required.") }
            guard a["model"] != nil || a["on"] != nil else { throw MCPRefusal("Give model, on, or both.") }
            var p = MCPTonePlan()
            try MCPTone.planEffect(slot: slot, model: a["model"]?.stringValue, params: [:], on: a["on"]?.boolValue, state: toneState(), safety: safety, into: &p)
            await execute(p, settle: true)
            let summary = p.isEmpty ? "\(slot.title) unchanged" : p.lines.joined(separator: "; ")
            let b = store.blocks[slot]
            return (["summary": .string(summary), "slot": .string(slot.rawValue), "model": .string(b?.model?.name ?? (b?.unknownId != nil ? "Unknown effect" : "None")), "on": .bool(b?.on ?? false)], summary)
        case "set_effect_param":
            guard let slot = a["slot"]?.stringValue.flatMap(Slot.init(rawValue:)), let param = a["param"]?.stringValue, let value = a["value"] else { throw MCPRefusal("slot, param and value are required.") }
            var p = MCPTonePlan()
            try MCPTone.planEffect(slot: slot, model: nil, params: [param: value], on: nil, state: toneState(), safety: safety, into: &p)
            execute(p)
            let c = p.effects.first?.params.first
            var shown: JSONValue = .null
            if let c, let def = store.blocks[slot]?.model?.params.first(where: { $0.index == c.index }) {
                if case .options(let o)? = def.meta, o.indices.contains(Int(c.value)) { shown = .string(o[Int(c.value)]) } else { shown = .number(c.value) }
            }
            return (["summary": .string(p.lines.joined(separator: "; ")), "slot": .string(slot.rawValue), "param": .string(c?.name ?? param),
                     "value": shown, "display": .string(c?.display ?? "")], p.lines.joined(separator: "; "))
        case "set_gate":
            var p = MCPTonePlan()
            MCPTone.planGate(a, into: &p)
            guard !p.isEmpty else { throw MCPRefusal("Give on, reduction, or both.") }
            execute(p)
            return (["summary": .string(p.lines.joined(separator: "; ")), "gate": ["on": .bool(store.gateOn), "reduction": store.gateReduction.map { .number(Double($0)) } ?? .null]], p.lines.joined(separator: "; "))
        case "set_cab_tone":
            guard store.cab.on else { throw MCPRefusal("The preset's cab/IR is off; choose a cab slot first (use_cab_slot).") }
            await loadCabLevel(); try stillOn(load)
            var p = MCPTonePlan()
            try MCPTone.planCabTone(a, state: toneState(), safety: safety, into: &p)
            guard !p.isEmpty else { throw MCPRefusal("Give at least one of level_db, high_pass_hz, low_pass_hz.") }
            execute(p)
            return (["summary": .string(p.lines.joined(separator: "; ")), "cab": .object(cabTone())],
                    p.lines.joined(separator: "; "))
        case "use_capture_slot": return try await useCaptureSlot(a)
        case "use_cab_slot": return try await useCabSlot(a)
        case "set_tempo":
            let bpm = a["bpm"]?.numberValue ?? 120
            if store.tempoLocked { throw MCPRefusal("An external MIDI clock sets the tempo right now, so it can't be changed.") }
            let value: Double
            switch MCPRules.tempo(bpm, nanos23: store.tempo23, messages: messages) { case .success(let v): value = v; case .failure(let r): throw r }
            // Nothing to send only when the preset has it, nothing is under way and the pedal plays it.
            if !store.hasTempo(value) {
                store.setTempo(value, live: false)
                _ = await until(seconds: 5) { !self.store.live.edits.waiting("tempo") }; try stillOn(load)
                guard !store.live.edits.open("tempo") else { throw MCPRefusal("The pedal did not take the tempo. Read the preset again (get_current_preset) and repeat it.") }
            }
            let shown = store.presetTempo ?? value
            let summary = "tempo \(MCPValidator.format(shown)) BPM"
            return (["summary": .string(summary), "tempo": ["bpm": .number(shown)]], summary)
        case "select_preset":
            let index = (a["number"]?.intValue ?? 1) - 1
            if store.dirtyForPrompt {
                store.toast("\(client) wanted to load preset \(index + 1). Save or discard your edits first.")
                throw MCPRefusal(errors.unsavedEdits)
            }
            // As the user's click (selectPreset), also when the current preset is unknown after a failed move read-back;
            // the call answers once the new preset's state, cab settings and effect values are in (review #7).
            if index != store.presetIndex || store.reorder.knowledge.unknown {
                guard let switching = store.switchPreset(index), await switching.value, store.presetIndex == index else {
                    throw MCPRefusal("The pedal did not switch to preset \(index + 1).")
                }
            }
            let summary = "loaded preset \(index + 1) “\(store.presetName(index))”"
            return (["summary": .string(summary), "preset": ["number": .number(Double(index + 1)), "name": .string(store.presetName(index))]], summary)
        case "discard_edits":
            if store.refuseIfPresetUnknown() { throw MCPRefusal(PresetKnowledge.message) }
            guard await store.discardEdits() else { throw MCPRefusal("The pedal did not reload the preset, so the edits may still be there (see the editor's message).") }
            let summary = "discarded the unsaved edits of preset \(store.presetIndex + 1)"
            return (["summary": .string(summary), "preset": ["number": .number(Double(store.presetIndex + 1)), "name": .string(store.presetName(store.presetIndex)), "unsaved": .bool(store.dirtyForPrompt)]], summary)
        case "preview_cab":
            let factory = a["source"]?.stringValue != "user", wanted = a["name"]?.stringValue ?? ""
            guard let lib = await store.ensureLibrary() else { throw MCPRefusal("The pedal did not send its library. Try again in a moment.") }
            guard let item = (factory ? lib.factoryIRs : lib.userIRs).first(where: { IRTransfer.sameName($0.name, wanted) || $0.name.caseInsensitiveCompare(wanted) == .orderedSame }) else {
                throw MCPRefusal("There is no \(factory ? "factory cab" : "user IR") named “\(wanted)”. list_library kind=cab lists them.")
            }
            guard await store.startIRPreview(IRRef(factory: factory, index: item.index, name: item.name)) else { throw MCPRefusal("The pedal did not start the preview of \(item.name).") }
            let summary = "previewing \(factory ? "cab" : "IR") \(item.name)"
            return (["summary": .string(summary), "audition": ["kind": "cab", "name": .string(item.name)]], summary)
        case "stop_preview":
            var stopped: [String] = []
            if store.auditions.capture.phase == .active {
                guard await store.stopCapturePreview() else { throw MCPRefusal("The pedal did not confirm stopping the Live Preview; it may still be playing.") }
                stopped.append("the Live Preview")
            }
            if store.auditions.ir.active != nil {
                guard await store.stopIRPreview() else { throw MCPRefusal("The pedal did not confirm stopping the cab preview; it may still be playing.") }
                stopped.append("the cab preview")
            }
            let summary = stopped.isEmpty ? "stop_preview: nothing was playing" : "stopped " + stopped.joined(separator: " and ")
            return (["summary": .string(summary), "stopped": .bool(!stopped.isEmpty)], summary)

        // MARK: confirm
        case "save": return try await save(client)
        case "save_as": return try await saveAs(a, client)
        case "rename": return try await rename(a, client)
        case "load_capture_into_slot", "load_cab_into_slot": return try await loadIntoSlot(a, cab: name == "load_cab_into_slot", client)
        case "set_cab_mic": return try await setCabMic(a, client, load)
        case "assign_footswitch": return try await assignFootswitch(a, client)

        // MARK: Cortex Cloud
        case "cloud_search": return try await cloudSearch(a)
        case "cloud_open":
            let id = a["product_id"]?.stringValue?.lowercased() ?? ""
            guard let url = CaptureText.cloudURL(id) else { throw MCPRefusal("product_id is not a Cortex Cloud product id.") }
            cloud.go(url)
            store.tab = .cloud
            bringToFront()
            let summary = "opened Cortex Cloud capture \(id) in the Cloud tab"
            return (["summary": .string(summary), "opened": true, "product_id": .string(id), "url": .string(url.absoluteString)], summary)
        case "cloud_preview":
            let id = a["product_id"]?.stringValue?.lowercased() ?? ""
            if let why = await store.startCapturePreview(fetch: { try await self.fetchBundle(id) }) { throw MCPRefusal(why) }
            let name = store.auditions.capture.name
            let summary = "Live Preview of \(name)"
            return (["summary": .string(summary), "previewing": true, "name": .string(name), "product_id": .string(id)], summary)
        case "cloud_send": return try await cloudSend(a, client)

        // MARK: Presets & local library (contract v2)
        case "export_current_preset": return try await exportCurrentPresetTool(a, load: load)
        case "inspect_preset": return try await inspectPresetTool(a)
        case "import_preset": return try await importPresetTool(a, client: client, load: load)
        case "list_library_presets": return try await listLibraryPresetsTool(a)
        case "get_library_preset": return try await getLibraryPresetTool(a)
        case "search_library_presets": return try await searchLibraryPresetsTool(a)
        case "save_preset_to_library": return try await savePresetToLibraryTool(a, load: load)
        default: throw MCPRefusal("Unknown tool: \(name).")
        }
    }

    // MARK: - state as JSON

    func status() -> JSONValue {
        let connected = store.connected && store.state != nil && store.session != nil   // else it is the last connection's
        let a = store.auditions
        let audition: JSONValue = a.capture.phase != .idle ? ["kind": "capture", "name": .string(a.capture.name)]
            : a.ir.active.map { ["kind": "cab", "name": .string($0.name)] } ?? .null
        return ["editor": ["edition": "native", "version": .string(Self.version)],
                "connected": .bool(connected),
                "pedal": connected ? ["name": .string(store.demo ? "Demo pedal" : store.pedalName), "firmware": store.state?.firmware.map(JSONValue.string) ?? .null] : .null,
                "preset": connected && current != nil ? ["number": .number(Double(store.presetIndex + 1)), "name": currentName, "unsaved": .bool(store.dirtyForPrompt)] : .null,
                "audition": audition,
                "cloud": ["signedIn": store.demo ? true : cloud.signedIn.map(JSONValue.bool) ?? .null],
                "assistants": ["clients": .array((server?.clientNames ?? []).map(JSONValue.string))]]
    }

    func ampJSON() -> JSONValue {
        func k(_ knob: AmpKnob) -> JSONValue { .number(MCPToneState.knob(store.amp[knob] ?? 0)) }
        return ["gain": k(.gain), "bass": k(.bass), "mid": k(.mid), "treble": k(.treble), "level": k(.level), "volume_db": .number((store.captureVolumeDb * 10).rounded() / 10)]
    }

    /// The cab's level and filters; null for one the pedal has not reported for this preset (mcp/PROTOCOL.md).
    func cabTone() -> [String: JSONValue] {
        let c = store.cab
        func v(_ k: PedalStore.CabValue, _ n: Double) -> JSONValue { c.on && c.known.contains(k) ? .number(n) : .null }
        return ["level_db": v(.level, (c.levelDb * 10).rounded() / 10), "high_pass_hz": v(.highPass, c.highPassHz.rounded()), "low_pass_hz": v(.lowPass, c.lowPassHz.rounded())]
    }
    func currentPreset() -> JSONValue {
        let s = store, c = s.cab, tone = cabTone(), factoryCab = s.state?.cabMicAndPosition != nil
        let i = s.presetIndex
        return ["number": .number(Double(i + 1)), "name": currentName, "unsaved": .bool(s.dirtyForPrompt),
                "amp": ampJSON(),
                "capture": ["on": .bool(s.captureOn), "slot": s.captureFromLibrary ? .null : s.captureSlot.map { .number(Double($0)) } ?? .null,
                            "name": .string(s.captureName), "fromLibrary": .bool(s.captureFromLibrary)],
                "cab": ["on": .bool(c.on), "slot": c.fromLibrary || c.slot == 0 ? .null : .number(Double(c.slot)), "name": .string(c.name), "factory": .bool(factoryCab),
                        "mic": factoryCab ? .string(c.mic) : .null, "position": factoryCab ? .number(Double(c.position)) : .null,
                        "mics": .array((factoryCab ? s.cabMicChoices : []).map(JSONValue.string)), "level_db": tone["level_db"]!, "high_pass_hz": tone["high_pass_hz"]!,
                        "low_pass_hz": tone["low_pass_hz"]!, "fromLibrary": .bool(c.fromLibrary)],
                "gate": ["on": .bool(s.gateOn), "reduction": s.gateReduction.map { .number(Double($0)) } ?? .null],
                "effects": .array(Slot.allCases.map { MCPResults.effect(slot: $0, block: s.blocks[$0], preset: i) }),
                "tempo": ["bpm": s.presetTempo.map(JSONValue.number) ?? .null]]
    }

    /// The values the loudness limits compare with: what the editor shows before the call.
    func toneState(cabSlot: Int? = nil) -> MCPToneState {
        var fx: [Slot: MCPToneState.Effect] = [:]
        for slot in Slot.allCases {
            let b = store.blocks[slot]
            fx[slot] = MCPToneState.Effect(model: b?.model, unknown: b?.unknownId != nil, on: b?.on ?? false, values: b?.values)
        }
        let caps = Array((store.metadata?.captureNames ?? []).prefix(store.captureSlotCount))
        let irs = Array((store.metadata?.irNames ?? []).prefix(store.cabSlotCount))
        // The cab level a level_db step is checked against: only one read from the pedal for the slot that plays, and
        // only when the call keeps that slot (review #2); otherwise unknown, and level_db is refused.
        let c = store.cab
        let cabLevel: Double? = c.known.contains(.level) && c.on && !c.fromLibrary && c.slot > 0 && (cabSlot == nil || cabSlot == c.slot) ? c.levelDb : nil
        return MCPToneState(amp: store.amp, captureVolumeDb: store.captureVolumeDb, cabLevelDb: cabLevel, gateOn: store.gateOn, gateReduction: store.gateReduction,
                            effects: fx, captureNames: caps, irNames: irs)
    }

    // MARK: - live edits

    /// Runs a plan through PedalStore's own actions, in the documented order. `settle`: after a model change, give
    /// the pedal a moment to load it before its parameters (as a person would).
    func execute(_ p: MCPTonePlan, settle: Bool = false) {
        if let n = p.captureSlot { store.setCapture(slot: n) }
        if let n = p.cabSlot { store.selectCab(slot: n) }
        for c in p.amp { store.setAmp(c.knob, c.raw, commit: true) }
        if let v = p.volumeDb { store.setCaptureVolume(v, commit: true) }
        if let on = p.gateOn { store.setGate(on: on) }
        if let r = p.gateReduction { store.setGateReduction(r, commit: true) }
        if let v = p.cabLevelDb { store.setCabLevel(v, commit: true) }
        if let v = p.cabHighPassHz { store.setCabHighPass(v, commit: true) }
        if let v = p.cabLowPassHz { store.setCabLowPass(v, commit: true) }
        for e in p.effects { executeEffect(e) }
    }
    func execute(_ p: MCPTonePlan, settle: Bool) async {
        execute(p)
        if settle, p.effects.contains(where: { $0.model != nil }) { try? await Task.sleep(for: .milliseconds(300)) }
    }
    /// `readBack`: let a model change read its values once it is in (set_effect); apply_tone reads the state back
    /// itself after all its writes. Never when the same call turns the slot off: a read of a bypassed block crashed
    /// the Nano (review #3).
    private func executeEffect(_ e: MCPTonePlan.EffectChange, readBack: Bool = true) {
        switch e.model {
        case .empty?: store.setFXModel(e.slot, nil)
        case .model(let m)?: store.setFXModel(e.slot, m, readBack: readBack && e.on != false && e.params.isEmpty)
        case nil: break
        }
        for p in e.params { store.setFXParam(e.slot, index: p.index, value: p.value, commit: true) }
        if let on = e.on, store.blocks[e.slot]?.on != on { store.setFX(e.slot, on: on) }
    }

    /// Everything checked first (nothing changes when any part is refused), then applied in order, then the pedal's
    /// state read back (at most ~3 s).
    private func applyTone(_ a: [String: JSONValue], load: Int) async throws -> (JSONValue, String) {
        var plan: MCPTonePlan
        if a["cab_tone"] != nil, a["cab_slot"] == nil || a["cab_slot"]?.intValue == store.cab.slot { await loadCabLevel() }
        let before = await losses()
        try stillOn(load)
        switch MCPTone.plan(applyTone: a, state: toneState(cabSlot: a["cab_slot"]?.intValue), safety: safety, messages: messages) { case .success(let p): plan = p; case .failure(let r): throw r }
        if plan.cabLevelDb != nil || plan.cabHighPassHz != nil || plan.cabLowPassHz != nil, !store.cab.on, plan.cabSlot == nil {
            throw MCPRefusal("The preset's cab/IR is off; add cab_slot to choose one before cab_tone.")
        }
        // Slots and amp first, then each effect with its model change given time to load before its parameters.
        var head = plan; head.effects = []
        execute(head)
        // No model change reads its values on its own (it would race the parameter and on/off writes after it); the
        // state read below reads every changed slot that is on, once, with its final values (review #3).
        var changed: [Slot] = []
        for e in plan.effects {
            try stillOn(load)   // after each wait: the rest of the tone never goes to another preset
            executeEffect(MCPTonePlan.EffectChange(slot: e.slot, model: e.model, params: [], on: nil), readBack: false)
            if e.model != nil, !e.params.isEmpty || e.on != nil { try? await Task.sleep(for: .milliseconds(300)); try stillOn(load) }
            executeEffect(MCPTonePlan.EffectChange(slot: e.slot, model: nil, params: e.params, on: e.on), readBack: false)
            if e.model != nil { changed.append(e.slot) }
        }
        for slot in changed { store.enableReads[slot]?.cancel(); store.enableReads[slot] = nil }
        plan.lines = plan.lines.isEmpty ? ["nothing to change"] : plan.lines
        // Let the edit writes go out, then read the pedal back (the reply also triggers the effect reads).
        try await allSent(since: before, load)
        _ = await until(seconds: 1) { !self.store.live.edits.pending(now: Date()) }
        try? await Task.sleep(for: .milliseconds(250))
        // Twice if need be: after a lost answer, the question it belonged to takes the next one (Session.Waiter).
        var read = await store.refreshState(timeout: 3)
        try stillOn(load)
        if !read { read = await store.refreshState(timeout: 3); try stillOn(load) }
        guard read else { throw MCPRefusal("The changes were sent, but the pedal did not answer when they were read back. Read the preset again (get_current_preset) to see what it holds.") }
        try? await Task.sleep(for: .milliseconds(300))
        if plan.cabSlot != nil { await loadCabLevel() }
        try stillOn(load)
        return (["changes": .array(plan.lines.map(JSONValue.string)), "preset": currentPreset()], "apply_tone: " + plan.lines.joined(separator: "; "))
    }

    private func useCaptureSlot(_ a: [String: JSONValue]) async throws -> (JSONValue, String) {
        let slot = a["slot"]?.intValue, on = a["on"]?.boolValue
        if let r = MCPRules.useSlot(slot: slot, on: on, messages: messages) { throw r }
        var line: String
        if on == false {
            if store.captureOn { store.toggleCapture() }
            line = "capture off"
        } else if let slot {
            var p = MCPTonePlan()
            try MCPTone.planCaptureSlot(slot, field: "slot", state: toneState(), messages: messages, into: &p)
            store.setCapture(slot: slot)
            line = p.lines[0]
        } else {
            if !store.captureOn { store.toggleCapture() }
            line = "capture on (slot \(store.captureSlot ?? 1))"
        }
        try? await Task.sleep(for: .milliseconds(450))   // setCapture reads the state back after 300 ms
        return (["summary": .string(line), "capture": ["on": .bool(store.captureOn), "slot": store.captureSlot.map { .number(Double($0)) } ?? .null, "name": .string(store.captureName)]], line)
    }

    private func useCabSlot(_ a: [String: JSONValue]) async throws -> (JSONValue, String) {
        let slot = a["slot"]?.intValue, on = a["on"]?.boolValue
        if let r = MCPRules.useSlot(slot: slot, on: on, messages: messages) { throw r }
        var line: String
        if on == false {
            if store.cab.on { if store.cab.slot > 0 { store.auditions.lastCabSlot = store.cab.slot }; store.selectCab(slot: 0) }
            line = "cab off"
        } else if let slot {
            var p = MCPTonePlan()
            try MCPTone.planCabSlot(slot, field: "slot", state: toneState(), messages: messages, into: &p)
            store.selectCab(slot: slot)
            line = p.lines[0]
        } else {
            let back = store.auditions.lastCabSlot ?? max(1, store.cab.slot)
            if !store.cab.on { store.selectCab(slot: back) }
            line = "cab on (slot \(store.cab.slot))"
        }
        try? await Task.sleep(for: .milliseconds(450))
        let c = store.cab
        return (["summary": .string(line), "cab": ["on": .bool(c.on), "slot": c.slot > 0 && !c.fromLibrary ? .number(Double(c.slot)) : .null, "name": .string(c.name)]], line)
    }

    // MARK: - confirmations

    /// Shows the editor's confirmation for an assistant's call and waits for the answer.
    func confirm(_ tool: String, askedBy: String, title: String, lines: [String], button: String) async throws -> Bool {
        store.tab = .editor
        guard await showEditorWindow() else { throw MCPRefusal(Self.noWindow) }
        store.agentPrompt = AgentPrompt(tool: tool, askedBy: askedBy, title: title, lines: lines, confirm: button)
        switch await store.waitForAgent(.prompt) {
        case .confirmed: return true
        case .failed(let why): throw MCPRefusal(why)   // the pedal went away while it was open
        default: return false
        }
    }

    private func save(_ client: String) async throws -> (JSONValue, String) {
        if store.refuseIfPresetUnknown() { throw MCPRefusal(PresetKnowledge.message) }
        let i = store.presetIndex, name = store.presetName(i)
        if let r = MCPRules.save(unsaved: store.dirtyForPrompt, number: i + 1, messages: messages) { throw r }
        let sound = store.currentSound   // the pedal may go to another preset while the dialog is open
        let seen = store.listSeen
        guard try await confirm("save", askedBy: client, title: "Save changes to preset \(i + 1) “\(name)”?",
                            lines: ["The unsaved edits are written into this preset on the pedal, replacing what it has stored."], button: "Save")
        else { throw MCPRefusal(errors.cancelled) }
        if let why = store.positionsRefusal(since: seen) { throw MCPRefusal(why) }   // the question may have been open for minutes
        let saved = await store.save(sound)
        guard saved.ok else { throw MCPRefusal(saved.text) }
        let summary = "saved preset \(i + 1) “\(store.presetName(i))”"
        return (["saved": true, "number": .number(Double(i + 1)), "name": .string(store.presetName(i))], summary)
    }

    private func saveAs(_ a: [String: JSONValue], _ client: String) async throws -> (JSONValue, String) {
        if let why = store.presetListRefusal { throw MCPRefusal(why) }
        let name = a["name"]?.stringValue ?? ""
        if let r = MCPRules.presetName(name) { throw r }
        var target: Int
        if let n = a["number"]?.intValue {
            target = n - 1
            guard target != store.presetIndex else { throw MCPRefusal("Preset \(n) is the current preset; save_as writes to another one (use save to overwrite this one).") }
        } else {
            target = store.saveAsDefault
        }
        store.tab = .editor
        guard await showEditorWindow() else { throw MCPRefusal(Self.noWindow) }
        store.agentSaveAs = (target, name)
        if let why = store.presetListRefusal { store.agentSaveAs = nil; throw MCPRefusal(why) }
        store.saveAsPrefill = name
        store.agentAskedBy = client
        store.openSaveAs(into: target)
        let outcome = await store.waitForAgent(.saveAs)
        store.agentSaveAs = nil; store.saveAsPrefill = nil
        if case .failed(let why) = outcome { throw MCPRefusal(why) }
        guard case .saved(let number, let saved) = outcome else { throw MCPRefusal(errors.cancelled) }
        return (["sent": true, "number": .number(Double(number)), "name": .string(saved)], "saved the live state as preset \(number) “\(saved)”")
    }

    private func rename(_ a: [String: JSONValue], _ client: String) async throws -> (JSONValue, String) {
        if let why = store.presetListRefusal { throw MCPRefusal(why) }
        let name = a["name"]?.stringValue ?? ""
        if let r = MCPRules.presetName(name) { throw r }
        store.tab = .editor
        guard await showEditorWindow() else { throw MCPRefusal(Self.noWindow) }
        if let why = store.presetListRefusal { throw MCPRefusal(why) }
        store.renamePrefill = name
        store.agentAskedBy = client
        store.openRename()
        let outcome = await store.waitForAgent(.rename)
        store.renamePrefill = nil
        if case .failed(let why) = outcome { throw MCPRefusal(why) }
        guard case .renamed(let number, let renamed) = outcome else { throw MCPRefusal(errors.cancelled) }
        return (["renamed": true, "number": .number(Double(number)), "name": .string(renamed)], "renamed preset \(number) to “\(renamed)”")
    }

    private func loadIntoSlot(_ a: [String: JSONValue], cab: Bool, _ client: String) async throws -> (JSONValue, String) {
        let factory = a["source"]?.stringValue != "user", wanted = a["name"]?.stringValue ?? "", slot = a["slot"]?.intValue ?? 1
        let count = cab ? store.cabSlotCount : store.captureSlotCount
        let kindWord = cab ? "cab/IR slot" : "capture slot"
        if let r = MCPRules.slotRange(slot, field: "slot", count: count, cab: cab, messages: messages) { throw r }
        guard let lib = await store.ensureLibrary() else { throw MCPRefusal("The pedal did not send its library. Try again in a moment.") }
        let items: [(index: Int, name: String)] = cab ? (factory ? lib.factoryIRs : lib.userIRs).map { ($0.index, $0.name) }
                                                      : (factory ? lib.factoryCaptures : lib.userCaptures).map { ($0.index, $0.name) }
        guard let item = items.first(where: { $0.name.caseInsensitiveCompare(wanted) == .orderedSame }) ?? items.first(where: { IRTransfer.sameName($0.name, wanted) }) else {
            throw MCPRefusal("There is no \(factory ? "factory" : "user") \(cab ? "cab or IR" : "capture") named “\(wanted)”. list_library kind=\(cab ? "cab" : "capture") lists them.")
        }
        let names = cab ? store.metadata?.irNames ?? [] : store.metadata?.captureNames ?? []
        let holds = slot - 1 < names.count ? names[slot - 1] : ""
        var lines = [holds.isEmpty ? "\(cab ? "Cab/IR" : "Capture") slot \(slot) is empty now." : "\(cab ? "Cab/IR" : "Capture") slot \(slot) holds “\(holds)” now."]
        if let usage = store.usage {
            let users = ((cab ? usage.cabs : usage.captures)[slot] ?? []).sorted().map { String($0 + 1) }
            lines.append(users.isEmpty ? "No preset uses it (last slot scan)." : "Preset\(users.count == 1 ? "" : "s") \(users.joined(separator: ", ")) use\(users.count == 1 ? "s" : "") it (last slot scan).")
        } else {
            lines.append("Which presets use it is not known (no slot scan yet).")
        }
        lines.append("The slot changes for every preset that uses it.")
        guard try await confirm(cab ? "load_cab_into_slot" : "load_capture_into_slot", askedBy: client, title: "Load “\(item.name)” into \(kindWord) \(slot)?", lines: lines, button: "Load")
        else { throw MCPRefusal(errors.cancelled) }
        let choice = PedalStore.SlotChoice(kind: cab ? .cab : .capture, name: item.name, factory: factory, index: item.index)
        guard await store.loadPicked(choice, slot: slot) else { throw MCPRefusal("The pedal refused to load \(item.name).") }
        return (["loaded": true, "slot": .number(Double(slot)), "name": .string(item.name)], "loaded \(item.name) into \(kindWord) \(slot)")
    }

    private func setCabMic(_ a: [String: JSONValue], _ client: String, _ load: Int) async throws -> (JSONValue, String) {
        let c = store.cab
        guard c.on, c.slot > 0, !c.fromLibrary else { throw MCPRefusal("The preset plays no cab from a cab slot, so there is no mic to change.") }
        guard store.state?.cabMicAndPosition != nil else { throw MCPRefusal("Cab slot \(c.slot) holds a user IR; user IRs have no mic.") }
        guard a["mic"] != nil || a["position"] != nil else { throw MCPRefusal("Give mic, position, or both.") }
        var mic = c.mic
        if let wanted = a["mic"]?.stringValue {
            guard let m = store.cabMicChoices.first(where: { $0.caseInsensitiveCompare(wanted.trimmingCharacters(in: .whitespaces)) == .orderedSame }) else {
                throw MCPRefusal("This cab offers these mics: \(store.cabMicChoices.joined(separator: ", ")).")
            }
            mic = m
        }
        let position = a["position"]?.intValue ?? c.position
        guard try await confirm("set_cab_mic", askedBy: client, title: "Change the mic of cab slot \(c.slot)?",
                            lines: ["\(c.mic), position \(c.position) → \(mic), position \(position)",
                                    "The mic is stored in the cab slot, so it changes for every preset that uses slot \(c.slot)."], button: "Change")
        else { throw MCPRefusal(errors.cancelled) }
        let now = store.cab
        guard store.loads.load == load, !store.loads.loading, now.on, now.slot == c.slot, now.name == c.name, !now.fromLibrary else { throw MCPRefusal("The preset or its cab changed while the dialog was open, so the mic was not changed.") }
        guard await store.changeCabMic(mic, position: position) else { throw MCPRefusal("The mic was not changed: the pedal did not take it, or the editor couldn't find this cab in the pedal's library (see the editor's message).") }
        return (["mic": .string(store.cab.mic), "position": .number(Double(store.cab.position))], "cab slot \(c.slot) mic \(mic), position \(position)")
    }

    private func assignFootswitch(_ a: [String: JSONValue], _ client: String) async throws -> (JSONValue, String) {
        guard let fs = a["footswitch"]?.stringValue.flatMap({ FootswitchSlot(label: $0) }), let number = a["preset"]?.intValue else { throw MCPRefusal("footswitch and preset are required.") }
        if let why = store.presetListRefusal { throw MCPRefusal(why) }
        let index = number - 1
        var lines: [String] = []
        if let now = store.footswitch?[fs] { lines.append("Footswitch \(fs.label) plays preset \(now + 1) “\(store.presetName(now))” now.") }
        else { lines.append("What footswitch \(fs.label) plays now is not known.") }
        if store.dirtyForPrompt { lines.append("The current preset has unsaved edits; the editor asks about them next (the pedal reloads it when it assigns).") }
        let seen = store.listSeen
        guard try await confirm("assign_footswitch", askedBy: client, title: "Assign preset \(number) “\(store.presetName(index))” to footswitch \(fs.label)?", lines: lines, button: "Assign")
        else { throw MCPRefusal(errors.cancelled) }
        if let why = store.positionsRefusal(since: seen) { throw MCPRefusal(why) }
        // The path of the user's click: with unsaved edits the editor's own prompt first (requestAssignment).
        // The answer is what the pedal did, not what the footswitch already showed (review #7).
        store.lastAssignmentChoice = nil; store.assignmentTask = nil; store.assignmentUnconfirmed = false
        let assigned: Bool
        if store.dirtyForPrompt {
            store.agentAssigning = true
            defer { store.agentAssigning = false }
            store.requestAssignment(fs, index: index)
            // The editor's own unsaved-edits prompt has the same deadline as the assistant's dialogs.
            if await !until(seconds: Self.dialogDeadline, { self.store.pendingAssignment == nil }) {
                store.lastAssignmentChoice = "cancel"; store.pendingAssignment = nil
                store.toast(messages.dialogExpired); store.append("Assistant: a dialog expired before it was answered")
            }
            guard let choice = store.lastAssignmentChoice, choice != "cancel", let task = store.assignmentTask else { throw MCPRefusal(errors.cancelled) }
            assigned = await task.value
        } else {
            assigned = await store.assignFootswitch(fs, index: index)
        }
        guard assigned || !store.assignmentUnconfirmed else { throw MCPRefusal("The footswitch assignment could not be confirmed, so the pedal may have taken it or not. Read the footswitches (list_presets) before you try it again.") }
        guard assigned else { throw MCPRefusal("The pedal didn't take the footswitch assignment (see the editor's message).") }
        return (["assigned": true, "footswitch": .string(fs.label), "preset": .number(Double(number))], "assigned preset \(number) to footswitch \(fs.label)")
    }

    // MARK: - Cortex Cloud

    private func cloudSearch(_ a: [String: JSONValue]) async throws -> (JSONValue, String) {
        let query = a["query"]?.stringValue ?? "", page = a["page"]?.intValue ?? 1
        let reply: JSONValue
        if store.demo { reply = DemoCloud.searchReply }
        else {
            switch await cloud.search(query: query, page: page) {
            case .success(let r): reply = r
            case .failure(let e): throw MCPRefusal(e.message)
            }
        }
        var hashes: Set<String>?
        if store.connected, let lib = await store.ensureLibrary() { hashes = Set((lib.factoryCaptures + lib.userCaptures).map { $0.hash.lowercased() }) }
        guard let result = MCPResults.cloudSearch(reply, query: query, page: page, libraryHashes: hashes) else {
            throw MCPRefusal("Cortex Cloud's search answered in a shape the editor doesn't know. The other tools keep working.")
        }
        return (result, "searched Cortex Cloud for “\(query)” (\(result["results"]?.arrayValue?.count ?? 0) results)")
    }

    /// The capture download with the Cloud tab's session; in demo mode one of the three made-up demo captures.
    func fetchBundle(_ id: String) async throws -> CaptureBundle {
        if store.demo { return try DemoCloud.bundle(id) }
        return try await cloud.fetchBundle(id: id)
    }

    private func cloudSend(_ a: [String: JSONValue], _ client: String) async throws -> (JSONValue, String) {
        let id = a["product_id"]?.stringValue?.lowercased() ?? ""
        let bundle: CaptureBundle
        do { bundle = try await fetchBundle(id) } catch { throw MCPRefusal("Could not fetch the capture from Cortex Cloud: \(error.localizedDescription)") }
        // The download takes a while: the user may have opened a dialog of their own, or the pedal gone, meanwhile (review #6).
        try await presetRead(store.loads.load)
        if await userBusy() { throw MCPRefusal(errors.busy) }
        guard await showEditorWindow() else { throw MCPRefusal(Self.noWindow) }
        store.agentAskedBy = client
        store.offerSend(bundle)
        guard store.pendingSend != nil else { store.agentAskedBy = nil; throw MCPRefusal(store.notice ?? "The editor could not offer the capture for sending.") }
        switch await store.waitForAgent(.send) {
        case .sent(let name): return (["sent": true, "name": .string(name)], "sent \(name) to the pedal's library")
        case .failed(let why): throw MCPRefusal(why)
        default: throw MCPRefusal(errors.cancelled)
        }
    }

    // MARK: - helpers

    /// True once `condition` holds (checked every 50 ms), false after `seconds`.
    func until(seconds: Double, _ condition: @escaping @MainActor () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while !condition() {
            if Date() > end || Task.isCancelled { return false }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return true
    }

    /// The editor window comes to the front (un-minimised) for cloud_open. `-ai.noActivate YES` (argument domain)
    /// keeps a hidden test instance in the background (CLAUDE.md: never activate it).
    func bringToFront() {
        guard !UserDefaults.standard.bool(forKey: "ai.noActivate") else { return }
        NSApp.activate(ignoringOtherApps: true)
        if let win = Self.editorWindow {
            if win.isMiniaturized { win.deminiaturize(nil) }
            win.makeKeyAndOrderFront(nil)
        }
    }

    static let noWindow = "The editor's window is closed, so it can't show the dialog. Open Nano Cortex Editor's window (click its Dock icon), then try again."
    /// The main window (never Settings, which SwiftUI also lets become main).
    static var editorWindow: NSWindow? {
        NSApp.windows.first { $0.canBecomeMain && !($0.identifier?.rawValue.hasPrefix("com_apple_SwiftUI_Settings") ?? false) && !$0.title.hasSuffix("Settings") }
    }
    /// Before a confirmation dialog: Settings closes (an open Settings window is not busy, PROTOCOL.md §4), the editor
    /// window comes to the front un-minimised, and when it was closed (⌘W leaves the app in the menu bar) it opens
    /// again, since the dialogs live on it (review #5). False when no window came up within 3 s. With
    /// `-ai.noActivate YES` (a hidden test instance, which has no window) nothing is shown or activated.
    func showEditorWindow() async -> Bool {
        guard !UserDefaults.standard.bool(forKey: "ai.noActivate") else { return true }
        for w in NSApp.windows where w.isVisible && (w.identifier?.rawValue.hasPrefix("com_apple_SwiftUI_Settings") == true || w.title.hasSuffix("Settings")) { w.close() }
        NSApp.activate(ignoringOtherApps: true)
        if !store.editorWindowOpen {
            AppSettings.shared.openMainWindow?()
            guard await until(seconds: 3, { self.store.editorWindowOpen }) else { return false }
        }
        if let win = Self.editorWindow {
            if win.isMiniaturized { win.deminiaturize(nil) }
            win.makeKeyAndOrderFront(nil)
        }
        return true
    }

    /// The cab level a level_db step is compared with must be the pedal's: when the cab that plays from a slot has
    /// not been read yet, ask for its settings and wait for them (at most 2 s); still unknown, level_db is refused.
    func loadCabLevel() async {
        let c = store.cab
        guard c.on, c.slot > 0, !c.fromLibrary, !c.loaded else { return }
        if await until(seconds: 1, { self.store.cab.loaded }) { return }   // asked for already, with the state
        store.refreshCab()
        _ = await until(seconds: 2) { self.store.cab.loaded }
    }
}

/// Demo mode's Cortex Cloud: three made-up captures (no real people or products) and a synthetic download for them.
enum DemoCloud {
    static let ids = ["00000000-0000-4000-8000-00000000d001", "00000000-0000-4000-8000-00000000d002", "00000000-0000-4000-8000-00000000d003"]
    static let searchReply: JSONValue = [
        "numberOfResults": 3, "numberOfPages": 1,
        "data": [
            ["productId": .string(ids[0]), "name": "Glass Pane Clean", "hash": "demo-d001", "tags": ["clean", "bright"], "authorUsername": "demo-maker",
             "downloads": 1520, "likes": 88, "description": "A made-up sparkling clean for demo mode.", "metadata": ["instrument": "guitar", "device": "amp_head", "gain": "clean"]],
            ["productId": .string(ids[1]), "name": "Velvet Crunch", "hash": "demo-d002", "tags": ["crunch", "warm"], "authorUsername": "demo-maker",
             "downloads": 940, "likes": 51, "description": "A made-up warm edge-of-breakup crunch for demo mode.", "metadata": ["instrument": "guitar", "device": "combo", "gain": "crunch"]],
            ["productId": .string(ids[2]), "name": "Iron Low End", "hash": "demo-d003", "tags": ["bass", "drive"], "authorUsername": "demo-bassist",
             "downloads": 310, "likes": 19, "description": "A made-up driven bass tone for demo mode.", "metadata": ["instrument": "bass", "device": "pedal", "gain": "high_gain"]],
        ],
    ]
    /// The synthetic download of NanoCore's tests (1289 made-up bytes), named after the demo capture.
    static let payload = "H4sIAAUWyGoC/+3VZXDUUBAA4MPd3Y/g0CtJLictTlugyBXoFSul5JKXu5Q2d0RKSynu7u7u7u7u7u7ubklph8IffnSmw0z3+/OSfdm3szNvshbSSnCIpiwmE+JMVpZwGAmcNpIWhsMpM241mxGLGMSRtNXhY2IYFlmMCJFWjuIIzuFDeTOCpPsHXGWmqIRV9fdKUgSR9PwrTljMJqNOj+tSgSLJtKiW16VR6dJnyJgpc5as2bLnyJkrd568+fIXKFiocJGixYqXKFmqdBl9Waxc+QoVK1WuUrWal8G7Ok6QRspktlh9fGvUrFW7Tt169f38Axo0bBTYuEnTZrag5i1aBttDWrVu07ZdaPuwDuEdaYd6Zzini4/oFBkluD2dRUlWorvExHaN6xbfvUfPXr379O3Xf8DAQYOHDB02fMTIUaPHjB03fsLESZOnTJ02fcbMWbPnzJ03f8HCRYuXLF22fMXKVavXrF23fsPGTZu3bN22fcfOXbv37N23/8DBQ4ePHD12/MTJU6fPnD13/sLFS5evXL12/cbNW7fv3L13/8HDR4+fPH32/MXLV6/fvH33/sPHT5+/fP32/Qf0D/1D/2m3f1s9W5DBHhBsT6O/f0tK53+E5BZSNv9xE079Of9JHKdImP+pIQ5z0ZIL89VjKb0JmJceE+gopJ1lR5Ks96M9siIiLc5EuhU2JCTQX9skEhlIlcGoMlAqgykZLYlWZJdbDGS1HIX4HbElK4JELc4iiRF5j8y7BW2D42OSCrMommeQPdaTkEFHecJdiGa1HZl2SmosFJPVY7AwNeKkeSHxS0p95QVJFpUoJMhJ6U6FV++KlhyNRCmxGIHF6wAAAAAAAAAAAAAAAAAAAAAA4D/wE7oFPBoAKAAA"
    static func bundle(_ id: String) throws -> CaptureBundle {
        guard let i = ids.firstIndex(of: id.lowercased()), let item = searchReply["data"]?[i] else { throw CloudError.message("Demo mode knows only the three demo captures of cloud_search.") }
        var b = try CaptureBundle.parse(payloadBase64: payload, name: nil, cloudId: id)
        b.record.name = item["name"]?.stringValue ?? b.record.name
        b.record.cloudUUID = id
        b.record.authorName = item["authorUsername"]?.stringValue ?? ""
        return b
    }
}
