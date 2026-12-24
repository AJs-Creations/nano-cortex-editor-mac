// The editor itself (PedalStore, AgentBridge) against NanoCore's fake pedal: no window, no Bluetooth, its own log file.
import XCTest
import NanoCore

@MainActor
final class StoreRig {
    let store: PedalStore
    let pedal: FakePedal
    let bridge: AgentBridge
    let library: LibraryStore
    let gate = WriteGate()
    private let log: URL
    private let libraryDir: URL

    /// `firmware` "2.2.1": the tempo frames from before 2.3.
    init(firmware: String = "2.3.0") async throws {
        UserDefaults.standard.set(true, forKey: "ai.noActivate")   // of the test runner, not the app's
        let base = FileManager.default.temporaryDirectory.appending(path: "nano-store-\(UUID().uuidString)")
        log = base.appending(path: "activity.log")
        libraryDir = base.appending(path: "Nano Cortex Library", directoryHint: .isDirectory)
        library = LibraryStore(rootURL: libraryDir)
        store = PedalStore(logFile: log, libraryStore: library)
        await store.connect(demo: true, firmware: firmware, demoReplyMs: 2)
        pedal = try XCTUnwrap(store.demoPedal)
        let contract = try XCTUnwrap(Bundle(for: StoreRig.self).url(forResource: "tools", withExtension: "json"))
        bridge = AgentBridge(store: store, cloud: CloudController(offline: true), contract: try MCPContract(data: Data(contentsOf: contract)), library: library)
        XCTAssertNotNil(store.state, "connected and read")
        await pedal.setModelOnPedal(.pre2, id: EditKind.overdrive.id!)   // an effect that is off (the demo has none)
        await pedal.mutate { $0.fxOn[.pre2] = false }
        _ = await store.refreshState(); XCTAssertEqual(store.blocks[.pre2]?.model?.name, EditKind.overdrive.name); XCTAssertEqual(store.blocks[.pre2]?.on, false)
        await pedal.setWriteGate { [gate] in try await gate.pass($0) }
        try await settled()
    }
    func close() async { gate.open(); await store.disconnect(); try? FileManager.default.removeItem(at: log.deletingLastPathComponent()) }
    static func with(firmware: String = "2.3.0", _ body: (StoreRig) async throws -> Void) async throws {
        let rig = try await StoreRig(firmware: firmware)
        do { try await body(rig) } catch { await rig.close(); throw error }
        await rig.close()
    }

    func until(_ what: String, seconds: Double = 8, file: StaticString = #filePath, line: UInt = #line, _ ok: () async -> Bool) async throws {
        let end = Date().addingTimeInterval(seconds)
        while !(await ok()) {
            guard Date() < end else { XCTFail("never came: \(what)\n" + store.log.suffix(14).joined(separator: "\n"), file: file, line: line); throw CancellationError() }
            try await Task.sleep(for: .milliseconds(3))
        }
    }
    /// Nothing on its way: no edit, no question, the current preset read.
    func settled(file: StaticString = #filePath, line: UInt = #line) async throws {
        try await until("a quiet session", file: file, line: line) {
            guard let s = store.session, !store.loads.loading, !editsWaiting else { return false }
            let busy = await s.isBusy, reads = await s.fxReads
            return !busy && !reads.draining
        }
    }
    var editsWaiting: Bool { store.live.edits.waiting }
    /// Frames written since `from`, by type.
    func types(since from: Int = 0) async -> [UInt32] { await pedal.writes.dropFirst(from).compactMap { Frame.type(of: $0) } }
    func saves(since from: Int = 0) async -> Int { await types(since: from).filter { $0 == 3 }.count }
    func sent() async -> Int { await pedal.writes.count }
    /// The cab level (5), high pass (6) and low pass (7) written since `from`: the fields of the type-94 frames, in order.
    func cabToneWrites(since from: Int = 0) async -> [Int] {
        await pedal.writes.dropFirst(from).flatMap { bytes -> [Int] in
            guard Frame.type(of: bytes) == 94, let body = Frame.body(of: bytes) else { return [] }
            let fields = ProtoFields.parse(body)
            return [5, 6, 7].filter { fields.first($0)?.float32 != nil }
        }
    }
    /// Moves a preset with an edit that isn't saved, until the editor asks. While a frame is being written it refuses and says so; then
    /// it is tried again, as the user would. A move that goes ahead without the question fails the test.
    func moveUntilAsked(from: Int, to: Int, _ what: String, file: StaticString = #filePath, line: UInt = #line) async throws -> Task<Bool, Never> {
        let end = Date() + 8
        while Date() < end {
            store.notice = nil
            let moving = Task { await store.movePreset(from: from, to: to) }; var moved: Bool?
            let watch = Task { @MainActor in moved = await moving.value }; defer { _ = watch }
            while moved == nil, store.reorder.prompt == nil { try await Task.sleep(for: .milliseconds(1)) }
            if store.reorder.prompt != nil { return moving }
            guard moved == false, store.notice == ReorderRefusal.busy.message else { XCTFail("\(what): no question, moved \(moved == true), \(store.notice ?? "no notice")", file: file, line: line); throw CancellationError() }
        }
        XCTFail("\(what): refused all the time", file: file, line: line); throw CancellationError()
    }
    /// A footswitch on the pedal loads preset `index`.
    func footswitch(_ index: Int) async {
        await pedal.mutate { $0.presetIndex = index; $0.dirty = false }
        await pedal.notifyAsPedal(type: 29, body: ProtoWriter().int(1, 1).int(4, UInt64(index)).build())
    }
    func call(_ name: String, _ args: JSONValue = .object([:])) async -> AgentBridge.Outcome { await bridge.call(name, args: args, client: "test") }
}

/// Holds writes of some types back, or fails them, on their way to the fake pedal.
final class WriteGate: @unchecked Sendable {
    private let lock = NSLock()
    private var held: Set<UInt32> = [], failing: [UInt32: Int] = [:], seen: [UInt32: Int] = [:]
    /// Writes of these types wait until `open`.
    func hold(_ types: UInt32...) { lock.withLock { held.formUnion(types) } }
    func open() { lock.withLock { held = []; failing = [:] } }
    func open(_ type: UInt32) { lock.withLock { _ = held.remove(type) } }
    /// Lets the held ones through; what is to fail still does.
    func open2() { lock.withLock { held = [] } }
    /// The next `n` writes of this type fail.
    func fail(_ type: UInt32, _ n: Int = 1) { lock.withLock { failing[type] = n } }
    func arrived(_ type: UInt32) -> Int { lock.withLock { seen[type] ?? 0 } }
    func forget() { lock.withLock { seen = [:] } }
    func pass(_ bytes: [UInt8]) async throws {
        guard let type = Frame.type(of: bytes) else { return }
        let fails = lock.withLock { () -> Bool in
            seen[type, default: 0] += 1
            guard let n = failing[type], n > 0 else { return false }
            failing[type] = n - 1
            return true
        }
        while lock.withLock({ held.contains(type) }) {
            try await Task.sleep(for: .milliseconds(2))
        }
        try Task.checkCancellation()
        if fails { throw TransportError.notConnected }
    }
}
