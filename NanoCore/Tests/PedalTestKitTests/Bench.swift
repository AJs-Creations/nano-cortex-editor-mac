import Foundation
import XCTest
import NanoCore
@testable import PedalTestKit

/// Links to a fake pedal that a test can listen to, change and cut.
final class TestLink: KitConnector, @unchecked Sendable {
    /// Who answers, by connection; the last one stays.
    private let pedals: [FakePedal], ids: [String]
    private let lock = NSLock()
    private var _connections = 0, _asked: [String?] = [], _packets: [[UInt8]] = []
    /// Rewrites an answer on its way to the kit; nil loses it.
    var change: (@Sendable (UInt32, [UInt8]) -> [UInt8]?)?
    /// Runs, and is waited for, before the pedal gets packet n (1-based, over all connections).
    var before: (@Sendable (Int, [UInt8]) async -> Void)?
    /// Packet n: the link drops, or the write never comes back.
    var cutAt: Int?, hangAt: Int?

    init(_ pedals: FakePedal..., ids: [String] = ["LINK-A"]) { self.pedals = pedals; self.ids = ids }
    var packets: [[UInt8]] { lock.withLock { _packets } }
    var types: Set<UInt32> { Set(packets.compactMap { Frame.type(of: $0) }) }
    var connections: Int { lock.withLock { _connections } }
    /// The device each connection was restricted to.
    var restrictedTo: [String?] { lock.withLock { _asked } }

    func connect(only: String?) async throws -> (transport: any NanoTransport, link: String) {
        let n = lock.withLock { () -> Int in _asked.append(only); defer { _connections += 1 }; return _connections }
        let wire = OneLink(Inner(self, pedals[min(n, pedals.count - 1)]))
        return (wire, ids[min(n, ids.count - 1)])
    }
    private final class Inner: NanoTransport, @unchecked Sendable {
        let owner: TestLink, pedal: FakePedal
        init(_ o: TestLink, _ p: FakePedal) { owner = o; pedal = p }
        func write(_ bytes: [UInt8]) async throws {
            let n = owner.lock.withLock { () -> Int in owner._packets.append(bytes); return owner._packets.count }
            await owner.before?(n, bytes)
            if n == owner.hangAt { try await Task.sleep(for: .seconds(3600)) }
            if n == owner.cutAt { throw TransportError.notConnected }
            try await pedal.write(bytes)
        }
        func disconnect() async {}
        func subscribe() -> AsyncStream<[UInt8]> {
            let packets = pedal.subscribe(), owner = owner
            return AsyncStream { c in
                let task = Task {
                    var whole = Frame.Reassembler()
                    for await p in packets {
                        guard let m = whole.feed(p) else { continue }
                        guard let body = owner.change.map({ $0(m.type, m.body) }) ?? m.body else { continue }
                        Frame.chunks(body: body, type: m.type, pad: false).forEach { c.yield($0) }
                    }
                    c.finish()
                }
                c.onTermination = { _ in task.cancel() }
            }
        }
    }
}

/// A body without one of its fields.
func without(_ field: Int, _ b: [UInt8]) -> [UInt8] {
    var out: [UInt8] = [], i = 0
    while i < b.count {
        let start = i
        guard let (tag, n) = Varint.read(b, at: i) else { break }
        i = n
        switch tag & 7 {
        case 0: i = Varint.read(b, at: i)!.1
        case 1: i += 8
        case 2: let (l, s) = Varint.read(b, at: i)!; i = s + Int(l)
        default: i += 4
        }
        if Int(tag >> 3) != field { out += b[start..<i] }
    }
    return out
}
final class Lines: @unchecked Sendable {
    private let lock = NSLock(); private var _all: [String] = []
    func add(_ s: String) { lock.withLock { _all.append(s) } }
    var all: [String] { lock.withLock { _all } }
    var text: String { all.joined(separator: "\n") }
}
struct Bench {
    let pedal: FakePedal, root = FileManager.default.temporaryDirectory.appendingPathComponent("kit-tests-\(UUID().uuidString)"), lines = Lines()
    static func state() -> DemoState { var s = DemoState.demo(); s.deviceId = "0123abcd"; return s }
    init(_ s: DemoState = Bench.state()) async { pedal = FakePedal(state: s); await pedal.setReplyDelay(0) }
    func clean() { try? FileManager.default.removeItem(at: root) }
    func look(_ link: TestLink) async throws -> LookResult { try await Look(link, RunFolder(root), show: { [lines] in lines.add($0) }).run() }
}
