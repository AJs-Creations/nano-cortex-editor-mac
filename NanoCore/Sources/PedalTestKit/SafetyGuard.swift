// The last check before a packet leaves the Mac. Every frame the kit sends passes `clear(tx:)`, whatever the test code
// above it does; a frame that is not on this list is never sent. The guard also reads every reply, so it knows which
// preset is loaded, which effects are on and whether the output is muted, from what the pedal said and not from what
// was asked. docs/PEDAL-TEST-KIT.md lists the rules.

import Foundation
import NanoCore

public final class SafetyGuard: @unchecked Sendable {
    private let lock = NSLock()
    public init() {}

    // MARK: what the run allows

    /// Reads only, until the snapshot is on disk and the operator has confirmed the backup.
    private var armed = false
    /// Preset index → the one name the kit may save there. Only presets that were empty in the snapshot.
    private var testPresets: [Int: String] = [:]
    private var unmutedAllowed = false
    private var handsOn = false

    public func arm(testPresets: [Int: String]) { lock.withLock { armed = true; self.testPresets = testPresets } }
    /// The operator agreed to go on without a confirmed mute (restoring only).
    public func allowUnmuted() { lock.withLock { unmutedAllowed = true } }
    /// The operator is turning knobs on the pedal (the gate test): reports of that are expected.
    public func setHandsOn(_ on: Bool) { lock.withLock { handsOn = on } }

    // MARK: what the pedal last said (nil = not known)

    private var active: Int?
    /// The preset the kit loaded last on this connection: the one every edit is meant for.
    private var wanted: Int?
    /// The pedal has said that `wanted` is loaded, and no edit has gone out since. The messages don't name the preset
    /// they are for, so each one needs its own state read: somebody may have stepped on a footswitch in between.
    private var proven = false
    private var effectOn: [Slot: Bool] = [:]
    private var _muted: Bool?
    private var waiting: [UInt32: Int] = [:]
    private var echoes: [[UInt64]] = []
    private var _violation: String?

    public var muted: Bool? { lock.withLock { _muted } }
    public var activePreset: Int? { lock.withLock { active } }
    /// The first thing the pedal said that nothing had asked for.
    public var violation: String? { lock.withLock { _violation } }
    /// A new connection: nothing is known until the pedal says it again. What the run allows stays.
    public func forgetPedal() {
        lock.withLock { active = nil; wanted = nil; proven = false; effectOn = [:]; _muted = nil; waiting = [:]; echoes = []; _violation = nil; handsOn = false }
    }

    // MARK: sending

    static let replies: [UInt32: UInt32] = [1: 2, 3: 4, 17: 18, 29: 30, 50: 51, 60: 61, 62: 63, 65: 66, 67: 68, 76: 77, 95: 96, 137: 138]

    /// What depends on the preset that is loaded: the live edits, storing, emptying.
    static let presetWrites: Set<UInt32> = [3, 26, 28, 31, 50, 62, 94, 99, 136]

    /// nil: the packet may go, and is counted as sent. Otherwise why it may not.
    public func clear(tx packet: [UInt8]) -> String? {
        lock.withLock {
            guard let type = Frame.type(of: packet), let body = Frame.body(of: packet) else { return "not a single plain message" }
            if let why = refusal(type, body, packet) ?? (Self.presetWrites.contains(type) && !proven ? Self.notProven : nil) { return why }
            let f = ProtoFields.parse(body)
            if let reply = Self.replies[type] { waiting[reply, default: 0] += 1 }
            if Self.presetWrites.contains(type) { proven = false }
            switch type {
            case 29: active = nil; effectOn = [:]; wanted = Int(Int64(bitPattern: f.int(4) ?? 0))
            case 67: _muted = nil
            case 31: if let s = slot(f, base: 4) { effectOn[s] = nil }; echoes.append([31, f.int(3) ?? 0, f.int(4) ?? 0])
            case 136: if let s = slot(f, base: 0) { effectOn[s] = nil }
            case 26: echoes.append([26, f.int(3) ?? 0, f.int(4) ?? 0])
            default: break
            }
            if echoes.count > 64 { echoes.removeFirst() }
            return nil
        }
    }

    private func slot(_ f: ProtoFields, base: UInt64) -> Slot? { Slot.allCases.first { $0.modelSlot + base == (f.int(3) ?? 0) } }

    private func refusal(_ type: UInt32, _ body: [UInt8], _ packet: [UInt8]) -> String? {
        let f = ProtoFields.parse(body)
        let index = Int(truncatingIfNeeded: f.int(3) ?? 0)
        switch type {
        // Reads.
        case 1: return packet == Writes.stateRequest || packet == Writes.metadataRequest ? nil : "an unknown state request"
        case 17, 60, 65, 76, 95: return nil
        case 30: return packet == Messages.presetChangeAck ? nil : "only the plain acknowledgement"
        case 137:
            guard let s = slot(f, base: 0) else { return "an unknown effect slot" }
            return effectOn[s] == true ? nil : "\(s.title) is not confirmed on: reading the parameters of an effect that is off can crash the pedal"
        // The only global setting the kit touches.
        case 67:
            guard armed else { return Self.notArmed }
            return [true, false].contains { packet == Writes.monitoring(.outputs, on: $0) } ? nil : "the only setting the kit changes is Mute Guitar Output"
        // Loading a preset (never an assignment).
        case 29:
            if let why = notReady { return why }
            let to = Int(Int64(bitPattern: f.int(4) ?? 0))
            guard (0..<64).contains(to), (0...4).contains(where: { packet == Messages.presetChange(index: to, footswitchSlot: $0) }) else { return "only a plain preset load, never a footswitch assignment" }
            return nil
        // Storing.
        case 3:
            if let why = notReady ?? notOnTestPreset { return why }
            guard let name = testPresets[index] else { return "preset \(index + 1) is not a confirmed empty test preset" }
            return packet == Writes.save(index: index, name: name) ? nil : "a test preset is only saved as \"\(name)\""
        case 50:
            if let why = notReady { return why }
            guard testPresets[index] != nil, packet == Writes.deletePreset(index: index) else { return "preset \(index + 1) is not a confirmed empty test preset" }
            return active != nil && active != index ? nil : "a preset is only emptied while another one is loaded"
        case 62:
            if let why = notReady ?? notOnTestPreset { return why }
            return index == active ? nil : "expression is only written to the loaded test preset"
        // Live edits: only while a test preset is loaded.
        case 26:
            return notReady ?? notOnTestPreset ?? ([0, 1, 2, 3, 4, 10, 11].contains(index) ? nil : "control \(index) is not one the kit changes")
        case 28:
            if let why = notReady ?? notOnTestPreset { return why }
            let v = f.int(4) ?? 0
            return (index == 4 && v < 25) || (index == 3 && v <= 5) || (index == 1 && v == 0) ? nil : "only selecting an existing capture or cab slot"
        case 31: return notReady ?? notOnTestPreset ?? ((4...9).contains(index) ? nil : "block \(index) is not one the kit switches")
        case 94:
            if let why = notReady ?? notOnTestPreset { return why }
            return !f.fields.isEmpty && Set(f.fields.keys).isSubset(of: [5, 6, 7]) ? nil : "a cab's mic and position belong to the slot and change every preset that uses it"
        case 99, 136: return notReady ?? notOnTestPreset ?? (slot(f, base: 0) == nil ? "an unknown effect slot" : nil)
        case 78, 80: return "loading a capture or IR into a slot can't be undone"
        default: return "message type \(type) is not one this kit sends"
        }
    }
    private static let notProven = "the pedal has not said which preset is loaded since the last message"
    private static let notArmed = "no writes before the snapshot is saved and the backup confirmed"
    private var notReady: String? {
        guard armed else { return Self.notArmed }
        return _muted == true || unmutedAllowed ? nil : "the output is not confirmed muted"
    }
    private var notOnTestPreset: String? {
        guard let active, testPresets[active] != nil else { return "the loaded preset is not a confirmed empty test preset" }
        return nil
    }

    // MARK: receiving

    /// Takes in a complete message. Sets `violation` at the first one that nothing asked for.
    public func observe(rx type: UInt32, _ body: [UInt8]) {
        lock.withLock {
            let f = ProtoFields.parse(body)
            if Self.replies.values.contains(type) {
                if let n = waiting[type], n > 0 { waiting[type] = n - 1 }
                else if type != 66 { violate("the pedal sent a \"\(MessageNames.name(type))\" message nobody asked for") }
            }
            switch type {
            case 2:
                let now = Int(f.int(13) ?? 0)
                active = now
                proven = now == wanted
                if let wanted, now != wanted { violate("preset \(now + 1) is loaded instead of preset \(wanted + 1)") }
                let off = f.first(31)?.bytes ?? []
                // An empty slot has no model: there is nothing to read in it, whatever its on/off byte says.
                for (i, s) in Slot.allCases.enumerated() { effectOn[s] = i < off.count && off[i] == 0 && (f.int(s.stateField) ?? 0) != 0 }
            case 66:
                let now = DeviceSettings.parse(body).muteOutputs
                if _muted == true, !now { violate("Mute Guitar Output went off by itself") }
                _muted = now
            case 29: active = nil; proven = false; effectOn = [:]; violate("the preset was changed on the pedal")
            case 26, 31, 99:
                if type == 31, f.int(3) == nil { break }   // a bare "something changed" notice follows loads and deletes
                if type == 31, let s = slot(f, base: 4) { effectOn[s] = nil }
                if handsOn || echoes.contains([UInt64(type), f.int(3) ?? 0, f.int(4) ?? 0]) { break }
                violate("a control was changed on the pedal (\(MessageNames.name(type)))")
            case 28, 64, 94, 115: break   // notices that follow the kit's own messages
            default:
                if !Self.replies.values.contains(type), !handsOn { violate("the pedal sent message type \(type), which this kit doesn't expect") }
            }
        }
    }
    private func violate(_ what: String) { if _violation == nil { _violation = what } }
}

/// The link with the log and the guard in it. The session above it can't reach the pedal any other way.
final class GuardedTransport: NanoTransport, @unchecked Sendable {
    private let inner: any NanoTransport, log: PacketLog, safety: SafetyGuard
    private let lock = NSLock()
    private var _refusal: String?
    init(_ inner: any NanoTransport, log: PacketLog, safety: SafetyGuard) { self.inner = inner; self.log = log; self.safety = safety }

    /// The first packet kept back, and why.
    var refusal: String? { lock.withLock { _refusal } }

    func write(_ bytes: [UInt8]) async throws {
        let type = Frame.type(of: bytes) ?? 0, what = MessageNames.describe(type, Frame.body(of: bytes) ?? [])
        if let why = safety.clear(tx: bytes) {
            log.refused(bytes, "\(what): \(why)")
            lock.withLock { if _refusal == nil { _refusal = "\(what): \(why)" } }
            throw TransportError.refused(why)
        }
        log.tx(bytes, what)
        do { try await inner.write(bytes) } catch { log.note("the write failed: \(error)"); throw error }
    }
    func subscribe() -> AsyncStream<[UInt8]> {
        let packets = inner.subscribe()
        return AsyncStream { c in
            let task = Task { [log, safety] in
                var whole = Frame.Reassembler()
                for await packet in packets {
                    let message = whole.feed(packet)
                    log.rx(packet, message.map { MessageNames.name($0.type) } ?? "part of a longer message")
                    if let message { safety.observe(rx: message.type, message.body) }
                    c.yield(packet)
                }
                c.finish()
            }
            c.onTermination = { _ in task.cancel() }
        }
    }
    func disconnect() async { await inner.disconnect() }
}
