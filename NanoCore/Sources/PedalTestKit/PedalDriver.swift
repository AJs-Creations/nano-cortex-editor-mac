// One connection to the pedal: NanoCore's Session over the guarded link, with every answer checked. Anything
// unexpected throws, and the run ends in the restore.

import Foundation
import NanoCore

public enum KitError: Error, Equatable, CustomStringConvertible {
    /// The guard kept a packet back: a fault in the kit, never sent.
    case refused(String)
    case unexpected(String)
    case linkLost
    case interrupted
    /// The kit or the operator decided not to go on.
    case stopped(String)

    public var description: String {
        switch self {
        case .refused(let why): "The kit's own safety guard kept back a message (\(why)). It was not sent."
        case .unexpected(let what): "Unexpected: \(what)."
        case .linkLost: "The connection to the pedal was lost."
        case .interrupted: "Stopped by the operator."
        case .stopped(let why): why
        }
    }
}

/// Opens a link to the pedal: Bluetooth in the tool, the fake pedal in the dry run and the tests. `onLost` is called
/// when the link drops by itself; the kit never reconnects without asking for a new link here.
public protocol KitConnector: Sendable {
    func connect(onLost: @escaping @Sendable () -> Void) async throws -> any NanoTransport
}

/// Ctrl-C. A run stops at its next step; a restore finishes first.
public final class Interrupt: @unchecked Sendable {
    private let lock = NSLock()
    private var _requested = false, _restoring = false
    public init() {}
    public var requested: Bool { lock.withLock { _requested } }
    public var restoring: Bool { lock.withLock { _restoring } }
    public func request() { lock.withLock { _requested = true } }
    func setRestoring(_ on: Bool) { lock.withLock { _restoring = on } }
    var stopsTheRun: Bool { lock.withLock { _requested && !_restoring } }
}

private final class LinkState: @unchecked Sendable {
    private let lock = NSLock()
    private var _lost = false, _session: Session?
    var lost: Bool { lock.withLock { _lost } }
    func set(_ s: Session) { lock.withLock { _session = s } }
    func lose() {
        let s = lock.withLock { () -> Session? in _lost = true; return _session }
        if let s { Task { await s.linkLost() } }   // whoever waits for a reply hears it at once
    }
}

actor PedalDriver {
    private let transport: any NanoTransport, safety: SafetyGuard, log: PacketLog, interrupt: Interrupt, pace: Double
    private let state: LinkState
    private var link: GuardedTransport
    private var session: Session

    /// `pace` scales the pauses after edits (1 on a pedal, 0 in the tests).
    static func open(_ connector: any KitConnector, safety: SafetyGuard, log: PacketLog, interrupt: Interrupt, pace: Double) async throws -> PedalDriver {
        let state = LinkState()
        safety.forgetPedal()
        let transport: any NanoTransport
        do { transport = try await connector.connect(onLost: { state.lose() }) }
        catch let e as KitError { throw e }
        catch { throw KitError.stopped("Could not connect: \(error)") }
        log.note("connected")
        let driver = PedalDriver(transport, state, safety, log, interrupt, pace)
        // A link that can't be used is closed, or the next attempt would share the pedal with it.
        do { await driver.pause(500); safety.forgetPedal(); try await driver.start() } catch { await driver.close(); throw error }
        return driver
    }
    private init(_ t: any NanoTransport, _ state: LinkState, _ safety: SafetyGuard, _ log: PacketLog, _ interrupt: Interrupt, _ pace: Double) {
        transport = t; self.state = state; self.safety = safety; self.log = log; self.interrupt = interrupt; self.pace = pace
        link = GuardedTransport(t, log: log, safety: safety)
        session = Session(transport: link)
        state.set(session)
    }
    private func start() async throws {
        do { _ = try await session.connect() } catch { throw mapped(error, "reading the pedal") }
        try check()
    }
    /// A fresh session on the same link after something went wrong on it: late replies are drained first.
    func renew() async throws {
        await session.linkLost()
        await pause(1500)
        safety.forgetPedal()
        link = GuardedTransport(transport, log: log, safety: safety)
        session = Session(transport: link)
        state.set(session)
        if state.lost { throw KitError.linkLost }
        try await start()
    }
    func close() async {
        await session.disconnect()
        state.lose()   // whatever still uses this driver needs a new connection
        log.note("disconnected by the kit")
    }
    var lost: Bool { state.lost }

    // MARK: basics

    func check() throws {
        if let r = link.refusal { throw KitError.refused(r) }
        if state.lost { throw KitError.linkLost }
        if let v = safety.violation { throw KitError.unexpected(v) }
        if interrupt.stopsTheRun { throw KitError.interrupted }
    }
    private func mapped(_ error: Error, _ what: String) -> Error {
        do { try check() } catch { return error }
        if case TransportError.timeout = error { return KitError.unexpected("no reply to \"\(what)\"") }
        return KitError.linkLost
    }
    func pause(_ ms: Double) async { if pace > 0 { try? await Task.sleep(for: .milliseconds(ms * pace)) } }

    func request(_ bytes: [UInt8], expecting: UInt32, timeout: TimeInterval = 5) async throws -> [UInt8] {
        try check()
        let what = MessageNames.describe(Frame.type(of: bytes) ?? 0, Frame.body(of: bytes) ?? [])
        do {
            let reply = try await session.request(bytes, label: what, expecting: expecting, timeout: timeout)
            try check()
            return reply
        } catch let e as KitError { throw e } catch { throw mapped(error, what) }
    }
    /// Time spent in `provePreset`, for the timing test.
    private(set) var proving: Duration = .zero
    /// Asks the pedal which preset is loaded, before every message that depends on it (the guard lets none go without).
    /// Another one than the kit loaded ends the test here.
    private func provePreset() async throws {
        let clock = ContinuousClock(), start = clock.now
        _ = try await stateBody()
        proving += clock.now - start
    }
    /// A live edit: no reply of its own, so a state read confirms it later.
    func send(_ bytes: [UInt8], pause ms: Double = 60) async throws {
        try await provePreset()
        guard await session.send(bytes, label: MessageNames.describe(Frame.type(of: bytes) ?? 0, Frame.body(of: bytes) ?? [])) else { try check(); throw KitError.linkLost }
        await pause(ms)
        try check()
    }
    /// A request the pedal answers with field 4 (or `status`) = 1.
    private func confirmed(_ bytes: [UInt8], expecting: UInt32, status: Int = 4, index: Int? = nil) async throws {
        let reply = ProtoFields.parse(try await request(bytes, expecting: expecting, timeout: 10))
        let what = MessageNames.describe(Frame.type(of: bytes) ?? 0, Frame.body(of: bytes) ?? [])
        guard reply.int(status) == 1 else { throw KitError.unexpected("the pedal did not confirm \"\(what)\"") }
        if let index, Int(reply.int(3) ?? 0) != index { throw KitError.unexpected("the pedal confirmed preset \(Int(reply.int(3) ?? 0) + 1) for \"\(what)\"") }
    }

    // MARK: reads

    func lists() async throws -> [UInt8] { try await request(Writes.metadataRequest, expecting: 2, timeout: 10) }
    func settings() async throws -> [UInt8] { try await request(Writes.settingsRequest, expecting: 66) }
    func stateBody() async throws -> [UInt8] { try await request(Writes.stateRequest, expecting: 2) }
    /// Everything the pedal tells about the loaded preset. Effects that are off are listed, not read.
    func readLoadedPreset() async throws -> PresetState {
        let body = try await stateBody(), d = StateDump.parse(body)
        var out = PresetState(index: d.presetIndex, state: Hex.text(body), expression: "")
        for slot in Slot.allCases {
            guard let fx = d.fx[slot.rawValue], let id = fx.modelIdHex, id != "00" else { continue }
            if fx.on { out.effects[slot.rawValue] = Hex.text(try await request(Writes.fxParamRefresh(slot), expecting: 138)) } else { out.unread.append(slot.rawValue) }
        }
        if d.cabOn { out.cab = Hex.text(try await request(KitFrames.cabRead(preset: d.presetIndex, slot: d.cabSlot), expecting: 96)) }
        out.expression = Hex.text(try await request(Writes.expressionRead(index: d.presetIndex), expecting: 61))
        return out
    }

    // MARK: writes

    /// Loads a preset and checks that it is the one asked for, unedited, and that the mute still holds.
    @discardableResult
    func load(_ index: Int, footswitch slot: Int) async throws -> StateDump {
        try await confirmed(Messages.presetChange(index: index, footswitchSlot: slot), expecting: 30)
        let d = StateDump.parse(try await stateBody())
        guard d.presetIndex == index else { throw KitError.unexpected("preset \(index + 1) was asked for and preset \(d.presetIndex + 1) is loaded") }
        guard !d.dirty else { throw KitError.unexpected("preset \(index + 1) has unsaved edits right after loading") }
        _ = try await settings()
        return d
    }
    func setOutputMute(_ on: Bool) async throws {
        try await confirmed(Writes.monitoring(.outputs, on: on), expecting: 68, status: 3)
        guard DeviceSettings.parse(try await settings()).muteOutputs == on else { throw KitError.unexpected("Mute Guitar Output reads \(on ? "off" : "on") after switching it \(on ? "on" : "off")") }
    }
    func save(_ index: Int, name: String) async throws { try await provePreset(); try await confirmed(Writes.save(index: index, name: name), expecting: 4, index: index) }
    func empty(_ index: Int) async throws { try await provePreset(); try await confirmed(Writes.deletePreset(index: index), expecting: 51, index: index) }
    func writeExpression(_ index: Int, _ set: ExpressionAssignments) async throws { try await provePreset(); try await confirmed(Writes.expressionSave(index: index, set), expecting: 63, status: 3) }
    func requestExpression(_ index: Int) async throws -> [UInt8] { try await request(Writes.expressionRead(index: index), expecting: 61) }
}
