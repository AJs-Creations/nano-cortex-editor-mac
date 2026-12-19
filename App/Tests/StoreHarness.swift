// The editor itself (PedalStore, AgentBridge) against NanoCore's fake pedal: no window, no Bluetooth, its own log file.
import XCTest
import NanoCore

@MainActor
final class StoreRig {
    let store: PedalStore
    let pedal: FakePedal
    let bridge: AgentBridge
    private let log: URL

    /// `firmware` "2.2.1": the tempo frames from before 2.3.
    init(firmware: String = "2.3.0") async throws {
        UserDefaults.standard.set(true, forKey: "ai.noActivate")   // of the test runner, not the app's
        log = FileManager.default.temporaryDirectory.appending(path: "nano-store-\(UUID().uuidString)/activity.log")
        store = PedalStore(logFile: log)
        await store.connect(demo: true, firmware: firmware, demoReplyMs: 5)
        pedal = try XCTUnwrap(store.demoPedal)
        let contract = try XCTUnwrap(Bundle(for: StoreRig.self).url(forResource: "tools", withExtension: "json"))
        bridge = AgentBridge(store: store, cloud: CloudController(offline: true), contract: try MCPContract(data: Data(contentsOf: contract)))
        XCTAssertNotNil(store.state, "connected and read")
        try await settled()
    }
    func close() async { await store.disconnect(); try? FileManager.default.removeItem(at: log.deletingLastPathComponent()) }

    func until(_ what: String, seconds: Double = 8, file: StaticString = #filePath, line: UInt = #line, _ ok: () async -> Bool) async throws {
        let end = Date().addingTimeInterval(seconds)
        while !(await ok()) {
            guard Date() < end else { XCTFail("never came: \(what)\n" + store.log.suffix(12).joined(separator: "\n"), file: file, line: line); throw CancellationError() }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
    /// Nothing on its way: no edit, no question, the current preset read.
    func settled() async throws {
        try await until("a quiet session") {
            guard let s = store.session, !store.loads.loading, !store.live.edits.pending(now: Date()) else { return false }
            let busy = await s.isBusy, reads = await s.fxReads; return !busy && reads.pending == nil
        }
    }
    /// Frames written since `from`, by type.
    func types(since from: Int) async -> [UInt32] { await pedal.writes.dropFirst(from).compactMap { Frame.type(of: $0) } }
    func saves(since from: Int = 0) async -> Int { await types(since: from).filter { $0 == 3 }.count }
    func call(_ name: String, _ args: JSONValue = .object([:])) async -> AgentBridge.Outcome { await bridge.call(name, args: args, client: "test") }
}
