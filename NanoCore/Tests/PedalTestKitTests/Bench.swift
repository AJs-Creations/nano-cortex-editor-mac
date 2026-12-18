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
    /// Runs, and is waited for, while connection n (1-based) is being made: nobody is listening to the pedal then.
    var connecting: (@Sendable (Int) async -> Void)?
    /// Packet n: the link drops, or the write never comes back.
    var cutAt: Int?, hangAt: Int?
    /// The pedal still gets the packet the link drops at, or the one whose write never comes back.
    var cutAfter = false
    /// And its answer is in before the Mac hears that the write failed.
    var answerFirst = false
    /// After the cut no connection succeeds until `backInReach()`.
    var staysAway = false
    private var away = false
    func backInReach() { lock.withLock { away = false; staysAway = false } }

    init(_ pedals: FakePedal..., ids: [String] = ["LINK-A"]) { self.pedals = pedals; self.ids = ids }
    var packets: [[UInt8]] { lock.withLock { _packets } }
    var types: Set<UInt32> { Set(packets.compactMap { Frame.type(of: $0) }) }
    var connections: Int { lock.withLock { _connections } }
    /// The device each connection was restricted to.
    var restrictedTo: [String?] { lock.withLock { _asked } }

    func connect(only: String?) async throws -> (transport: any NanoTransport, link: String) {
        if lock.withLock({ away }) { throw TransportError.notConnected }
        await connecting?(connections + 1)
        for p in pedals { while await p.repliesInFlight > 0 { await Task.yield() } }   // what the last link missed stays missed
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
            if n == owner.hangAt { if owner.cutAfter { try? await pedal.write(bytes) }; try await Task.sleep(for: .seconds(3600)) }
            if n == owner.cutAt {
                owner.lock.withLock { if owner.staysAway { owner.away = true } }
                if owner.cutAfter { try? await pedal.write(bytes) }
                if owner.answerFirst { while await pedal.repliesInFlight > 0 { await Task.yield() }; try? await Task.sleep(for: .milliseconds(100)) }
                throw TransportError.notConnected
            }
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
    /// In the form a real pedal has it: every slot names an effect, also the ones that are off, and the gate is a fraction.
    static func state() -> DemoState {
        var s = DemoState.demo(); s.deviceId = "0123abcd"; s.gateFraction = 0.1
        for (slot, id) in [(Slot.pre2, UInt64(27)), (.post1, 7027)] { s.fxModel[slot] = .some(Varint.encode(id)); s.fxOn[slot] = false }
        return s
    }
    /// `sounds`: every preset keeps a sound of its own, as a writing test needs it.
    init(_ s: DemoState = Bench.state(), sounds: Bool = false) async { pedal = FakePedal(state: s, remembersPresets: sounds); await pedal.setReplyDelay(0) }
    func clean() { try? FileManager.default.removeItem(at: root) }
    func look(_ link: TestLink) async throws -> LookResult { try await Look(link, RunFolder(root), show: { [lines] in lines.add($0) }).run() }
}

/// Answers like an operator who agrees, and does on the pedal what the instructions ask for.
final class Script: KitOperator, @unchecked Sendable {
    let pedal: FakePedal
    private let lock = NSLock()
    private var _asked: [String] = [], percent = 0
    let said = Lines()
    var asked: [String] { lock.withLock { _asked } }
    /// Questions containing one of these are answered no.
    var refuse: [String] = []
    /// Runs before an instruction is followed or a question answered.
    var also: (@Sendable (String) async -> Void)?
    init(_ p: FakePedal) { pedal = p }

    private func hear(_ q: String) async { lock.withLock { _asked.append(q) }; await also?(q) }
    func say(_ text: String) { said.add(text) }
    func confirm(_ q: String) async -> Bool { await hear(q); return !refuse.contains { q.contains($0) } }
    func ask(_ q: String) async -> String { await hear(q); return q.contains("percentage") ? "\(lock.withLock { percent })" : q.contains("y/n") ? "y" : "" }
    func wait(_ text: String) async {
        await hear(text)
        if text.contains("all the way DOWN (0 %)") { await pedal.turnOnPedal(.gateReduction, raw: 108) }
        if text.contains("turn AMOUNT all the way UP") { await pedal.turnOnPedal(.gateReduction, raw: 208) }
        if let r = text.range(of: "Set the Input Gate to ") {
            let p = Int(text[r.upperBound...].prefix { $0.isNumber }) ?? 0
            lock.withLock { percent = p }
            await pedal.mutate { $0.gateReduction = p * 255 / 100 - 108; $0.gateFraction = nil; $0.dirty = true }   // an imaginary app scale: raw = 2.55 × percent
        }
    }
}

extension Bench {
    /// A bench after a read-only session that passed.
    static func ready(_ s: DemoState = Bench.state()) async throws -> Bench {
        let b = await Bench(s, sounds: true), r = try await b.look(TestLink(b.pedal))
        if !r.passed { throw KitError.stopped(b.lines.text) }
        return b
    }
    /// A review that allows one test on this build, or all of them.
    static func approved(_ build: String, _ test: String? = nil) -> Set<Approval> { Set((test.map { [$0] } ?? HardwareTest.all.map(\.key)).map { Approval(build: build, test: $0) }) }
    func build() throws -> String { try RunFolder(root).runs().compactMap { try $0.record().pedal?.build }.first ?? "" }
    func run(_ test: String, _ link: TestLink, _ person: Script, _ interrupt: Interrupt = Interrupt(), presets: [Int]? = nil) async throws -> TrialResult {
        let approved = Bench.approved(try build(), test)
        return try await Trial(link, RunFolder(root), person, interrupt, reviewed: approved, presets: presets, pace: 0, scan: 4).run(HardwareTest.find(test)!)
    }
    func restore(_ link: TestLink, _ person: Script) async throws -> TrialResult? {
        let approved = Bench.approved(await pedal.state.firmware + "+demo")
        return try await Trial(link, RunFolder(root), person, reviewed: approved, pace: 0).restore()
    }
    /// A run cut off after its first save, the pedal out of reach: what `restore` is for.
    static func cutOff(_ test: String = "empty") async throws -> (Bench, TestLink) {
        let b = try await Bench.ready(), link = TestLink(b.pedal), pedal = b.pedal
        link.staysAway = true
        link.before = { [weak link] n, p in if Frame.type(of: p) == 3, await pedal.state.muteOutputs { link?.cutAt = n + 8 } }
        _ = try await b.run(test, link, Script(b.pedal))
        XCTAssertTrue(try b.open()); let names = await pedal.state.presetNames; XCTAssertTrue(names.contains { $0.hasPrefix("KIT ") })
        link.before = nil; link.cutAt = nil; link.backInReach()
        return (b, link)
    }
    func open() throws -> Bool { try RunFolder(root).runs().contains { try $0.record().isOpen } }

    /// Everything on the pedal a run must leave alone.
    struct Image: Equatable { var presets: [[UInt8]], names: [String], active: Int, dirty: Bool, muteInput: Bool, muteOutputs: Bool, feet: Footswitches, captures: [String], irs: [String], mic: String, position: Int, led: Int, usb: Float, users: [String] }
    func image() async -> Image {
        let s = await pedal.state
        return Image(presets: await pedal.storedPresets(), names: s.presetNames, active: s.presetIndex, dirty: s.dirty, muteInput: s.muteInput, muteOutputs: s.muteOutputs, feet: s.footswitch,
                     captures: s.captureNames, irs: s.irNames, mic: s.cabMic, position: s.cabPosition, led: s.ledBrightness, usb: s.usbVolumeDb, users: s.userIRs)
    }
}
