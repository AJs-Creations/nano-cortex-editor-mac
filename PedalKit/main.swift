// nano-pedal-kit: the hardware test kit's command line (docs/PEDAL-TEST-KIT.md). A developer tool, never part of the
// app. It uses the app's own Bluetooth transport and NanoCore's protocol code; everything that decides what may be sent
// is in NanoCore's PedalTestKit, tested against the fake pedal.

import Foundation
import NanoCore
import PedalTestKit

let usage = """
nano-pedal-kit: hardware tests for a Nano Cortex that leave the pedal as it was.

  nano-pedal-kit list                          the tests
  nano-pedal-kit run <test> [options]          run one (number or name)
  nano-pedal-kit restore [<run folder>]        put back a run that was cut off

Options:
  --dry-run            show every message a run sends, on a made-up pedal; no Bluetooth
  --presets 62,63,64   the empty presets to use (otherwise the last empty ones)
  --dir <folder>       where runs are kept (default: ~/Library/Application Support/nano-pedal-kit)

Read docs/PEDAL-TEST-KIT.md before the first run on a pedal.
"""

func fail(_ text: String) -> Never { FileHandle.standardError.write(Data((text + "\n").utf8)); exit(64) }

// MARK: the person at the keyboard

/// Reads lines on a thread of its own, so Ctrl-C ends a question that is waiting for an answer.
final class Terminal: KitOperator, @unchecked Sendable {
    private let lock = NSLock()
    private var waiting: CheckedContinuation<String?, Never>?
    private var ended = false
    let interrupt: Interrupt
    init(_ i: Interrupt) {
        interrupt = i
        Thread.detachNewThread { [weak self] in
            while let line = readLine() { self?.deliver(line) }
            self?.close()
        }
    }
    private func deliver(_ line: String?) { let c = lock.withLock { () -> CheckedContinuation<String?, Never>? in defer { waiting = nil }; return waiting }; c?.resume(returning: line) }
    private func close() { lock.withLock { ended = true }; deliver(nil) }
    func cancelQuestion() { deliver(nil) }

    private func line(_ prompt: String) async -> String {
        print(prompt, terminator: " "); fflush(stdout)
        return await withCheckedContinuation { (c: CheckedContinuation<String?, Never>) in
            let now = lock.withLock { () -> Bool in if ended || (interrupt.requested && !interrupt.restoring) { return true }; waiting = c; return false }
            if now { c.resume(returning: nil) }
        } ?? ""
    }
    func say(_ text: String) { print(text) }
    func confirm(_ question: String) async -> Bool { await line("\n" + question + "\nType yes to go on, anything else for no:").trimmingCharacters(in: .whitespaces).lowercased() == "yes" }
    func ask(_ question: String) async -> String { await line("\n" + question + "\n>") }
    func wait(_ instructions: String) async { _ = await line("\n" + instructions + "\n[Return]") }
}

/// The dry run: prints each question and takes yes.
struct DryPerson: KitOperator {
    func say(_ text: String) { print(text) }
    func confirm(_ question: String) async -> Bool { print("ASKS      " + question.replacingOccurrences(of: "\n", with: "\n          ") + "  (taken as yes)"); return true }
    func ask(_ question: String) async -> String { print("ASKS      " + question); return "" }
    func wait(_ instructions: String) async { print("BY HAND   " + instructions.replacingOccurrences(of: "\n", with: "\n          ")) }
}

// MARK: links

struct BluetoothConnector: KitConnector {
    func connect(onLost: @escaping @Sendable () -> Void) async throws -> any NanoTransport {
        let ble = BluetoothTransport()
        ble.onLog = { print("  Bluetooth: " + $0) }
        ble.onProblem = { if let p = $0 { print("  " + p) } }
        // The kit asks for a new connection itself: a link that came back on its own would not be muted or known.
        ble.onLinkLost = { onLost(); Task { await ble.disconnect() } }
        let giveUp = Task { try await Task.sleep(for: .seconds(180)); await ble.disconnect() }
        defer { giveUp.cancel() }
        do { try await ble.connect() } catch {
            await ble.disconnect()
            throw KitError.stopped("No connection to the pedal: " + ((error as? LinkError).map { $0 == .cancelled ? "it did not answer within 3 minutes." : $0.message } ?? "\(error)"))
        }
        return ble
    }
}
struct FakeConnector: KitConnector {
    let pedal = FakePedal(state: .demo(), remembersPresets: true)
    func connect(onLost: @escaping @Sendable () -> Void) async throws -> any NanoTransport { pedal }
}

// MARK: commands

var arguments = Array(CommandLine.arguments.dropFirst())
@MainActor func option(_ name: String) -> String? {
    guard let i = arguments.firstIndex(of: name) else { return nil }
    guard i + 1 < arguments.count else { fail("\(name) needs a value.") }
    defer { arguments.removeSubrange(i...(i + 1)) }
    return arguments[i + 1]
}
@MainActor func flag(_ name: String) -> Bool { guard let i = arguments.firstIndex(of: name) else { return false }; arguments.remove(at: i); return true }

let dry = flag("--dry-run")
var options = KitOptions(root: option("--dir").map { URL(fileURLWithPath: $0) } ?? RunStore.defaultRoot)
if let list = option("--presets") {
    let numbers = list.split(separator: ",").map { Int($0.trimmingCharacters(in: .whitespaces)) }
    guard !numbers.contains(nil), numbers.allSatisfy({ (1...64).contains($0!) }) else { fail("--presets takes preset numbers from 1 to 64, like 62,63,64.") }
    options.testPresets = numbers.map { $0! - 1 }
}

let interrupt = Interrupt()
signal(SIGPIPE, SIG_IGN)
var signals: [DispatchSourceSignal] = []

func summary(_ r: RunResult) -> Int32 {
    print("\nRun folder (private: it holds your preset names): \(r.folder.path)")
    if let s = r.stopped { print("The test stopped early: \(s)") }
    print(r.restored ? "The pedal is as it was before." : "The pedal is NOT confirmed as it was before. See above, then run: nano-pedal-kit restore")
    return r.restored ? (r.stopped == nil ? 0 : 1) : 2
}

switch arguments.first {
case "list":
    for t in HardwareTest.all {
        print("\(t.number)\t\(t.key)\t\(t.title)\n\t\tabout \(t.minutes) min, \(t.testPresets == 0 ? "no test preset" : "\(t.testPresets) empty preset\(t.testPresets == 1 ? "" : "s")")")
        t.byHand.forEach { print("\t\tby hand: \($0)") }
    }
    exit(0)
case "run":
    guard arguments.count == 2, let test = HardwareTest.find(arguments[1]) else { fail("Which test? nano-pedal-kit list shows them.") }
    if dry {
        options.root = FileManager.default.temporaryDirectory.appendingPathComponent("nano-pedal-kit-dry-\(UUID().uuidString)")
        options.pace = 0
        print("DRY RUN on a made-up pedal: nothing is sent over Bluetooth. A real run sends the same kinds of messages; names and values come from your pedal.\n")
        let runner = KitRunner(connector: FakeConnector(), person: DryPerson(), options: options) { line in
            if line.hasPrefix("TX") { print("SENDS     " + line.dropFirst(4)) } else if line.hasPrefix("REFUSED") { print(line) }
        }
        do {
            let r = try await runner.run(test)
            try? FileManager.default.removeItem(at: options.root)
            print("\nDry run finished; nothing was kept.")
            exit(r.restored && r.stopped == nil ? 0 : 1)
        } catch { fail("\(error)") }
    }
case "restore":
    guard arguments.count <= 2, !dry else { fail(usage) }
default:
    print(usage); exit(arguments.isEmpty || arguments.first == "help" || arguments.first == "--help" ? 0 : 64)
}

let person = Terminal(interrupt)
for number in [SIGINT, SIGTERM, SIGHUP] {
    signal(number, SIG_IGN)
    let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
    source.setEventHandler {
        if interrupt.restoring { print("\nStill putting the pedal back; that finishes first."); return }
        print("\nStopping; the pedal is put back first.")
        interrupt.request(); person.cancelQuestion()
    }
    source.resume(); signals.append(source)
}
let runner = KitRunner(connector: BluetoothConnector(), person: person, options: options, interrupt: interrupt)
do {
    if arguments[0] == "run" { exit(summary(try await runner.run(HardwareTest.find(arguments[1])!))) }
    let run: RunStore
    if arguments.count == 2 {
        let given = URL(fileURLWithPath: arguments[1])
        run = RunStore(folder: FileManager.default.fileExists(atPath: given.path) ? given : options.root.appendingPathComponent(arguments[1]))
    } else {
        guard let last = RunStore.unfinished(in: options.root).first else { print("Nothing to put back: every run in \(options.root.path) is finished."); exit(0) }
        run = last
    }
    exit(summary(try await runner.resumeRestore(run)))
} catch { fail("\(error)") }
