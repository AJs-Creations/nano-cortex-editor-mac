// App-side state: owns the transport and the current session, mirrors the
// session's events into observable properties, keeps per-slot effect state and
// the Activity log. Every edit goes live to the pedal; `save()` commits.

import Foundation
import Observation
import NanoCore

@MainActor @Observable
final class PedalStore {
    enum Link: Equatable { case off, scanning, connecting, connected, reconnecting }
    enum Stage: String, CaseIterable { case gate, pre1, pre2, capture, cab, post1, post2, post3
        var title: String { switch self { case .gate: "Gate"; case .capture: "Capture"; case .cab: "Cab / IR"; default: Slot(rawValue: rawValue)!.title } }
        var short: String { switch self { case .gate: "Gate"; case .capture: "Capture"; case .cab: "Cab"; case .pre1: "Pre 1"; case .pre2: "Pre 2"; case .post1: "Post 1"; case .post2: "Post 2"; case .post3: "Post 3" } }
        var slot: Slot? { Slot(rawValue: rawValue) }
    }
    /// An FX slot (NanoCore `FXSlotState`): model, on/off, values in parameter units and where they came from (read
    /// live, saved values for an effect that is off, or defaults). `unknownId`: the pedal reports a model id Models.swift
    /// doesn't list (a newer firmware): shown as "Unknown effect", read-only apart from on/off and replacing it with a
    /// known effect (no parameter writes or refreshes).
    typealias Block = FXSlotState
    struct CabState { var on: Bool; var slot: Int; var fromLibrary = false; var name: String; var mic: String; var position: Int; var libraryIndex: Int?; var levelDb: Double; var highPassHz: Double; var lowPassHz: Double
        /// Which of the last three are the pedal's, or were set here: the others are unknown, whatever their number says. They
        /// come with an answer of their own, and only for a cab that plays from a slot.
        var known: Set<CabValue> = []
        var loaded: Bool { known.count == CabValue.allCases.count }
    }
    enum CabValue: String, CaseIterable { case level, highPass, lowPass; var key: String { "cab:" + rawValue } }

    var link: Link = .off
    var pedalName = "Nano Cortex"
    var metadata: Metadata?
    var state: StateDump?
    var blocks: [Slot: Block] = [:]
    var cab = CabState(on: false, slot: 0, name: "", mic: "Dynamic 57", position: 1, libraryIndex: nil, levelDb: 0, highPassHz: 20, lowPassHz: 20000)
    var gateOn = false
    /// As the pedal holds it; outside the range the editor knows it has no percentage and shows its raw value.
    var gate = GateReduction(percent: 50)
    var gateReduction: Int? { gate.percent }
    /// Which preset load the editor is in, and whether one is under way (LiveMath.swift).
    var loads = PresetLoads()
    var amp: [AmpKnob: Int] = [:]
    var captureVolumeDb = 0.0
    var captureOn = false
    var captureSlot: Int? = nil
    var captureFromLibrary = false     // the preset references its capture from the library, not a slot
    var cabPositionFromRecord: Int?    // hardware-pass comparison of the two position encodings
    var cabFullName = ""
    var cabMics: [String] = []         // from the pedal's cab settings reply
    /// The mics a factory cab offers: the pedal's list, or the factory cabs' usual five until it has sent one (the
    /// inspector's Mic choice and AI assistants' set_cab_mic use the same list).
    var cabMicChoices: [String] { cabMics.isEmpty ? Self.defaultCabMics : cabMics }
    static let defaultCabMics = ["Condenser 184", "Condenser 414", "Dynamic 421", "Dynamic 57", "Ribbon 160"]
    var captureName = ""
    /// The pedal's dirty report (115, state field 41): the unsaved-changes mark, Save and Discard. The prompts also count
    /// an edit still on its way (`dirtyForPrompt`, PedalStore+Live.swift).
    var dirty = false
    /// The session reads no effect values: an answer of the pedal never came (DECISIONS #52).
    var effectReadsStopped = false
    /// Live pedal sync and the in-flight edit guard, monitoring, preset moves, muted backup (PedalStore+Live, +Monitoring, +Backup, PresetReorder).
    let live = LiveSync()
    let monitor = MonitoringState()
    let reorder = ReorderState()
    let backup: BackupState
    let restore = RestoreState()
    let localLibrary: LibraryController
    var libraryStore: LibraryStore { backup.libraryStore }
    var library: Library?
    /// The current preset's tempo (state field 56, the pedal's 145 echo, or our own writes); nil until read. Whole BPM
    /// before NanOS 2.3; on 2.3+ one decimal is kept (40–240, `Tempo23`).
    var presetTempo: Double?
    /// Before 2.3: the tempo the pedal only plays (a step of the tempo trainer, a tap on the pedal), nil when it plays the
    /// preset's. It never goes into the preset by itself.
    private(set) var playingTempo: Double?
    /// What the tempo fields and the metronome show.
    var shownTempo: Double? { playingTempo ?? presetTempo }
    /// What stands in the tempo fields: "120", "120.5" on 2.3+, "–" until one was read, and "…" while a preset loads. The number
    /// known then is the sound's before it, and it stays that when the state never comes (DECISIONS #56).
    var tempoText: String { tempoReading ? "…" : shownTempo.map(Tempo23.format) ?? "–" }
    var tempoReading: Bool { connected && loads.loading }
    static let tempoReadingNote = "Reading the tempo from the pedal…"
    /// NanOS 2.3+: the pedal's tempo screen (NanoCore TempoScreen.swift, DECISIONS #41): the Global | Preset mode, the
    /// external-clock lock and the open → answer → write → close sequence. Unused on older firmware.
    var tempoScreen = TempoScreen()
    /// The editor's copy of the pedal metronome's settings (the pedal never reports them, DECISIONS #42). Remembered in
    /// `metro.pedal` (Electron: localStorage "pedalMetronome"); demo mode keeps changes in memory (the UI tests share
    /// the owner's defaults).
    private(set) var pedalMetronome = PedalMetronome.decode(UserDefaults.standard.data(forKey: PedalStore.pedalMetronomeKey))
    static let pedalMetronomeKey = "metro.pedal"
    var tunerOn = false
    var tunerReading: TunerReading?
    /// The tuner's reference pitch, A4 in Hz: what the pedal reports (state field 46) until it is set on the tuner card.
    var tunerReference = TunerReference.standard
    /// Mute output on the tuner card, as last sent; a tuner that opens starts unmuted.
    var tunerMuted = false
    var log: [String] = []
    var error: String?
    /// Why a connect in progress is not getting anywhere (Bluetooth off or not allowed, no pedal found yet); nil otherwise.
    /// The connect card shows it with a Troubleshooting link while it keeps trying.
    var linkProblem: String?
    var demo = false
    #if DEBUG
    /// Holds every edit this long before it goes to the session, as a busy Mac could (dev remote `/fakehooks?editpause=`).
    @ObservationIgnored var editPause: Duration?
    #endif
    var selectedStage: Stage = .capture { didSet { expressionOpen = false } }   // a node click leaves the Expression panel
    /// Expression pedal assignments of `expressionPreset` (nil until read). Read on connect and on every preset load.
    var expression: ExpressionAssignments?
    var expressionPreset: Int?
    var expressionOpen = false             // the inspector shows the Expression pedal panel (EXP pill in the chain)
    var expressionError: String?
    var expressionQueued: (index: Int, set: ExpressionAssignments, load: Int, edits: [EditRecords.Token])?
    private var expressionWriting = false
    /// The Activity drawer. Only Developer tools open it (the dev remote's `/drawer` can force it for screenshots).
    var showLog = AppSettings.shared.showLogAtLaunch && AppSettings.shared.devTools
    var notice: String?                    // transient toast
    /// The one-time "newer firmware" banner under the header (Compatibility.newerFirmwareNotice); dismissible.
    var firmwareNotice: String?
    /// Saved effect values (`restoreSavedValues`), loaded on first use; the pending write; the reads after an enable.
    @ObservationIgnored var savedValues: FXSavedValues?
    @ObservationIgnored var savedValuesWrite: Task<Void, Never>?
    @ObservationIgnored var enableReads: [Slot: Task<Void, Never>] = [:]
    /// Unknown model ids already logged this connection ("slot:id"), so the log gets one line per id.
    @ObservationIgnored private var loggedUnknown: Set<String> = []
    /// Demo mode remembers the warned version in memory only (the demo firmware is fake; the UI tests share the
    /// owner's UserDefaults domain).
    @ObservationIgnored private var demoFirmwareWarned: String?
    static let firmwareWarnedKey = "ui.firmwareWarned"
    /// A preset switch waiting on the "save changes?" question, and the sound it is about.
    var pendingPreset: Int? { didSet { if pendingPreset != nil, oldValue == nil { promptSound = currentSound } } }
    @ObservationIgnored var promptSound: Sound?
    /// Save or Save as, from the click to the result.
    var saving = false
    /// Single-preset JSON import in flight (PedalStore+PresetFile.swift).
    var importingPreset = false
    /// Library Send to Pedal preparation in flight (PedalStore+Library.swift; claimed synchronously before async lookup).
    var librarySendPreparing = false
    var librarySendConfirmation: LibrarySendConfirmation? = nil
    var presetImportReport: PresetImportReport? = nil
    @ObservationIgnored var lastImportReport: PresetImportReport? = nil
    @ObservationIgnored var importSettleMs: Int = 120
    /// Captures fresh 138 / 96 replies during preset-import read-back verification (never optimistic local state).
    @ObservationIgnored var importFXCapture: ((Slot, [Float]) -> Void)? = nil
    @ObservationIgnored var importCabCapture: ((CabSettings) -> Void)? = nil
    var slotChooser: SlotChoice?           // library item waiting for a slot
    enum Tab { case editor, library, cloud }
    var tab: Tab = .editor
    var pendingSend: CaptureBundle?        // Cloud capture waiting for "Send?"
    var uploading = false
    var offerSlot: SlotChoice?             // after an upload: "load into a slot now?"
    var confirmSignOut = false
    /// The lists and the current preset of this connection (PedalStore+PresetList.swift).
    var firstRead = FirstRead.reading
    @ObservationIgnored var firstReads = 0
    /// Gets the demo pedal before anything is read from it (the tests).
    @ObservationIgnored var prepareDemoPedal: (@Sendable (FakePedal) async -> Void)?
    /// "Rename…" on a preset that has to be loaded first: its name field opens once it is.
    var renameAfterLoad: Int?
    /// The "Save as…" sheet (openSaveAs): "the current sound" is the one it was opened for.
    var saveAsOpen = false { didSet { if saveAsOpen, !oldValue { saveAsSound = currentSound } } }
    @ObservationIgnored var saveAsSound: Sound?
    var deleteTarget: Int? = nil {         // "Delete preset N?" confirmation (openDelete)
        didSet { if deleteTarget != nil, deleteTarget == presetIndex { settleTempoStep() } }
    }
    var renameRequested = false            // a menu asked for the rename sheet
    var saveAsTarget: Int? = nil           // preselected slot for Save as (from a preset row's menu)
    var modelPickerOpen = false            // open the effect list for the selected stage (from a node's menu)
    var libraryOpen: LibraryKind? = nil    // open the library popover (from a slot cell's menu)
    var libraryTarget: Int? = nil          // …and load straight into this slot, skipping the chooser
    var usage: SlotUsage?                  // the last slot usage scan that ran to its end; nil: which presets use a slot is not known
    var scanning: Int? = nil               // presets scanned so far while a scan runs
    struct SlotChoice: Identifiable { let id = UUID(); var kind: LibraryKind; var name: String; var factory: Bool; var index: Int }
    enum LibraryKind { case capture, cab }
    struct SlotUsage { var captures: [Int: [Int]]; var cabs: [Int: [Int]]; var date: Date }   // slot → preset indexes
    /// Status bar text after the link state: upload progress, or "Sent: …" (shown only with Developer tools on).
    var lastAction = ""
    var shortcutsOpen = false              // "Keyboard shortcuts" sheet (? or the status bar button)
    /// Session recording (status bar Record): the tap stays installed on every session; the recorder ignores packets while off.
    let recorder = SessionRecorder()
    var recording = false
    /// Cloud capture preview, library IR audition, Cloud IR send and IR delete (PedalStore+Audition.swift).
    let auditions = AuditionCenter()
    // Settings → Device (PROTOCOL-NOTES §13): read when the section opens; writes need a successful read first.
    var deviceInfo: DeviceInfo?
    var deviceSettings: DeviceSettings?
    var deviceReading = false
    var deviceError: String?
    var ledBrightness = 153                // 0–255 as the pedal stores it; the UI shows percent
    var usbVolumeDb = -6.0
    var devicePending: (Int, Float)?
    private(set) var deviceWriting = false
    /// Capture info popover: which control it hangs off, and what the pedal answered.
    enum InfoAnchor: Equatable { case node, slot(Int) }
    var captureInfoAnchor: InfoAnchor?
    var captureInfo: CaptureDetails?
    var captureInfoError: String?
    /// AI assistants (AgentBridge.swift): the confirmation an assistant's call is waiting on, who asked (the first line
    /// of the editor's own Save as / Rename / Send sheets when an assistant opened them), the names it prefilled.
    var agentPrompt: AgentPrompt?
    var agentAskedBy: String?
    var saveAsPrefill: String?
    var renamePrefill: String?
    /// The rename sheet is up (ContentView owns it; the busy check reads this).
    var renameOpen = false
    @ObservationIgnored var agentSaveAs: (index: Int, name: String)?
    @ObservationIgnored var agentWait: AgentWait?
    /// The last answer to the footswitch prompt ("save", "discard", "cancel"), and the save-and-assign or assign it
    /// started (true once the pedal took the assignment), for an assistant's assign_footswitch.
    @ObservationIgnored var lastAssignmentChoice: String?
    /// The last assignment went out, and whether the pedal took it was not known at its end.
    @ObservationIgnored var assignmentUnconfirmed = false
    /// What is known of the assignments: the pedal's, one is on its way, or one that went out may have been taken or not.
    /// Then nothing is shown or told until a state settles it (`settleAssignments`, DECISIONS #52).
    enum Assignments { case known, underWay, unknown }
    var assignments = Assignments.known
    @ObservationIgnored var assignmentTask: Task<Bool, Never>?
    /// An assistant's assign_footswitch waits on the unsaved-edits prompt it opened (`endAgentDialogs` closes it).
    @ObservationIgnored var agentAssigning = false
    /// The main window's content is on screen (ContentView appeared): the dialogs an assistant opens live on it.
    @ObservationIgnored var editorWindowOpen = false

    /// The metronome sync listens here (`attach`).
    var onPresetTempo: ((Int) -> Void)?
    private var tempoCommit: Task<Void, Never>?
    /// Before 2.3: a step, a tap or a drag that plays already and goes into the preset once it has settled.
    @ObservationIgnored private var tempoStep: (bpm: Double, edit: EditRecords.Token)?
    /// 2.3+: a change the tempo screen hasn't sent yet.
    @ObservationIgnored private var tempoEdit: EditRecords.Token?
    private var tempoWrittenAt = Date.distantPast
    private var tempoTaps = TapTempo()
    @ObservationIgnored private var tempoTimers: [TempoScreen.Timer: Task<Void, Never>] = [:]
    @ObservationIgnored private var tempoOutbox: [(bytes: [UInt8], label: String, edit: EditRecords.Token?)] = []
    @ObservationIgnored private var tempoPump: Task<Void, Never>?
    @ObservationIgnored private var tempoOpenWaiters: [CheckedContinuation<Void, Never>] = []
    /// The metronome (`attach`): one click at a time with the pedal's, and its Pedal tab.
    @ObservationIgnored weak var metronome: Metronome?

    private var transport: (any NanoTransport)?
    /// The fake pedal in demo mode (the dev remote simulates pedal-side actions on it).
    var demoPedal: FakePedal? { transport as? FakePedal }
    private var ble: BluetoothTransport?
    /// Every action goes through this. nil until the lists and the preset of this very connection have been read: until then the
    /// editor is read-only and knows nothing, whatever the screen still shows of the last one (DECISIONS #57).
    var session: Session? { firstRead.number == nil ? nil : rawSession }
    /// The connection itself, for the first read, for questions that only read, and for its end. Nothing else uses it.
    private(set) var rawSession: Session?
    private var eventTask: Task<Void, Never>?

    var connected: Bool { link == .connected }
    var presetNames: [String] { metadata?.presetNames ?? [] }
    var presetIndex: Int { state?.presetIndex ?? 0 }
    /// Footswitch slots IA, IB, IIA, IIB (0-based presets), from the state dump and footswitch presses.
    /// nil while a change that can shift them, or an assignment that may have been taken or not, is not read back.
    var footswitch: Footswitches? { assignments == .unknown || !reorder.knowledge.allowsCurrentPresetActions ? nil : state?.footswitch }
    /// After a state: the session says whether an assignment that went out is settled by it, or still may go either way.
    func settleAssignments() async {
        guard assignments == .unknown, let session = rawSession, let now = await session.settledFootswitch, assignments == .unknown, rawSession === session else { return }
        state?.footswitch = now; assignments = .known
        append("Footswitch assignments read: " + FootswitchSlot.allCases.map { "\($0.label) \(now[$0] + 1)" }.joined(separator: ", "))
    }
    var captureSlotCount: Int { max(25, metadata?.captureNames.count ?? 0) }
    var cabSlotCount: Int { max(5, metadata?.irNames.count ?? 0) }
    /// Hardware-style label: banks 1–5 × A–E for the first 25, plain numbers beyond.
    static func slotLabel(_ slot: Int) -> String { slot <= 25 ? "\((slot - 1) / 5 + 1)\(["A", "B", "C", "D", "E"][(slot - 1) % 5])" : "\(slot)" }
    /// Free to save over, by the pedal's own list (`Metadata.emptyPresets`); never by the name, nor while the list may be out of date.
    func presetIsEmpty(_ i: Int) -> Bool { positions == .known && metadata?.emptyPresets.contains(i) == true }
    /// The same for the screen only, which keeps what it shows during a change.
    func presetLooksEmpty(_ i: Int) -> Bool { positions != .unknown && metadata?.emptyPresets.contains(i) == true }
    /// Where Save as goes unless told otherwise: the first free preset, else the next one (the sheet then warns).
    var saveAsDefault: Int {
        let count = max(64, presetNames.count)
        return (0..<count).first { $0 != presetIndex && presetIsEmpty($0) } ?? (presetIndex + 1) % count
    }
    /// For the screen. A preset in use whose name can't be read goes by its number, and so do all while it is not known which is where.
    func presetName(_ i: Int) -> String { presetLooksEmpty(i) ? "Empty" : positions != .unknown && i < presetNames.count && !presetNames[i].isEmpty ? presetNames[i] : "Preset \(i + 1)" }
    /// Whether the list still says which preset is where (PedalStore+PresetList.swift).
    var positions = Positions.known
    /// Counts what went out that can change the list, and the lists that were different from the one before.
    @ObservationIgnored var listChanges = 0
    @ObservationIgnored var listNumber = 0

    static let logFile: URL = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0].appending(path: "Logs/Nano Cortex Editor/activity.log")
    /// Written for every user, Developer tools or not; rotates to `activity.1.log` past ~2 MB (DECISION #21).
    /// Help → Show Log File and Settings → Advanced reveal it (`revealLogFile`, Settings.swift).
    @ObservationIgnored let logWriter: RotatingLogFile
    /// `logFile` and `libraryStore`: the tests write to isolated temporary paths.
    init(logFile: URL = PedalStore.logFile, libraryStore: LibraryStore = LibraryStore()) {
        logWriter = RotatingLogFile(url: logFile)
        backup = BackupState(libraryStore: libraryStore)
        localLibrary = LibraryController(libraryStore: libraryStore)
    }
    private var noticeTask: Task<Void, Never>?
    func toast(_ text: String) {
        notice = text; noticeTask?.cancel()
        noticeTask = Task { try? await Task.sleep(for: .seconds(3.5)); if !Task.isCancelled { notice = nil } }
    }

    func append(_ line: String) {
        let entry = "\(Date().formatted(date: .omitted, time: .standard))  \(line)"
        log.append(entry)
        recorder.note(line)
        if log.count > 500 { log.removeFirst(log.count - 500) }
        if line.hasPrefix("TX "), !backup.running, !restore.running { lastAction = "Sent: " + line.dropFirst(3) }
        logWriter.append(entry)
    }

    /// Developer tools turned off: close the Activity drawer and end a recording in progress (saved to the default
    /// recording folder, so nothing is lost).
    func devToolsChanged(_ on: Bool) {
        guard !on else { return }
        showLog = false
        guard recording else { return }
        let started = recorder.startDate ?? Date()
        if let rec = stopRecording() { _ = write(rec, to: Self.recordingFolder.appending(path: SessionRecorder.fileName(for: started))) }
    }

    // MARK: connect / disconnect

    /// `firmware`: what the demo pedal reports (dev remote `/demo?firmware=`); else `-demo.firmware 2.4.0` at launch.
    /// Both are launch arguments (argument domain); nothing is written to the defaults.
    func connect(demo: Bool = false, firmware: String? = nil, demoReplyMs: UInt64? = nil) async {
        guard link == .off else { append("Connect ignored: already \(link)"); return }
        error = nil
        linkProblem = nil
        self.demo = demo
        if demo {
            var s = DemoState.demo()
            if let fw = firmware ?? UserDefaults.standard.string(forKey: "demo.firmware"), !fw.isEmpty { s.firmware = fw }
            // `-demo.unknownFX post2=7E`: that slot holds a model id the editor doesn't know (UI tests, screenshots).
            if let spec = UserDefaults.standard.string(forKey: "demo.unknownFX"), let eq = spec.firstIndex(of: "="),
               let slot = Slot(rawValue: String(spec[..<eq])), let id = UInt8(spec[spec.index(after: eq)...], radix: 16) {
                s.fxModel[slot] = .some([id]); s.fxOn[slot] = true
            }
            // `-demo.fx pre2=A51F` (or `pre2=A51F:off`): that slot holds a known model by its id bytes; `-demo.stage pre2`
            // selects a stage at launch (screenshots of an instance without the dev remote).
            if let spec = UserDefaults.standard.string(forKey: "demo.fx"), let eq = spec.firstIndex(of: "="), let slot = Slot(rawValue: String(spec[..<eq])) {
                let value = spec[spec.index(after: eq)...].split(separator: ":")
                let hex = value.first.map(String.init) ?? ""
                if let model = Models.byId(hex, in: slot.rawValue), let id = model.id { s.fxModel[slot] = .some(id); s.fxOn[slot] = value.last != "off" }
            }
            // `-demo.gateRaw 82`: the gate value the official app can store outside the range we show as 0–100 %.
            if let raw = UserDefaults.standard.string(forKey: "demo.gateRaw").flatMap(Int.init), (0...255).contains(raw) { s.gateReduction = raw - 108 }
            if let stage = UserDefaults.standard.string(forKey: "demo.stage").flatMap(Stage.init(rawValue:)) { selectedStage = stage }
            // NanOS 2.3+ tempo hooks: `-demo.tempoGlobal YES` (the pedal in Global mode), `-demo.midiClock YES` (an external
            // MIDI clock runs: the tempo is read-only).
            s.tempoGlobal = UserDefaults.standard.bool(forKey: "demo.tempoGlobal")
            s.externalMidiClock = UserDefaults.standard.bool(forKey: "demo.midiClock")
            let pedal = FakePedal(state: s)
            if let demoReplyMs { await pedal.setReplyDelay(demoReplyMs) }
            await prepareDemoPedal?(pedal)
            transport = pedal
            link = .connected
            pedalName = "Demo pedal"
            await startSession()
            return
        }
        let ble = self.ble ?? BluetoothTransport()
        self.ble = ble
        transport = ble
        ble.onLog = { [weak self] line in Task { @MainActor in self?.append(line) } }
        ble.onPhase = { [weak self] phase in Task { @MainActor in self?.apply(phase) } }
        ble.onLinkLost = { [weak self] in Task { @MainActor in await self?.sessionLost() } }
        ble.onReconnected = { [weak self] in Task { @MainActor in await self?.startSession() } }
        ble.onProblem = { [weak self] problem in Task { @MainActor in self?.linkProblem = problem } }
        ble.onFailed = { [weak self] error in Task { @MainActor in await self?.reconnectFailed(error) } }
        link = .scanning
        do {
            try await ble.connect()
            await startSession()
        } catch LinkError.cancelled {
            // Cancel / Stop waiting: disconnect() has already reset everything.
        } catch {
            self.error = (error as? LinkError)?.message ?? "Could not connect: \(error)"
            linkProblem = nil
            link = .off
        }
    }

    /// An automatic reconnect gave up (the pedal came back but isn't answering): back to the connect card, saying why.
    private func reconnectFailed(_ e: LinkError) async {
        await disconnect()
        error = e.message
    }

    func disconnect() async {
        endAuditionsOnDisconnect()
        flushEventFences(ok: false)
        endAgentDialogs(.failed(AgentBridge.bundledContract?.errors.notConnected ?? "The pedal disconnected."), pedalGone: true)
        flushSavedValues(); savedValues = nil   // demo mode's stay in memory for that session only
        enableReads.values.forEach { $0.cancel() }; enableReads = [:]
        await rawSession?.disconnect()
        await transport?.disconnect()
        rawSession = nil; firstRead = .reading; transport = nil; renameAfterLoad = nil
        link = .off; firstRead = .reading; closePresetSheets()
        state = nil; metadata = nil; library = nil; dirty = false; loads.reset(); blocks = [:]; demo = false
        tunerOn = false; tunerReading = nil; tunerMuted = false   // no tuner without a pedal: the card could not be closed
        tunerReference = TunerReference.standard                  // the next pedal reports its own
        resetLive()
        deviceInfo = nil; deviceSettings = nil; deviceError = nil; captureInfoAnchor = nil; captureInfo = nil
        dropTempoStep(); presetTempo = nil; playingTempo = nil; tempoTaps = TapTempo()
        resetTempoScreen(); metronome?.pedalTabChanged()
        expression = nil; expressionPreset = nil; expressionQueued = nil
        lastAction = ""
        firmwareNotice = nil; loggedUnknown = []
        refreshBackupRecoveryBanner()
        refreshRestoreRecoveryBanner()
    }

    /// Settings → Connection: drop the remembered pedal (the next Connect scans) and end a real connection.
    func forgetPedal() async {
        if link != .off, !demo { await disconnect() }
        AppSettings.shared.forgetRememberedPedal()
        append("Forgot the remembered pedal; the next Connect scans for one.")
    }

    private func apply(_ phase: BluetoothTransport.Phase) {
        switch phase {
        case .off: link = .off; linkProblem = nil; AppSettings.shared.refreshRemembered()   // a device proven not a Nano is forgotten
        case .scanning: link = .scanning
        case .connecting(let n): link = .connecting; pedalName = n
        case .connected(let n): link = .connected; pedalName = n; linkProblem = nil; AppSettings.shared.refreshRemembered()
        case .reconnecting(let n): link = .reconnecting; pedalName = n
        }
    }

    func sessionLost() async {
        firstRead = .reading; closePresetSheets()
        loads.began(expecting: nil)   // the pedal may come back on another preset: nothing on screen counts until it is read
        endAuditionsOnDisconnect()
        flushEventFences(ok: false)
        endAgentDialogs(.failed(AgentBridge.bundledContract?.errors.notConnected ?? "The pedal disconnected."), pedalGone: true)
        eventTask?.cancel()
        await rawSession?.linkLost()
        rawSession = nil
        resetLive()   // timers and what the pedal reported belong to the lost session
        refreshBackupRecoveryBanner()
        refreshRestoreRecoveryBanner()
        append("Link lost; waiting for the pedal to advertise again…")
    }

    func startSession() async {
        guard let transport else { return }
        let s = Session(transport: transport, tap: recorder.tap)
        rawSession = s
        resetTempoScreen()   // a new connection starts with the pedal's tempo screen closed
        eventTask?.cancel()
        eventTask = Task { [weak self] in for await e in s.events { await self?.handle(e) } }
        await readFirst(s) { try await s.connect() }
    }

    // MARK: state

    /// `keepModels`: a refresh after a bypass report; the effects can't have changed, and the pedal may report stale ids.
    /// False: an older answer, for another preset than the one that is loading. Nothing of it is used (review).
    /// `asked`: the records' number from right before the question (EditRecords.asked), nil when nobody here asked. `reload`
    /// false: a Refresh, which reads the same preset again without the pedal loading it.
    @discardableResult
    func applyState(_ st: StateDump, presetLoad: Bool, keepModels: Bool = false, reload: Bool = true, asked: Int? = nil) async -> Bool {
        let previous = state, presetLoad = presetLoad || loads.loading   // whoever asked: it ends that load
        var st = st
        if keepModels, !presetLoad, let p = previous { for (k, v) in p.fx { st.fx[k]?.modelIdHex = v.modelIdHex } }
        let scope = loads.scope
        if presetLoad, reload, !loads.loading { loads.began(expecting: nil) }
        guard loads.stateApplied(preset: st.presetIndex) else {
            append("Ignored an older answer: preset \(st.presetIndex + 1), while another one loads")
            return false
        }
        let loaded = loads.scope != scope
        if loaded { abandonTempo(); live.gestures.reset(); live.edits.loaded() }   // a knob held for the old preset must not be put on this one; its edits and a waiting or dragged tempo are gone
        let held = heldValues(newerThan: asked)
        state = st
        // With the tuner open the pedal has the reference set here, and an older answer must not put the field back.
        if !tunerOn, let hz = st.tunerReference.flatMap(TunerReference.reported) { tunerReference = hz }
        // An answer from before an edit doesn't take back the "unsaved" the pedal has reported since.
        dirty = st.dirty || dirty && !loaded && (asked.map(live.edits.reported(since:)) ?? false)
        liveStateApplied(presetLoad: presetLoad)
        amp = [.gain: st.gain, .level: st.level, .bass: st.bass, .mid: st.mid, .treble: st.treble]
        captureVolumeDb = st.captureVolumeDb
        captureOn = st.captureOn
        captureSlot = st.captureSlot
        captureFromLibrary = st.captureFromLibrary
        captureName = st.captureName
        gateOn = st.gateOn
        gate = st.gate   // always: a value we can't show as a percentage must not leave the last preset's on screen
        let newerTempo = asked.map { live.edits.newer("tempo", than: $0) } ?? false   // set here after the question
        if tempo23 {
            // NanOS 2.3+: fields 55 / 56 / 60 / 61; a change of ours under way keeps the tempo and mode shown.
            runTempo(tempoScreen.dump(tempo: newerTempo ? tempoScreen.tempo ?? st.tempo : st.tempo, global: st.tempoIsGlobal, externalClock: st.externalMidiClock, screenActive: st.tempoScreenActive, asked: asked, now: Date()))
        } else {
            // Field 56 is the preset's tempo buffer; a live tempo not committed yet stays on screen until a preset load.
            // The pedal plays a preset's own tempo from its load on; a read of the same preset says nothing about what plays.
            if loaded { playingTempo = nil }
            if !newerTempo { presetTempo = st.tempo.rounded(); if playingTempo == presetTempo { playingTempo = nil }; tellTempo() }
        }
        // The cab settings (level, filters, mic) only come from a refresh reply, for the slot that plays: another slot,
        // the cab switched on, or another preset makes the ones on screen stale until it answers (an assistant's cab
        // level_db step is checked only against a loaded level, review #2).
        let cabChanged = presetLoad || previous?.cabSlot != st.cabSlot || previous?.cabOn != st.cabOn || previous?.cabFromLibrary != st.cabFromLibrary
        if cabChanged { cab.known = [] }
        cab.on = st.cabOn; cab.slot = st.cabFromLibrary ? 0 : st.cabSlot; cab.fromLibrary = st.cabFromLibrary; cab.name = st.irShortName
        if let mp = st.cabMicAndPosition { cab.mic = mp.mic; cab.position = mp.position }
        // A block keeps its values on a re-read of the same preset and model; another model, or another preset, starts
        // from the defaults or the values saved for it (Electron #31). Active blocks then read their own values: on a
        // preset change saved values are dropped for them first, so a stale set never stands in for a live read.
        let presetChanged = presetLoad || loaded || previous?.presetIndex != st.presetIndex
        var toRead: [Slot] = []
        for slot in Slot.allCases {
            let fx = st.fx[slot.rawValue]
            let model = fx?.modelIdHex.flatMap { Models.byId($0, in: slot.rawValue) }
            let unknown = model == nil ? fx?.modelIdHex : nil
            if let unknown, loggedUnknown.insert("\(slot.rawValue):\(unknown)").inserted {
                append("Unknown effect id 0x\(unknown) in \(slot.rawValue) (firmware \(st.firmware ?? "?"))")
            }
            let old = blocks[slot]
            var b = old ?? Block(model: model, on: false, unknownId: unknown, preset: st.presetIndex)
            let wasOn = old?.on ?? false
            b.on = fx?.on ?? false; b.unknownId = unknown
            // A load that is done, also of the same preset: the pedal has what is stored, not what was edited or imported.
            if old == nil || loaded || old?.model?.name != model?.name || (presetChanged && b.preset != st.presetIndex) {
                b.model = model; b.reset(preset: st.presetIndex)
                restoreSavedValues(&b, slot)
            } else if !b.loaded || b.preset != st.presetIndex {
                restoreSavedValues(&b, slot)
            }
            if presetChanged, b.on, b.fromSaved {
                b.reset(preset: st.presetIndex)
                append("\(slot.title): saved values dropped for the preset load; waiting for the pedal's values")
            }
            blocks[slot] = b
            // Only effects that are on are read: reading a bypassed block crashed the Nano.
            if b.on, b.unknownId == nil, !(b.model?.params.isEmpty ?? true), presetChanged || !wasOn || !b.valuesKnown(preset: st.presetIndex) { toRead.append(slot) }
        }
        restoreHeld(held)
        reapplyExpression()
        if let asked { stateShown(asked, held: held, keepModels: keepModels) }
        await settleAssignments()
        guard let session = rawSession else { return true }
        if presetLoad || st.presetIndex != expressionPreset { Task { await readExpression() } }
        // Parameters only come from the refresh replies; ask for them on a preset load and whenever a block's model changed.
        if st.cabOn, st.cabSlot > 0, !st.cabFromLibrary, cabChanged || !cab.loaded { askForCab() }
        if !toRead.isEmpty { await session.readFXParams(toRead, replacing: presetChanged, asked: live.edits.asked()) }
        return true
    }

    private func handle(_ e: SessionEvent) async {
        switch e {
        case .metadata: break   // a list comes in through `readTheList`, where it is known what it was asked after
        // Nobody here asked, so it may be older than any edit (0): what was set here since the preset was loaded stays, and a
        // read of our own follows.
        case .state(let s):
            if case .failed = firstRead { return }   // without the lists it would pass for a synced pedal
            await applyState(s, presetLoad: false, asked: 0)
        case .dirty(let d): applyDirtyReport(d)
        case .presetChangedOnDevice(let i, let slots):
            if restore.running { restore.flags.markExternalPresetChange() }
            append("Preset changed on the pedal: \(i + 1)"); abandonTempo(); livePresetChangedOnDevice(); pedalChangedPreset(to: i); state?.footswitch = slots; endAuditionsAfterPedalPresetChange()
        case .library(let l): library = l
        case .effectReadsStopped(let stopped):
            effectReadsStopped = stopped
            append(stopped ? "Effect values are not read: an answer of the pedal never came" : "Effect values are read again")
            if stopped { toast("Effect values can’t be read now. Disconnect and connect again to read them.") }
        case .fxParams(let slot, let floats, let asked):
            guard var b = blocks[slot], b.model != nil, b.unknownId == nil else { return }
            let held = heldValues(newerThan: asked)
            b.applyRead(floats, preset: presetIndex)
            blocks[slot] = b
            saveValues(floats, slot)
            restoreHeld(held)
            live.edits.seen(asked) { $0.hasPrefix("param:\(slot.rawValue):") }
            importFXCapture?(slot, floats)
            restore.fxCapture?(slot, floats)
        case .cab(let c, let asked):
            restore.cabCapture?(c, asked)
            applyCab(c, asked: asked)
        case .tempo(let bpm):
            if tempo23 {   // the open's answer, or the pedal's own change
                let news = tempoScreen.report(bpm: bpm, now: Date())
                if news.changed { live.edits.changedOnPedal() }
                runTempo(news.actions); return
            }
            // Our own live writes echo back; only a change made on the pedal (tap on footswitch I) is news.
            guard Date().timeIntervalSince(tempoWrittenAt) > 1, tempoStep == nil, bpm.rounded() != shownTempo else { return }
            append("Tempo changed on the pedal: \(Int(bpm.rounded())) BPM")
            pedalPlays(bpm)
        case .live(let r): applyLive(r)
        case .tuner(let r): tunerReading = r
        case .tunerMode(let on): tunerOn = on; if !on { tunerMuted = false }
        case .log(let line): append(line)
        case .fence(let fid): eventFenceWaiters.removeValue(forKey: fid)?.resume(returning: true)
        case .disconnected:
            flushEventFences(ok: false)
            append("Session ended")
        }
    }

    @ObservationIgnored private var nextEventFenceId: UInt64 = 0
    @ObservationIgnored private var eventFenceWaiters: [UInt64: CheckedContinuation<Bool, Never>] = [:]
    /// Test hook: drops incoming `.fence` delivery so tests can exercise a real `drainSessionEvents` timeout or in-flight disconnect.
    @ObservationIgnored var testDropEventFence: Bool = false

    private func flushEventFences(ok: Bool) {
        let ws = Array(eventFenceWaiters.values)
        eventFenceWaiters.removeAll()
        ws.forEach { $0.resume(returning: ok) }
    }

    /// Drains all `Session.events` already yielded by `targetSession` strictly before this call (FIFO causal fence).
    /// Returns `true` ONLY when the matching `.fence(fid)` actually arrives while still connected to `targetSession`;
    /// returns `false` explicitly on disconnect or timeout so callers fail closed!
    func drainSessionEvents(for targetSession: Session, timeout: Duration = .milliseconds(500)) async -> Bool {
        guard connected, session === targetSession else { return false }
        nextEventFenceId &+= 1
        let fid = nextEventFenceId
        let dropFence = testDropEventFence
        let arrived = await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
            eventFenceWaiters[fid] = c
            if !dropFence {
                Task { await targetSession.emitEventFence(fid) }
            }
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: timeout)
                self?.eventFenceWaiters.removeValue(forKey: fid)?.resume(returning: false)
            }
        }
        return arrived && connected && session === targetSession
    }

    // MARK: presets

    /// Switches presets; with unsaved edits it asks first (`pendingPreset` drives the prompt).
    func selectPreset(_ index: Int) {
        if backup.running { toast("Wait for the pedal backup to finish."); return }
        if restore.running { toast("Wait for the pedal restore to finish."); return }
        if told(firstReadRefusal) { return }   // before the question: "unsaved" is the last connection's until then
        if positions != .known || presetsChanging { afterTheChange { self.selectPreset(index) }; return }
        guard index != presetIndex || reorder.knowledge.unknown else { return }
        settleTempoStep()   // a step or a tap that waits is an edit of this preset
        if dirtyForPrompt { pendingPreset = index; return }
        switchPreset(index)
    }
    /// The switch runs in a task of its own; its value is true once the new preset's state is applied (an assistant's
    /// select_preset and save_as wait for it).
    /// `saved`: the save it follows; not when anything was changed since.
    @discardableResult
    func switchPreset(_ index: Int, after saved: SaveResult? = nil) -> Task<Bool, Never>? {
        guard !told(firstReadRefusal), let session else { return nil }
        let seen = listSeen
        pendingPreset = nil
        if saved == nil { abandonTempo() }   // pending tempo writes belong to the old preset
        return Task {
            await changeEnds()
            guard !told(positionsRefusal(since: seen)), await stopAnyAudition("the preset switch"), !told(positionsRefusal(since: seen)), saved == nil || covers(saved!, "the preset was not changed") else { return false }
            let known = !loads.loading, load = loads.began(expecting: index); defer { finishLoad(load) }
            do { return await applyState(try await session.selectPreset(index: index), presetLoad: true) }
            catch { append("Preset change failed: \(error)"); await refused(error, load, known: known); return false }
        }
    }
    /// The pedal refused a preset change and still has the preset on screen: nothing was loaded, so its edits and values stay, and an
    /// ordinary read follows. `known`: no other load was open before this one. Otherwise `finishLoad` finds out.
    private func refused(_ error: any Error, _ load: Int, known: Bool) async {
        guard let no = error as? PresetRefused else { return }
        toast("\(no)")
        guard known, loads.load == load, let now = state?.presetIndex, no.reported == now else { return }
        if no.dirty == true { dirty = true }
        loads.cancelPreservingCurrent(load)
        await refreshState()
    }
    /// For a backup or a restore, after a refusal: why no other preset change may go out, nil when there is nothing to lose. Unsaved
    /// edits are latched (`dirty`) at once. When it can't be read whether there are any, that counts as if there were.
    func unsavedAfterRefusal(_ no: PresetRefused, session: Session, timeout: TimeInterval) async -> (code: String, reason: String)? {
        var unsaved = no.dirty
        if unsaved == nil { unsaved = (try? await session.statesFromNow(timeout: timeout))?.contains(where: \.dirty) }
        if unsaved == false { return nil }
        dirty = true
        return unsaved == true ? ("dirty", "That preset has unsaved edits, which were left alone.")
            : ("state_unconfirmed", "Whether that preset has unsaved edits could not be read, so no other preset was loaded.")
    }
    /// A footswitch (or MIDI) loaded another preset: the session asks for its state. If that answer is lost, ask again.
    private func pedalChangedPreset(to index: Int) {
        finishLoad(loads.began(expecting: index), after: 1)
    }
    /// A load that is over, or should be. When its state never came, the editor doesn't know which preset the pedal is
    /// on: it asks again (five times at most), and until a read is in, edits and an assistant's calls wait (PresetLoads).
    func finishLoad(_ load: Int, after seconds: Double = 0) {
        Task {
            try? await Task.sleep(for: .seconds(seconds))
            for _ in 0..<5 {
                guard loads.ended(load), rawSession != nil else { return }
                await refreshState()
                guard loads.loading else { return }
                try? await Task.sleep(for: .seconds(1))
            }
            if loads.load == load { reorder.knowledge.readFailed() }
        }
    }
    /// An assignment waiting on the "save changes?" prompt (the pedal drops unsaved edits on an assignment).
    struct PendingAssignment: Equatable { var slot: FootswitchSlot; var index: Int; var sound: Sound }
    var pendingAssignment: PendingAssignment?
    /// Footswitch assignment from the UI: with unsaved edits it asks first, like a preset switch.
    func requestAssignment(_ slot: FootswitchSlot, index: Int) {
        if let why = presetListRefusal { toast(why); return }
        settleTempoStep()
        if dirtyForPrompt { pendingAssignment = PendingAssignment(slot: slot, index: index, sound: currentSound); return }
        Task { await assignFootswitch(slot, index: index) }
    }
    /// The prompt's answer: "save" saves first, "discard" assigns anyway, anything else cancels.
    func resolveAssignment(_ choice: String) {
        guard let p = pendingAssignment else { return }
        pendingAssignment = nil
        lastAssignmentChoice = choice
        switch choice {
        case "save": assignmentTask = Task {
            guard let saved = await savedFirst(p.sound, "nothing was assigned") else { return false }
            return await assignFootswitch(p.slot, index: p.index, after: saved)
        }
        case "discard": assignmentTask = Task { await assignFootswitch(p.slot, index: p.index) }
        default: assignmentTask = nil
        }
    }
    /// Puts preset `index` on footswitch `slot` (type 29 with field 4 = −1, PROTOCOL-NOTES §10). The pedal reloads
    /// the current preset as stored, dropping unsaved edits (seen in the phone trace), so callers ask first
    /// (`requestAssignment`). Only from an explicit user action. True once the pedal took it.
    @discardableResult
    func assignFootswitch(_ slot: FootswitchSlot, index: Int, after saved: SaveResult? = nil) async -> Bool {
        if let why = await beginByTheList("the footswitch assignment") { toast(why); return false }
        guard let session, saved == nil || covers(saved!, "nothing was assigned") else { return false }
        abandonTempo()   // the pedal reloads the preset
        let load = loads.began(expecting: nil); defer { finishLoad(load) }
        assignmentUnconfirmed = false; assignments = .underWay
        do {
            let st = try await session.assignFootswitch(slot: slot, presetIndex: index)
            await applyState(st, presetLoad: true)
            if self.session === session { assignments = .unknown; await settleAssignments() }   // an earlier one may be open still
            guard st.footswitch[slot] == index else {
                append("Footswitch \(slot.label) has preset \(st.footswitch[slot] + 1), not \(index + 1)"); toast("The pedal didn’t take the footswitch assignment.")
                return false
            }
            append("Assigned preset \(index + 1) to footswitch \(slot.label)")
            toast("Preset \(index + 1) on footswitch \(slot.label)")
            return true
        } catch {
            assignmentUnconfirmed = true
            if self.session === session { assignments = .unknown }   // a new connection has read them
            append("Footswitch assignment not confirmed: \(error)")
            toast("The footswitch assignment could not be confirmed. Check the footswitches before you try again.")
            return false
        }
    }
    /// "Assign…" popover target (from a footswitch cell's menu).
    var footswitchPicker: FootswitchSlot? = nil

    /// Throws away the live edits: re-selecting the current slot makes the pedal reload the preset as saved
    /// (the delete flow in the Electron app relies on the same reload). Only from an explicit user action.
    var discardRequested = false
    /// True once the pedal reloaded the preset.
    @discardableResult
    func discardEdits() async -> Bool {
        guard !told(firstReadRefusal), let session, state != nil, !refuseIfPresetUnknown() else { return false }
        let list = firstRead.number
        guard await stopAnyAudition("Discard"), !told(firstReadRefusal(since: list)) else { return false }
        abandonTempo()
        let index = presetIndex
        let known = !loads.loading, load = loads.began(expecting: index); defer { finishLoad(load) }
        do {
            let st = try await session.selectPreset(index: index)
            guard await applyState(st, presetLoad: true) else { return false }
            append("Discarded the edits to preset \(index + 1)")
            toast("Edits discarded; preset \(index + 1) reloaded")
            return true
        } catch { append("Discard failed: \(error)"); await refused(error, load, known: known); return false }
    }
    /// The question's "Save and switch".
    func saveAndSwitch(_ index: Int) {
        if told(firstReadRefusal) { return }
        let sound = promptSound ?? currentSound
        Task {
            if let saved = await savedFirst(sound, "the preset was not changed") { switchPreset(index, after: saved) } else { pendingPreset = nil }
        }
    }
    /// Writes the live state into another preset slot under `name`, then switches to it. The original keeps
    /// its saved state (the pedal drops the unsaved edits on the switch). Only ever from an explicit user action.
    /// Returns why it wasn't saved, or nil. The editor stays when anything was changed after the save went out.
    func saveAs(index: Int, name: String) async -> String? {
        if backup.running { return "A pedal backup is in progress. Wait for it to finish." }
        if restore.running { return "A pedal restore is in progress. Wait for it to finish." }
        if let why = firstReadRefusal { return why }
        let sound = (saveAsOpen ? saveAsSound : nil) ?? currentSound
        if !reorder.knowledge.allowsCurrentPresetActions { return PresetKnowledge.message }
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        if trimmed.count < 4 { return "Preset name must have at least 4 characters." }
        if trimmed.utf8.count > 64 { return "Preset name is too long." }
        if saving { return Self.saveRunning }
        saving = true; defer { saving = false }
        if let why = await beginByTheList("Save as") { return why }
        // From here an assistant's call ends with what becomes of the save, also when the sheet is closed or the link goes.
        if agentWait?.kind == .saveAs { agentWait?.confirmed = true }
        let saved = await sendSave(sound, to: index, name: trimmed, seen: listSeen)
        guard saved.ok else {
            let forAgent = agentWait?.kind == .saveAs
            if forAgent || session == nil || !connected { toast(saved.text) }   // the sheet closes with the call, or has closed with the link
            if forAgent { resolveAgent(.saveAs, .failed(saved.text)) }
            return saved.text
        }
        append("Saved the live state as preset \(index + 1) \"\(trimmed)\"")
        let told = "Saved as preset \(index + 1), \(trimmed)."
        let stay = !stillOn(sound) ? " The pedal went to another preset meanwhile, so the editor stays there."
            : live.edits.sequence != saved.sequence ? " What you changed after that is not in it, so the editor stays on preset \(sound.preset + 1)." : ""
        toast(told + stay)
        let switching = stay.isEmpty ? switchPreset(index, after: saved) : nil
        // An assistant's save_as: its call answers once the pedal is on the new preset (so the next call reads that
        // one), and the sheet is closed first so a queued call doesn't find it open (review #4).
        if agentWait?.kind == .saveAs {
            saveAsOpen = false
            _ = await switching?.value
            resolveAgent(.saveAs, .saved(index + 1, trimmed))
        }
        return nil
    }

    /// Empties a preset slot on the pedal (type 50, PROTOCOL-NOTES §9). Confirmed by the user in a sheet first.
    func deletePreset(index: Int) async -> String? {
        if backup.running { return "A pedal backup is in progress. Wait for it to finish." }
        if restore.running { return "A pedal restore is in progress. Wait for it to finish." }
        let seen = listSeen
        if let why = await beginByTheList("Delete") { return why }
        guard let session else { return "Not connected" }
        if index == presetIndex { await tempoLands() }
        if let why = presetListRefusal(since: seen) { return why }   // that took a moment
        let change = changeBegins(); usage = nil
        let lost = index == presetIndex && live.edits.open("tempo"), load = index == presetIndex ? shiftBegins() : nil
        do {
            let answer: Bool?
            do { answer = try await session.deletePreset(index: index) } catch TransportError.otherAnswer { answer = nil }   // the list decides
            if answer == false {
                changeUnsure(change)
                let why = "The pedal refused to delete preset \(index + 1)."
                if let load { _ = await shiftEnds(load) }
                return why + (lost ? Self.tempoDropped : "")
            }
            let listed = await readTheList()   // free again only when the list says so
            let deleted = answer == true || listed && self.session === session && presetIsEmpty(index)
            if let load { _ = await shiftEnds(load) }
            guard deleted else {
                return notConfirmed(session, "that preset \(index + 1) was deleted", TransportError.otherAnswer) + (lost ? Self.tempoDropped : "")
            }
            append("Deleted preset \(index + 1)")
            toast("Preset \(index + 1) deleted" + (listed ? "." : ", but the preset list could not be read after it. Press Try again."))
            return nil
        } catch {
            let why = notConfirmed(session, "that preset \(index + 1) was deleted", error)
            changeUnsure(change); if let load { _ = await shiftEnds(load) }
            return why + (lost ? Self.tempoDropped : "")
        }
    }
    private static let tempoDropped = " The tempo you had just set was not kept."

    func rename(_ name: String) async -> String? {
        if backup.running { return "A pedal backup is in progress. Wait for it to finish." }
        if restore.running { return "A pedal restore is in progress. Wait for it to finish." }
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        if trimmed.count < 4 { return "Preset name must have at least 4 characters." }
        if trimmed.utf8.count > 64 { return "Preset name is too long." }
        if let why = await beginByTheList("Rename") { return why }
        guard let session, let st = state else { return "Not connected" }
        if presetIsEmpty(st.presetIndex) { usage = nil }   // a preset the scan left out
        let change = changeBegins()
        do {
            guard try await session.rename(index: st.presetIndex, name: trimmed) else { changeUnsure(change); return "The pedal refused the new name." }
            changeConfirmed(change, preset: st.presetIndex, name: trimmed)
        } catch TransportError.otherAnswer {
            guard await listShows(session, { storedName(st.presetIndex) == trimmed }) else {
                return notConfirmed(session, "the new name of preset \(st.presetIndex + 1)", TransportError.otherAnswer)
            }
        } catch { changeUnsure(change, preset: st.presetIndex); return notConfirmed(session, "the new name of preset \(st.presetIndex + 1)", error) }
        resolveAgent(.rename, .renamed(st.presetIndex + 1, trimmed))
        return nil
    }
    /// Re-reads everything from the pedal (names and the current state), like the initial sync. Read-only.
    func refresh() {
        if backup.running { toast("Wait for the pedal backup to finish."); return }
        if restore.running { toast("Wait for the pedal restore to finish."); return }
        if case .failed = firstRead { readFirstAgain(); return }
        guard session != nil else { return }   // it is being read for the first time
        toast("Reading presets and captures from the pedal")
        if positions == .unknown { positions = .changing }   // right away: "Try again" goes, and a second click waits for this one
        else if presetsChanging { afterTheChange { self.refresh() }; return }
        Task {
            var now: StateDump?, asked = 0
            guard await readTheList({ asked = self.live.edits.asked(); let (m, s) = try await $0.readAll(); now = s; return m }), let now else {
                toast(positions == .known ? "Refresh failed. The names and the sound shown are the ones read before." : Self.positionsUnknown)
                return
            }
            library = nil; await applyState(now, presetLoad: true, reload: false, asked: asked)
        }
    }
    /// ⌘↑ / ⌘↓: the neighbouring preset (asks first when there are unsaved edits).
    func stepPreset(_ delta: Int) {
        guard state != nil else { return }
        if presetsChanging { afterTheChange { self.stepPreset(delta) }; return }   // the neighbours of the number it has then
        if refuseIfPresetUnknown() { return }
        selectPreset(max(0, min(max(64, presetNames.count) - 1, presetIndex + delta)))
    }

    func requestState() { guard rawSession != nil else { return }; Task { await refreshState() } }
    /// Reads the current state and applies it (no preset load); returns when it has, false when no answer came or it
    /// could not be used.
    @discardableResult
    func refreshState(timeout: TimeInterval = 5) async -> Bool {
        let asked = live.edits.asked()
        guard let session = rawSession, let s = try? await session.requestState(timeout: timeout) else { return false }
        return await applyState(s, presetLoad: false, asked: asked)
    }

    // MARK: firmware compatibility

    /// After a sync: a firmware newer than `Compatibility.testedFirmware` gets a one-time banner per version
    /// (remembered in `ui.firmwareWarned`; in memory only in demo mode). Older, equal or unreadable: nothing.
    func checkFirmware(_ firmware: String?) {
        let key = Self.firmwareWarnedKey
        let last = demo ? demoFirmwareWarned : UserDefaults.standard.string(forKey: key)
        guard Compatibility.shouldWarn(firmware: firmware, lastWarned: last), let core = firmware.flatMap(Compatibility.core) else { return }
        if demo { demoFirmwareWarned = core } else { UserDefaults.standard.set(core, forKey: key) }
        firmwareNotice = Compatibility.newerFirmwareNotice
        append("Firmware \(firmware ?? "?") is newer than the tested \(Compatibility.testedFirmware)")
    }

    // MARK: tempo (type 145, PROTOCOL-NOTES §11)

    // Firmware < 2.3: 1.2.3's frames, timing and 30–300 range, unchanged (whole BPM). 2.3+: the tempo screen below.

    private func tellTempo() { if let v = shownTempo { onPresetTempo?(Int(v.rounded())) } }
    /// Before 2.3: the pedal plays this now, whatever the preset has.
    func pedalPlays(_ bpm: Double) {
        let v = bpm.rounded()
        playingTempo = v == presetTempo ? nil : v
        tellTempo()
    }
    /// `live`: the pedal plays the tempo and the preset stays clean (a trainer step). Not live: written into
    /// the preset too, which marks it edited; Save keeps it. On 2.3+ both go through the tempo screen (live: written,
    /// closed later; not live: written and closed at once).
    func setTempo(_ bpm: Double, live: Bool) {
        guard firstReadRefusal == nil || mayEdit() else { return }
        guard live && !tempo23 ? !loads.loading : mayEdit() else { return }   // a trainer's step in a load: the next one plays again
        if tempo23 { changeTempo(live ? tempoScreen.live(bpm, now: Date()) : tempoScreen.commit(bpm, now: Date())); return }
        let v = Double(max(30, min(300, Int(bpm.rounded()))))
        if !live { presetTempo = v }
        pedalPlays(v)
        guard let session else { return }
        tempoWrittenAt = Date()
        if live { Task { await session.setTempo(bpm: v, live: true) } } else { editWrite("tempo") { await $0.setTempo(bpm: v, live: false) }; dropTempoStep() }
    }
    /// What was typed into a tempo field. Only that is sent, and only to the preset it was typed for; Return in a field
    /// nobody typed into just lets a step go into the preset. The preset's own tempo is sent when the pedal plays another.
    func typedTempo(_ entry: KnobEntry?) {
        guard let typed = entry?.submitted(in: loads.scope) else { if !tempo23 { settleTempoStep() }; return }
        let v = tempo23 ? TypedNumber.commitDecimal(typed, range: Tempo23.range) : TypedNumber.commit(typed, range: 30...300).map(Double.init)
        guard let v, !tempoLocked, !hasTempo(v) else { return }
        setTempo(v, live: false)
    }
    /// The preset has this tempo, the pedal has confirmed nothing else, and plays it.
    func hasTempo(_ v: Double) -> Bool { !loads.loading && v == presetTempo && playingTempo == nil && !live.edits.open("tempo") }
    /// Plays `bpm` now; it goes into the preset later (`settleTempoStep`) and counts as an edit from here on.
    private func stepTempo(_ bpm: Double) {
        guard mayEdit() else { return }
        presetTempo = Double(max(30, min(300, Int(bpm.rounded()))))
        setTempo(bpm, live: true)
        guard session != nil, let v = presetTempo else { return }
        let edit = live.edits.began("tempo")
        dropTempoStep()
        tempoStep = (v, edit)
    }
    /// It plays already, or the trainer has gone on from it: that isn't interrupted.
    func settleTempoStep() {
        guard let step = tempoStep else { return }
        let play = playingTempo == nil
        tempoWrittenAt = Date()
        editWrite("tempo") { await $0.setTempo(bpm: step.bpm, live: false, play: play) }
        dropTempoStep()
    }
    private func dropTempoStep() {
        tempoCommit?.cancel(); tempoCommit = nil
        if let step = tempoStep { live.edits.cancelled(step.edit); tempoStep = nil }
    }
    /// Save: what is still settling goes out now. On 2.3+ the screen closes too.
    func settleTempo() {
        if !tempo23 { settleTempoStep() } else if tempoScreen.phase != .closed { runTempo(tempoScreen.flush(now: Date())) }
    }
    /// Before the delete of the loaded preset: what was set has gone out to it, the screen's close included (2.3+). When the link
    /// is stuck it goes on after a moment, and the edit stays open.
    private func tempoLands() async {
        let end = Date() + 2
        repeat { settleTempo(); if !live.edits.waiting("tempo"), !tempoBusy { return }; try? await Task.sleep(for: .milliseconds(10)) } while connected && Date() < end
    }
    /// 2.3+: the tempo screen still has something to send.
    var tempoBusy: Bool { tempo23 && (tempoPump != nil || tempoScreen.phase != .closed) }
    /// The tempo on screen is the user's and not yet what a state read would say.
    var tempoIsOurs: Bool { tempo23 ? tempoScreen.busy(now: Date()) : tempoStep != nil }
    /// A step, a tap or a metronome change: live now, committed into the preset once it has settled for `settle` s
    /// (2.3+: the screen closes then).
    func nudgeTempo(_ bpm: Double, settle: Double = Tempo23.settleStep) {
        guard firstReadRefusal == nil || mayEdit() else { return }
        if tempo23 {
            guard mayEdit() else { return }
            changeTempo(tempoScreen.live(bpm, now: Date())); runTempo(tempoScreen.closeSoon(after: settle)); return
        }
        stepTempo(bpm)
        guard tempoStep != nil else { return }
        tempoCommit = Task { [weak self] in
            try? await Task.sleep(for: .seconds(settle))
            if !Task.isCancelled { self?.settleTempoStep() }
        }
    }
    /// A drag on the Tempo label: live while it moves; at the end 2.2.1 commits at once and 2.3+ closes the screen
    /// after the step delay (Electron: tempoCommitSoon(COMMIT_STEP)).
    func dragTempo(_ bpm: Double) {
        guard firstReadRefusal == nil || mayEdit() else { return }
        if tempo23 { tempoScreen.dragging = true; setTempo(bpm, live: true) } else { stepTempo(bpm) }
    }
    func endTempoDrag() {
        guard firstReadRefusal == nil || mayEdit() else { return }
        if tempo23 { tempoScreen.dragging = false; runTempo(tempoScreen.closeSoon(after: Tempo23.settleStep)) }
        else { settleTempoStep() }
    }
    /// The inspector's Tap (and the Pedal tab's): each tap plays the new tempo; it is committed when the taps stop.
    /// On 2.3+ the exact tapped tempo goes out (one decimal kept, as Electron's).
    func tapTempo() {
        guard !tempoLocked else { return }
        if tempo23 { if let v = tempoTaps.tapExact() { nudgeTempo(v, settle: Tempo23.settleTap) } }
        else if let v = tempoTaps.tap() { nudgeTempo(Double(v), settle: Tempo23.settleTap) }
    }

    // MARK: NanOS 2.3+ tempo screen and pedal metronome (DECISIONS #41, #42)

    /// Connected to a pedal on firmware 2.3 or newer: the tempo screen, 40–240 BPM, the Global | Preset switch and the
    /// metronome window's Pedal tab.
    var tempo23: Bool { connected && Tempo23.applies(firmware: state?.firmware) }
    /// An external MIDI clock sets the tempo (state field 61): the tempo and the mode are read-only.
    var tempoLocked: Bool { tempo23 && tempoScreen.externalClock }
    /// The tempo field's range: the pedal's on 2.3+, 1.2.3's 30–300 before.
    var tempoRange: ClosedRange<Double> { tempo23 ? Tempo23.range : Tempo.range }
    /// The pedal's Global | Preset switch (Global: one tempo for all presets).
    var tempoIsGlobal: Bool { tempoScreen.global }
    func setTempoMode(global: Bool) { guard tempo23, mayEdit() else { return }; changeTempo(tempoScreen.setMode(global: global, now: Date())) }

    /// A Pedal-tab control: the editor's copy changes and goes to the pedal whole. One click at a time: switching the
    /// pedal metronome on stops this computer's.
    func setPedalMetronome(_ m: PedalMetronome) {
        guard firstReadRefusal == nil || mayEdit() else { return }
        let m = m.normalized, switchedOn = pedalMetronome.muted && !m.muted
        pedalMetronome = m
        if !demo { UserDefaults.standard.set(m.encoded, forKey: Self.pedalMetronomeKey) }
        if switchedOn, let metro = metronome, metro.running { metro.stop() }
        if tempo23 { changeTempo(tempoScreen.setMetronome(m, now: Date())) }
    }
    func togglePedalMetronome() { var m = pedalMetronome; m.muted.toggle(); setPedalMetronome(m) }
    /// The metronome window's Pedal tab shows (or not): while it does the screen stays open; leaving it closes.
    func setPedalTabShown(_ shown: Bool) {
        guard tempo23 && session != nil || !shown else { return }
        runTempo(tempoScreen.setHeld(shown, now: Date()))
    }

    /// The same for a change the user made: an edit until the frame that carries it has gone out.
    private func changeTempo(_ actions: [TempoScreen.Action]) {
        if tempoScreen.pending || actions.contains(where: { if case .write(let b, let l) = $0 { TempoScreen.sets(b, label: l) } else { false } }) {
            let edit = live.edits.began("tempo")
            if let old = tempoEdit { live.edits.cancelled(old) }
            tempoEdit = edit
        }
        runTempo(actions)
    }
    /// Runs what the tempo screen asks for: writes in order, its timers, state reads.
    private func runTempo(_ actions: [TempoScreen.Action]) {
        for a in actions {
            switch a {
            case .write(let bytes, let label): tempoWrite(bytes, label: label)
            case .start(let t, let s):
                tempoTimers[t]?.cancel()
                tempoTimers[t] = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(s))
                    guard !Task.isCancelled, let self else { return }
                    self.tempoTimers[t] = nil
                    self.runTempo(self.tempoScreen.fired(t, now: Date()))
                }
            case .cancel(let t): tempoTimers[t]?.cancel(); tempoTimers[t] = nil
            case .reread: requestState()
            case .log(let line): append(line)
            case .opened: let w = tempoOpenWaiters; tempoOpenWaiters = []; w.forEach { $0.resume() }
            }
        }
        syncTempo()
    }
    /// The tempo shown follows the screen's (2.3+).
    private func syncTempo() {
        guard tempo23, let v = tempoScreen.tempo, v != presetTempo else { return }
        presetTempo = v
        onPresetTempo?(Int(v.rounded()))
    }
    /// One writer for the screen's frames, so they reach the pedal in the order the sequence made them.
    private func tempoWrite(_ bytes: [UInt8], label: String) {
        var edit: EditRecords.Token?
        if TempoScreen.sets(bytes, label: label) { edit = tempoEdit; tempoEdit = nil }
        tempoOutbox.append((bytes, label, edit))
        guard tempoPump == nil else { return }
        tempoPump = Task { [weak self] in await self?.drainTempoWrites() }
    }
    private func drainTempoWrites() async {
        while !tempoOutbox.isEmpty {
            let w = tempoOutbox.removeFirst()
            guard let session else { tempoOutbox.removeAll(); break }
            let ok = await session.send(w.bytes, label: w.label)
            if w.bytes == Writes.tempoScreenClose {
                runTempo(tempoScreen.closeDone(ok, at: live.edits.asked(), loading: loads.loading))
                continue
            }
            if ok { if let e = w.edit { live.edits.ended(e, ok: true, at: Date()) }; continue }
            // The frame that opens the screen counts too: without it the next one only opens it, and its tempo is lost.
            let lost = [w.edit, tempoEdit].compactMap { $0 } + tempoOutbox.compactMap(\.edit)
            tempoEdit = nil; tempoOutbox = []
            runTempo(tempoScreen.writeFailed())
            if lost.map({ live.edits.ended($0, ok: false, at: Date()) }).contains(true) { editFailed("tempo") }
        }
        tempoPump = nil
    }
    /// The pending write goes out and the screen closes (waiting for the open's answer if needed).
    func flushTempo() async {
        guard tempo23 else { return }
        let opening = tempoScreen.phase == .opening
        runTempo(tempoScreen.flush(now: Date()))
        if opening, tempoScreen.phase == .opening { await withCheckedContinuation { tempoOpenWaiters.append($0) } }
        while let p = tempoPump { await p.value }
    }
    /// A load, also of the same preset: a tempo that waits or is being dragged belongs to the sound before it (no state read:
    /// the load reads it anyway).
    func abandonTempo() {
        if tempo23 { runTempo(tempoScreen.abandon(now: Date())) } else { dropTempoStep() }
        if let e = tempoEdit { live.edits.cancelled(e); tempoEdit = nil }
    }
    /// A new connection or a disconnect: the screen is closed, nothing pending.
    private func resetTempoScreen() {
        tempoTimers.values.forEach { $0.cancel() }; tempoTimers = [:]
        tempoOutbox = []; tempoEdit = nil
        tempoScreen.reset(); tempoScreen.metronome = pedalMetronome
        let w = tempoOpenWaiters; tempoOpenWaiters = []; w.forEach { $0.resume() }
    }

    /// Two-way sync with the metronome (Settings → Metronome → Follow the preset tempo), one click at a time with the
    /// pedal's metronome, and the window's Pedal tab (2.3+).
    func attach(_ metro: Metronome) {
        metronome = metro
        metro.editScope = { [weak self] in self?.loads.scope ?? 0 }
        metro.presetLinked = { [weak self] in self?.connected == true && self?.presetTempo != nil }
        metro.onTempoChanged = { [weak self, weak metro] v, commit in
            guard let self, self.session != nil, metro?.tempoFollowsPreset == true else { return }
            if commit { self.nudgeTempo(Double(v), settle: Tempo23.settleMetronome) }
            else if self.loads.loading { return }
            else if self.tempo23 { self.changeTempo(self.tempoScreen.live(Double(v), now: Date())); self.runTempo(self.tempoScreen.closeSoon(after: Tempo23.settleMetronome)) }   // a trainer step
            else { self.setTempo(Double(v), live: true) }
        }
        onPresetTempo = { [weak metro] v in metro?.adopt(presetTempo: v) }
        metro.pedalTabAvailable = { [weak self] in self?.tempo23 == true }
        metro.onPedalTabShown = { [weak self] shown in self?.setPedalTabShown(shown) }
        // Starting this computer's metronome mutes the pedal's, if the editor's copy says it is on.
        metro.onStart = { [weak self] in
            guard let self, self.tempo23, !self.pedalMetronome.muted else { return }
            var m = self.pedalMetronome; m.muted = true; self.setPedalMetronome(m)
        }
        // The metronome's sample messages (a picked sample trimmed or refused, a stored one missing at launch).
        metro.setReporter { [weak self] line, toast in self?.append(line); if let toast { self?.toast(toast) } }
    }

    // MARK: live edits
    // Knob writes go out while dragging (the session coalesces same-key writes while the link is busy), so the
    // pedal follows the knob instead of jumping on release. `commit` only marks the end of a gesture.

    // Every edit asks `mayEdit` before it changes anything on screen. Its write goes through `editWrite` (the in-flight guard for the prompts) and knobs through `noteGesture`
    // (reports for a control being dragged wait): PedalStore+Live.swift.
    func setAmp(_ knob: AmpKnob, _ value: Int, commit: Bool) {
        guard mayEdit() else { return }
        amp[knob] = value
        guard session != nil else { return }
        noteGesture("amp:\(knob.rawValue)", commit: commit); editWrite("amp:\(knob.rawValue)") { await $0.setAmp(knob, value) }
    }
    func setCaptureVolume(_ db: Double, commit: Bool) {
        guard mayEdit() else { return }
        captureVolumeDb = db
        guard session != nil else { return }
        noteGesture("capture-volume", commit: commit); editWrite("capture-volume") { await $0.setCaptureVolume(db: db) }
    }
    func setCapture(slot: Int) {
        guard mayEdit() else { return }
        captureOn = true; captureSlot = slot; captureName = metadata?.captureNames[slot - 1] ?? ""
        editWrite("captureSlot") { await $0.selectCapture(slot: slot) }
        Task { try? await Task.sleep(for: .milliseconds(300)); requestState() }
    }
    func toggleCapture() {
        guard mayEdit() else { return }
        if captureOn { captureOn = false; editWrite("captureSlot") { await $0.bypassCapture() } } else { setCapture(slot: captureSlot ?? 1) }
    }
    func setGate(on: Bool) { guard mayEdit() else { return }; gateOn = on; editWrite("switch:gate") { await $0.setGate(on: on) } }
    func setGateReduction(_ pct: Int, commit: Bool) {
        guard mayEdit() else { return }
        gate = GateReduction(percent: pct)
        guard session != nil else { return }
        noteGesture("gate-reduction", commit: commit); editWrite("gate-reduction") { await $0.setGateReduction(percent: pct) }
    }

    /// On/off works for an unknown effect too (the enable write doesn't depend on the model); only known models get
    /// their parameters re-read.
    func setFX(_ slot: Slot, on: Bool) {
        guard mayEdit(), var b = blocks[slot], b.model != nil || b.unknownId != nil else { return }
        b.on = on; blocks[slot] = b
        noteBypassClick(slot, on: on)
        let known = b.model != nil
        editWrite("switch:\(slot.rawValue)", { await $0.setFX(slot, on: on) }) { [self] in
            noteBypassSent(slot, on: on)
            if on, known { readAfterEnable(slot) }
        }
    }
    /// A new model starts from its defaults on the pedal, so those are shown (never saved values: `FXSlotState.choose`).
    /// `readBack`: read its values once it is in (when the slot is on); an assistant's apply_tone reads them itself
    /// after its parameter and on/off writes (review #3).
    func setFXModel(_ slot: Slot, _ model: ModelDef?, readBack: Bool = true) {
        guard mayEdit(), var b = blocks[slot] else { return }
        if let model {
            b.choose(model, preset: presetIndex); blocks[slot] = b
            editWrite("model:\(slot.rawValue)", { await $0.setFXModel(slot, model) }) { [self] in if readBack, b.on { readAfterEnable(slot) } }
        } else {
            b.model = nil; b.unknownId = nil; b.reset(preset: nil); let wasOn = b.on; b.on = false; blocks[slot] = b
            if wasOn { editWrite("switch:\(slot.rawValue)") { await $0.setFX(slot, on: false) } }
        }
    }
    /// `index` is the parameter's place in the UI; the write carries its wire index (Graphic 9's HPF is wire 0).
    func setFXParam(_ slot: Slot, index: Int, value: Double, commit: Bool) {
        guard mayEdit(), var b = blocks[slot], let m = b.model, index < m.params.count else { return }
        b.set(value, at: index, preset: presetIndex); blocks[slot] = b
        saveCurrentValues(slot)   // one value is now known; a saved set stays marked as saved
        guard session != nil else { return }
        let p = m.params[index], normalized = FXParams.normalized(value, meta: p.meta)
        noteGesture("fx:\(slot.rawValue):\(index)", commit: commit); editWrite("param:\(slot.rawValue):\(index)") { await $0.setFXParam(slot, index: p.wireIndex, normalized: normalized) }
    }

    // MARK: saved effect values (Electron #31)

    /// The pedal doesn't report an effect that is off, so the values last read for each pedal, preset, slot and model
    /// are kept (`FXSavedValues`, the newest 500) and shown for it, marked as saved. Display only: they never count as
    /// known and are never written back as a set. In UserDefaults (`fx.savedValues`); demo mode keeps them in memory
    /// only (the UI tests share the owner's defaults, as for the firmware warning).
    static let savedValuesKey = "fx.savedValues"
    func restoreSavedValues(_ b: inout Block, _ slot: Slot) {
        guard let model = b.model, b.unknownId == nil, let preset = state?.presetIndex else { return }
        if b.applySaved(loadedSavedValues().entry(pedal: pedalName, preset: preset, slot: slot, model: model), preset: preset) {
            append("\(slot.title) is showing saved values last read for preset \(preset + 1)")
        }
    }
    /// A full read: kept as read.
    private func saveValues(_ floats: [Float], _ slot: Slot) {
        guard let model = blocks[slot]?.model, let preset = state?.presetIndex else { return }
        var saved = loadedSavedValues(); saved.save(floats, pedal: pedalName, preset: preset, slot: slot, model: model); storeSavedValues(saved)
    }
    /// After one value changed on a set that was read or restored: the set as it now stands.
    func saveCurrentValues(_ slot: Slot) {
        guard let b = blocks[slot], let floats = b.floatsToSave else { return }
        saveValues(floats, slot)
    }
    private func loadedSavedValues() -> FXSavedValues {
        if let savedValues { return savedValues }
        let loaded = demo ? FXSavedValues() : FXSavedValues(data: UserDefaults.standard.data(forKey: Self.savedValuesKey))
        savedValues = loaded
        return loaded
    }
    /// Written at most every half second (a knob drag changes the set many times a second).
    private func storeSavedValues(_ saved: FXSavedValues) {
        savedValues = saved
        guard !demo, savedValuesWrite == nil else { return }
        savedValuesWrite = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            self?.flushSavedValues()
        }
    }
    func flushSavedValues() {
        savedValuesWrite?.cancel(); savedValuesWrite = nil
        guard !demo, let savedValues else { return }
        UserDefaults.standard.set(savedValues.encoded(), forKey: Self.savedValuesKey)
    }
    /// Turning an effect on (here or on the pedal) reads its values 250 ms later, once (upstream's `readAfterEnable`).
    func readAfterEnable(_ slot: Slot) {
        enableReads[slot]?.cancel()
        enableReads[slot] = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard let self, !Task.isCancelled else { return }
            self.enableReads[slot] = nil
            guard self.connected, let session = self.rawSession, let b = self.blocks[slot], b.on, b.unknownId == nil, !(b.model?.params.isEmpty ?? true) else { return }
            await session.readFXParams([slot], asked: self.live.edits.asked())
        }
    }

    func selectCab(slot: Int) {   // 0 = bypass
        guard mayEdit() else { return }
        if slot != cab.slot || !cab.on { cab.known = [] }   // the other cab's level and filters are still to come
        cab.on = slot > 0; cab.slot = slot; cab.name = slot > 0 ? (metadata?.irNames[slot - 1] ?? "") : cab.name
        editWrite("cabSlot") { await $0.selectCab(slot: slot) }
        Task { try? await Task.sleep(for: .milliseconds(300)); requestState() }
    }
    func refreshCab() { if cab.slot > 0 { askForCab() } }
    /// Asks for the level, the filters and the mic of the cab slot that plays (95 → 96).
    /// Asks again when no answer comes: until one has, the values stay unknown.
    func askForCab(again: Int = 2) {
        guard let session = rawSession, cab.slot > 0 else { return }
        let asked = live.edits.asked(), slot = cab.slot
        live.cabAsk = (asked, loads.load, slot)
        Task {
            await session.refreshCab(slot: slot, asked: asked)
            try? await Task.sleep(for: Session.cabReadTimeout + .milliseconds(100))
            if again > 0, live.cabAsk?.asked == asked, live.cabAsk?.load == loads.load, cab.slot == slot, !cab.loaded { askForCab(again: again - 1) }
        }
    }
    /// The answer names no slot, so it counts only for the newest question, and only while that preset and slot still play.
    private func applyCab(_ c: CabSettings, asked: Int?) {
        let ask = live.cabAsk
        guard !loads.loading, cab.on, cab.slot > 0, !cab.fromLibrary, let ask, asked ?? ask.asked == ask.asked, ask.load == loads.load, ask.slot == cab.slot else {
            append("Ignored the settings of another cab"); return
        }
        cab.libraryIndex = c.libraryIndex ?? cab.libraryIndex; cabPositionFromRecord = c.positionFromRecord; cabFullName = c.fullName; if !c.mics.isEmpty { cabMics = c.mics }
        func take(_ key: String, _ set: () -> Void) { if !live.edits.newer(key, than: ask.asked) { set() } }   // what was set here meanwhile stays
        take("mic") { if let m = c.mic { cab.mic = m }; if let p = c.position { cab.position = p } }
        take("cab:level") { cab.levelDb = c.levelDb }
        take("cab:highPass") { cab.highPassHz = c.highPassHz }
        take("cab:lowPass") { cab.lowPassHz = c.lowPassHz }
        cab.known = Set(CabValue.allCases)
        live.edits.seen(ask.asked) { $0.hasPrefix("cab:") }
        importCabCapture?(c)
    }
    func setCabLevel(_ db: Double, commit: Bool) { setCab(.level, { $0.levelDb = db }) { await $0.setCabLevel(db: db) } }
    func setCabHighPass(_ hz: Double, commit: Bool) { setCab(.highPass, { $0.highPassHz = hz }) { await $0.setCabHighPass(hz: hz) } }
    func setCabLowPass(_ hz: Double, commit: Bool) { setCab(.lowPass, { $0.lowPassHz = hz }) { await $0.setCabLowPass(hz: hz) } }
    private func setCab(_ v: CabValue, _ show: (inout CabState) -> Void, _ write: @escaping @Sendable (Session) async -> Bool) {
        guard mayEdit() else { return }
        show(&cab); cab.known.insert(v)   // known from now on, whether or not the pedal ever reported it
        editWrite(v.key, write)
    }
    func setCabMic(_ mic: String, position: Int) { _ = startCabMic(mic, position: position) }
    /// True once the pedal has taken it. False when nothing was sent (the cab's library index can't be found, or another
    /// preset or cab plays by now), with the old mic and position back on screen, or when the write failed.
    @discardableResult
    func changeCabMic(_ mic: String, position: Int) async -> Bool { await startCabMic(mic, position: position)?.value ?? false }
    private func startCabMic(_ mic: String, position: Int) -> Task<Bool, Never>? {
        guard mayEdit(), let session else { return nil }
        let old = (cab.mic, cab.position), load = loads.load, slot = cab.slot, name = cab.name
        cab.mic = mic; cab.position = position
        let edit = live.edits.began("mic")
        return Task { await sendCabMic(mic, position: position, for: (load, slot, name), old: old, edit, session) }
    }
    private func sendCabMic(_ mic: String, position: Int, for cabThen: (load: Int, slot: Int, name: String), old: (String, Int), _ edit: EditRecords.Token, _ session: Session) async -> Bool {
        let name = cabThen.name
        // The write needs the cab's index in the pedal's IR library: from the cab settings reply, else from the library list.
        var index = cab.libraryIndex
        if index == nil { index = await ensureLibrary()?.factoryIRs.first(where: { $0.name == name })?.index }
        let same = loads.load == cabThen.load && !loads.loading && cab.slot == cabThen.slot && cab.name == name
        guard let index, same else {
            live.edits.cancelled(edit)
            if same, cab.mic == mic, cab.position == position { cab.mic = old.0; cab.position = old.1 }
            if same { append("Cab mic/position ignored: the cab's library index is unknown"); toast("Couldn't find this cab in the pedal's library.") }
            else { append("Edit dropped: another preset or cab was loaded before it went out"); toast("Another preset or cab plays by now. The mic was not changed.") }
            return false
        }
        let ok = await session.setCabMic(libraryIndex: index, cabName: name, mic: mic, position: position)
        if live.edits.ended(edit, ok: ok, at: Date()) { editFailed("mic") }
        return ok
    }

    // MARK: expression pedal (types 60–63, PROTOCOL-NOTES §12)

    /// Reads the current preset's assignments. A reply for a preset that is no longer current is dropped, and one that an
    /// assignment made meanwhile is newer than.
    func readExpression() async {
        guard let session = rawSession, let index = state?.presetIndex else { return }
        if expressionPreset != index { expression = nil; expressionPreset = index }
        let asked = live.edits.asked(), load = loads.load
        do {
            let set = try await session.readExpression(index: index)
            guard state?.presetIndex == index, loads.load == load, !live.edits.newer("expression", than: asked) else { return }
            expression = set; expressionError = nil
            live.edits.seen(asked) { $0 == "expression" }
            append("Expression assignments of preset \(index + 1): " + (set.isEmpty ? "none" : describe(set)))
            reapplyExpression()   // the position the pedal already reported
        } catch {
            guard state?.presetIndex == index else { return }
            expressionError = "The pedal did not send its expression assignments."
            append("Expression assignments request failed: \(error)")
        }
    }
    /// Replaces the whole set on the pedal (one type 62). While a write is in flight only the latest set waits,
    /// so dragging a heel/toe knob sends one 62 per round trip, never a backlog. Live; Save commits (unverified).
    func setExpression(_ set: ExpressionAssignments) {
        guard mayEdit(), let index = state?.presetIndex else { return }
        expression = set; expressionPreset = index
        expressionQueued = (index, set, loads.load, (expressionQueued?.edits ?? []) + [live.edits.began("expression")])
        guard !expressionWriting else { return }
        expressionWriting = true
        Task {
            while let next = expressionQueued {
                expressionQueued = nil
                var ok = false
                if let session, loads.load == next.load, !loads.loading {
                    do {
                        ok = try await session.saveExpression(index: next.index, next.set)
                        if !ok { append("The pedal refused the expression assignments"); toast("The pedal refused the expression assignments.") }
                    } catch { append("Expression assignments write failed: \(error)") }
                } else { append("Edit dropped: another preset was loaded before it went out") }
                let failed = next.edits.map { live.edits.ended($0, ok: ok, at: Date()) }
                if failed.contains(true) { editFailed("expression") }
            }
            expressionWriting = false
        }
    }
    func clearExpression() {
        guard let set = expression, !set.isEmpty else { return }
        setExpression(ExpressionAssignments())
        toast("Expression assignments cleared. Save to keep the change.")
    }
    private func describe(_ set: ExpressionAssignments) -> String {
        (set.ranges.keys.sorted().map { t in let r = set.ranges[t]!; return "\(t.key) \(r.min)–\(r.max)\(r.inverted ? " inverted" : "")" }
         + set.bypasses.keys.sorted().map { "\($0.key) bypass \(set.bypasses[$0]!.modeKey)" }).joined(separator: ", ")
    }

    // MARK: library, tuner

    func ensureLibrary() async -> Library? {
        if let library { return library }
        guard let session else { return nil }
        do { let l = try await session.requestLibrary(); library = l; return l } catch { append("Library request failed: \(error)"); return nil }
    }
    /// From a slot cell's menu: open the library and load the picked item straight into `slot`.
    func openLibrary(_ kind: LibraryKind, into slot: Int?) { libraryTarget = slot; libraryOpen = kind }
    /// From a preset row's menu: Save as with that slot preselected.

    func pick(_ choice: SlotChoice, slot: Int) {
        slotChooser = nil
        Task { await loadPicked(choice, slot: slot) }
    }
    /// The slot chooser's \"Load into slot\" (and an assistant's confirmed load_*_into_slot): true once the pedal took it.
    @discardableResult
    func loadPicked(_ choice: SlotChoice, slot: Int) async -> Bool {
        guard let library else { return false }
        let ok: Bool
        switch choice.kind {
        case .capture:
            guard let item = (choice.factory ? library.factoryCaptures : library.userCaptures).first(where: { $0.index == choice.index }) else { return false }
            ok = await loadLibraryCapture(item, factory: choice.factory, into: slot)
        case .cab:
            guard let item = (choice.factory ? library.factoryIRs : library.userIRs).first(where: { $0.index == choice.index }) else { return false }
            ok = await loadLibraryCab(item, factory: choice.factory, into: slot)
        }
        toast(ok ? "\(choice.kind == .capture ? "Capture" : "Cab") \(choice.name) loaded into slot \(slot)" : "The pedal refused to load \(choice.name).")
        if ok { usage = nil }
        return ok
    }

    /// Walks every non-empty preset to see which capture and cab slots they use. Audible on the pedal, so only on an explicit click.
    /// True when the scan ran to the end (an assistant's get_slot_usage scan refuses otherwise). Only then, and only while the
    /// pedal it walked is still connected, is there a result: a slot that looks unused may be used by a preset it missed.
    @discardableResult
    func scanSlotUsage() async -> Bool {
        if backup.running { toast("Wait for the pedal backup to finish."); return false }
        if restore.running { toast("Wait for the pedal restore to finish."); return false }
        guard !told(firstReadRefusal), let session, state != nil, scanning == nil else { return false }
        let list = firstRead.number
        guard !told(positionsRefusal(since: listSeen)), await stopAnyAudition("the scan"), !told(firstReadRefusal(since: list)), !told(positionsRefusal(since: listSeen)), let st = state else { return false }
        let changes = listChanges, number = listNumber
        let origin = st.presetIndex
        var caps: [Int: [Int]] = [:], cabs: [Int: [Int]] = [:]
        scanning = 0; usage = nil
        let load = loads.began(expecting: origin); defer { finishLoad(load) }
        var complete = true, unsaved = false
        for i in 0..<presetNames.count where !presetIsEmpty(i) {
            do {
                let s = try await session.selectPreset(index: i)
                guard s.presetIndex == i else { if s.dirty { dirty = true }; throw TransportError.refused("the pedal is on preset \(s.presetIndex + 1)") }
                if let c = s.captureSlot { caps[c, default: []].append(i) } else if s.captureFromLibrary { caps[0, default: []].append(i) }   // 0 = straight from the library
                if s.cabFromLibrary { cabs[0, default: []].append(i) } else if s.cabSlot > 0 { cabs[s.cabSlot, default: []].append(i) }
            } catch { append("Slot scan stopped at preset \(i + 1): \(error)"); complete = false
                if let no = error as? PresetRefused, let edits = await unsavedAfterRefusal(no, session: session, timeout: 2) { append("The scan did not go back to preset \(origin + 1). \(edits.reason)"); unsaved = true }
                break
            }
            scanning = i + 1
        }
        // Edits on the preset that stayed loaded, or edits that can't be ruled out, stay: going back would drop them.
        if !unsaved, complete || !dirtyForPrompt, let back = try? await session.selectPreset(index: origin) { await applyState(back, presetLoad: true) }
        complete = complete && self.session === session && listChanges == changes && listNumber == number   // a new session per connection, there after its first read
        if complete { usage = SlotUsage(captures: caps, cabs: cabs, date: Date()) }
        scanning = nil
        append(complete ? "Slot usage scanned: \(caps.count) capture slots and \(cabs.count) cab slots in use" : "Slot usage scan incomplete")
        toast(complete ? "Slot usage scanned." : "The scan stopped early, so which presets use a slot is not known.")
        return complete
    }

    func loadLibraryCapture(_ item: LibraryCapture, factory: Bool, into slot: Int) async -> Bool {
        guard !told(firstReadRefusal), let session else { return false }
        do {
            let ok = try await session.loadLibraryCapture(slot: slot, factory: factory, index: item.index, name: item.name)
            if ok { metadata?.captureNames[slot - 1] = item.name; setCapture(slot: slot) }
            return ok
        } catch { append("Library load failed: \(error)"); return false }
    }
    func loadLibraryCab(_ item: LibraryItem, factory: Bool, into slot: Int) async -> Bool {
        guard !told(firstReadRefusal), let session else { return false }
        do {
            let ok = try await session.loadLibraryCab(slot: slot, factory: factory, index: item.index, name: item.name)
            if ok { metadata?.irNames[slot - 1] = item.name; selectCab(slot: slot) }
            return ok
        } catch { append("Library load failed: \(error)"); return false }
    }
    // MARK: session recording

    func startRecording() {
        recorder.start()
        recording = true
        append("Recording started")
        toast("Recording every packet. Click Record again to save the file.")
    }
    /// Ends the recording; the caller decides where it goes (save panel, or a path from the dev remote).
    func stopRecording() -> SessionRecording? {
        recording = false
        return recorder.stop(demo: demo, device: connected ? pedalName : nil, preset: state.map { $0.presetIndex + 1 })
    }
    func write(_ rec: SessionRecording, to url: URL) -> Bool {
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try rec.json().write(to: url, options: .atomic)
            append("Saved \(rec.events.count) packets to \(url.path)")
            toast("Saved \(rec.events.count) packets as \(url.lastPathComponent)")
            return true
        } catch { append("Saving the recording failed: \(error)"); toast("Couldn't save the recording."); return false }
    }
    /// `~/Documents/Nano Cortex Editor`; from a debug source build, the checkout's git-ignored `recordings/` folder.
    static var recordingFolder: URL {
        #if DEBUG
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        // Source builds save into the checkout's git-ignored `recordings/` folder: recordings are never committed.
        if FileManager.default.fileExists(atPath: repo.appending(path: "project.yml").path) { return repo.appending(path: "recordings") }
        #endif
        return FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appending(path: "Nano Cortex Editor")
    }

    // MARK: Cortex Cloud → pedal

    func offerSend(_ bundle: CaptureBundle) {
        guard connected else { toast("Connect your Nano Cortex first, then send \(bundle.record.name) again."); return }
        guard !uploading else { toast("A capture is already being sent."); return }
        pendingSend = bundle
        tab = .editor
    }
    func sendPending() {
        guard let bundle = pendingSend else { return }
        agentWait?.confirmed = true   // an assistant's cloud_send waits for the transfer, not the sheet
        pendingSend = nil
        Task { await send(bundle) }
    }
    /// Streams the capture into the pedal's library, refreshes the library, then offers a slot. For an assistant's
    /// cloud_send the call answers only once all of that is done (the transfer flag cleared), and no slot is offered:
    /// the assistant goes on with load_capture_into_slot, which the open offer would refuse as busy (review #1).
    func send(_ bundle: CaptureBundle) async {
        guard connected, !uploading else { resolveAgent(.send, .failed(uploading ? "A capture is already being sent." : "The editor is not connected to the pedal.")); return }
        let forAgent = agentWait?.kind == .send
        uploading = true
        let name = bundle.record.name, session = session
        defer { uploading = false; lastAction = "" }
        func done() { uploading = false; lastAction = "" }
        let reply: Messages.UploadReply
        do {
            reply = try await uploadCapture(cns: bundle.cns, record: bundle.record) { [weak self] i, n in Task { @MainActor in self?.lastAction = "Sending \(name): \(i) / \(n)" } }
        } catch { done(); toast("Sending failed: \(error)"); append("Capture upload failed: \(error)"); resolveAgent(.send, .failed("Sending failed: \(error)")); return }
        guard reply.ok else { done(); toast("The pedal refused \(name)."); append("Capture upload refused: \(reply)"); resolveAgent(.send, .failed("The pedal refused \(name).")); return }
        toast("\(name) is now in the pedal’s library.")
        append("Capture \"\(reply.name)\" stored as user capture \(reply.userIndex) (\(reply.hash.prefix(8)))")
        let lib = await ensureLibrary()
        done()
        if forAgent { resolveAgent(.send, .sent(name)); return }
        guard self.session === session else { return }   // the slot to choose would be the next pedal's
        let item = lib?.userCaptures.first { $0.hash == reply.hash } ?? lib?.userCaptures.first { $0.name == name }
        offerSlot = SlotChoice(kind: .capture, name: name, factory: false, index: item?.index ?? reply.userIndex)
    }

    func uploadCapture(cns: [UInt8], record: CaptureRecord, progress: @escaping @Sendable (Int, Int) -> Void) async throws -> Messages.UploadReply {
        guard let session else { throw TransportError.notConnected }
        let r = try await session.uploadCapture(cns: cns, record: record, progress: progress)
        library = nil
        return r
    }
    // MARK: device page

    /// Reads device info (46/47 + 91/92) and the global settings (65/66).
    func readDevice() async {
        guard let session, !deviceReading else { if session == nil { deviceError = connected ? firstReadRefusal : "Connect to the pedal to read its settings." }; return }
        deviceReading = true; deviceError = nil
        defer { deviceReading = false }
        do { deviceInfo = try await session.readDeviceInfo() } catch { append("Device info failed: \(error)") }
        do {
            let s = try await session.readDeviceSettings()
            deviceSettings = s
            if let b = s.ledBrightness { ledBrightness = b }
            if let v = s.usbVolumeDb { usbVolumeDb = Double(v) }
            applyMonitoringReport(s)
            append("Settings: LED brightness \(s.ledBrightness.map(String.init) ?? "?"), USB volume \(s.usbVolumeDb.map { String(format: "%.1f", $0) } ?? "?") dB")
        } catch {
            deviceSettings = nil
            deviceError = "The pedal didn’t send its settings (\(error))."
            append("Settings request failed: \(error)")
        }
    }

    /// Live write of LED brightness and/or USB volume. Both go in every write (as the phone app does), so nothing is
    /// sent until the settings were read. While one write waits for its 68 ack, newer values replace the queued one.
    func setDeviceSettings(brightness: Int? = nil, usbVolumeDb db: Double? = nil) {
        guard session != nil, deviceSettings != nil else { return }
        if let brightness { ledBrightness = max(0, min(255, brightness)) }
        if let db { usbVolumeDb = max(-20, min(0, (db * 2).rounded() / 2)) }
        devicePending = (ledBrightness, Float(usbVolumeDb))
        guard !deviceWriting else { return }
        deviceWriting = true
        Task {
            defer { deviceWriting = false }
            while let next = devicePending, let session {
                devicePending = nil
                do {
                    if !(try await monitor.gate.run { try await session.writeDeviceSettings(brightness: next.0, usbVolumeDb: next.1) }) { append("The pedal refused the settings write.") }
                } catch { append("Settings write failed: \(error)"); devicePending = nil; return }
            }
        }
    }

    /// Capture details without the popover (dev remote).
    func fetchCaptureInfo(slot: Int) async -> CaptureDetails? {
        guard let session else { return nil }
        do { return try await session.captureDetails(slot: slot) } catch { append("Capture details failed: \(error)"); return nil }
    }

    /// "Info…" on a capture slot (1–25): asks the pedal (17 → 18) and opens the popover on `anchor`.
    func showCaptureInfo(slot: Int, anchor: InfoAnchor) {
        guard !told(firstReadRefusal), let session else { return }
        captureInfo = nil; captureInfoError = nil; captureInfoAnchor = anchor
        Task {
            do {
                let d = try await session.captureDetails(slot: slot)
                guard captureInfoAnchor == anchor else { return }
                if d.ok { captureInfo = d } else { captureInfoError = "Slot \(Self.slotLabel(slot)) is empty." }
            } catch { captureInfoError = "The pedal didn’t answer (\(error))."; append("Capture details failed: \(error)") }
        }
    }

    /// Every "tuner on" carries the reference pitch and the card's Mute output.
    func tuner(on: Bool, muted: Bool = false) {
        guard !told(firstReadRefusal), let session else { return }
        tunerMonitoring(opening: on && !tunerOn, closing: !on && tunerOn)
        tunerOn = on; tunerMuted = on && muted; if !on { tunerReading = nil }
        let reference = Float(tunerReference)
        Task { await session.tuner(on: on, baseFrequency: reference, muted: muted) }
    }

    /// The reference pitch from the tuner card, kept to 400–480 Hz. With the tuner open it goes to the pedal at once,
    /// the mute as it is; otherwise with the next "tuner on".
    func setTunerReference(_ hz: Int) {
        let hz = TunerReference.clamp(hz)
        guard hz != tunerReference, !told(firstReadRefusal) else { return }
        tunerReference = hz
        if tunerOn { tuner(on: true, muted: tunerMuted) }
    }
}
