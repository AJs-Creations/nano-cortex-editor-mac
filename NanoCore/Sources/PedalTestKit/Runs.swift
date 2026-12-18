// Where runs are kept: one folder each, with run.json, snapshot.json, packets.log, report.txt and shapes.txt. One run at
// a time, and none while anything in the folder is missing or damaged.

import Foundation

public struct RunRecord: Codable, Equatable, Sendable {
    /// Part of the folder's name, so a record can't end up in another run's folder.
    public var id: String
    public var what: String
    public var startedAt: String
    public var pedal: PedalIdentity?
    /// The run came to its end.
    public var finished = false
    /// Everything it looked for was there: a writing test may build on it.
    public var passed = false
}

/// The folder that holds the runs, locked for as long as this object lives.
public final class RunFolder: @unchecked Sendable {
    public let root: URL
    private let lock: Int32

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
            guard let r = try? run.record(), name.hasSuffix("-" + r.id) else { throw KitError.stopped("\(name) in \(root.path) is not a whole run: something is missing or damaged. Nothing was started. Look at it, and move it away if it is not needed.") }
            return run
        }
    }
    /// A new run. Its folder appears under its name only once the record is in it.
    public func create(_ what: String, now: Date = Date()) throws -> Run {
        _ = try runs()
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd-HHmmss"
        let id = String(UUID().uuidString.prefix(8)), name = "\(f.string(from: now))-\(what)-\(id)", draft = root.appendingPathComponent("." + name)
        try FileManager.default.createDirectory(at: draft, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try Run(folder: draft).save(RunRecord(id: id, what: what, startedAt: now.formatted(.iso8601)))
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
