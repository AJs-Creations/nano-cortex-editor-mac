import Foundation
import XCTest
import NanoCore
@testable import PedalTestKit

/// Links to one fake pedal that can be cut at any write, with or without the pedal having received it.
final class TestLink: KitConnector, @unchecked Sendable {
    enum Cut { case beforeThePedalGotIt, afterThePedalGotIt }
    let pedal: FakePedal
    private let lock = NSLock()
    private var _writes = 0, _types: Set<UInt32> = []
    /// Write numbers (1-based, over all connections) at which the link drops.
    private let cuts: Set<Int>, how: Cut
    /// After the first cut, connecting fails until `backInReach()`.
    private var staysAway: Bool, away = false
    var onWrite: (@Sendable (Int) -> Void)?
    /// Runs, and is waited for, before the pedal gets a write.
    var beforeWrite: (@Sendable ([UInt8]) async -> Void)?
    var writes: Int { lock.withLock { _writes } }
    var types: Set<UInt32> { lock.withLock { _types } }

    init(_ pedal: FakePedal, cuts: Set<Int> = [], how: Cut = .afterThePedalGotIt, staysAway: Bool = false) { self.pedal = pedal; self.cuts = cuts; self.how = how; self.staysAway = staysAway }
    func backInReach() { lock.withLock { away = false; staysAway = false } }

    func connect(onLost: @escaping @Sendable () -> Void) async throws -> any NanoTransport {
        if lock.withLock({ away }) { throw TransportError.notConnected }
        while await pedal.repliesInFlight > 0 { await Task.yield() }   // what the last link missed stays missed
        return Wire(self, onLost)
    }
    /// The number of this write, and whether the link drops at it.
    private func count(_ bytes: [UInt8]) -> Bool {
        let (n, cut) = lock.withLock { () -> (Int, Bool) in
            _writes += 1; if let t = Frame.type(of: bytes) { _types.insert(t) }
            let cut = cuts.contains(_writes); if cut, staysAway { away = true }
            return (_writes, cut)
        }
        onWrite?(n)
        return cut
    }

    final class Wire: NanoTransport, @unchecked Sendable {
        private let owner: TestLink, onLost: @Sendable () -> Void, hub = NotificationHub()
        private let lock = NSLock()
        private var dead = false, feed: Task<Void, Never>?
        init(_ o: TestLink, _ l: @escaping @Sendable () -> Void) {
            owner = o; onLost = l
            let packets = o.pedal.subscribe()
            feed = Task { [hub] in for await p in packets { hub.yield(p) } }
        }
        func subscribe() -> AsyncStream<[UInt8]> { hub.subscribe() }
        func write(_ bytes: [UInt8]) async throws {
            if lock.withLock({ dead }) { throw TransportError.notConnected }
            await owner.beforeWrite?(bytes)
            guard owner.count(bytes) else { try await owner.pedal.write(bytes); return }
            kill()
            if owner.how == .afterThePedalGotIt { try? await owner.pedal.write(bytes) }
            onLost()
            throw TransportError.notConnected
        }
        private func kill() { lock.withLock { dead = true }; feed?.cancel() }
        func disconnect() async { kill(); hub.finishAll() }
    }
}

/// Answers like an operator who agrees, and does on the pedal what the instructions ask for.
final class Script: KitOperator, @unchecked Sendable {
    let pedal: FakePedal
    private let lock = NSLock()
    private var _said: [String] = [], _asked: [String] = []
    var said: [String] { lock.withLock { _said } }
    var asked: [String] { lock.withLock { _asked } }
    /// Questions containing one of these are answered no.
    var refuse: [String] = []
    var muteSurvivesPowerCycle = true
    /// Runs before an instruction is followed or a question answered.
    var also: (@Sendable (String) async -> Void)?
    init(_ p: FakePedal) { pedal = p }

    func say(_ text: String) { lock.withLock { _said.append(text) } }
    func confirm(_ q: String) async -> Bool { lock.withLock { _asked.append(q) }; await also?(q); return !refuse.contains { q.contains($0) } }
    func ask(_ q: String) async -> String {
        lock.withLock { _asked.append(q) }; await also?(q)
        if q.contains("percentage") { return "\(lock.withLock { percent })" }
        return q.contains("y/n") ? "y" : ""
    }
    private var percent = 0
    func wait(_ text: String) async {
        lock.withLock { _asked.append(text) }; await also?(text)
        if text.contains("all the way DOWN (0 %)") { await pedal.turnOnPedal(.gateReduction, raw: 108) }
        if text.contains("turn AMOUNT all the way UP") { await pedal.turnOnPedal(.gateReduction, raw: 208) }
        if let r = text.range(of: "Set the Input Gate to ") {
            let p = Int(text[r.upperBound...].prefix { $0.isNumber }) ?? 0
            lock.withLock { percent = p }
            await pedal.mutate { $0.gateReduction = p * 255 / 100 - 108; $0.dirty = true }   // an imaginary app scale: raw = 2.55 × percent
        }
        if text.contains("Unplug the pedal's power") { await pedal.powerCycle(mutesSurvive: muteSurvivesPowerCycle) }
    }
}

struct Bench {
    let pedal: FakePedal, person: Script, root: URL
    /// Preset 2 loaded, 24 presets in use, the rest empty; an assignment and unequal footswitches to look after.
    static func state() -> DemoState { var s = DemoState.demo(); s.deviceId = "pedal-a"; return s }
    init(_ state: DemoState = Bench.state()) {
        pedal = FakePedal(state: state, remembersPresets: true)
        person = Script(pedal)
        root = FileManager.default.temporaryDirectory.appendingPathComponent("kit-tests-\(UUID().uuidString)")
    }
    func quick() async { await pedal.setReplyDelay(0) }
    var options: KitOptions { var o = KitOptions(root: root); o.pace = 0; o.scanCount = 4; return o }
    func runner(_ link: TestLink, interrupt: Interrupt = Interrupt()) -> KitRunner { KitRunner(connector: link, person: person, options: options, interrupt: interrupt) }
    func clean() { try? FileManager.default.removeItem(at: root) }

    /// Everything on the pedal a run must leave alone.
    struct Image: Equatable { var presets: [[UInt8]], names: [String], active: Int, dirty: Bool, muteInput: Bool, muteOutputs: Bool, feet: Footswitches, captures: [String], irs: [String], mic: String, position: Int, led: Int, usb: Float, users: [String] }
    func image() async -> Image {
        let s = await pedal.state
        return Image(presets: await pedal.storedPresets(), names: s.presetNames, active: s.presetIndex, dirty: s.dirty, muteInput: s.muteInput, muteOutputs: s.muteOutputs, feet: s.footswitch,
                     captures: s.captureNames, irs: s.irNames, mic: s.cabMic, position: s.cabPosition, led: s.ledBrightness, usb: s.usbVolumeDb, users: s.userIRs)
    }
}
