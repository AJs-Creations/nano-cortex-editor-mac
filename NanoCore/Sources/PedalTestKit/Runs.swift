// Where runs are kept: one folder each, with run.json, snapshot.json, packets.log, report.txt and shapes.txt. One run at
// a time, and none while anything in the folder is missing or damaged.

import CryptoKit
import Foundation
import NanoCore

public struct RunRecord: Codable, Equatable, Sendable {
    /// Part of the folder's name, so a record can't end up in another run's folder.
    public var id: String
    public var what: String
    public var startedAt: String
    public var pedal: PedalIdentity?
    public enum Phase: String, Codable, Sendable {
        /// Nothing has been changed on the pedal.
        case reading
        /// The pedal may not be as it was: `changes` says what may be left there.
        case changing
        /// The run came to its end, and the pedal is as it was.
        case closed
    }
    public var phase = Phase.reading
    public var finished: Bool { phase == .closed }
    /// Everything it looked for was there: a writing test may build on it.
    public var passed = false
    /// Only from a writing test, once it begins to change things.
    public var changes: Changes?
    /// Which version of the checks made a read-only session (`Look.checks`); nil: one from before they were counted.
    public var checks: Int?
    /// The pedal may not be as it was before this run.
    public var isOpen: Bool { phase == .changing }
    /// nil: a read-only session.
    var test: HardwareTest? { HardwareTest.all.first { $0.key == what } }
    init(id: String, what: String, startedAt: String) { self.id = id; self.what = what; self.startedAt = startedAt }
    private enum Keys: String, CodingKey { case id, what, startedAt, pedal, phase, passed, changes, checks, finished }
    public init(from d: Decoder) throws {
        let c = try d.container(keyedBy: Keys.self)
        id = try c.decode(String.self, forKey: .id); what = try c.decode(String.self, forKey: .what); startedAt = try c.decode(String.self, forKey: .startedAt)
        pedal = try c.decodeIfPresent(PedalIdentity.self, forKey: .pedal); changes = try c.decodeIfPresent(Changes.self, forKey: .changes)
        passed = try c.decode(Bool.self, forKey: .passed); checks = try c.decodeIfPresent(Int.self, forKey: .checks)
        if what == "look", !c.contains(.phase) {   // from the first version (4b03be6), which asked less of an answer: it doesn't count as passed
            phase = try c.decode(Bool.self, forKey: .finished) ? .closed : .reading; passed = false
        } else { phase = try c.decode(Phase.self, forKey: .phase) }
    }
    public func encode(to e: Encoder) throws {
        var c = e.container(keyedBy: Keys.self)
        try c.encode(id, forKey: .id); try c.encode(what, forKey: .what); try c.encode(startedAt, forKey: .startedAt); try c.encodeIfPresent(pedal, forKey: .pedal)
        try c.encode(phase, forKey: .phase); try c.encode(passed, forKey: .passed); try c.encodeIfPresent(changes, forKey: .changes)
        try c.encodeIfPresent(checks, forKey: .checks)
    }
    static func name(_ id: String, _ preset: Int) -> String { "KIT \(id) \(preset + 1)" }
}

/// What a writing test may have left on the pedal. It is in the record before the first message that changes anything.
public struct Changes: Codable, Equatable, Sendable {
    /// The digest of snapshot.json as it was written, so it can't be swapped or cut.
    public var before: String
    /// The same for presets.json, once it is there. Without it no preset has been edited.
    public var presets: String?
    /// Test preset → the name this run saves it under. No other run uses that name.
    public var names: [Int: String]
    /// Set before the first save into a preset.
    public var saved: Set<Int> = []
    /// Set before expression assignments are written while that preset is loaded.
    public var assigned: Set<Int> = []
    /// Set before the first preset is loaded. Until then at most the mute is not as it was.
    public var loaded = false
    /// Set before the first edit of a test preset: unsaved edits there may be this run's.
    public var edited: Set<Int> = []
}

/// The folder that holds the runs, locked for as long as this object lives.
public final class RunFolder: @unchecked Sendable {
    public let root: URL
    private let lock: Int32
    /// How a packet log writes (the tests make it fail).
    var logWrite: @Sendable (FileHandle, Data) throws -> Void = { try $0.write(contentsOf: $1) }

    /// `~/Library/Application Support/nano-pedal-kit`: outside any repository, since a run holds the owner's preset names.
    public static var standard: URL { FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/nano-pedal-kit") }

    public init(_ root: URL) throws {
        self.root = root
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        lock = open(root.appendingPathComponent(".lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard lock >= 0 else { throw KitError.stopped("Can't write in \(root.path).") }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else { close(lock); throw KitError.stopped("Another run is going on. One at a time.") }
    }
    deinit { close(lock) }

    /// Every run, newest first. Throws at the first thing that is not a whole run.
    public func runs() throws -> [Run] {
        let names = try FileManager.default.contentsOfDirectory(atPath: root.path).filter { !$0.hasPrefix(".") }.sorted(by: >)
        return try names.map { name in
            let run = Run(folder: root.appendingPathComponent(name))
            guard let r = try? run.record(), name.hasSuffix("-" + r.id), (try? run.verify(r)) != nil else { throw KitError.stopped("\(name) in \(root.path) is not a whole run: something is missing or damaged. Nothing was started. Look at it, and move it away if it is not needed.") }
            return run
        }
    }
    /// A new run. Its folder appears under its name only once the record is in it.
    func log(of run: Run, echo: (@Sendable (String) -> Void)?) throws -> PacketLog { try PacketLog(url: run.url("packets.log"), echo: echo, write: logWrite) }
    public func create(_ what: String, now: Date = Date()) throws -> Run {
        _ = try runs()
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = TimeZone(identifier: "UTC"); f.dateFormat = "yyyy-MM-dd-HHmmss-SSS"   // in order, whatever the clock on the wall does
        let id = String(UUID().uuidString.prefix(8)), name = "\(f.string(from: now))-\(what)-\(id)", draft = root.appendingPathComponent("." + name)
        try FileManager.default.createDirectory(at: draft, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try Run(folder: draft).save(RunRecord(id: id, what: what, startedAt: now.formatted(.iso8601)))
        try Run(folder: draft).save([], as: "packets.log")
        let run = Run(folder: root.appendingPathComponent(name))
        try FileManager.default.moveItem(at: draft, to: run.folder)
        return run
    }
}

public struct Run: Sendable {
    public let folder: URL
    public func url(_ name: String) -> URL { folder.appendingPathComponent(name) }
    public func record() throws -> RunRecord { try read("run.json") }
    public func snapshot() throws -> Snapshot { try read("snapshot.json") }
    public func save(_ r: RunRecord) throws { try write(r, "run.json") }
    public func save(_ s: Snapshot) throws { try write(s, "snapshot.json") }
    /// The presets a writing test may use, as they were.
    func presets() throws -> [Int: PresetState] { try read("presets.json") }
    func save(_ p: [Int: PresetState]) throws { try write(p, "presets.json") }
    func digest(_ name: String) throws -> String { SHA256.hash(data: try Data(contentsOf: url(name))).map { String(format: "%02x", $0) }.joined() }

    /// Throws unless everything the record speaks of is there, whole, and fits together.
    func verify(_ r: RunRecord) throws {
        func need(_ ok: Bool) throws { if !ok { throw KitError.stopped("The files of this run don't fit together.") } }
        func has(_ name: String) throws { try need(FileManager.default.fileExists(atPath: url(name).path)) }
        try has("packets.log")
        if r.phase == .closed { try has("report.txt") }
        guard let test = r.test else {
            try need(r.what == "look" && r.phase != .changing && r.changes == nil)
            if r.passed { try need(r.phase == .closed && r.pedal != nil); let s = try snapshot(); try need(s.gaps.isEmpty && s.leftOut.isEmpty && s.pedal == r.pedal); try has("shapes.txt") }
            return
        }
        try need(!r.passed && (r.phase == .closed || (r.changes != nil) == (r.phase == .changing)))
        guard let c = r.changes else { try need(!FileManager.default.fileExists(atPath: url("presets.json").path)); return }
        try need(c.names.count == test.presets && r.pedal != nil)
        let before = try snapshot()
        try need(try digest("snapshot.json") == c.before && before.gaps.isEmpty && before.leftOut.isEmpty && before.pedal == r.pedal)
        try need(Set(c.names.keys).isSubset(of: before.freePresets) && c.names.allSatisfy { $0.value == RunRecord.name(r.id, $0.key) })
        try need(c.loaded || c.presets == nil); try need(c.edited.isSubset(of: c.names.keys))
        guard let d = c.presets else { try need(c.edited.isEmpty && c.saved.isEmpty && c.assigned.isEmpty); return }
        let states = try presets()
        try need(try digest("presets.json") == d && Set(states.keys).isSuperset(of: c.names.keys) && c.saved.isSubset(of: c.names.keys) && c.assigned.isSubset(of: c.saved))
        for (i, s) in states { try need(s.gaps.isEmpty && s.isSilent && s.dump.presetIndex == i) }
    }
    public func save(_ lines: [String], as name: String) throws { try write(Data((lines.joined(separator: "\n") + "\n").utf8), name) }

    private func read<T: Decodable>(_ name: String) throws -> T { try JSONDecoder().decode(T.self, from: Data(contentsOf: url(name))) }
    private func write<T: Codable & Equatable>(_ value: T, _ name: String) throws {
        let e = JSONEncoder(); e.outputFormatting = [.prettyPrinted, .sortedKeys]
        try write(e.encode(value), name)
        guard let back: T = try? read(name), back == value else { throw KitError.stopped("\(name) could not be read back after saving it.") }
    }
    /// On the disk itself before it takes the old file's place, so a crash leaves the old or the new one, never half.
    private func write(_ data: Data, _ name: String) throws {
        let draft = url("." + name)
        guard FileManager.default.createFile(atPath: draft.path, contents: nil, attributes: [.posixPermissions: 0o600]) else { throw KitError.stopped("Can't write \(name) in \(folder.path).") }
        let h = try FileHandle(forWritingTo: draft)
        try h.write(contentsOf: data); try h.synchronize(); try h.close()
        guard rename(draft.path, url(name).path) == 0 else { throw KitError.stopped("Can't write \(name) in \(folder.path).") }
    }
}
