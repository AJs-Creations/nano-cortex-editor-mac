// The link to the pedal, abstracted so the session logic runs headless.
// `BluetoothTransport` (app target, CoreBluetooth) and `FakePedal` (here) both implement it.

import Foundation

public protocol NanoTransport: Sendable {
    /// A fresh stream of C305 notifications for one session. Cancelling its consumer ends only that stream;
    /// the transport keeps the link and can hand out another one (reconnects).
    func subscribe() -> AsyncStream<[UInt8]>
    /// One C304 write with response. Throws when the link is gone.
    func write(_ bytes: [UInt8]) async throws
    func disconnect() async
}

public enum TransportError: Error, Sendable { case notConnected, timeout(String), refused(String)
    /// It never went out, so it changed nothing. With the others the pedal may have got it.
    case notSent(String)
    /// Submitted to the underlying transport (e.g. CoreBluetooth `writeValue`), then cancelled before ack:
    /// the pedal MAY have received it, so callers MUST treat it as possibly sent (never unlock stale state!).
    case cancelledAfterSubmission
    /// Submitted to the underlying transport (e.g. CoreBluetooth `writeValue`), then disconnected before ack:
    /// the pedal MAY have received it, so `missing[write]` MUST NOT be rolled back as proven unsent!
    case disconnectedAfterSubmission
    /// The same, because the pedal went to another preset than the one it was meant for.
    case presetChanged
    /// No answer that counts: it names another preset than the one asked for, or none, or an earlier one to the same question is still
    /// missing. What is read from the pedal afterwards decides (DECISIONS #60).
    case otherAnswer
}

/// The pedal answered a preset change with a no (type 30 without field 4 = 1). `reported`: the preset it said it is on when asked
/// right after, nil when that could not be read. Both are 0-based; the text counts from 1. `dirty`: whether that preset has unsaved
/// edits, nil when that could not be read. Another preset change would drop them, so whoever wants to try again looks here first.
public struct PresetRefused: Error, Equatable, Sendable, CustomStringConvertible {
    public let requested: Int, reported: Int?, dirty: Bool?
    public init(requested: Int, reported: Int?, dirty: Bool? = nil) { self.requested = requested; self.reported = reported; self.dirty = dirty }
    public var description: String {
        "The pedal refused to load preset \(requested + 1)" + (reported.map { $0 == requested ? "." : "; it is still on preset \($0 + 1)." } ?? "; which preset it is on could not be read.")
    }
}

/// Fan-out of notification packets to any number of per-session streams.
public final class NotificationHub: @unchecked Sendable {
    private let lock = NSLock()
    private var subscribers: [UUID: AsyncStream<[UInt8]>.Continuation] = [:]
    public init() {}
    public func subscribe() -> AsyncStream<[UInt8]> {
        let id = UUID()
        return AsyncStream { c in
            lock.lock(); subscribers[id] = c; lock.unlock()
            c.onTermination = { [weak self] _ in guard let self else { return }; self.lock.lock(); self.subscribers[id] = nil; self.lock.unlock() }
        }
    }
    public func yield(_ packet: [UInt8]) {
        lock.lock(); let subs = Array(subscribers.values); lock.unlock()
        subs.forEach { $0.yield(packet) }
    }
    public func finishAll() {
        lock.lock(); let subs = Array(subscribers.values); subscribers.removeAll(); lock.unlock()
        subs.forEach { $0.finish() }
    }
}
