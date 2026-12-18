// A run's folder: snapshot.json, journal.json, packets.log and report.txt. The journal is written before each step that
// changes something, so `restore` knows what to put back even after a crash or a power cut on the Mac.

import Foundation

public struct Journal: Codable, Equatable, Sendable {
    public struct TestPreset: Codable, Equatable, Sendable {
        public var index: Int
        /// The only name the kit saves here; a preset with another name is not the kit's to empty.
        public var name: String
        /// Set before the first save: the slot may hold the kit's preset.
        public var saved = false
        public var expressionWritten = false
    }
    public var test: String
    public var startedAt: String
    public var testPresets: [TestPreset] = []
    /// Set before the first message that changes anything (the mute, then preset loads): there is something to put back.
    public var touched = false
    /// Things only the operator can put back, in the official app.
    public var byHand: [String] = []
    public var finished = false
}

public struct RunStore: Sendable {
    public let folder: URL
    public init(folder: URL) { self.folder = folder }

    /// `~/Library/Application Support/nano-pedal-kit`: outside any repository, since a run holds the owner's preset names.
    public static var defaultRoot: URL { FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/nano-pedal-kit") }

    public static func create(in root: URL, test: String, now: Date) throws -> RunStore {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd-HHmmss"
        let base = "\(f.string(from: now))-\(test)"
        var folder = root.appendingPathComponent(base), n = 2
        while FileManager.default.fileExists(atPath: folder.path) { folder = root.appendingPathComponent("\(base)-\(n)"); n += 1 }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return RunStore(folder: folder)
    }
    /// Runs that changed something and were not confirmed as put back, newest first.
    public static func unfinished(in root: URL) -> [RunStore] {
        let all = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        return all.sorted { $0.lastPathComponent > $1.lastPathComponent }.map(RunStore.init).filter { store in
            guard FileManager.default.fileExists(atPath: store.url("journal.json").path) else { return false }
            return (try? store.journal())?.finished != true   // an unreadable journal counts as unfinished
        }
    }

    public func url(_ name: String) -> URL { folder.appendingPathComponent(name) }
    public func save(_ s: Snapshot) throws { try write(s, "snapshot.json") }
    public func save(_ j: Journal) throws { try write(j, "journal.json") }
    public func snapshot() throws -> Snapshot { try read("snapshot.json") }
    public func journal() throws -> Journal { try read("journal.json") }

    private func write<T: Encodable & Decodable & Equatable>(_ value: T, _ name: String) throws {
        let e = JSONEncoder(); e.outputFormatting = [.prettyPrinted, .sortedKeys]
        try e.encode(value).write(to: url(name), options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url(name).path)
        guard let back: T = try? read(name), back == value else { throw KitError.stopped("\(name) could not be read back after saving it.") }
    }
    private func read<T: Decodable>(_ name: String) throws -> T { try JSONDecoder().decode(T.self, from: Data(contentsOf: url(name))) }
}
