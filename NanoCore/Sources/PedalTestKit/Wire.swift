// One connection to one pedal. The kit asks one question at a time and waits for its answer; the first thing that goes
// wrong ends the connection for good. Nothing can be asked before the pedal has said who it is.

import Foundation
import NanoCore

public enum KitError: Error, Equatable, CustomStringConvertible {
    /// The last check kept a packet back: a fault in the kit. It was not sent.
    case refused(String)
    case unexpected(String)
    case linkLost
    /// The pedal confirmed a save or a delete of another preset than the one asked for. Nothing is written after that.
    case wrongPreset(String)
    /// Not the pedal this run belongs to.
    case anotherPedal
    /// The kit decided not to go on.
    case stopped(String)

    public var description: String {
        switch self {
        case .refused(let why): "The kit's own last check kept back a message (\(why)). It was not sent."
        case .unexpected(let what): "Unexpected: \(what)."
        case .wrongPreset(let what): "The pedal answered for another preset: \(what). Nothing more was saved or emptied."
        case .linkLost: "The connection to the pedal was lost."
        case .anotherPedal: "This is not the pedal of this run."
        case .stopped(let why): why
        }
    }
}

/// Who the pedal is: its serial number, never a name or something it shares with others of the same firmware.
public struct PedalIdentity: Codable, Equatable, Sendable {
    public var serial: String
    /// The full firmware build, like "2.3.0+1a2b3c4d".
    public var build: String
    public var name: String
    /// The Bluetooth id this Mac knows it by: the one device a later run connects to.
    public var link: String

    /// From the answer to `KitMessage.identity`; nil without a serial number or a firmware.
    init?(_ body: [UInt8], link: String) {
        guard let f = ProtoFields.whole(body), let serial = f.string(6), !serial.isEmpty, let build = f.string(5), !build.isEmpty else { return nil }
        self.serial = serial; self.build = build; self.name = f.string(7) ?? ""; self.link = link
    }
    /// The same pedal on the same firmware.
    func matches(_ other: PedalIdentity) -> Bool { serial == other.serial && build == other.build }
}

/// Opens a link: Bluetooth in the tool, the fake pedal in the dry run and the tests. `only`: the one device it may be.
public protocol KitConnector: Sendable {
    func connect(only: String?) async throws -> (transport: any NanoTransport, link: String)
}

/// A transport that is good for one connection: once lost it stays lost, even if the link below comes back by itself.
/// What was proven about the pedal holds for one connection only.
public final class OneLink: NanoTransport, @unchecked Sendable {
    private let inner: any NanoTransport, lock = NSLock()
    private var lost = false, ends: [AsyncStream<[UInt8]>.Continuation] = []
    public init(_ inner: any NanoTransport) { self.inner = inner }
    public func lose() {
        let e = lock.withLock { () -> [AsyncStream<[UInt8]>.Continuation] in lost = true; defer { ends = [] }; return ends }
        e.forEach { $0.finish() }
    }
    public func write(_ bytes: [UInt8]) async throws {
        if lock.withLock({ lost }) { throw TransportError.notConnected }
        try await inner.write(bytes)
    }
    public func subscribe() -> AsyncStream<[UInt8]> {
        let packets = inner.subscribe()
        return AsyncStream { c in
            if lock.withLock({ if !lost { ends.append(c) }; return lost }) { c.finish(); return }
            let task = Task { for await p in packets { c.yield(p) }; c.finish() }
            c.onTermination = { _ in task.cancel() }
        }
    }
    public func disconnect() async { lose(); await inner.disconnect() }
}

actor Wire {
    private let transport: any NanoTransport, check: LastCheck, log: PacketLog
    private var reader: Task<Void, Never>?
    private var fault: KitError?
    /// The question that is open. It is settled when its packet has gone out and its answer is in, in whichever order the Mac
    /// hears of the two: an answer doesn't make up for a write that failed.
    private struct Question { let number: Int, reply: UInt32?, answer: CheckedContinuation<[UInt8], Error>; var written = false, body: [UInt8]? }
    private var waiting: Question?
    private var number = 0
    /// Who answered on this connection.
    private(set) var pedal: PedalIdentity!
    /// Messages nobody asked for that mean no harm, by type.
    private(set) var notices: [UInt32: Int] = [:]
    /// The slowest answer, for the report.
    private(set) var slowest: (text: String, ms: Double) = ("", 0)

    /// Connects and asks the pedal who it is. `expecting`: the run's pedal; another one is let go at once.
    static func open(_ connector: any KitConnector, expecting: PedalIdentity?, check: LastCheck, log: PacketLog) async throws -> Wire {
        let (transport, link): (any NanoTransport, String)
        do { (transport, link) = try await connector.connect(only: expecting?.link) }
        catch let e as KitError { throw e }
        catch { throw KitError.stopped("Could not connect: \(error)") }
        log.note("connected")
        check.forget()
        let wire = Wire(transport, check, log)
        do { try await wire.start(link, expecting) } catch { await wire.close(); throw error }
        return wire
    }
    private init(_ t: any NanoTransport, _ c: LastCheck, _ l: PacketLog) { transport = t; check = c; log = l }

    private func start(_ link: String, _ expecting: PedalIdentity?) async throws {
        let packets = transport.subscribe()
        reader = Task { [weak self, log] in
            var whole = Frame.Reassembler()
            for await packet in packets {
                let message = whole.feed(packet)
                log.rx(packet, message.map { Incoming.name($0.type) } ?? "part of a longer message")
                if let message { await self?.heard(message.type, message.body) }
            }
            await self?.end(.linkLost)
        }
        guard let who = PedalIdentity(try await ask(.identity), link: link) else { throw KitError.unexpected("the pedal did not give its serial number and firmware") }
        if let expecting, !who.matches(expecting) || who.link != expecting.link { throw KitError.anotherPedal }
        pedal = who
    }
    func close() async {
        end(.linkLost)
        reader?.cancel()
        await transport.disconnect()
        log.note("disconnected by the kit")
    }

    /// Controls the kit has set, as the pedal may repeat them back.
    private var sent: [[UInt64]] = []
    /// The operator is turning controls on the pedal right now.
    private var handsOn = false
    func setHandsOn(_ on: Bool) { handsOn = on }
    /// nil while the connection is good.
    var broken: KitError? { fault }
    /// The pedal reported a change the kit did not make.
    private(set) var touched = false

    /// Asks and returns the body of the answer (empty for a message the pedal doesn't answer: it has been sent then). The
    /// time limit covers the sending too.
    @discardableResult
    func ask(_ message: KitMessage) async throws -> [UInt8] {
        if let fault { throw fault }
        guard waiting == nil else { throw KitError.refused("two questions at once") }
        number += 1
        let n = number, clock = ContinuousClock(), start = clock.now
        let body: [UInt8] = try await withCheckedThrowingContinuation { c in
            waiting = Question(number: n, reply: message.reply, answer: c, body: message.reply == nil ? [] : nil)
            Task {
                do { try await send(message); written(n) } catch { end(n, error as? KitError ?? .linkLost) }
            }
            Task {
                try? await Task.sleep(for: .seconds(message.patience))
                end(n, .unexpected("no answer to \"\(message.text)\" within \(Int(message.patience)) s"))
            }
        }
        let took = clock.now - start, ms = Double(took.components.seconds) * 1000 + Double(took.components.attoseconds) / 1e15
        if ms > slowest.ms { slowest = (message.text, ms) }
        return body
    }

    /// The only place a packet leaves the kit.
    private func send(_ message: KitMessage) async throws {
        let packet = message.bytes
        if let why = check.refusal(packet) { log.refused(packet, "\(message.text): \(why)"); throw KitError.refused("\(message.text): \(why)") }
        log.tx(packet, message.text)
        if !message.isRead, message.reply == nil { sent.append(Self.control(Frame.type(of: packet) ?? 0, Frame.body(of: packet) ?? [])); if sent.count > 64 { sent.removeFirst() } }
        do { try await transport.write(packet) } catch { log.note("the write failed: \(error)"); throw KitError.linkLost }
    }

    private static func control(_ type: UInt32, _ body: [UInt8]) -> [UInt64] { let f = ProtoFields.parse(body); return [UInt64(type), f.int(3) ?? 0, f.int(4) ?? 0] }
    private func written(_ n: Int) { if waiting?.number == n { waiting?.written = true; settle() } }
    private func settle() { if let w = waiting, w.written, let body = w.body { waiting = nil; w.answer.resume(returning: body) } }

    private func heard(_ type: UInt32, _ body: [UInt8]) {
        check.heard(type, body)
        if let w = waiting, w.reply == type, w.body == nil { waiting?.body = body; settle(); return }
        if Incoming.replies.contains(type) { end(.unexpected("the pedal sent \"\(Incoming.name(type))\", which nobody asked for")) }
        else if handsOn, type != 29 { notices[type, default: 0] += 1 }
        else if check.changing, Incoming.follows.contains(type), type != 31 || ProtoFields.parse(body).int(3) == nil { notices[type, default: 0] += 1 }   // follows the kit's own loads and edits
        else if check.changing, sent.contains(Self.control(type, body)) { notices[type, default: 0] += 1 }
        else if Incoming.changes.contains(type) { touched = true; end(.unexpected("something was changed on the pedal (\(Incoming.name(type)))")) }
        else { notices[type, default: 0] += 1 }
    }
    /// Ends the connection: whoever waits hears why, and so does everyone who asks later.
    private func end(_ why: KitError) {
        if fault == nil { fault = why }
        if let w = waiting { waiting = nil; w.answer.resume(throwing: fault!) }
    }
    /// The same, if question `n` is still open.
    private func end(_ n: Int, _ why: KitError) { if waiting?.number == n { end(why) } }
}
