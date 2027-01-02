// The editing session: one transport, a serialized write queue with per-key
// coalescing (fast knob turns never back up; the pedal always gets the latest
// value next), typed-reply waiters, and a stream of parsed events for the UI.

import Foundation

public struct TunerReading: Equatable, Sendable { public var note: String; public var cents: Float; public var centered: Bool }

public enum SessionEvent: Sendable {
    case metadata(Metadata)
    case state(StateDump)
    case library(Library)
    case dirty(Bool)
    case presetChangedOnDevice(index: Int, footswitch: Footswitches)
    /// `asked`: what the question came with (`readFXParams`, `refreshCab`), so an older answer can be told from a newer one.
    case fxParams(Slot, [Float], asked: Int)
    case cab(CabSettings, asked: Int?)
    /// No effect values are read any more, for longer than an answer takes: one to a question about the state never came. Until
    /// the pedal is connected again, as a rule; `false` when they are read again after all.
    case effectReadsStopped(Bool)
    case tuner(TunerReading?)
    case tunerMode(on: Bool)
    /// The pedal's tempo changed (type 145 echo): after a live write, or on the pedal itself (tap on footswitch I).
    case tempo(Double)
    /// Something changed on the pedal itself: a knob, a bypass, the expression pedal (LiveReports.swift).
    case live(LiveReport)
    case log(String)
    /// FIFO causal barrier yielded via `emitEventFence(_:)` so callers can drain all earlier stream events.
    case fence(UInt64)
    case disconnected
}

public actor Session {
    public nonisolated let events: AsyncStream<SessionEvent>
    private let emit: AsyncStream<SessionEvent>.Continuation
    private let transport: any NanoTransport
    private let tap: PacketTap?
    private var reader: Task<Void, Never>?
    private var reassembler = Frame.Reassembler()
    public private(set) var connected = false

    // Write queue
    private struct Job { var key: String?; var label: String; var bytes: [UInt8]; var waiters: [CheckedContinuation<Bool, Never>]; var request: UInt64? = nil; var assistant = false; var expectedGeneration: UInt64? = nil; var gateToken: UInt64? = nil }
    private var queue: [Job] = []
    /// Incremented on every preset load (device or editor) and disconnect so preset-scoped bulk edits
    /// (such as preset import) can never leak onto another preset even if its state dump arrives early.
    private var presetGeneration: UInt64 = 0
    public var currentPresetGeneration: UInt64 { presetGeneration }
    /// Lock-protected synchronous cancellation handle for the currently in-flight gated write so
    /// closing the write gate cancels `writeTask` (and `BluetoothTransport.PendingWrite`) SYNCHRONOUSLY
    /// on the caller's thread with ZERO actor hop and ZERO race between `Task.init` and registration!
    private final class ActiveGatedFlightBox: @unchecked Sendable {
        private let lock = NSLock()
        private var nextId: UInt64 = 0
        private var activeId: UInt64 = 0
        private var registered = false
        private var readyWaiter: CheckedContinuation<Void, Never>?
        private var token: UInt64?
        private var task: Task<Void, Error>?

        func prepareFlight() -> UInt64 {
            lock.withLock {
                nextId &+= 1
                if nextId == 0 { nextId = 1 }
                activeId = nextId
                registered = false
                readyWaiter = nil
                token = nil
                task = nil
                return nextId
            }
        }

        func awaitRegistered(flightId: UInt64, _ c: CheckedContinuation<Void, Never>) {
            let resumeNow: Bool = lock.withLock {
                if activeId != flightId || registered {
                    return true
                }
                readyWaiter = c
                return false
            }
            if resumeNow { c.resume() }
        }

        func register(flightId: UInt64, token: UInt64, task: Task<Void, Error>, gate: (@Sendable () -> Bool)?) {
            let result: (shouldCancel: Bool, waiter: CheckedContinuation<Void, Never>?) = lock.withLock {
                guard activeId == flightId else { return (false, nil) }
                let closed = (gate != nil && gate!() == false)
                if !closed {
                    self.token = token
                    self.task = task
                }
                registered = true
                let w = readyWaiter
                readyWaiter = nil
                return (closed, w)
            }
            if result.shouldCancel {
                task.cancel()
            }
            result.waiter?.resume()
        }

        func clear(flightId: UInt64) {
            let waiter: CheckedContinuation<Void, Never>? = lock.withLock {
                guard activeId == flightId else { return nil }
                token = nil
                task = nil
                registered = true
                let w = readyWaiter
                readyWaiter = nil
                return w
            }
            waiter?.resume()
        }

        func cancelSync(token: UInt64) {
            let toCancel: Task<Void, Error>? = lock.withLock {
                guard self.token == token else { return nil }
                return self.task
            }
            toCancel?.cancel()
        }
    }
    private let activeGatedFlight = ActiveGatedFlightBox()
    /// The write currently awaiting `transport.write(...)`, so a preset switch, timeout, scoped restore abort,
    /// or disconnect can cancel a held write at the last cancellable transport boundary before it hits the radio.
    /// (A BLE GATT packet already submitted to CoreBluetooth is tracked via `TransportError.cancelledAfterSubmission`.)
    private var inFlightWrite: (task: Task<Void, Error>, isPresetScoped: Bool, isGated: Bool, isMonitoringWrite: Bool, request: UInt64?, gateToken: UInt64?)?
    /// What waits to go out, in order (for the tests).
    var waiting: [String] { queue.map(\.label) }
    private var pumping = false
    /// Messages that change the loaded preset: knobs, slots, on/off, expression, cab, effects, tempo.
    private static let presetEdits: Set<UInt32> = [26, 28, 31, 62, 94, 99, 136, 145]
    /// The preset changed on the pedal and its state hasn't been read yet: edits made until then were meant for the old one.
    private var presetUnread = false
    /// Preset edits that never went out since connecting: dropped by a preset change on the pedal, or a failed write.
    public private(set) var unsentEdits = 0
    /// An assistant's edits that were still waiting when the user set the same control: the newer value went out instead.
    public private(set) var replacedEdits = 0
    /// Both at once, for whoever wants to know what became of the edits made since.
    public struct EditLosses: Equatable, Sendable { public var unsent = 0, replaced = 0; public init() {} }
    public var editLosses: EditLosses { var l = EditLosses(); l.unsent = unsentEdits; l.replaced = replacedEdits; return l }
    /// True in a task that runs an assistant's tool (and in the tasks its edits start).
    @TaskLocal public static var forAssistant = false
    /// The streamed transfer going out now ("capture upload", "IR download", "capture preview"), nil when none.
    public private(set) var streamBusy: String?
    private var streamSenders: [UInt64: Task<Void, Never>] = [:]

    // Typed-reply waiters
    /// Replies carry no number, but come in the order of the questions: one answers the oldest question that has gone out,
    /// never one still in the queue. `c` nil: a question of the session's own, its answer goes to the event stream.
    /// `lists`: asked for the lists too. Their answer has the same type as one with only the state, but each goes to its own question.
    private struct Waiter {
        let id: UInt64
        let c: CheckedContinuation<[UInt8], Error>?
        var typedC: CheckedContinuation<(UInt32, [UInt8]), Error>? = nil
        var groupTypes: [UInt32] = []
        var lists = false
        var sent = false
        /// When true, only replies arriving strictly AFTER `transport.write` completes satisfy this waiter
        /// (prevents a delayed pre-write type-66 notification from falsely confirming a post-write type-65 readback).
        var requireWriteComplete = false
        var writeCompleted = false
        /// A message of `PresetWrite` that went out while answers to earlier ones like it were missing. `good`: no answer since was a no.
        var retry: PresetWrite? = nil, good = true
    }
    private var waiters: [UInt32: [Waiter]] = [:]
    /// A save, delete, rename or move, and the preset it is for (a move: both positions).
    private struct PresetWrite: Hashable {
        static let answers: [UInt32: UInt32] = [4: 3, 51: 50, 112: 111, PresetMove.reply: PresetMove.request]
        let type: UInt32, preset: UInt64, to: UInt64?
        init(type: UInt32, preset: UInt64, to: UInt64? = nil) {
            self.type = type; self.preset = preset; self.to = to
        }
        /// nil for any other message, and for an answer that doesn't name it.
        init?(type: UInt32, _ body: [UInt8]) {
            let f = ProtoFields.parse(body)
            guard Self.answers.values.contains(type), let preset = f.int(3), type != PresetMove.request || f.int(4) != nil else { return nil }
            self.type = type; self.preset = preset; to = type == PresetMove.request ? f.int(4) : nil
        }
        static func isYes(_ type: UInt32, _ body: [UInt8]) -> Bool { ProtoFields.parse(body).int(type == PresetMove.reply ? 5 : 4) == 1 }
    }
    /// How many answers to each of them are still missing on this connection. While one is, an answer may be the late one to an earlier
    /// try, so it confirms nothing alone: all have to be in, and good. Otherwise what is read from the pedal afterwards decides
    /// (`.otherAnswer`, DECISIONS #60). An answer that names no preset can't be counted, so one stays missing then.
    private var missing: [PresetWrite: Int] = [:]
    /// How long the rest may take once one has come.
    static let restPatience: Duration = .milliseconds(1500)
    /// Counts an answer. True when a second try waits for more than this one.
    private func isHeldBack(_ type: UInt32, _ body: [UInt8]) -> Bool {
        guard let asked = PresetWrite.answers[type], let about = PresetWrite(type: asked, body) else { return false }
        if let n = missing[about] { missing[about] = n > 1 ? n - 1 : nil }
        guard let i = waiters[type]?.firstIndex(where: \.sent), waiters[type]![i].retry == about else { return false }
        if !PresetWrite.isYes(type, body) { waiters[type]![i].good = false }
        let w = waiters[type]![i]
        if missing[about] != nil {
            Task { try? await Task.sleep(for: Self.restPatience); self.fail(waiter: w.id, type: type, with: TransportError.otherAnswer) }
            return true
        }
        if !w.good { fail(waiter: w.id, type: type, with: TransportError.otherAnswer); return true }
        return false
    }
    /// Cab questions (95) that are out: waiter → what they came with.
    private var cabAsked: [UInt64: Int] = [:]
    private var submittedCancelledWaiters: Set<UInt64> = []
    private var nextWaiterId: UInt64 = 0
    // FX parameter reads (137 → 138), one at a time: a reply doesn't say which slot it answers (`readFXParams`).
    private var fxQueue: [Slot] = []
    private var fxPending: Slot?
    private var fxAsked: [Slot: Int] = [:], fxPendingAsked = 0
    private var fxDraining = false
    private var fxTimer: Task<Void, Never>?
    private var fxDrainTimer: Task<Void, Never>?
    private var fxGeneration: UInt64 = 0
    /// Which effects the loaded preset has on, by the pedal's own word since it was loaded and the switches written after
    /// that. Not in it: not known. A read (137) only leaves for an effect that is on here: one of an effect that was off
    /// crashed a pedal (DECISIONS #52).
    private var fxOn: [Slot: Bool] = [:]
    /// Counts preset loads and effect switches, ours and the pedal's. A state counts for `fxOn` only as far as it was asked
    /// for after the last of them: `loadedAt` for all effects, `switchedAt` for one.
    private var clock = 0, loadedAt = 0, switchedAt: [Slot: Int] = [:]
    /// The preset the last load named; a state of another one doesn't count either.
    private var loadedIndex: Int?
    /// `clock` at each state question that went out and may still be answered. Answers carry no number, and nothing says they
    /// come in order: once one is overdue, or a second one goes out while one is awaited, an answer could be anybody's
    /// (`.doubtful`). None of those counts. When all have come the state is asked for once more (`.checking`), and only that
    /// answer, or a new link, allows reads again.
    private var statesAsked: [(number: Int, clock: Int)] = [], stateNumber = 0
    /// `clock` when a move or the delete of the loaded preset went out. Each answer takes the oldest question off `statesAsked`,
    /// whichever it was for, so one that takes a later question than this was asked for afterwards at least.
    private var shiftedAt = 0
    private struct OutdatedState: Error {}
    private enum StateAnswers { case certain, doubtful, checking }
    private var stateAnswers = StateAnswers.certain { didSet { watchDoubt() } }
    private var doubtTimer: Task<Void, Never>?, saidStopped = false
    /// How long reads may wait for an overdue state before the editor says so.
    public static let doubtPatience: Duration = .seconds(10)
    private let doubtPatience: Duration
    private func watchDoubt() {
        guard stateAnswers == .certain else {
            if doubtTimer == nil { doubtTimer = Task { [doubtPatience] in try? await Task.sleep(for: doubtPatience); if !Task.isCancelled { sayStopped(true) } } }
            return
        }
        doubtTimer?.cancel(); doubtTimer = nil
        if saidStopped { sayStopped(false) }
    }
    private func sayStopped(_ stopped: Bool) { saidStopped = stopped; emit.yield(.effectReadsStopped(stopped)) }
    /// Tempo frames that failed.
    private var lostTempos = 0
    /// `clock` at each question for the lists that may still be answered, and at the last message that can change them.
    private var listsAsked: [Int] = [], listChangedAt = 0
    /// Last known footswitch assignments (state dumps, device-side changes): field 9 of a preset change needs them.
    public private(set) var footswitch: Footswitches?
    /// Assignments that went out and no state has settled yet: the preset, and `clock` then. `index` nil: an earlier one of the
    /// same footswitch was not settled either, so no single answer with the right preset can tell.
    private var unsettled: [FootswitchSlot: (index: Int?, at: Int)] = [:]
    /// The assignments the pedal has; nil while one that was sent may have been taken or not.
    public var settledFootswitch: Footswitches? { unsettled.isEmpty ? footswitch : nil }
    /// `asked`: when the oldest question still counted as awaited was asked; nil when there was none. Each answer takes the oldest
    /// off that count, whichever it was for. So an answer settles what went out before `asked`: of those heard by then one at
    /// least was asked for afterwards, and none named the new preset. One that names it settles it at once: whatever it was
    /// for, the pedal has it.
    private func settle(_ now: Footswitches, asked: Int?) {
        unsettled = unsettled.filter { slot, sent in !(asked.map { $0 >= sent.at } ?? false) && now[slot] != sent.index }
    }

    /// `tap` sees every raw packet in both directions (session recording); it must not block.
    public init(transport: any NanoTransport, tap: PacketTap? = nil, doubtPatience: Duration = Session.doubtPatience) {
        self.transport = transport
        self.doubtPatience = doubtPatience
        self.tap = tap
        var c: AsyncStream<SessionEvent>.Continuation!
        events = AsyncStream { c = $0 }
        emit = c
    }

    // MARK: connection

    /// Starts reading and performs the initial sync. Returns the metadata and the current state.
    public func connect() async throws -> (Metadata, StateDump) {
        connected = true
        let stream = transport.subscribe()
        reader = Task {
            for await packet in stream { await self.received(packet) }
            await self.lost()
        }
        return try await readAll()
    }

    /// Yields a FIFO causal fence into `events` so consumers can drain all earlier buffered events deterministically.
    public func emitEventFence(_ id: UInt64) {
        emit.yield(.fence(id))
    }

    /// Re-reads everything the initial sync reads: preset, capture and IR names plus the current state.
    public func readAll() async throws -> (Metadata, StateDump) {
        let (lists, reply) = try await askForLists(timeout: 10)
        guard StateDump.isState(reply) else { throw TransportError.refused("the pedal did not say which preset is loaded") }
        return (lists, StateDump.parse(reply))
    }

    /// The lists as they are after everything that went out before. Answers carry no number: when one to a question from before
    /// the last change may still come, as many more answers have to agree. One of them at least was asked for afterwards then.
    private func askForLists(timeout: TimeInterval) async throws -> (Metadata, [UInt8]) {
        let old = listsAsked.filter { $0 < listChangedAt }.count
        var heard: Metadata?, same = 0
        for _ in 0...(old == 0 ? 0 : old + 2) {
            let reply = try await request(Writes.metadataRequest, label: "FE metadata request", expecting: 2, timeout: timeout)
            let lists = try Self.complete(reply)
            same = lists == heard ? same + 1 : 1; heard = lists
            if same > old { return (lists, reply) }
        }
        throw TransportError.refused("the pedal's answers about its presets did not agree")
    }
    private static func complete(_ reply: [UInt8]) throws -> Metadata {
        guard let m = Metadata.complete(reply) else { throw TransportError.refused("the pedal's lists of presets and slots were not complete") }
        return m
    }

    public func disconnect() async {
        await transport.disconnect()
        await lost()
    }

    /// The transport reports the link dropped: stop reading its stream (so a new session can take it over)
    /// and fail everything pending. The transport itself may reconnect later.
    public func linkLost() { lost() }

    private func lost() {
        guard connected else { return }
        connected = false
        reader?.cancel()
        for job in queue { job.waiters.forEach { $0.resume(returning: false) } }
        queue.removeAll()
        var resumedGrouped = Set<UInt64>()
        for (_, list) in waiters {
            for w in list {
                let err: TransportError = w.sent ? .notConnected : .notSent("connection lost")
                if let tc = w.typedC {
                    if resumedGrouped.insert(w.id).inserted { tc.resume(throwing: err) }
                } else {
                    w.c?.resume(throwing: err)
                }
            }
        }
        waiters.removeAll(); cabAsked = [:]; submittedCancelledWaiters = []; missing = [:]
        presetGeneration &+= 1
        inFlightWrite?.task.cancel(); inFlightWrite = nil
        resetFXReads(); fxOn = [:]; loadedIndex = nil; statesAsked = []; stateAnswers = .certain; unsettled = [:]; listsAsked = []
        emit.yield(.disconnected)
    }

    // MARK: incoming

    private func received(_ packet: [UInt8]) {
        tap?(.rx, packet, nil)
        guard let (body, type) = reassembler.feed(packet) else { return }
        let isState = type == 2 && StateDump.isState(body)   // one without a state says nothing, whoever asked for it
        let outdated = type == 2 && statesAsked.first.map { $0.clock < shiftedAt } == true
        if isState, !outdated {
            let now = StateDump.parse(body).footswitch
            footswitch = now; presetUnread = false; settle(now, asked: statesAsked.map(\.clock).min())
        }
        let lists = type == 2 && Metadata.hasLists(body)
        if lists, !listsAsked.isEmpty { listsAsked.removeFirst() }
        if isHeldBack(type, body) { return }
        let asked = waiters[type]?.firstIndex { $0.sent && (!$0.requireWriteComplete || $0.writeCompleted) && $0.lists == lists }.map { takeWaiter(type, $0) }
        if type == 2, !statesAsked.isEmpty {
            let at = statesAsked.removeFirst().clock
            if stateAnswers == .doubtful { if statesAsked.isEmpty { stateAnswers = .checking; askForState() } }
            else if isState { stateAnswers = .certain; if !outdated { heardEffects(StateDump.parse(body), askedAt: at) } }
            else if stateAnswers == .checking { stateAnswers = .doubtful }
        }
        if outdated, !lists || asked?.c == nil {
            emit.yield(.log("Ignored a state that was asked for before the presets changed"))
            asked?.c?.resume(throwing: OutdatedState())
            return
        }
        if let tc = asked?.typedC {
            tc.resume(returning: (type, body))
            if type == 2 || type == 77 || type == 145 { return }
            if LiveReport.types.contains(type) { return }
            return
        }
        if let c = asked?.c {
            c.resume(returning: body)
            if type == 2 || type == 77 || type == 145 { return }   // the requester applies these; events are for unsolicited traffic
            if LiveReport.types.contains(type) { return }          // a reply (a settings read), not a report
        }
        if let report = LiveReport.parse(type: type, body: body) {
            if case .fxEnabled(let slot, let on) = report { switched(slot, on) }
            // The pedal answers an expression read (60) with a `{1:1 3:2}` 64 before its 61: that is not a position.
            if case .expression = report, waiters[61] != nil { return }
            emit.yield(.live(report))
            return
        }
        switch type {
        case 2:
            guard isState else { emit.yield(.log("Ignored an answer without a state")); return }
            emit.yield(.state(StateDump.parse(body)))
        case 115:
            emit.yield(.dirty((ProtoFields.parse(body).int(3) ?? 0) != 0))
        case 29:
            // Changed on the device (footswitch): ack like the official app, then re-read.
            let f = ProtoFields.parse(body)
            let index = Int(f.int(4) ?? 0)
            let slots = Footswitches.fromPresetSlots(f)
            footswitch = slots
            presetLoads(index)
            dropWaitingEdits()
            emit.yield(.presetChangedOnDevice(index: index, footswitch: slots))
            enqueue(Messages.presetChangeAck, key: nil, label: "Preset change ack")
            askForState()
        case 138:
            fxReplied(FXParams.parse(body: body))
        case 96:
            emit.yield(.log("RX cab settings (\(body.count) B): " + body.map { String(format: "%02X", $0) }.joined()))
            emit.yield(.cab(CabSettings.parse(body: body), asked: asked.flatMap { cabAsked.removeValue(forKey: $0.id) }))
        case 128:
            let f = ProtoFields.parse(body)
            let note = f.string(4) ?? ""
            let cents = f.first(5)?.float32 ?? 0
            emit.yield(.tuner(note.isEmpty ? nil : TunerReading(note: note, cents: cents, centered: (f.int(7) ?? 0) != 0)))
        case 127:
            emit.yield(.tunerMode(on: (ProtoFields.parse(body).int(4) ?? 0) == 1))
        case 77:
            emit.yield(.library(Library.parse(body)))
        case 145:
            if let bpm = Tempo.parseEcho(body: body) { emit.yield(.tempo(bpm)) }
        default: break
        }
    }

    // MARK: write queue

    /// Queues a write. Jobs with the same key replace a not-yet-sent one (coalescing).
    @discardableResult
    public func send(_ bytes: [UInt8], key: String? = nil, label: String, expectedGeneration: UInt64? = nil) async -> Bool {
        await send(bytes, key: key, label: label, request: nil, expectedGeneration: expectedGeneration)
    }
    private func send(_ bytes: [UInt8], key: String?, label: String, request: UInt64?, expectedGeneration: UInt64? = nil) async -> Bool {
        await withCheckedContinuation { c in enqueue(bytes, key: key, label: label, waiter: c, request: request, expectedGeneration: expectedGeneration) }
    }

    /// Asks for the state on the session's own account, unless that is waiting to go out already.
    private func askForState() {
        guard !queue.contains(where: { $0.key == "state" }) else { return }
        nextWaiterId += 1
        let id = nextWaiterId, label = "Current preset state request"
        waiters[2, default: []].append(Waiter(id: id, c: nil))
        enqueue(Writes.stateRequest, key: "state", label: label, request: id)
        Task { try? await Task.sleep(for: .seconds(5)); self.timedOut(id, type: 2, label: label) }
    }
    /// The link refused a state question: no answer to it is awaited, or effect values would stay unread until the next
    /// connection. Should it have gone out all the same, its answer must not pass for the next one's: the state counts again
    /// after a question that came through. The session asks one itself a little later, once (`own`: that was it); after that
    /// the next one asked by anybody will do.
    private func stateNotAsked(_ number: Int, own: Bool) {
        statesAsked.removeAll { $0.number == number }
        stateAnswers = .doubtful
        guard !own else { return }
        Task { try? await Task.sleep(for: Self.stateRetry); if connected, stateAnswers == .doubtful, statesAsked.isEmpty { askForState() } }
    }
    static let stateRetry: Duration = .milliseconds(500)
    private func takeWaiter(_ type: UInt32, _ i: Int) -> Waiter {
        let w = waiters[type]!.remove(at: i)
        if waiters[type]!.isEmpty { waiters[type] = nil }
        for otherType in w.groupTypes where otherType != type {
            if let j = waiters[otherType]?.firstIndex(where: { $0.id == w.id }) {
                waiters[otherType]!.remove(at: j)
                if waiters[otherType]!.isEmpty { waiters[otherType] = nil }
            }
        }
        return w
    }
    private func markSent(_ request: UInt64, retry: PresetWrite?) {
        for type in Array(waiters.keys) {
            if let i = waiters[type]?.firstIndex(where: { $0.id == request }) {
                waiters[type]![i].sent = true
                waiters[type]![i].retry = retry
            }
        }
    }
    private func markUnsent(_ request: UInt64) {
        for type in Array(waiters.keys) {
            if let i = waiters[type]?.firstIndex(where: { $0.id == request }) {
                waiters[type]![i].sent = false
                waiters[type]![i].retry = nil
            }
        }
    }
    private func markWriteCompleted(_ request: UInt64) {
        for type in Array(waiters.keys) {
            if let i = waiters[type]?.firstIndex(where: { $0.id == request }) {
                waiters[type]![i].writeCompleted = true
            }
        }
    }
    /// An edit the editor did not hand over, because the preset it was made for is gone.
    public func editNotSent() { unsentEdits += 1; emit.yield(.log("Edit dropped: another preset was loaded before it went out")) }

    /// Edits and saves queued for the preset that was loaded until now don't go out to the new one.
    private func dropWaitingEdits() {
        presetUnread = true
        let dropped = queue.filter { Self.isForThisPreset($0.bytes) }
        guard !dropped.isEmpty else { return }
        queue.removeAll { Self.isForThisPreset($0.bytes) }
        unsentEdits += dropped.filter { Self.isEdit($0.bytes) }.count
        emit.yield(.log("Not sent, the preset changed on the pedal: " + dropped.map(\.label).joined(separator: ", ")))
        for job in dropped { job.waiters.forEach { $0.resume(returning: false) } }
    }
    private static func isEdit(_ bytes: [UInt8]) -> Bool { Frame.type(of: bytes).map(presetEdits.contains) ?? false }
    /// A save (3) writes what plays now, so it too is only right for the preset it was asked for.
    private static func isForThisPreset(_ bytes: [UInt8]) -> Bool { isEdit(bytes) || Frame.type(of: bytes) == 3 }

    /// Optional thread-safe write gate installed by muted restore / Stop so a cancel, dirty edit, footswitch
    /// switch, timeout, or unsolicited Mute OFF synchronously blocks AND cancels mutating + Mute OFF (and
    /// optionally all monitoring) BLE frames before `transport.write` delivers them.
    private var mutatingWriteGateToken: UInt64 = 0
    private var mutatingWriteGate: (@Sendable () -> Bool)?
    private var mutatingWriteGateAllMonitoring = false
    /// Read-only queries, keepalive, preset-change ack, and non-Mute-OFF monitoring writes bypass `mutatingWriteGate`.
    private static let nonMutatingTypes: Set<UInt32> = [1, 17, 30, 46, 60, 65, 67, 76, 91, 95, 137]

    private static func isMuteOffFrame(_ bytes: [UInt8]) -> Bool {
        guard Frame.type(of: bytes) == MessageType.saveSettings.rawValue,
              let body = Frame.body(of: bytes) else { return false }
        return ProtoFields.parse(body).int(13) == 0
    }

    private static func isGatedWrite(_ bytes: [UInt8], expectedGeneration: UInt64?, gateAllMonitoring: Bool) -> Bool {
        guard let t = Frame.type(of: bytes) else { return false }
        // Round-4 P0 (1): Any Mute OFF (type 67 field 13 == 0) is ALWAYS gated (covers both automatic
        // restore/backup Mute OFF AND Restore Mute & Stop OFF even when expectedGeneration is nil!).
        // When `gateAllMonitoring` is true (Restore Mute & Stop), ALL type-67 monitoring writes are gated.
        if t == MessageType.saveSettings.rawValue {
            return gateAllMonitoring || isMuteOffFrame(bytes)
        }
        return !nonMutatingTypes.contains(t)
    }

    @discardableResult
    public func setMutatingWriteGate(_ gate: (@Sendable () -> Bool)?, gateAllMonitoring: Bool = false) -> UInt64 {
        mutatingWriteGateToken &+= 1
        if mutatingWriteGateToken == 0 { mutatingWriteGateToken = 1 }
        mutatingWriteGate = gate
        mutatingWriteGateAllMonitoring = gateAllMonitoring
        return mutatingWriteGateToken
    }

    public func clearMutatingWriteGate(token: UInt64) {
        guard mutatingWriteGateToken == token else { return }
        mutatingWriteGate = nil
        mutatingWriteGateAllMonitoring = false
    }

    /// Round-4 P0 (3): SYNCHRONOUS, actor-hop-free cancellation of any currently in-flight gated write
    /// owned by `token`. Invokes `writeTask.cancel()` (and therefore `BluetoothTransport.PendingWrite.cancel()`)
    /// synchronously on the caller's thread before returning!
    public nonisolated func cancelGatedWriteSync(token: UInt64) {
        activeGatedFlight.cancelSync(token: token)
    }

    /// Immediately cancels any in-flight held gated write AND drops queued gated writes owned by `token`
    /// before BLE delivery. Scoped strictly to `token` so it can never cancel a subsequent run's writes!
    public func cancelGatedWrites(token: UInt64) {
        activeGatedFlight.cancelSync(token: token)
        if let flight = inFlightWrite, flight.isGated, flight.gateToken == token {
            flight.task.cancel()
        }
        var kept: [Job] = []
        for job in queue {
            if Self.isGatedWrite(job.bytes, expectedGeneration: job.expectedGeneration, gateAllMonitoring: mutatingWriteGateAllMonitoring), job.gateToken == token {
                if Self.isEdit(job.bytes) { unsentEdits += 1 }
                emit.yield(.log("Cancelled queued gated write: " + job.label))
                job.waiters.forEach { $0.resume(returning: false) }
            } else {
                kept.append(job)
            }
        }
        queue = kept
    }

    private func enqueue(_ bytes: [UInt8], key: String?, label: String, waiter: CheckedContinuation<Bool, Never>? = nil, request: UInt64? = nil, expectedGeneration: UInt64? = nil) {
        if let (slot, on) = Self.effectSwitch(bytes), !on { dropFXRead(of: slot) }
        let gated = Self.isGatedWrite(bytes, expectedGeneration: expectedGeneration, gateAllMonitoring: mutatingWriteGateAllMonitoring)
        let activeGateToken: UInt64? = (mutatingWriteGate != nil && gated) ? mutatingWriteGateToken : nil
        if let gate = mutatingWriteGate, gated, !gate() {
            if Self.isEdit(bytes) { unsentEdits += 1 }
            emit.yield(.log("Not sent, restore write gate closed: " + label))
            waiter?.resume(returning: false)
            return
        }
        if let expectedGeneration, expectedGeneration != presetGeneration {
            if Self.isEdit(bytes) { unsentEdits += 1 }
            emit.yield(.log("Not sent, preset changed: " + label))
            waiter?.resume(returning: false)
            return
        }
        if presetUnread, Self.isForThisPreset(bytes) { if Self.isEdit(bytes) { unsentEdits += 1 }; emit.yield(.log("Not sent, another preset is loading: " + label)); waiter?.resume(returning: false); return }
        if let key, let i = queue.firstIndex(where: { $0.key == key }) {
            if queue[i].assistant, !Self.forAssistant { replacedEdits += 1 }
            queue[i].bytes = bytes; queue[i].label = label; queue[i].assistant = Self.forAssistant; queue[i].expectedGeneration = expectedGeneration; queue[i].gateToken = activeGateToken
            if let waiter { queue[i].waiters.append(waiter) }
        } else {
            queue.append(Job(key: key, label: label, bytes: bytes, waiters: waiter.map { [$0] } ?? [], request: request, assistant: Self.forAssistant, expectedGeneration: expectedGeneration, gateToken: activeGateToken))
        }
        if !pumping { pumping = true; Task { await self.pump() } }
    }

    /// A queued job with `key` stops coalescing: later writes with that key queue behind whatever came after it.
    private func seal(key: String) {
        if let i = queue.firstIndex(where: { $0.key == key }) { queue[i].key = nil }
    }

    private static func isProvenUnsentWriteError(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        switch error as? TransportError {
        case .notSent, .presetChanged, .notConnected:
            return true
        case .cancelledAfterSubmission, .disconnectedAfterSubmission, .timeout, .refused, .otherAnswer, .none:
            return false
        }
    }

    private func pump() async {
        while !queue.isEmpty {
            let job = queue.removeFirst()
            var ok = false
            let gated = Self.isGatedWrite(job.bytes, expectedGeneration: job.expectedGeneration, gateAllMonitoring: mutatingWriteGateAllMonitoring)
            let isMonitoringWrite = Frame.type(of: job.bytes) == MessageType.saveSettings.rawValue
            let effectiveGateToken: UInt64? = job.gateToken ?? ((mutatingWriteGate != nil && gated) ? mutatingWriteGateToken : nil)
            if let gate = mutatingWriteGate, gated, !gate() {
                if Self.isEdit(job.bytes) { unsentEdits += 1 }
                emit.yield(.log("Not sent, restore write gate closed: " + job.label))
                job.waiters.forEach { $0.resume(returning: false) }
                continue
            }
            if let g = job.expectedGeneration, g != presetGeneration {
                if Self.isEdit(job.bytes) { unsentEdits += 1 }
                emit.yield(.log("Not sent, preset changed: " + job.label))
                job.waiters.forEach { $0.resume(returning: false) }
                continue
            }
            if Frame.type(of: job.bytes) == Self.fxRead, !mayReadEffect(job.bytes) { job.waiters.forEach { $0.resume(returning: false) }; continue }
            let effect = Self.effectSwitch(job.bytes)
            if let effect { switched(effect.slot, false) }   // on only once that write is through
            let begun = clock
            noteLoad(job.bytes)
            if connected {
                emit.yield(.log("TX " + job.label))
                tap?(.tx, job.bytes, job.label)
                let write = Frame.message(in: job.bytes).flatMap { PresetWrite(type: $0.type, $0.body) }, earlier = write.flatMap { missing[$0] } ?? 0
                if let write { missing[write] = earlier + 1 }
                if let r = job.request { markSent(r, retry: earlier > 0 ? write : nil) }
                let asksState = Frame.type(of: job.bytes) == 1
                if asksState {
                    if !statesAsked.isEmpty { stateAnswers = .doubtful }
                    stateNumber += 1; statesAsked.append((stateNumber, clock))
                    if job.bytes == Writes.metadataRequest { listsAsked.append(clock) }
                }
                do {
                    // Guard the last cancellable transport boundary: wrap the write in a cancellable task so
                    // a preset switch (presetLoads) or disconnect (lost) cancels a held/queued preset-scoped
                    // write before it reaches the pedal. Once a BLE GATT packet has actually left the radio
                    // over the air, hardware delivery is physically irreversible.
                    let transport = self.transport
                    let payload = job.bytes
                    let cancelOnPresetChange = job.expectedGeneration != nil
                    let writeTask: Task<Void, Error>
                    let flightId: UInt64?
                    if gated, let tok = effectiveGateToken {
                        let box = self.activeGatedFlight
                        let gateSnapshot = mutatingWriteGate
                        let fid = box.prepareFlight()
                        flightId = fid
                        writeTask = Task {
                            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                                box.awaitRegistered(flightId: fid, c)
                            }
                            if let gateSnapshot, !gateSnapshot() { throw CancellationError() }
                            try Task.checkCancellation()
                            try await transport.write(payload)
                        }
                        box.register(flightId: fid, token: tok, task: writeTask, gate: gateSnapshot)
                    } else {
                        flightId = nil
                        writeTask = Task { try await transport.write(payload) }
                    }
                    inFlightWrite = (writeTask, cancelOnPresetChange, gated, isMonitoringWrite, job.request, effectiveGateToken)
                    defer {
                        if let fid = flightId { activeGatedFlight.clear(flightId: fid) }
                        inFlightWrite = nil
                    }
                    try await writeTask.value
                    ok = true
                    if let r = job.request { markWriteCompleted(r) }
                }
                catch {
                    emit.yield(.log("ERROR: write failed for \(job.label): \(error)"))
                    // Round-3 P0 (1): ONLY `CancellationError` proves pre-submission cancellation!
                    // `TransportError.cancelledAfterSubmission` (e.g. CoreBluetooth after `writeValue`) MUST remain
                    // marked `sent = true` so callers treat it as possibly-sent and NEVER unlock stale state!
                    if error is CancellationError, let r = job.request {
                        markUnsent(r)
                    } else if case TransportError.cancelledAfterSubmission = error, let r = job.request {
                        submittedCancelledWaiters.insert(r)
                    }
                    if asksState { stateNotAsked(stateNumber, own: job.key == "state") }
                    if let write, missing[write] ?? 0 > earlier, Self.isProvenUnsentWriteError(error) {
                        // Delta Fix 1: ONLY roll back `missing[write]` when the write is PROVEN unsent
                        // (pre-submission cancel, notSent, presetChanged, or pre-submission notConnected).
                        // Post-submission errors (including generic CoreBluetooth didWriteValueFor errors)
                        // MUST leave `missing[write]` incremented so a late reply cannot confirm a retry!
                        missing[write] = earlier > 0 ? earlier : nil
                    }
                }
            }
            // Off is always believed. On only if nothing newer was heard while the write was under way: a switch, or a load.
            if let effect, !effect.on || (ok && switchedAt[effect.slot] == begun) { switched(effect.slot, effect.on) }
            if !ok, Self.isEdit(job.bytes) { unsentEdits += 1 }
            if !ok, Frame.type(of: job.bytes) == MessageType.tempo.rawValue { lostTempos += 1 }
            job.waiters.forEach { $0.resume(returning: ok) }
        }
        pumping = false
    }

    /// Writes queued or going out, or a reply still awaited. A refresh asked for by a live report waits until this clears.
    public var isBusy: Bool { pumping || !queue.isEmpty || waiters.contains { $0.key != 96 && !$0.value.isEmpty } || fxPending != nil || !fxQueue.isEmpty }

    /// Sends and waits for a reply of `type`. `timeout` runs from here: it covers the wait in the queue and the write too,
    /// so a write that never completes can't hold the caller. What has not gone out by then never does.
    public func request(_ bytes: [UInt8], label: String, expecting type: UInt32, timeout: TimeInterval = 5, expectedGeneration: UInt64? = nil, requireWriteComplete: Bool = false) async throws -> [UInt8] {
        guard connected else { throw TransportError.notConnected }
        if let expectedGeneration, expectedGeneration != presetGeneration { throw TransportError.presetChanged }
        nextWaiterId += 1
        let id = nextWaiterId
        return try await withCheckedThrowingContinuation { c in
            waiters[type, default: []].append(Waiter(id: id, c: c, lists: bytes == Writes.metadataRequest, requireWriteComplete: requireWriteComplete))
            Task {
                let sent = await self.send(bytes, key: nil, label: label, request: id, expectedGeneration: expectedGeneration)
                let genChanged = expectedGeneration.map { $0 != self.presetGeneration } ?? false
                if !sent {
                    let err: TransportError = genChanged ? .presetChanged : .notConnected
                    let unsentErr: TransportError = (genChanged || (self.presetUnread && Self.isForThisPreset(bytes))) ? .presetChanged : .notSent(label)
                    self.fail(waiter: id, type: type, with: err, unsent: unsentErr)
                }
            }
            Task {
                try? await Task.sleep(for: .seconds(timeout))
                self.timedOut(id, type: type, label: label)
            }
        }
    }
    private func timedOut(_ id: UInt64, type: UInt32, label: String) {
        if let i = queue.firstIndex(where: { $0.request == id }) { queue.remove(at: i).waiters.forEach { $0.resume(returning: false) } }
        // Round-3 P0 (3) + Round-4 P0 (1): If a held gated, preset-scoped, or monitoring (type-67 Mute) request
        // is STILL in-flight when its timeout fires, cancel the in-flight task immediately so it cannot land later!
        if let flight = inFlightWrite, flight.request == id,
           (flight.isGated || flight.isPresetScoped || flight.isMonitoringWrite) {
            flight.task.cancel()
        }
        let retry = waiters[type]?.first { $0.id == id }?.retry != nil
        fail(waiter: id, type: type, with: retry ? TransportError.otherAnswer : .timeout(label), unsent: .notSent(label))   // a no-op once this waiter was answered
    }
    /// Fails one waiter only: a timer that fires after its request was answered must not touch later requests of the same type.
    /// `unsent`: the error instead when its question never went out.
    private func fail(waiter id: UInt64, type: UInt32, with error: Error, unsent: TransportError? = nil) {
        guard let i = waiters[type]?.firstIndex(where: { $0.id == id }) else { return }
        let w = takeWaiter(type, i)
        if type == 2, w.sent, !statesAsked.isEmpty { stateAnswers = .doubtful }   // its answer may still come
        cabAsked[id] = nil
        let wasCancelledAfterSubmit = submittedCancelledWaiters.remove(id) != nil
        let finalErr: Error = wasCancelledAfterSubmit ? TransportError.cancelledAfterSubmission : (w.sent ? error : unsent ?? error)
        if let tc = w.typedC { tc.resume(throwing: finalErr) } else { w.c?.resume(throwing: finalErr) }
    }

    /// Sends and waits for the first reply matching any of `types`. Used by restore save to accept
    /// both type-4 SavePresetResponse and type-112 RenamePresetResponse (including Preset 1 omitted field 3).
    private func requestAny(_ bytes: [UInt8], label: String, expecting types: [UInt32], timeout: TimeInterval = 10, expectedGeneration: UInt64? = nil) async throws -> (UInt32, [UInt8]) {
        guard connected else { throw TransportError.notConnected }
        if let expectedGeneration, expectedGeneration != presetGeneration { throw TransportError.presetChanged }
        guard let primary = types.first else { throw TransportError.otherAnswer }
        nextWaiterId += 1
        let id = nextWaiterId
        return try await withCheckedThrowingContinuation { c in
            for t in types {
                waiters[t, default: []].append(Waiter(id: id, c: nil, typedC: c, groupTypes: types, lists: false, requireWriteComplete: false))
            }
            Task {
                let sent = await self.send(bytes, key: nil, label: label, request: id, expectedGeneration: expectedGeneration)
                let genChanged = expectedGeneration.map { $0 != self.presetGeneration } ?? false
                if !sent {
                    let err: TransportError = genChanged ? .presetChanged : .notConnected
                    let unsentErr: TransportError = (genChanged || (self.presetUnread && Self.isForThisPreset(bytes))) ? .presetChanged : .notSent(label)
                    self.fail(waiter: id, type: primary, with: err, unsent: unsentErr)
                }
            }
            Task {
                try? await Task.sleep(for: .seconds(timeout))
                self.timedOut(id, type: primary, label: label)
            }
        }
    }

    // MARK: FX parameter reads

    /// A read unanswered after this long is given up (upstream: 900 ms).
    public static let fxReadTimeout: Duration = .milliseconds(900)
    /// After a read was cancelled (a preset change) or timed out, its reply may still come: the queue waits this long and
    /// the first reply in that time is dropped, so it can't land on the next block or preset (Electron #31's drain).
    public static let fxCancelHold: Duration = .milliseconds(1200), fxTimeoutHold: Duration = .milliseconds(300)

    /// Drops the queued reads, also the one waiting among the other writes; a read that went out is given up and its late
    /// reply drained (`fxCancelHold`).
    public func cancelFXParamReads() {
        fxQueue.removeAll()
        giveUpFXRead(hold: Self.fxCancelHold)
    }
    private static let fxRead: UInt32 = 137
    private func giveUpFXRead(hold: Duration) {
        guard fxPending != nil else { return }
        fxPending = nil; fxTimer?.cancel(); fxTimer = nil
        let waiting = queue.count
        queue.removeAll { Frame.type(of: $0.bytes) == Self.fxRead }
        if queue.count == waiting { holdFXReads(hold) } else { nextFXRead() }   // one that never went out has no late reply
    }
    /// An effect is being switched off: what was asked about it must not go out any more.
    private func dropFXRead(of slot: Slot) {
        fxQueue.removeAll { $0 == slot }
        if fxPending == slot { giveUpFXRead(hold: Self.fxCancelHold) }
    }
    private func switched(_ slot: Slot, _ on: Bool) { clock += 1; switchedAt[slot] = clock; fxOn[slot] = on; if !on { dropFXRead(of: slot) } }
    /// Another preset is loading, or the same one again: nothing is known about its effects until its state has been read.
    private func presetLoads(_ index: Int?) {
        presetGeneration &+= 1
        if let flight = inFlightWrite, flight.isPresetScoped { flight.task.cancel() }
        clock += 1; loadedAt = clock; switchedAt = [:]; fxOn = [:]; loadedIndex = index
        cancelFXParamReads()
    }
    /// The same for what the editor is about to write.
    /// Save, delete, rename and move: what can change an entry of the preset list.
    private static let listChanges: Set<UInt32> = [3, 50, 111, PresetMove.request]
    /// The loaded preset may have another number or another sound now, and the footswitches other presets. Only a state asked for
    /// after this tells: until then the assignments known are not sent along with a preset change either.
    private func presetsShift() { shiftedAt = clock; footswitch = nil }
    private func noteLoad(_ bytes: [UInt8]) {
        let f = Frame.body(of: bytes).map(ProtoFields.parse)
        if let type = Frame.type(of: bytes), Self.listChanges.contains(type) { clock += 1; listChangedAt = clock }
        switch Frame.type(of: bytes) {
        case MessageType.setPresetSlots.rawValue:   // a preset change, or a footswitch assignment (-1), which reloads the same one
            let i = Int32(truncatingIfNeeded: f?.int(4) ?? 0); presetLoads(i < 0 ? loadedIndex : Int(i))
            guard i < 0, let f else { break }
            for slot in FootswitchSlot.allCases {
                let preset = Int32(truncatingIfNeeded: f.int(slot.presetSlotsField) ?? 0)
                if preset >= 0 { unsettled[slot] = (unsettled[slot] == nil ? Int(preset) : nil, clock) }
            }
        case 50 where Int(f?.int(3) ?? 0) == loadedIndex: presetLoads(loadedIndex); presetsShift()   // the loaded preset is emptied
        case PresetMove.request: loadedIndex = nil; presetsShift()   // the loaded preset may get another number
        default: break
        }
    }
    private func heardEffects(_ d: StateDump, askedAt: Int) {
        guard askedAt >= loadedAt, loadedIndex == nil || loadedIndex == d.presetIndex else { return }
        loadedIndex = d.presetIndex
        for slot in Slot.allCases where askedAt >= switchedAt[slot] ?? 0 {
            let on = d.fx[slot.rawValue]?.on == true
            fxOn[slot] = on; if !on { dropFXRead(of: slot) }
        }
    }
    /// The slot and the direction of an effect's on/off write.
    private static func effectSwitch(_ bytes: [UInt8]) -> (slot: Slot, on: Bool)? {
        guard Frame.type(of: bytes) == 31, let body = Frame.body(of: bytes), case .fxEnabled(let slot, let on)? = LiveReport.parse(type: 31, body: body) else { return nil }
        return (slot, on)
    }
    /// The last look before a read goes out: the preset and the switch may have changed while it waited.
    private func mayReadEffect(_ bytes: [UInt8]) -> Bool {
        let n = Frame.body(of: bytes).flatMap { ProtoFields.parse($0).int(3) }
        if stateAnswers == .certain, let slot = Slot.allCases.first(where: { $0.modelSlot == n }), fxOn[slot] == true { return true }
        emit.yield(.log("FX parameter refresh not sent: " + (stateAnswers != .certain ? "which state answer is the newest isn't known yet" : "the effect is off, or its preset has not been read yet")))
        fxPending = nil; fxTimer?.cancel(); fxTimer = nil
        nextFXRead()
        return false
    }
    /// The FX read in flight, the queue behind it and whether a late reply is being drained (tests, the dev remote).
    public var fxReads: (pending: Slot?, queued: [Slot], draining: Bool) { (fxPending, fxQueue, fxDraining) }

    private func resetFXReads() {
        fxQueue.removeAll(); fxPending = nil; fxDraining = false
        fxTimer?.cancel(); fxTimer = nil; fxDrainTimer?.cancel(); fxDrainTimer = nil
    }
    private func holdFXReads(_ hold: Duration) {
        fxDraining = true
        fxDrainTimer?.cancel()
        fxDrainTimer = Task {
            try? await Task.sleep(for: hold)
            guard !Task.isCancelled else { return }
            self.fxDrainEnded()
        }
    }
    private func fxDrainEnded() {
        guard fxDraining else { return }
        fxDraining = false; fxDrainTimer = nil
        emit.yield(.log("FX parameter reply drain finished."))
        nextFXRead()
    }
    private func nextFXRead() {
        guard connected, fxPending == nil, !fxDraining, !fxQueue.isEmpty else { return }
        let slot = fxQueue.removeFirst()
        fxPending = slot; fxPendingAsked = fxAsked.removeValue(forKey: slot) ?? 0
        fxGeneration += 1
        let generation = fxGeneration
        fxTimer?.cancel()
        fxTimer = Task {
            try? await Task.sleep(for: Self.fxReadTimeout)
            guard !Task.isCancelled else { return }
            self.fxReadTimedOut(generation)
        }
        enqueue(Writes.fxParamRefresh(slot), key: nil, label: "\(slot.title) param refresh")
    }
    private func fxReadTimedOut(_ generation: UInt64) {
        guard generation == fxGeneration, let slot = fxPending else { return }
        emit.yield(.log("FX parameter refresh timed out for \(slot.title)"))
        giveUpFXRead(hold: Self.fxTimeoutHold)
    }
    private func fxReplied(_ floats: [Float]) {
        if let slot = fxPending {
            fxPending = nil; fxTimer?.cancel(); fxTimer = nil
            emit.yield(.fxParams(slot, floats, asked: fxPendingAsked))
            Task { try? await Task.sleep(for: .milliseconds(80)); self.nextFXRead() }
        } else if fxDraining {
            fxDraining = false; fxDrainTimer?.cancel(); fxDrainTimer = nil
            emit.yield(.log("Discarded a late FX parameter response while draining the previous request."))
            nextFXRead()
        } else {
            emit.yield(.log("FX parameter response received with no pending block."))
        }
    }

    // MARK: editing API (all live on the pedal; `save` commits). True once the write has gone out.

    /// An answer to a question from before the presets shifted is not used: it is asked again, within the same time.
    public func requestState(timeout: TimeInterval = 5) async throws -> StateDump {
        let end = Date() + timeout
        while true {
            do {
                let reply = try await request(Writes.stateRequest, label: "Current preset state request", expecting: 2, timeout: max(0.1, end.timeIntervalSinceNow))
                guard StateDump.isState(reply) else { throw TransportError.refused("the pedal did not say which preset is loaded") }   // zeros would pass for one
                return StateDump.parse(reply)
            } catch is OutdatedState {}
        }
    }

    /// Reads enough state replies to cover every outstanding state request plus one fresh request, returning ALL
    /// observed replies in arrival order so callers that must fail closed on any disagreement never discard a
    /// fresh changed-preset reply if a delayed earlier reply arrives out of order after it.
    public func statesFromNow(timeout: TimeInterval = 5) async throws -> [StateDump] {
        let old = statesAsked.count + queue.filter { Frame.type(of: $0.bytes) == 1 }.count
        let end = Date() + timeout
        var seen: [StateDump] = [try await requestState(timeout: max(0.1, end.timeIntervalSinceNow))]
        for _ in 0..<old {
            let remaining = end.timeIntervalSinceNow
            guard remaining > 0 else { throw TransportError.timeout("Current preset state request") }
            seen.append(try await requestState(timeout: remaining))
        }
        return seen
    }

    /// The state as it is after everything that went out before. Answers carry no number, so one question more than may still be
    /// answered: the last answer is to one asked from here on.
    public func stateFromNow(timeout: TimeInterval = 5) async throws -> StateDump {
        try await statesFromNow(timeout: timeout).last!
    }

    /// Loads a preset and reads its state. Throws `PresetRefused` when the pedal says no; which preset it is on is asked first then.
    public func selectPreset(index: Int, timeout: TimeInterval = 5) async throws -> StateDump {
        let wasUnread = presetUnread
        let prevLoaded = loadedIndex
        cancelFXParamReads()   // a read for the old preset must not land on the new one
        presetUnread = true    // nor an edit made from here until the new one has been read; those already waiting go out first
        let answer: [UInt8]
        do { answer = try await request(Messages.presetChange(index: index, footswitch: settledFootswitch), label: "Preset change \(index + 1)", expecting: 30, timeout: timeout) }
        catch TransportError.notSent(let label) {
            // Round-3 P1 (5): Switch was proven never submitted — restore prior presetUnread & loadedIndex so edits/Save still work!
            presetUnread = wasUnread
            loadedIndex = prevLoaded
            throw TransportError.notSent(label)
        }
        catch { loadedIndex = nil; throw error }   // which one is loaded is for the next state to say
        guard Messages.presetChangeAccepted(answer) else {
            loadedIndex = nil   // not the one asked for; edits wait for the state (`presetUnread`)
            // An answer to an earlier question may not know the newest edit: all are awaited, and one that says unsaved is enough.
            let seen = try? await statesFromNow(timeout: timeout)
            let refusal = PresetRefused(requested: index, reported: seen?.last?.presetIndex, dirty: seen?.contains(where: \.dirty))
            emit.yield(.log("Preset change \(index + 1): \(refusal)"))
            throw refusal
        }
        do {
            let state = try await requestState(timeout: timeout)
            if state.presetIndex != index { emit.yield(.log("Preset change \(index + 1): the pedal accepted it, but reports preset \(state.presetIndex + 1)")) }
            return state
        } catch TransportError.notSent(let label) {
            // Round-4 P0 (2): Type-29 already succeeded on the pedal! Never let a follow-up type-1 `notSent`
            // (e.g., queued state-read timeout) mask the sent preset switch or look like an unsent switch!
            loadedIndex = nil
            throw TransportError.timeout(label)
        } catch {
            loadedIndex = nil
            throw error
        }
    }
    /// Puts preset `presetIndex` on a footswitch slot (type 29, field 4 = −1), then re-reads the state: only that says whether
    /// the pedal took it. Throws when that could not be read either, or when it may be an answer from before.
    public func assignFootswitch(slot: FootswitchSlot, presetIndex: Int) async throws -> StateDump {
        cancelFXParamReads()   // the pedal reloads the preset
        do { _ = try await request(Writes.assignFootswitch(slot: slot, presetIndex: presetIndex), label: "Assign preset \(presetIndex + 1) to footswitch \(slot.label)", expecting: 30) }
        catch {   // it may have done it without saying so: what it has now decides, and it is not asked to do it again
            guard connected else { throw error }
            emit.yield(.log("The pedal did not confirm the assignment; reading what it has"))
        }
        var now = try await requestState()
        if unsettled[slot] != nil { now = try await requestState() }   // that one may have been an earlier question's
        guard unsettled[slot] == nil else { throw TransportError.refused("it may be from before the assignment") }
        return now
    }
    /// True once the pedal has confirmed this very save, false when it refused. Throws `notSent` when it never went out (also
    /// when the pedal changed the preset meanwhile); after any other error the pedal may have saved it. Delete and rename do the same.
    public func save(index: Int, name: String) async throws -> Bool {
        try Self.said(try await request(Writes.save(index: index, name: name), label: "save preset \(index + 1)", expecting: 4), about: index)
    }
    /// Dedicated restore Save (type 3): accepts both type-4 SavePresetResponse and type-112 RenamePresetResponse,
    /// treating an omitted field 3 as index 0 ONLY for Preset 1 (`index == 0`) when no earlier save/rename on
    /// index 0 is unanswered. Throws `TransportError.otherAnswer` on any ambiguous reply (non-Preset-1 omitted
    /// field 3, mismatched index, or earlier unanswered save/rename on that slot) so callers preserve dirty state.
    public func saveForRestore(index: Int, name: String, timeout: TimeInterval = 10, expectedGeneration: UInt64? = nil) async throws -> Bool {
        let saveKey = PresetWrite(type: 3, preset: UInt64(index))
        let renameKey = PresetWrite(type: 111, preset: UInt64(index))
        let earlierSaveMissing = missing[saveKey] ?? 0
        let earlierRenameMissing = missing[renameKey] ?? 0
        let (replyType, body) = try await requestAny(
            Writes.save(index: index, name: name),
            label: "Restore save preset \(index + 1)",
            expecting: [4, 112],
            timeout: timeout,
            expectedGeneration: expectedGeneration
        )
        let f = ProtoFields.parse(body)
        if earlierSaveMissing > 0 || (replyType == 112 && earlierRenameMissing > 0) {
            throw TransportError.otherAnswer
        }
        let hasField3 = f.int(3) != nil
        if !hasField3 && index != 0 {
            throw TransportError.otherAnswer
        }
        let replyIndex = f.int(3) ?? 0
        guard replyIndex == UInt64(index) else {
            throw TransportError.otherAnswer
        }
        // Balance `missing[saveKey]` when `isHeldBack` could not decrement it (omitted field 3 on Preset 1, or type-112 answer to type-3 save).
        if (!hasField3 || replyType == 112), let n = missing[saveKey] {
            missing[saveKey] = n > 1 ? n - 1 : nil
        }
        return f.int(4) == 1
    }
    /// `{3: preset, 4: status}`. The preset has to be in it: a left-out one is not preset 1's (DECISIONS #60).
    private static func said(_ body: [UInt8], about index: Int) throws -> Bool {
        let f = ProtoFields.parse(body)
        guard f.int(3) == UInt64(index) else { throw TransportError.otherAnswer }
        return f.int(4) == 1
    }
    /// Empties a preset slot on the pedal. Only ever from an explicit, confirmed user action.
    public func deletePreset(index: Int) async throws -> Bool {
        try Self.said(try await request(Writes.deletePreset(index: index), label: "Delete preset \(index + 1)", expecting: 51, timeout: 10), about: index)
    }
    /// Re-reads the names (presets, captures, IRs) without touching the current preset.
    public func requestMetadata(timeout: TimeInterval = 10) async throws -> Metadata { try await askForLists(timeout: timeout).0 }

    public func rename(index: Int, name: String) async throws -> Bool {
        try Self.said(try await request(Messages.renamePreset(index: index, name: name), label: "Rename preset \(index + 1) to \"\(name)\"", expecting: 112), about: index)
    }

    @discardableResult public func setAmp(_ knob: AmpKnob, _ value: Int, expectedGeneration: UInt64? = nil) async -> Bool { await send(Writes.amp(knob, value), key: "amp:\(knob.rawValue)", label: "Amp \(knob.rawValue) = \(value)", expectedGeneration: expectedGeneration) }
    @discardableResult public func setCaptureVolume(db: Double, expectedGeneration: UInt64? = nil) async -> Bool { await send(Writes.captureVolume(db: db), key: "capture-volume", label: "Capture volume \(db) dB", expectedGeneration: expectedGeneration) }
    @discardableResult public func setCaptureVolume(raw: Int, expectedGeneration: UInt64? = nil) async -> Bool { await send(Writes.captureVolume(raw: raw), key: "capture-volume", label: "Capture volume raw \(raw)", expectedGeneration: expectedGeneration) }
    @discardableResult public func setGate(on: Bool, expectedGeneration: UInt64? = nil) async -> Bool { await send(Writes.gateEnabled(on), label: on ? "Gate ON" : "Gate OFF", expectedGeneration: expectedGeneration) }
    @discardableResult public func setGateReduction(percent: Int, expectedGeneration: UInt64? = nil) async -> Bool { await send(Writes.gateReduction(percent: percent), key: "gate-reduction", label: "Gate reduction \(percent)%", expectedGeneration: expectedGeneration) }
    @discardableResult public func setGateReduction(raw: Int, expectedGeneration: UInt64? = nil) async -> Bool { await send(Writes.gateReduction(raw: raw), key: "gate-reduction", label: "Gate reduction raw \(raw)", expectedGeneration: expectedGeneration) }
    @discardableResult public func setFX(_ slot: Slot, on: Bool, expectedGeneration: UInt64? = nil) async -> Bool { await send(Writes.fxEnabled(slot, on), label: "\(slot.title) \(on ? "ON" : "OFF")", expectedGeneration: expectedGeneration) }
    @discardableResult public func setFXParam(_ slot: Slot, index: Int, normalized: Float, expectedGeneration: UInt64? = nil) async -> Bool { await send(Writes.fxParam(slot, index: index, normalized: normalized), key: "fx:\(slot.rawValue):\(index)", label: "\(slot.title) param \(index)", expectedGeneration: expectedGeneration) }
    @discardableResult public func setFXModel(_ slot: Slot, _ model: ModelDef, expectedGeneration: UInt64? = nil) async -> Bool { guard let id = model.id else { return false }; return await send(Writes.fxModel(slot, id: id), label: "\(slot.title) model select \(model.name)", expectedGeneration: expectedGeneration) }
    /// Reads the current parameter values of these slots, one after the other; each arrives as `.fxParams`. Only ask for
    /// effects that are on: reading a bypassed block crashed the Nano. `replacing` drops what was still queued (and
    /// cancels a read in flight) first, like upstream's `queueFXParamRefreshes`; otherwise the slots join the queue
    /// unless already in it (`readAfterEnable`).
    /// `asked` comes back with the answer, if this call's read is the one it answers.
    public func readFXParams(_ slots: [Slot], replacing: Bool = false, asked: Int = 0) {
        if replacing { cancelFXParamReads() }
        for s in slots where s != fxPending { fxAsked[s] = asked; if !fxQueue.contains(s) { fxQueue.append(s) } }
        nextFXRead()
    }

    @discardableResult public func selectCapture(slot: Int, expectedGeneration: UInt64? = nil) async -> Bool { await send(Writes.captureSelect(slot: slot), label: "capture change \(slot)", expectedGeneration: expectedGeneration) }
    @discardableResult public func bypassCapture(expectedGeneration: UInt64? = nil) async -> Bool { await send(Writes.captureBypass, label: "Capture bypass", expectedGeneration: expectedGeneration) }
    @discardableResult public func selectCab(slot: Int, expectedGeneration: UInt64? = nil) async -> Bool { await send(Writes.cabSelect(slot: slot), label: "Cab/IR slot select \(slot)", expectedGeneration: expectedGeneration) }
    /// The answer comes as `.cab`. Doesn't wait for the write: whoever applies a state must not hang on it.
    /// `asked` comes back with it. An answer after `cabReadTimeout` is nobody's, or the next question's.
    public static let cabReadTimeout: Duration = .milliseconds(1500)
    public func refreshCab(slot: Int, asked: Int = 0, requireWriteComplete: Bool = false) {
        nextWaiterId += 1
        let id = nextWaiterId, label = "Cab/IR param refresh slot \(slot)"
        waiters[96, default: []].append(Waiter(id: id, c: nil, requireWriteComplete: requireWriteComplete)); cabAsked[id] = asked
        enqueue(Writes.cabRefresh(slot: slot), key: nil, label: label, request: id)
        Task { try? await Task.sleep(for: Self.cabReadTimeout); self.timedOut(id, type: 96, label: label) }
    }
    @discardableResult public func setCabLevel(db: Double, expectedGeneration: UInt64? = nil) async -> Bool { await send(Writes.cabLevel(db: db), key: "cab-level", label: "Cab/IR level \(db) dB", expectedGeneration: expectedGeneration) }
    @discardableResult public func setCabLevel(normalized: Float, expectedGeneration: UInt64? = nil) async -> Bool { await send(Writes.cabLevel(normalized: normalized), key: "cab-level", label: "Cab/IR level norm \(normalized)", expectedGeneration: expectedGeneration) }
    @discardableResult public func setCabHighPass(hz: Double, expectedGeneration: UInt64? = nil) async -> Bool { await send(Writes.cabHighPass(hz: hz), key: "cab-hpf", label: "Cab/IR high pass \(hz) Hz", expectedGeneration: expectedGeneration) }
    @discardableResult public func setCabHighPass(normalized: Float, expectedGeneration: UInt64? = nil) async -> Bool { await send(Writes.cabHighPass(normalized: normalized), key: "cab-hpf", label: "Cab/IR high pass norm \(normalized)", expectedGeneration: expectedGeneration) }
    @discardableResult public func setCabLowPass(hz: Double, expectedGeneration: UInt64? = nil) async -> Bool { await send(Writes.cabLowPass(hz: hz), key: "cab-lpf", label: "Cab/IR low pass \(hz) Hz", expectedGeneration: expectedGeneration) }
    @discardableResult public func setCabLowPass(normalized: Float, expectedGeneration: UInt64? = nil) async -> Bool { await send(Writes.cabLowPass(normalized: normalized), key: "cab-lpf", label: "Cab/IR low pass norm \(normalized)", expectedGeneration: expectedGeneration) }
    @discardableResult public func setCabMic(libraryIndex: Int, cabName: String, mic: String, position: Int) async -> Bool { await send(Writes.cabMicPosition(libraryIndex: libraryIndex, cabName: cabName, mic: mic, position: position), label: "Cab mic/position \(mic) pos \(position)") }

    public func requestLibrary() async throws -> Library { Library.parse(try await request(Writes.libraryRequest, label: "Library content request", expecting: 77, timeout: 10)) }
    public func loadLibraryCapture(slot: Int, factory: Bool, index: Int, name: String) async throws -> Bool {
        let r = try await request(Writes.loadLibraryCapture(slot: slot, factory: factory, index: index, name: name), label: "Load library capture \"\(name)\" into slot \(slot)", expecting: 81, timeout: 10)
        return ProtoFields.parse(r).int(3) == 1
    }
    public func loadLibraryCab(slot: Int, factory: Bool, index: Int, name: String) async throws -> Bool {
        let r = try await request(Writes.loadLibraryCab(slot: slot, factory: factory, index: index, name: name), label: "Load library cab \"\(name)\" into cab slot \(slot)", expecting: 79, timeout: 10)
        return ProtoFields.parse(r).int(3) == 1
    }

    /// Streams a capture into the pedal's library. Progress is (sent, total) writes.
    public func uploadCapture(cns: [UInt8], record: CaptureRecord, progress: (@Sendable (Int, Int) -> Void)? = nil) async throws -> Messages.UploadReply {
        let body = try await stream(Messages.uploadCapture(cns: cns, record: record), label: "Capture upload \"\(record.name)\"",
                                    what: "capture upload", expecting: MessageType.uploadCaptureReply.rawValue, progress: progress)
        return Messages.parseUploadReply(body: body)
    }

    // MARK: streamed transfers, one at a time (13 capture upload, 15 Cloud IR, 150 capture preview)

    /// The writes of one streamed message only make sense together, and each waits for its own reply: while one
    /// streams, another is refused (`StreamError.busy`) instead of interleaving. The writes go out in order, then the
    /// reply of type `reply` (or a timeout, a failed write, a lost link or the caller's cancellation) ends it; the
    /// sending task never outlives the call.
    public func stream(_ parts: [[UInt8]], label: String, what: String, expecting reply: UInt32, timeout: TimeInterval = 20,
                       progress: (@Sendable (Int, Int) -> Void)? = nil) async throws -> [UInt8] {
        guard connected else { throw TransportError.notConnected }
        if let busy = streamBusy { throw StreamError.busy(busy) }
        streamBusy = what
        nextWaiterId += 1
        let id = nextWaiterId
        defer { streamBusy = nil; streamSenders.removeValue(forKey: id)?.cancel() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { c in
                waiters[reply, default: []].append(Waiter(id: id, c: c, sent: true))
                streamSenders[id] = Task {
                    for (i, part) in parts.enumerated() {
                        if Task.isCancelled { return }   // the call ended (lost link, cancelled): no more parts
                        let ok = await self.send(part, label: "\(label) \(i + 1)/\(parts.count)")
                        if !ok { self.fail(waiter: id, type: reply, with: StreamError.writeFailed(part: i + 1, of: parts.count)); return }
                        progress?(i + 1, parts.count)
                    }
                    do { try await Task.sleep(for: .seconds(timeout)) } catch { return }   // cancelled: the call has ended
                    self.fail(waiter: id, type: reply, with: TransportError.timeout(what))
                }
            }
        } onCancel: {
            Task { await self.fail(waiter: id, type: reply, with: CancellationError()) }
        }
    }

    // MARK: device (PROTOCOL-NOTES §13)

    /// Device info (46 → 47: firmware, serial), then the keep-alive (91 → 92: firmware build, device name).
    /// The second one is optional: a pedal that does not answer it still gives the first.
    public func readDeviceInfo(now: Date = Date()) async throws -> DeviceInfo {
        let reply = try await request(Writes.deviceInfoRequest(unixTime: UInt64(max(0, now.timeIntervalSince1970))), label: "Device info request", expecting: 47)
        var info = DeviceInfo.parse(deviceInfo: reply)
        if let k = try? await request(Writes.keepAlive, label: "Keep-alive", expecting: 92, timeout: 3) { info.merge(keepAlive: k) }
        return info
    }
    public func readDeviceSettings(timeout: TimeInterval = 5) async throws -> DeviceSettings {
        DeviceSettings.parse(try await request(Writes.settingsRequest, label: "Settings request", expecting: 66, timeout: timeout))
    }
    /// Sends a fresh type-65 request and ONLY accepts a type-66 reply arriving strictly AFTER that type-65 write completes.
    public func readFreshDeviceSettings(timeout: TimeInterval = 3) async throws -> DeviceSettings {
        DeviceSettings.parse(try await request(Writes.settingsRequest, label: "Settings request (fresh)", expecting: 66, timeout: timeout, requireWriteComplete: true))
    }
    /// Writes LED brightness and USB playback volume together (one type-67 message, like the phone app) and waits for 68.
    public func writeDeviceSettings(brightness: Int, usbVolumeDb: Float) async throws -> Bool {
        let label = "Settings: LED brightness \(brightness) (\(DeviceSettings.brightnessPercent(brightness))%), USB volume \(String(format: "%.1f", usbVolumeDb)) dB"
        let reply = try await request(Writes.deviceSettings(brightness: brightness, usbVolumeDb: usbVolumeDb), label: label, expecting: 68)
        return ProtoFields.parse(reply).int(3) == 1
    }
    /// Details of the capture in slot 1–25 (17 → 18).
    public func captureDetails(slot: Int) async throws -> CaptureDetails {
        CaptureDetails.parse(try await request(Writes.captureDetails(slot: slot), label: "Capture details slot \(slot)", expecting: 18), slot: slot)
    }

    /// The preset tempo (type 145, PROTOCOL-NOTES §11). `live`: the pedal plays it, the preset stays clean; same-key
    /// writes coalesce like knobs. Not live: the final value goes out as a live write and then a scope-0 write into the
    /// preset (the pedal reports dirty; Save commits it), the order the official app uses. Later live writes queue
    /// behind the commit instead of overtaking it. `play` false: only into the preset, whatever plays goes on. True once
    /// both frames have gone out.
    @discardableResult public func setTempo(bpm: Double, live: Bool, play: Bool = true, expectedGeneration: UInt64? = nil) async -> Bool {
        let v = Tempo.clamp(bpm), shown = v == v.rounded() ? String(Int(v)) : String(format: "%.1f", v)
        if live {
            return await send(Writes.tempo(bpm: v, live: true), key: "tempo", label: "Tempo \(shown) BPM (live)", expectedGeneration: expectedGeneration)
        } else {
            if play { enqueue(Writes.tempo(bpm: v, live: true), key: "tempo", label: "Tempo \(shown) BPM (live)", expectedGeneration: expectedGeneration) }
            seal(key: "tempo")
            let lost = lostTempos, kept = await send(Writes.tempo(bpm: v, live: false), label: "Preset tempo \(shown) BPM", expectedGeneration: expectedGeneration)
            return kept && lostTempos == lost
        }
    }
    /// Asks for the current tempo (the pedal answers with a 145 echo).
    public func requestTempo() async throws -> Double? {
        Tempo.parseEcho(body: try await request(Writes.tempoQuery, label: "Tempo request", expecting: MessageType.tempo.rawValue))
    }
    /// Type 60 → 61: the preset's expression pedal assignments (PROTOCOL-NOTES §12).
    public func readExpression(index: Int) async throws -> ExpressionAssignments {
        ExpressionAssignments.parse(reply: try await request(Writes.expressionRead(index: index), label: "Expression assignments request (preset \(index + 1))", expecting: 61))
    }
    /// Type 62 → 63: replaces the whole set (empty clears it). Live in the edit buffer; Save commits (unverified).
    public func saveExpression(index: Int, _ set: ExpressionAssignments, expectedGeneration: UInt64? = nil) async throws -> Bool {
        let label = set.isEmpty ? "Expression assignments cleared (preset \(index + 1))" : "Expression assignments (preset \(index + 1)): \(set.count)"
        let reply = try await request(Writes.expressionSave(index: index, set), label: label, expecting: 63, expectedGeneration: expectedGeneration)
        return ProtoFields.parse(reply).int(3) == 1
    }

    public func tuner(on: Bool, baseFrequency: Float = 440, muted: Bool = false) async { await send(Messages.tunerMode(on: on, baseFrequency: baseFrequency, live: true, muted: muted), label: on ? "Tuner on (\(String(format: "%g", baseFrequency)) Hz)" : "Tuner off") }
}

