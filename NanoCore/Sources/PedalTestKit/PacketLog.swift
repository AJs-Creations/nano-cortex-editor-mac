// Every packet in both directions, written to disk before it is sent or handled, so the log is complete up to the
// moment anything goes wrong. Private to the owner: it holds preset names and an id of the pedal.

import Foundation
import NanoCore

public final class PacketLog: @unchecked Sendable {
    private let lock = NSLock()
    private let handle: FileHandle?
    /// Shows a line on screen too (the dry run prints what would be sent).
    private let echo: (@Sendable (String) -> Void)?
    private var _sent = 0, _received = 0, _failure: String?
    private let write: @Sendable (FileHandle, Data) throws -> Void
    /// Why the log on disk is not complete; nil while it is.
    public var failure: String? { lock.withLock { _failure } }
    public var sent: Int { lock.withLock { _sent } }
    public var received: Int { lock.withLock { _received } }

    public init(url: URL?, echo: (@Sendable (String) -> Void)? = nil, write: @escaping @Sendable (FileHandle, Data) throws -> Void = { try $0.write(contentsOf: $1) }) throws {
        self.echo = echo; self.write = write
        guard let url else { handle = nil; return }
        if !FileManager.default.fileExists(atPath: url.path) {
            guard FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600]) else { throw KitError.stopped("Can't write the packet log at \(url.path).") }
        }
        handle = try FileHandle(forWritingTo: url)
        try handle?.seekToEnd()
    }
    deinit { try? handle?.close() }

    public func tx(_ packet: [UInt8], _ what: String) { lock.withLock { _sent += 1 }; line("TX", what, packet) }
    public func rx(_ packet: [UInt8], _ what: String) { lock.withLock { _received += 1 }; line("RX", what, packet) }
    /// A packet the guard kept back: it never reached the link.
    public func refused(_ packet: [UInt8], _ why: String) { line("REFUSED", why, packet) }
    public func note(_ text: String) { line("--", text, nil) }

    private func line(_ kind: String, _ what: String, _ packet: [UInt8]?) {
        let text = kind + "  " + what + (packet.map { "  |  " + Hex.text($0) } ?? "")
        lock.withLock {
            guard let handle else { return }
            do { try write(handle, Data((Date().formatted(.iso8601.time(includingFractionalSeconds: true)) + "  " + text + "\n").utf8)) } catch { if _failure == nil { _failure = "\(error)" } }
        }
        echo?(text)
    }
}
