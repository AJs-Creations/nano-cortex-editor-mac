// The read-only session: what the pedal says about itself, read twice, saved and checked. It answers test 7 of the
// preset-format analysis (the capture hash) and shows where a real pedal's answers differ from what the fake pedal, and
// so every test of this kit, assumes. Nothing it sends changes anything (LastCheck.swift).

import Foundation
import NanoCore

public struct Finding: Equatable, Sendable {
    /// nil: something to know, neither good nor bad.
    public var ok: Bool?
    public var text: String
    public var line: String { (ok == nil ? "  NOTE  " : ok! ? "  OK    " : "  NO    ") + text }
}

public struct LookResult: Sendable {
    public var folder: URL
    public var findings: [Finding]
    /// Why it ended early, if it did.
    public var stopped: KitError?
    /// Every answer came, could be read to its end and was the same the second time.
    public var collected: Bool
    /// And nothing in them is left to interpretation: what a review has to settle before anything may be written.
    public var open: [String]
    public var passed: Bool { collected && open.isEmpty }
}

public actor Look {
    /// The version of what a read-only session checks. A writing test builds only on one made with the same. Any change to what
    /// is asked, compared or required gets a new number (`FourthReviewTests` notices a change to the code).
    public static let checks = 3
    private let connector: any KitConnector, folder: RunFolder, show: @Sendable (String) -> Void, echo: (@Sendable (String) -> Void)?
    private var findings: [Finding] = [], report: [String] = [], open: [String] = []

    /// `show` prints a line for the person at the keyboard, `echo` every packet (the dry run).
    public init(_ connector: any KitConnector, _ folder: RunFolder, show: @escaping @Sendable (String) -> Void, echo: (@Sendable (String) -> Void)? = nil) {
        self.connector = connector; self.folder = folder; self.show = show; self.echo = echo
    }
    private func say(_ text: String) { show(text); report.append(text) }
    private func find(_ ok: Bool?, _ text: String) { let f = Finding(ok: ok, text: text); findings.append(f); say(f.line) }

    public func run() async throws -> LookResult {
        let run = try folder.create("look"), log = try folder.log(of: run, echo: echo)
        var record = try run.record()
        record.checks = Self.checks
        say("Read-only session. Nothing is changed on the pedal.")
        say("Folder: \(run.folder.path)"); say("Checks: version \(Self.checks)")
        var stopped: KitError?
        do {
            let wire = try await Wire.open(connector, expecting: nil, check: LastCheck(mayWrite: false), log: log)
            do { try await look(wire, run, &record) } catch { stopped = error as? KitError ?? .stopped("\(error)") }
            await wire.close()
        } catch { stopped = error as? KitError ?? .stopped("\(error)") }
        if let stopped { say("Stopped. \(stopped)") }
        if let why = log.failure { find(false, "packets.log is not complete, writing it failed: \(why)") }
        let collected = stopped == nil && !findings.contains { $0.ok == false }
        say("\nCollected: " + (collected ? "yes. Every answer came in full, twice the same." : "NO. See the lines with NO\(stopped == nil ? "" : " and the reason it stopped")."))
        say("Verified: " + (!collected ? "no, there is nothing to verify yet." : open.isEmpty ? "yes. The answers have the form the kit expects. Only you can compare them with the pedal." : "NO. The review has to settle:"))
        if collected { open.forEach { say("  - " + $0) } }
        record.passed = collected && open.isEmpty; record.phase = .closed
        try run.save(report, as: "report.txt")
        try run.save(record)
        return LookResult(folder: run.folder, findings: findings, stopped: stopped, collected: collected, open: open)
    }

    private func look(_ wire: Wire, _ run: Run, _ record: inout RunRecord) async throws {
        let pedal = await wire.pedal!
        record.pedal = pedal; try run.save(record)
        say("Pedal \"\(pedal.name)\", serial number \(pedal.serial), firmware \(pedal.build)")

        let first = try await Self.read(wire)
        try run.save(first)
        let more = try await Self.readMore(first, wire)
        let second = try await Self.read(wire), moreAgain = try await Self.readMore(first, wire)
        let who = PedalIdentity(try await wire.ask(.identity), link: pedal.link)
        find(who == pedal, who == pedal ? "the serial number and the firmware were the same at the end" : "the pedal gave another serial number, firmware or name at the end")

        let again = Compare.all(first, second) + (more.details == moreAgain.details ? [] : [Difference(what: "the details of the capture slot", before: "one answer", after: "another")])
            + (more.library == moreAgain.library ? [] : [Difference(what: "the library", before: "one answer", after: "another")])
        if again.isEmpty { find(true, "read twice, the same both times") } else { again.forEach { find(false, "differs when read again: " + $0.description) } }
        let gaps = Array(Set(first.gaps + second.gaps + more.gaps + moreAgain.gaps)).sorted()
        if gaps.isEmpty { find(true, "64 presets, 25 capture slots, 5 cab slots, the settings, the loaded preset\(more.details == nil ? "" : ", its capture's details") and the library were read in full") } else { gaps.forEach { find(false, $0) } }
        open += first.leftOut.map { $0 + ": a zero, or missing" }
        captureHash(first, more)
        let d = first.preset.dump
        if first.preset.cab == nil { open.append("the cab's answer was not asked for, because the loaded preset has no cab from a slot: " + Self.wanted) }
        if d.dirty { find(false, "the loaded preset has unsaved edits: save or discard them and run this again") }
        if !first.muted { find(nil, "Mute Guitar Output is off") } else { find(nil, "Mute Guitar Output is ON") }

        let empty = first.records(18).filter { Snapshot.name(in: $0) == nil }
        let known = empty.filter(Snapshot.isEmpty).count
        if known != empty.count { open.append("\(empty.count - known) of \(empty.count) list entries without a name are not the empty one the kit knows") }
        find(nil, "\(first.presetNames.count - empty.count) presets have a name; the \(empty.count) without one " + (Set(empty).count <= 1 ? "all have the same list entry" : "have \(Set(empty).count) different list entries"))
        for (type, n) in await wire.notices.sorted(by: { $0.key < $1.key }) { find(nil, "sent by the pedal without being asked: \(Incoming.name(type)), \(n) times") }
        let slowest = await wire.slowest
        find(nil, String(format: "slowest answer: %.0f ms (%@)", slowest.ms, slowest.text))
        try await shapes(first, run)

        say("\nCompare this with the pedal and the official app:")
        say("  Loaded: preset \(d.presetIndex + 1) \"\(first.presetNames.indices.contains(d.presetIndex) ? first.presetNames[d.presetIndex] : "")\"")
        for slot in FootswitchSlot.allCases { say("  Footswitch \(slot.label): preset \(d.footswitch[slot] + 1)") }
        say("  Capture \"\(d.captureName)\"" + (d.captureOn ? "" : " (off)") + ", cab \"\(d.irShortName)\"" + (d.cabOn ? "" : " (off)"))
        say("  Input gate " + (d.gateOn ? "on" : "off") + ", raw value \(ProtoFields.parse(Hex.bytes(first.preset.state)).first(53)?.float32.map { "\($0 * 255)" } ?? "missing") of 255")
        for slot in Slot.allCases {
            let fx = d.fx[slot.rawValue], id = fx?.modelIdHex ?? "00"
            say("  \(slot.title): \(Models.byId(id, in: slot.rawValue)?.name ?? "id \(id)"), \(fx?.on == true ? "on" : "off")")
        }
    }

    /// Everything, once.
    static func read(_ wire: Wire) async throws -> Snapshot {
        let lists = try await wire.ask(.lists), settings = try await wire.ask(.settings), state = try await wire.ask(.state)
        let d = StateDump.parse(state)
        guard (0..<Snapshot.presetCount).contains(d.presetIndex) else { throw KitError.unexpected("the pedal says preset \(d.presetIndex + 1) is loaded") }
        let expression = try await wire.ask(.expression(preset: d.presetIndex))
        let cab = d.cabOn && (1...Snapshot.cabCount).contains(d.cabSlot) ? try await wire.ask(.cab(preset: d.presetIndex, slot: d.cabSlot)) : nil
        return Snapshot(takenAt: Date().formatted(.iso8601), pedal: await wire.pedal, lists: Hex.text(lists), settings: Hex.text(settings),
                        preset: PresetState(state: Hex.text(state), cab: cab.map(Hex.text), expression: Hex.text(expression)))
    }

    /// What only this session asks for. Every answer has to be whole by itself: one that says nothing is not made good by another.
    struct More {
        /// Type 18; nil when the capture is not in a slot.
        var details: [UInt8]?, slot = 0
        /// Type 77.
        var library: [UInt8]

        var gaps: [String] {
            var out: [String] = []
            func text(_ f: ProtoFields?, _ n: Int) -> Bool { !(f?.string(n) ?? "").isEmpty }
            if let details {
                let f = ProtoFields.whole(details), record = f?.first(11)?.bytes.flatMap(ProtoFields.whole)
                if f?.int(3) != 1 || !text(f, 9) || !text(f, 10) || !text(record, 1) || !text(record, 2) { out.append("the details of capture slot \(slot) are missing or not complete") }
            }
            guard let l = ProtoFields.whole(library), !l[3].isEmpty, !l[4].isEmpty else { return out + ["the library is missing or not complete"] }
            let captures = (l[3] + l[5]).filter { let r = $0.bytes.flatMap(ProtoFields.whole); return !text(r, 1) || !text(r, 2) }.count, cabs = (l[4] + l[6]).filter { ($0.string ?? "").isEmpty }.count
            if captures > 0 { out.append("\(captures) captures in the library have no name or no hash") }
            if cabs > 0 { out.append("\(cabs) cabs in the library have no name") }
            return out
        }
    }
    private static func readMore(_ s: Snapshot, _ wire: Wire) async throws -> More {
        let slot = s.preset.dump.captureSlot.flatMap { (1...Snapshot.captureCount).contains($0) ? $0 : nil }
        var details: [UInt8]?
        if let slot { details = try await wire.ask(.captureDetails(slot: slot)) }
        return More(details: details, slot: slot ?? 0, library: try await wire.ask(.library))
    }
    private static let wanted = "load a saved preset whose capture and cab both play from a slot, and run this again"

    /// Test 7: is field 32.3 of the state the whole hash of the capture? Hashes that differ are an answer; one that is missing is open.
    private func captureHash(_ s: Snapshot, _ more: More) {
        let d = s.preset.dump
        guard !d.captureName.isEmpty, !d.captureId.isEmpty else { open.append("the capture hash: the loaded preset has no capture; " + Self.wanted); return }
        find(nil, "capture hash: field 32.3 is \(d.captureId.count) characters long")
        func judge(_ hash: String, _ what: String) {
            if hash.isEmpty { open.append("the capture hash: nothing in \(what)"); return }
            let how: String? = d.captureId == hash ? "the whole of" : hash.hasPrefix(d.captureId) ? "the first \(d.captureId.count) characters of" : d.captureId.hasPrefix(hash) ? "longer than, but starts with," : nil
            find(nil, "capture hash: \(how ?? "NOT") \(what)")
        }
        if let details = more.details {
            judge(CaptureDetails.parse(details, slot: more.slot).hash, "the hash in the details of capture slot \(more.slot)")
            let listed = s.records(17)
            judge(listed.indices.contains(more.slot - 1) ? ProtoFields.parse(listed[more.slot - 1]).string(1) ?? "" : "", "the hash in the slot list")
        } else { open.append("the details of a capture slot were not asked for, because the capture is not in one: " + Self.wanted) }
        let presets = s.records(18)
        judge(presets.indices.contains(s.activePreset) ? ProtoFields.parse(presets[s.activePreset]).string(8) ?? "" : "", "the hash in the preset list")
        let library = Library.parse(more.library), hits = (library.factoryCaptures + library.userCaptures).filter { $0.name == d.captureName }
        if hits.isEmpty { open.append("the capture hash: no capture in the library has this name") }
        for h in hits { judge(h.hash, "the library's hash") }
    }

    // MARK: against the fake pedal

    /// Writes the form of every answer (which fields, of what kind, how many; no names, ids or values) next to the form
    /// the fake pedal gives it, for the review that has to come before any writing test. Free of personal data.
    private func shapes(_ s: Snapshot, _ run: Run) async throws {
        let fake = try await Self.read(Wire.open(FakeConnector(), expecting: nil, check: LastCheck(mayWrite: false), log: PacketLog(url: nil)))
        var lines = ["The form of the pedal's answers against the fake pedal's. Field numbers, kinds and counts only: no names, ids or values.", "Firmware \(s.pedal.build.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || ".+-_".contains($0)) } ? s.pedal.build : "(has unusual characters, left out)")",
                     "List entries without a name: \(s.records(18).filter { Snapshot.name(in: $0) == nil }.count), exactly the known empty one: \(s.records(18).filter(Snapshot.isEmpty).count)"]
        for (what, real, made) in [("lists", s.lists, fake.lists), ("settings", s.settings, fake.settings), ("state", s.preset.state, fake.preset.state),
                                   ("cab", s.preset.cab, fake.preset.cab), ("expression", s.preset.expression, fake.preset.expression)] {
            let a = Shape.of(real), b = Shape.of(made)
            lines.append("\n\(what)\(real == nil ? " (not read: no cab from a slot)" : "")")
            for path in Set(a.keys).union(b.keys).sorted(by: { $0.compare($1, options: .numeric) == .orderedAscending }) {
                let mark = real == nil || a[path] == b[path] ? "  " : a[path] == nil ? "- " : b[path] == nil ? "+ " : "* "
                lines.append("\(mark)\(path): pedal \(a[path] ?? "-"), fake \(b[path] ?? "-")")
            }
        }
        try run.save(lines, as: "shapes.txt")
        let off = lines.filter { $0.hasPrefix("+ ") || $0.hasPrefix("- ") || $0.hasPrefix("* ") }.count
        find(nil, "\(off) fields have another form than the fake pedal gives them: shapes.txt (no personal data)")
    }
}

enum Shape {
    /// Path of a field ("18.4.1") → kind and how many of them.
    static func of(_ hex: String?) -> [String: String] {
        var seen: [String: (kinds: Set<String>, count: Int)] = [:]
        func walk(_ bytes: [UInt8], _ path: String, _ depth: Int) {
            for (n, values) in ProtoFields.parse(bytes).fields {
                for v in values {
                    let p = path + "\(n)"
                    let kind: String
                    switch v {
                    case .varint: kind = "number"
                    case .fixed32: kind = "float"
                    case .fixed64: kind = "8 bytes"
                    case .bytes(let b):
                        let text = String(bytes: b, encoding: .utf8).map { $0.unicodeScalars.allSatisfy { $0.value >= 32 } } ?? false
                        if b.isEmpty { kind = "empty" } else if text { kind = "text" } else if depth < 3, let inner = ProtoFields.whole(b), !inner.fields.isEmpty { kind = "message"; walk(b, p + ".", depth + 1) } else { kind = "bytes" }
                    }
                    seen[p, default: ([], 0)].kinds.insert(kind); seen[p]!.count += 1
                }
            }
        }
        walk(Hex.bytes(hex ?? ""), "", 0)
        return seen.mapValues { "\($0.count) × " + $0.kinds.sorted().joined(separator: "/") }
    }
}

/// The made-up pedal of the dry run; one for the read-only session and the writing test after it.
public struct FakeConnector: KitConnector {
    let pedal: FakePedal
    public init(_ pedal: FakePedal = FakePedal(remembersPresets: true)) { self.pedal = pedal }
    public func connect(only: String?) async throws -> (transport: any NanoTransport, link: String) { (OneLink(pedal), "FAKE") }
}
