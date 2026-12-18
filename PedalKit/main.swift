// nano-pedal-kit: the hardware test kit's command line (docs/PEDAL-TEST-KIT.md). A developer tool, never part of the
// app. It uses the app's own Bluetooth transport and NanoCore's protocol code; everything that decides what may be sent
// is in NanoCore's PedalTestKit, tested against the fake pedal.

import Foundation
import NanoCore
import PedalTestKit

let usage = """
nano-pedal-kit: finds out how a Nano Cortex answers. This version only reads; it can't change anything on the pedal.

  nano-pedal-kit look              read the pedal, check the answers and save them
  nano-pedal-kit look --dry-run    the same on a made-up pedal; shows every message, no Bluetooth

Read docs/PEDAL-TEST-KIT.md before the first run on a pedal.
"""

func fail(_ text: String) -> Never { FileHandle.standardError.write(Data((text + "\n").utf8)); exit(64) }

/// Remembers nothing: which pedal a run belongs to is in the run's folder.
final class NoMemory: PedalMemory {
    var identifier: String? { nil }
    func remember(identifier: String, name: String?) {}
    func forget() {}
}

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

signal(SIGPIPE, SIG_IGN)
setvbuf(stdout, nil, _IOLBF, 0)
var arguments = Array(CommandLine.arguments.dropFirst())
let dry = arguments.contains("--dry-run"); arguments.removeAll { $0 == "--dry-run" }
guard arguments == ["look"] else { print(usage); exit(arguments.isEmpty || arguments == ["help"] || arguments == ["--help"] ? 0 : 64) }

do {
    if dry {
        print("DRY RUN on a made-up pedal: nothing is sent over Bluetooth.\n")
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("nano-pedal-kit-dry-\(UUID().uuidString)")
        let look = Look(FakeConnector(), try RunFolder(folder), show: { print($0) }, echo: { if $0.hasPrefix("TX") { print("SENDS     " + $0.dropFirst(4)) } else if $0.hasPrefix("REFUSED") { print($0) } })
        let r = try await look.run()
        try FileManager.default.removeItem(at: folder)
        print("\nDry run finished; nothing was kept.")
        exit(r.passed ? 0 : 1)
    }
    let r = try await Look(BluetoothConnector(), try RunFolder(RunFolder.standard), show: { print($0) }).run()
    print("\nThe folder is private: it holds your preset names and the pedal's serial number. Only shapes.txt is free of them.")
    exit(r.passed ? 0 : 1)
} catch { fail("\(error)") }
