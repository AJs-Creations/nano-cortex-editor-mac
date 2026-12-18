// nano-pedal-kit: the hardware test kit's command line (docs/PEDAL-TEST-KIT.md). A developer tool, never part of the
// app. It uses the app's own Bluetooth transport and NanoCore's protocol code; everything that decides what may be sent
// is in NanoCore's PedalTestKit, tested against the fake pedal.

import Foundation
import NanoCore
import PedalTestKit

let usage = """
nano-pedal-kit: finds out how a Nano Cortex answers.

  nano-pedal-kit look                read the pedal, check the answers and save them; changes nothing
  nano-pedal-kit list                the writing tests
  nano-pedal-kit run <test>          run one (number or name) in empty presets and put the pedal back
      --presets 62,63,64             the empty presets to use (otherwise the last ones)
  nano-pedal-kit restore             put back a run that was cut off

With --dry-run, look and run use a made-up pedal and show every message; no Bluetooth.
A writing test needs a read-only session that passed, and a review that allows this test on this firmware.
Read docs/PEDAL-TEST-KIT.md before the first run on a pedal.
"""

func fail(_ text: String) -> Never { FileHandle.standardError.write(Data((text + "\n").utf8)); exit(64) }

/// Remembers nothing: which pedal a run belongs to is in the run's folder.
final class NoMemory: PedalMemory {
    var identifier: String? { nil }
    func remember(identifier: String, name: String?) {}
    func forget() {}
}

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

// MARK: Bluetooth

struct BluetoothConnector: KitConnector {
    func connect(only: String?) async throws -> (transport: any NanoTransport, link: String) {
        let ble = BluetoothTransport(memory: NoMemory(), only: only), link = OneLink(ble)
        ble.onLog = { print("  Bluetooth: " + $0) }
        ble.onProblem = { if let p = $0 { print("  " + p) } }
        ble.onLinkLost = { link.lose(); Task { await ble.disconnect() } }   // never used again, even if it comes back
        let giveUp = Task { try await Task.sleep(for: .seconds(180)); await ble.disconnect() }
        defer { giveUp.cancel() }
        do { try await ble.connect() } catch {
            await ble.disconnect()
            throw KitError.stopped("No connection to the pedal: " + ((error as? LinkError).map { $0 == .cancelled ? "it did not answer within 3 minutes." : $0.message } ?? "\(error)"))
        }
        guard let id = ble.readyIdentifier, only == nil || only == id else { await link.disconnect(); throw KitError.anotherPedal }
        return (link, id)
    }
}

// MARK: commands

signal(SIGPIPE, SIG_IGN)
setvbuf(stdout, nil, _IOLBF, 0)
var arguments = Array(CommandLine.arguments.dropFirst())
let dry = arguments.contains("--dry-run"); arguments.removeAll { $0 == "--dry-run" }
var presets: [Int]?
if let i = arguments.firstIndex(of: "--presets") {
    let numbers = i + 1 < arguments.count ? arguments[i + 1].split(separator: ",").map { Int($0.trimmingCharacters(in: .whitespaces)) ?? 0 } : []
    guard !numbers.isEmpty, numbers.allSatisfy({ (1...64).contains($0) }) else { fail("--presets takes preset numbers from 1 to 64, like 62,63,64.") }
    presets = numbers.map { $0 - 1 }; arguments.removeSubrange(i...(i + 1))
}
let command = arguments.first ?? "help"
let test = command == "run" && arguments.count == 2 ? HardwareTest.find(arguments[1]) : nil
switch command {
case "look" where arguments.count == 1 && presets == nil: break
case "run" where test != nil: break
case "restore" where arguments.count == 1 && presets == nil && !dry: break
case "list" where arguments.count == 1:
    for t in HardwareTest.all {
        print("\(t.number)\t\(t.key)\t\(t.title)\n\t\tabout \(t.minutes) min, \(t.presets) empty preset\(t.presets == 1 ? "" : "s")")
        t.byHand.forEach { print("\t\tby hand: \($0)") }
    }
    exit(0)
default: print(usage); exit(["help", "--help"].contains(command) ? 0 : 64)
}

func summary(_ r: TrialResult) -> Int32 {
    if !r.findings.isEmpty || r.stopped != nil {
        let no = r.findings.filter { $0.ok == false }.count
        print("\nTest: " + (r.stopped.map { "stopped early. \($0)" } ?? (no == 0 ? "passed, every observation was as hoped." : "NOT passed, \(no) observation\(no == 1 ? " was" : "s were") not as hoped (the lines with NO).")))
    }
    if r.keptEdits { print("Pedal: your unsaved edits are still on it, and this run is open. Save them first and load nothing before that; the output may still be muted. The steps are above.") } else {
    print(r.restored ? (r.loadedNothing ? "Pedal: the kit loaded and edited no preset, and the mute is as it was before." : "Pedal: as it was before.") : r.accepted ? "Pedal: as it was before, apart from your own changes. The run is closed." : "Pedal: NOT confirmed as it was before. See above, then run: nano-pedal-kit restore") }
    print("The folder is private: it holds your preset names and the pedal's serial number.")
    return r.restored || r.accepted ? (r.passed ? 0 : 1) : 2
}

do {
    if dry {
        print("DRY RUN on a made-up pedal: nothing is sent over Bluetooth.\n")
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("nano-pedal-kit-dry-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = try RunFolder(root), pedal = FakeConnector()
        let echo: @Sendable (String) -> Void = { if $0.hasPrefix("TX") { print("SENDS     " + $0.dropFirst(4)) } else if $0.hasPrefix("REFUSED") { print($0) } }
        let look = try await Look(pedal, folder, show: { if test == nil { print($0) } }, echo: test == nil ? echo : nil).run()
        var ok = look.passed
        if let test {
            let build = try folder.runs().first?.record().pedal?.build ?? ""
            let r = try await Trial(pedal, folder, DryPerson(), reviewed: [Approval(build: build, test: test.key)], presets: presets, pace: 0, echo: echo).run(test)
            _ = summary(r)
            ok = ok && r.restored && r.stopped == nil   // about the kit: what the made-up pedal "answers" is no result
        }
        try FileManager.default.removeItem(at: root)
        print("\nDry run finished; nothing was kept.")
        exit(ok ? 0 : 1)
    }
    let folder = try RunFolder(RunFolder.standard)
    if command == "look" {
        let r = try await Look(BluetoothConnector(), folder, show: { print($0) }).run()
        print("\nThe folder is private: it holds your preset names and the pedal's serial number. Only shapes.txt is free of them.")
        exit(r.passed ? 0 : 1)
    }
    let interrupt = Interrupt(), person = Terminal(interrupt)
    var signals: [DispatchSourceSignal] = []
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
    let trial = Trial(BluetoothConnector(), folder, person, interrupt, presets: presets)
    if let test { exit(summary(try await trial.run(test))) }
    guard let r = try await trial.restore() else { print("Nothing to put back: every run is finished."); exit(0) }
    exit(summary(r))
} catch { fail("\(error)") }
