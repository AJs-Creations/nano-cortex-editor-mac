// Shared local preset library store (item 332, Phase A).
//
// Manages the app-independent folder layout shared between Electron, Mac, and future iOS:
//   Nano Cortex Library/
//     index.json                              # local v1 sidecar (tags, folders, favorites, notes, summaries)
//     presets/<slug>-<short8>.nano-preset.json
//     backups/
//     irs/
//     .trash/
//
// Hard rules enforced here:
// - Never mutate `.nano-preset.json` for local metadata (tags/folders/favorites/notes live in index.json).
// - Never save capture files (.cns, .nam, .bin, .aidata, or raw weight arrays).
// - Never store serial numbers or pedal names inside saved preset files.
// - Opaque preset IDs (`p_<8hex>`); never overwrite an existing preset entry/file.
// - Strict POSIX path confinement (`openat`/`O_NOFOLLOW`/`fstat` regular files only, reject `.`/`..` and symlinks, bounded reads).
// - Atomic writes (temp file + fsync + renameat for index.json; temp file + fsync + linkat no-overwrite for preset files).

import CryptoKit
import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// MARK: - Errors

public enum LibraryStoreError: Error, Equatable, Sendable, LocalizedError {
    case invalidPresetID(String)
    case invalidPath(String)
    case symlinkRejected(String)
    case nonRegularFile(String)
    case oversizeFile(bytes: Int, limit: Int)
    case captureFileRejected(String)
    case privacyViolation(String)
    case notAPreset(NanoPresetFileKind?)
    case invalidPreset([PresetFormatFinding])
    case invalidMetadata(String)
    case entryNotFound(String)
    case alreadyExists(String)
    case ioError(String)

    public var errorDescription: String? {
        switch self {
        case .invalidPresetID(let id):
            return "Invalid preset ID: \(id)"
        case .invalidPath(let path):
            return "Invalid library path: \(path)"
        case .symlinkRejected(let path):
            return "Refused symlink inside library: \(path)"
        case .nonRegularFile(let path):
            return "Refused non-regular file inside library: \(path)"
        case .oversizeFile(let bytes, let limit):
            return "File size (\(bytes) bytes) exceeds the \(limit)-byte limit."
        case .captureFileRejected(let reason):
            return "Capture files cannot be stored in the preset library: \(reason)"
        case .privacyViolation(let reason):
            return "Preset rejected for privacy rule: \(reason)"
        case .notAPreset(let kind):
            return "Expected a nano-preset file, got \(kind?.rawValue ?? "unknown")."
        case .invalidPreset(let errors):
            return errors.first?.message ?? "Preset validation failed."
        case .invalidMetadata(let reason):
            return "Invalid library metadata: \(reason)"
        case .entryNotFound(let id):
            return "Preset not found in library: \(id)"
        case .alreadyExists(let path):
            return "Refused to overwrite existing file: \(path)"
        case .ioError(let message):
            return message
        }
    }
}

// MARK: - index.json v1 schema (matches Electron sidecar spec verbatim)

public struct LibraryEffectSlots: Codable, Equatable, Sendable {
    public var pre1: String?
    public var pre2: String?
    public var post1: String?
    public var post2: String?
    public var post3: String?

    public init(
        pre1: String? = nil,
        pre2: String? = nil,
        post1: String? = nil,
        post2: String? = nil,
        post3: String? = nil
    ) {
        self.pre1 = pre1
        self.pre2 = pre2
        self.post1 = post1
        self.post2 = post2
        self.post3 = post3
    }

    private enum CodingKeys: String, CodingKey {
        case pre1, pre2, post1, post2, post3
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(pre1, forKey: .pre1)
        try c.encode(pre2, forKey: .pre2)
        try c.encode(post1, forKey: .post1)
        try c.encode(post2, forKey: .post2)
        try c.encode(post3, forKey: .post3)
    }

    public var orderedNames: [String] {
        [pre1, pre2, post1, post2, post3].compactMap { $0 }
    }
}

public struct LibraryEntrySummary: Codable, Equatable, Sendable {
    public var formatVersion: String
    public var tempoBpm: Double?
    public var captureName: String?
    public var captureSource: String?
    public var captureHash: String?
    public var cabName: String?
    public var cabSource: String?
    public var cabMic: String?
    public var effects: [String]
    public var effectSlots: LibraryEffectSlots

    public init(
        formatVersion: String = NanoPresetChecker.version,
        tempoBpm: Double? = nil,
        captureName: String? = nil,
        captureSource: String? = nil,
        captureHash: String? = nil,
        cabName: String? = nil,
        cabSource: String? = nil,
        cabMic: String? = nil,
        effects: [String] = [],
        effectSlots: LibraryEffectSlots = .init()
    ) {
        self.formatVersion = formatVersion
        self.tempoBpm = tempoBpm
        self.captureName = captureName
        self.captureSource = captureSource
        self.captureHash = captureHash
        self.cabName = cabName
        self.cabSource = cabSource
        self.cabMic = cabMic
        self.effects = effects
        self.effectSlots = effectSlots
    }

    private enum CodingKeys: String, CodingKey {
        case formatVersion, tempoBpm, captureName, captureSource, captureHash
        case cabName, cabSource, cabMic, effects, effectSlots
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(formatVersion, forKey: .formatVersion)
        try c.encode(tempoBpm, forKey: .tempoBpm)
        try c.encode(captureName, forKey: .captureName)
        try c.encode(captureSource, forKey: .captureSource)
        try c.encode(captureHash, forKey: .captureHash)
        try c.encode(cabName, forKey: .cabName)
        try c.encode(cabSource, forKey: .cabSource)
        try c.encode(cabMic, forKey: .cabMic)
        try c.encode(effects, forKey: .effects)
        try c.encode(effectSlots, forKey: .effectSlots)
    }
}

public struct LibraryIndexEntry: Codable, Equatable, Sendable {
    public var file: String
    public var sha256: String
    public var mtimeMs: Int64
    public var name: String
    public var tags: [String]
    public var folder: String?
    public var favorite: Bool
    public var notes: String?
    public var irMd5: String?
    public var addedAt: String
    public var updatedAt: String
    public var summary: LibraryEntrySummary

    public init(
        file: String,
        sha256: String,
        mtimeMs: Int64,
        name: String,
        tags: [String] = [],
        folder: String? = nil,
        favorite: Bool = false,
        notes: String? = nil,
        irMd5: String? = nil,
        addedAt: String,
        updatedAt: String,
        summary: LibraryEntrySummary
    ) {
        self.file = file
        self.sha256 = sha256
        self.mtimeMs = mtimeMs
        self.name = name
        self.tags = tags
        self.folder = folder
        self.favorite = favorite
        self.notes = notes
        self.irMd5 = irMd5
        self.addedAt = addedAt
        self.updatedAt = updatedAt
        self.summary = summary
    }

    private enum CodingKeys: String, CodingKey {
        case file, sha256, mtimeMs, name, tags, folder, favorite, notes, irMd5
        case addedAt, updatedAt, summary
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        file = try c.decode(String.self, forKey: .file)
        sha256 = try c.decode(String.self, forKey: .sha256)
        if let intMs = try? c.decode(Int64.self, forKey: .mtimeMs) {
            mtimeMs = intMs
        } else {
            mtimeMs = Int64((try c.decode(Double.self, forKey: .mtimeMs)).rounded())
        }
        name = try c.decode(String.self, forKey: .name)
        tags = try c.decodeIfPresent([String].self, forKey: .tags) ?? []
        folder = try c.decodeIfPresent(String.self, forKey: .folder)
        favorite = try c.decodeIfPresent(Bool.self, forKey: .favorite) ?? false
        notes = try c.decodeIfPresent(String.self, forKey: .notes)
        irMd5 = try c.decodeIfPresent(String.self, forKey: .irMd5)
        addedAt = try c.decode(String.self, forKey: .addedAt)
        updatedAt = try c.decode(String.self, forKey: .updatedAt)
        summary = try c.decode(LibraryEntrySummary.self, forKey: .summary)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(file, forKey: .file)
        try c.encode(sha256, forKey: .sha256)
        try c.encode(mtimeMs, forKey: .mtimeMs)
        try c.encode(name, forKey: .name)
        try c.encode(tags, forKey: .tags)
        try c.encode(folder, forKey: .folder)
        try c.encode(favorite, forKey: .favorite)
        try c.encode(notes, forKey: .notes)
        try c.encode(irMd5, forKey: .irMd5)
        try c.encode(addedAt, forKey: .addedAt)
        try c.encode(updatedAt, forKey: .updatedAt)
        try c.encode(summary, forKey: .summary)
    }
}

public struct LibraryIndex: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 1

    public var schemaVersion: Int
    public var updatedAt: String
    public var folders: [String]
    public var entries: [String: LibraryIndexEntry]

    public init(
        schemaVersion: Int = LibraryIndex.currentSchemaVersion,
        updatedAt: String,
        folders: [String] = [],
        entries: [String: LibraryIndexEntry] = [:]
    ) {
        self.schemaVersion = schemaVersion
        self.updatedAt = updatedAt
        self.folders = folders
        self.entries = entries
    }
}

// MARK: - API types

public struct LibraryPresetMetadata: Equatable, Sendable {
    public var name: String?
    public var tags: [String]
    public var folder: String?
    public var notes: String?
    public var favorite: Bool

    public init(
        name: String? = nil,
        tags: [String] = [],
        folder: String? = nil,
        notes: String? = nil,
        favorite: Bool = false
    ) {
        self.name = name
        self.tags = tags
        self.folder = folder
        self.notes = notes
        self.favorite = favorite
    }
}

public enum LibrarySortOrder: String, Codable, Equatable, Sendable {
    case updated
    case name
    case added
}

public struct LibraryPresetListItem: Equatable, Sendable {
    public let id: String
    public let name: String
    public let tags: [String]
    public let folder: String?
    public let favorite: Bool
    public let tempoBpm: Double?
    public let captureName: String?
    public let captureSource: String?
    public let cabName: String?
    public let cabSource: String?
    public let effects: [String]
    public let formatVersion: String
    public let addedAt: String
    public let updatedAt: String

    public init(id: String, entry: LibraryIndexEntry) {
        self.id = id
        self.name = entry.name
        self.tags = entry.tags
        self.folder = entry.folder
        self.favorite = entry.favorite
        self.tempoBpm = entry.summary.tempoBpm
        self.captureName = entry.summary.captureName
        self.captureSource = entry.summary.captureSource
        self.cabName = entry.summary.cabName
        self.cabSource = entry.summary.cabSource
        self.effects = entry.summary.effects
        self.formatVersion = entry.summary.formatVersion
        self.addedAt = entry.addedAt
        self.updatedAt = entry.updatedAt
    }
}

public struct LibraryPresetPage: Equatable, Sendable {
    public let total: Int
    public let offset: Int
    public let limit: Int
    public let presets: [LibraryPresetListItem]
}

public struct LibraryPresetRecord: Equatable, Sendable {
    public let id: String
    public let entry: LibraryIndexEntry
    public let preset: JSONValue
    public let rawData: Data
    public let warnings: [PresetFormatFinding]
}

public struct LibrarySaveResult: Equatable, Sendable {
    public let id: String
    public let entry: LibraryIndexEntry
    public let warnings: [PresetFormatFinding]
}

public struct LibrarySearchQuery: Equatable, Sendable {
    public var query: String?
    public var tag: String?
    public var folder: String?
    public var capture: String?
    public var cab: String?
    public var effect: String?
    public var source: String?
    public var favorite: Bool?
    public var sort: LibrarySortOrder
    public var limit: Int
    public var offset: Int

    public init(
        query: String? = nil,
        tag: String? = nil,
        folder: String? = nil,
        capture: String? = nil,
        cab: String? = nil,
        effect: String? = nil,
        source: String? = nil,
        favorite: Bool? = nil,
        sort: LibrarySortOrder = .updated,
        limit: Int = 50,
        offset: Int = 0
    ) {
        self.query = query
        self.tag = tag
        self.folder = folder
        self.capture = capture
        self.cab = cab
        self.effect = effect
        self.source = source
        self.favorite = favorite
        self.sort = sort
        self.limit = limit
        self.offset = offset
    }
}

public struct LibraryRebuildReport: Equatable, Sendable {
    public let indexedCount: Int
    public let preservedMetadataCount: Int
    public let skippedFiles: [String]
}

public struct LibraryTrashResult: Equatable, Sendable {
    public let id: String
    public let trashedFile: String
}

// MARK: - LibraryStore

public final class LibraryStore: @unchecked Sendable {
    public static let defaultFolderName = "Nano Cortex Library"
    public static let indexFileName = "index.json"
    public static let presetsDirectoryName = "presets"
    public static let backupsDirectoryName = "backups"
    public static let irsDirectoryName = "irs"
    public static let trashDirectoryName = ".trash"
    public static let presetFileSuffix = ".nano-preset.json"
    public static let backupFileSuffix = ".nano-backup.json"

    public static let maxPresetBytes = NanoPresetChecker.maxBytesPreset // 256 KB
    public static let maxBackupBytes = NanoPresetChecker.maxBytesBackup // 4 MB
    public static let maxIndexBytes = 16 * 1024 * 1024

    public static let maxTags = 20
    public static let maxTagLength = 40
    public static let maxFolderLength = 64
    public static let maxNotesLength = 2000
    public static let maxNameLength = 120

    private static let forbiddenCaptureExtensions: Set<String> = [
        "cns", "nam", "bin", "aidata"
    ]
    private static let forbiddenCaptureKeys: Set<String> = [
        "weights", "modeldata", "neuralweights", "capturedata",
        "aidata", "namdata", "rawweights", "tensordata"
    ]
    private static let forbiddenPrivacyKeys: Set<String> = [
        "serial", "serialnumber", "serial_number", "pedalserial",
        "deviceserial", "hardwareserial", "pedalname", "pedal_name"
    ]
    private static let serialPattern: NSRegularExpression = {
        try! NSRegularExpression(pattern: "\\bNP[0-9]{2}[A-Z]{2}[0-9]{3,}\\b")
    }()
    private static let validIDPattern: NSRegularExpression = {
        try! NSRegularExpression(pattern: "^p_[0-9a-zA-Z_-]{6,32}$")
    }()
    private static let shortHexSuffixPattern: NSRegularExpression = {
        try! NSRegularExpression(pattern: "-([0-9a-f]{8})\\.nano-preset\\.json$")
    }()

    public let rootURL: URL
    public let checker: NanoPresetChecker
    private let lock = NSLock()
    private let clock: @Sendable () -> Date

    /// Default shared library folder:
    /// - macOS: `~/Documents/Nano Cortex Library/` (shared with Electron)
    /// - iOS / other platforms: app Documents `Nano Cortex Library/` (same internal tree)
    public static func defaultRootURL(fileManager: FileManager = .default) -> URL {
        #if os(macOS)
        return fileManager.homeDirectoryForCurrentUser
            .appendingPathComponent("Documents", isDirectory: true)
            .appendingPathComponent(defaultFolderName, isDirectory: true)
        #else
        let docs = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        return docs.appendingPathComponent(defaultFolderName, isDirectory: true)
        #endif
    }

    public init(
        rootURL: URL = LibraryStore.defaultRootURL(),
        checker: NanoPresetChecker = .shared,
        clock: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.rootURL = rootURL
        self.checker = checker
        self.clock = clock
    }

    // MARK: - Public validators

    public static func isValidPresetID(_ id: String) -> Bool {
        let range = NSRange(id.startIndex..<id.endIndex, in: id)
        return validIDPattern.firstMatch(in: id, range: range) != nil
    }

    public static func isForbiddenCaptureExtension(_ fileName: String) -> Bool {
        let lower = fileName.lowercased()
        guard let dot = lower.lastIndex(of: ".") else { return false }
        let ext = String(lower[lower.index(after: dot)...])
        return forbiddenCaptureExtensions.contains(ext)
    }

    // MARK: - Layout

    public func ensureLayout() throws {
        try withLock {
            try ensureLayoutLocked()
        }
    }

    // MARK: - Index read / write / rebuild

    public func loadIndex() throws -> LibraryIndex {
        try withLock {
            try loadOrRebuildIndexLocked()
        }
    }

    @discardableResult
    public func rebuildIndex() throws -> (index: LibraryIndex, report: LibraryRebuildReport) {
        try withLock {
            try ensureLayoutLocked()
            let rootFD = try openRootDirectoryFD()
            defer { close(rootFD) }
            let previous = try? readValidIndexIfPresent(rootFD: rootFD)
            return try rebuildIndexLocked(rootFD: rootFD, preservingFrom: previous)
        }
    }

    // MARK: - Save / List / Get / Search / Update / Trash

    public func savePreset(
        data: Data,
        sourceFileName: String? = nil,
        metadata: LibraryPresetMetadata = .init()
    ) throws -> LibrarySaveResult {
        try withLock {
            if let sourceFileName {
                try Self.validateSourceFileName(sourceFileName)
            }
            guard data.count <= Self.maxPresetBytes else {
                throw LibraryStoreError.oversizeFile(bytes: data.count, limit: Self.maxPresetBytes)
            }

            let checked = checker.check(data)
            if checked.kind == .backup {
                throw LibraryStoreError.notAPreset(.backup)
            }
            guard checked.ok, let rootJSON = checked.data else {
                throw LibraryStoreError.invalidPreset(checked.errors)
            }
            guard checked.kind == .preset else {
                throw LibraryStoreError.notAPreset(checked.kind)
            }

            try Self.validatePresetContentSafety(rootJSON)

            let presetName = rootJSON["preset"]?["name"]?.stringValue ?? "Preset"
            let sidecarName = try Self.validatedName(metadata.name ?? presetName)
            let tags = try Self.validatedTags(metadata.tags)
            let folder = try Self.validatedFolder(metadata.folder)
            let notes = try Self.validatedNotes(metadata.notes)

            try ensureLayoutLocked()
            let rootFD = try openRootDirectoryFD()
            defer { close(rootFD) }
            let presetsFD = try openSubdirectoryFD(parentFD: rootFD, name: Self.presetsDirectoryName)
            defer { close(presetsFD) }

            var index = try loadOrRebuildIndexLocked(rootFD: rootFD)
            let existingFileNames = Set(listDirectoryEntryNames(dirFD: presetsFD))
            let (id, short8) = Self.generateUniqueID(
                existingIDs: Set(index.entries.keys),
                existingFileNames: existingFileNames
            )
            let slug = Self.slugify(sidecarName)
            let fileName = "\(slug)-\(short8)\(Self.presetFileSuffix)"
            let relativePath = "\(Self.presetsDirectoryName)/\(fileName)"

            // Write atomically without overwriting any existing file (linkat fails with EEXIST).
            let mtimeMs = try writeNewRegularFileNoOverwrite(dirFD: presetsFD, name: fileName, data: data)

            let nowStr = Self.formatISO8601(clock())
            let sha = Self.sha256Hex(data)
            let summary = Self.extractSummary(from: rootJSON)
            let entry = LibraryIndexEntry(
                file: relativePath,
                sha256: sha,
                mtimeMs: mtimeMs,
                name: sidecarName,
                tags: tags,
                folder: folder,
                favorite: metadata.favorite,
                notes: notes,
                irMd5: nil,
                addedAt: nowStr,
                updatedAt: nowStr,
                summary: summary
            )

            index.entries[id] = entry
            if let folder, !index.folders.contains(where: { $0.caseInsensitiveCompare(folder) == .orderedSame }) {
                index.folders.append(folder)
                index.folders.sort { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
            }
            index.updatedAt = nowStr
            try writeIndexAtomically(rootFD: rootFD, index: index)

            return LibrarySaveResult(id: id, entry: entry, warnings: checked.warnings)
        }
    }

    public func savePreset(
        json: JSONValue,
        sourceFileName: String? = nil,
        metadata: LibraryPresetMetadata = .init()
    ) throws -> LibrarySaveResult {
        let data = Data((json.pretty + "\n").utf8)
        return try savePreset(data: data, sourceFileName: sourceFileName, metadata: metadata)
    }

    public func listPresets(
        limit: Int = 50,
        offset: Int = 0,
        sort: LibrarySortOrder = .updated
    ) throws -> LibraryPresetPage {
        try withLock {
            let rootFD = try openRootDirectoryFD()
            defer { close(rootFD) }
            let index = try loadOrRebuildIndexLocked(rootFD: rootFD)
            let clampedLimit = max(1, min(200, limit))
            let clampedOffset = max(0, offset)
            let sorted = Self.sortEntries(index.entries, by: sort)
            let slice = sorted.dropFirst(clampedOffset).prefix(clampedLimit)
            return LibraryPresetPage(
                total: sorted.count,
                offset: clampedOffset,
                limit: clampedLimit,
                presets: slice.map { LibraryPresetListItem(id: $0.key, entry: $0.value) }
            )
        }
    }

    public func getPreset(id: String) throws -> LibraryPresetRecord {
        try withLock {
            guard Self.isValidPresetID(id) else {
                throw LibraryStoreError.invalidPresetID(id)
            }
            let rootFD = try openRootDirectoryFD()
            defer { close(rootFD) }
            let index = try loadOrRebuildIndexLocked(rootFD: rootFD)
            guard let entry = index.entries[id] else {
                throw LibraryStoreError.entryNotFound(id)
            }

            let fileName = try Self.validatePresetRelativePath(entry.file)
            let presetsFD = try openSubdirectoryFD(parentFD: rootFD, name: Self.presetsDirectoryName)
            defer { close(presetsFD) }

            let (data, _) = try readConfinedRegularFile(
                dirFD: presetsFD,
                name: fileName,
                maxBytes: Self.maxPresetBytes,
                displayPath: entry.file
            )
            let checked = checker.check(data)
            guard checked.ok, checked.kind == .preset, let json = checked.data else {
                if checked.kind != nil && checked.kind != .preset {
                    throw LibraryStoreError.notAPreset(checked.kind)
                }
                throw LibraryStoreError.invalidPreset(checked.errors)
            }
            try Self.validatePresetContentSafety(json)
            return LibraryPresetRecord(
                id: id,
                entry: entry,
                preset: json,
                rawData: data,
                warnings: checked.warnings
            )
        }
    }

    public func searchPresets(_ query: LibrarySearchQuery) throws -> LibraryPresetPage {
        try withLock {
            let rootFD = try openRootDirectoryFD()
            defer { close(rootFD) }
            let index = try loadOrRebuildIndexLocked(rootFD: rootFD)

            let qText = query.query?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let qTag = query.tag?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let qFolder = query.folder?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let qCapture = query.capture?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let qCab = query.cab?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let qEffect = query.effect?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let qSource = query.source?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

            let filtered = index.entries.filter { (_, entry) in
                if let fav = query.favorite, entry.favorite != fav { return false }
                if let qTag, !qTag.isEmpty, !entry.tags.contains(where: { $0.lowercased() == qTag }) { return false }
                if let qFolder, !qFolder.isEmpty, entry.folder?.lowercased() != qFolder { return false }
                if let qCapture, !qCapture.isEmpty, !(entry.summary.captureName?.lowercased().contains(qCapture) ?? false) { return false }
                if let qCab, !qCab.isEmpty, !(entry.summary.cabName?.lowercased().contains(qCab) ?? false) { return false }
                if let qEffect, !qEffect.isEmpty, !entry.summary.effects.contains(where: { $0.lowercased().contains(qEffect) }) { return false }
                if let qSource, !qSource.isEmpty {
                    let capMatch = entry.summary.captureSource?.lowercased() == qSource
                    let cabMatch = entry.summary.cabSource?.lowercased() == qSource
                    if !capMatch && !cabMatch { return false }
                }
                if let qText, !qText.isEmpty {
                    let haystacks: [String?] = [
                        entry.name,
                        entry.notes,
                        entry.folder,
                        entry.summary.captureName,
                        entry.summary.cabName,
                        entry.summary.cabMic,
                    ]
                    let hitScalar = haystacks.compactMap { $0?.lowercased() }.contains { $0.contains(qText) }
                    let hitTag = entry.tags.contains { $0.lowercased().contains(qText) }
                    let hitFX = entry.summary.effects.contains { $0.lowercased().contains(qText) }
                    if !hitScalar && !hitTag && !hitFX { return false }
                }
                return true
            }

            let clampedLimit = max(1, min(100, query.limit))
            let clampedOffset = max(0, query.offset)
            let sorted = Self.sortEntries(filtered, by: query.sort)
            let slice = sorted.dropFirst(clampedOffset).prefix(clampedLimit)
            return LibraryPresetPage(
                total: sorted.count,
                offset: clampedOffset,
                limit: clampedLimit,
                presets: slice.map { LibraryPresetListItem(id: $0.key, entry: $0.value) }
            )
        }
    }

    @discardableResult
    public func updateMetadata(
        id: String,
        name: String? = nil,
        tags: [String]? = nil,
        folder: String?? = nil,
        notes: String?? = nil,
        favorite: Bool? = nil
    ) throws -> LibraryIndexEntry {
        try withLock {
            guard Self.isValidPresetID(id) else {
                throw LibraryStoreError.invalidPresetID(id)
            }
            let rootFD = try openRootDirectoryFD()
            defer { close(rootFD) }
            var index = try loadOrRebuildIndexLocked(rootFD: rootFD)
            guard var entry = index.entries[id] else {
                throw LibraryStoreError.entryNotFound(id)
            }

            if let name {
                entry.name = try Self.validatedName(name)
            }
            if let tags {
                entry.tags = try Self.validatedTags(tags)
            }
            if let folderUpdate = folder {
                let normalized = try Self.validatedFolder(folderUpdate)
                entry.folder = normalized
                if let normalized, !index.folders.contains(where: { $0.caseInsensitiveCompare(normalized) == .orderedSame }) {
                    index.folders.append(normalized)
                    index.folders.sort { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
                }
            }
            if let notesUpdate = notes {
                entry.notes = try Self.validatedNotes(notesUpdate)
            }
            if let favorite {
                entry.favorite = favorite
            }

            let nowStr = Self.formatISO8601(clock())
            entry.updatedAt = nowStr
            index.entries[id] = entry
            index.updatedAt = nowStr
            try writeIndexAtomically(rootFD: rootFD, index: index)
            return entry
        }
    }

    @discardableResult
    public func trashPreset(id: String) throws -> LibraryTrashResult {
        try withLock {
            guard Self.isValidPresetID(id) else {
                throw LibraryStoreError.invalidPresetID(id)
            }
            try ensureLayoutLocked()
            let rootFD = try openRootDirectoryFD()
            defer { close(rootFD) }
            var index = try loadOrRebuildIndexLocked(rootFD: rootFD)
            guard let entry = index.entries[id] else {
                throw LibraryStoreError.entryNotFound(id)
            }

            let fileName = try Self.validatePresetRelativePath(entry.file)
            let presetsFD = try openSubdirectoryFD(parentFD: rootFD, name: Self.presetsDirectoryName)
            defer { close(presetsFD) }
            let trashFD = try openSubdirectoryFD(parentFD: rootFD, name: Self.trashDirectoryName)
            defer { close(trashFD) }

            // Refuse to move symlinks or non-regular files.
            var st = stat()
            if fstatat(presetsFD, fileName, &st, AT_SYMLINK_NOFOLLOW) != 0 {
                let e = errno
                if e != ENOENT {
                    throw LibraryStoreError.ioError("Failed to stat \(entry.file): \(Self.errnoMessage(e))")
                }
            } else {
                try Self.ensureRegularStat(st, displayPath: entry.file)
            }

            let stamp = Self.compactTimestamp(clock())
            var trashName = "\(stamp)-\(id)-\(fileName)"
            // Ensure unique trash name if called twice within the same second.
            var attempt = 1
            while fstatat(trashFD, trashName, &st, AT_SYMLINK_NOFOLLOW) == 0 {
                attempt += 1
                trashName = "\(stamp)-\(attempt)-\(id)-\(fileName)"
            }

            if fstatat(presetsFD, fileName, &st, AT_SYMLINK_NOFOLLOW) == 0 {
                if renameat(presetsFD, fileName, trashFD, trashName) != 0 {
                    throw LibraryStoreError.ioError("Failed to move \(entry.file) to trash: \(Self.errnoMessage(errno))")
                }
            }

            index.entries.removeValue(forKey: id)
            index.updatedAt = Self.formatISO8601(clock())
            try writeIndexAtomically(rootFD: rootFD, index: index)
            return LibraryTrashResult(id: id, trashedFile: "\(Self.trashDirectoryName)/\(trashName)")
        }
    }

    // MARK: - Internal locking & layout

    private func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    private func ensureLayoutLocked() throws {
        let fm = FileManager.default
        let rootPath = rootURL.path

        // Check if root exists as a symlink or non-directory.
        var st = stat()
        if lstat(rootPath, &st) == 0 {
            if (st.st_mode & S_IFMT) == S_IFLNK {
                throw LibraryStoreError.symlinkRejected(rootPath)
            }
            if (st.st_mode & S_IFMT) != S_IFDIR {
                throw LibraryStoreError.nonRegularFile(rootPath)
            }
        } else {
            try fm.createDirectory(at: rootURL, withIntermediateDirectories: true)
        }

        let rootFD = try openRootDirectoryFD()
        defer { close(rootFD) }

        for sub in [
            Self.presetsDirectoryName,
            Self.backupsDirectoryName,
            Self.irsDirectoryName,
            Self.trashDirectoryName
        ] {
            var subStat = stat()
            if fstatat(rootFD, sub, &subStat, AT_SYMLINK_NOFOLLOW) == 0 {
                let kind = subStat.st_mode & S_IFMT
                if kind == S_IFLNK {
                    throw LibraryStoreError.symlinkRejected(sub)
                }
                if kind != S_IFDIR {
                    throw LibraryStoreError.nonRegularFile(sub)
                }
            } else if errno == ENOENT {
                if mkdirat(rootFD, sub, 0o755) != 0 {
                    throw LibraryStoreError.ioError("Failed to create \(sub): \(Self.errnoMessage(errno))")
                }
            } else {
                throw LibraryStoreError.ioError("Failed to inspect \(sub): \(Self.errnoMessage(errno))")
            }
        }
    }

    private func openRootDirectoryFD() throws -> Int32 {
        let path = rootURL.path
        var st = stat()
        if lstat(path, &st) != 0 {
            let e = errno
            if e == ENOENT {
                try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
            } else {
                throw LibraryStoreError.ioError("Failed to access library root: \(Self.errnoMessage(e))")
            }
        } else if (st.st_mode & S_IFMT) == S_IFLNK {
            throw LibraryStoreError.symlinkRejected(path)
        } else if (st.st_mode & S_IFMT) != S_IFDIR {
            throw LibraryStoreError.nonRegularFile(path)
        }

        let fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        if fd < 0 {
            let e = errno
            if e == ELOOP { throw LibraryStoreError.symlinkRejected(path) }
            throw LibraryStoreError.ioError("Failed to open library root: \(Self.errnoMessage(e))")
        }
        return fd
    }

    private func openSubdirectoryFD(parentFD: Int32, name: String) throws -> Int32 {
        let fd = openat(parentFD, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        if fd < 0 {
            let e = errno
            if e == ELOOP { throw LibraryStoreError.symlinkRejected(name) }
            if e == ENOTDIR { throw LibraryStoreError.nonRegularFile(name) }
            if e == ENOENT {
                if mkdirat(parentFD, name, 0o755) != 0 {
                    throw LibraryStoreError.ioError("Failed to create \(name): \(Self.errnoMessage(errno))")
                }
                let retryFD = openat(parentFD, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
                if retryFD < 0 {
                    throw LibraryStoreError.ioError("Failed to open \(name): \(Self.errnoMessage(errno))")
                }
                return retryFD
            }
            throw LibraryStoreError.ioError("Failed to open \(name): \(Self.errnoMessage(e))")
        }
        return fd
    }

    private func loadOrRebuildIndexLocked() throws -> LibraryIndex {
        try ensureLayoutLocked()
        let rootFD = try openRootDirectoryFD()
        defer { close(rootFD) }
        return try loadOrRebuildIndexLocked(rootFD: rootFD)
    }

    private func loadOrRebuildIndexLocked(rootFD: Int32) throws -> LibraryIndex {
        if let existing = try readValidIndexIfPresent(rootFD: rootFD) {
            return existing
        }
        let (rebuilt, _) = try rebuildIndexLocked(rootFD: rootFD, preservingFrom: nil)
        return rebuilt
    }

    private func readValidIndexIfPresent(rootFD: Int32) throws -> LibraryIndex? {
        var st = stat()
        if fstatat(rootFD, Self.indexFileName, &st, AT_SYMLINK_NOFOLLOW) != 0 {
            let e = errno
            if e == ENOENT { return nil }
            throw LibraryStoreError.ioError("Failed to stat index.json: \(Self.errnoMessage(e))")
        }
        // Explicitly reject symlink or non-regular index.json rather than silently following it!
        try Self.ensureRegularStat(st, displayPath: Self.indexFileName)

        let (data, _) = try readConfinedRegularFile(
            dirFD: rootFD,
            name: Self.indexFileName,
            maxBytes: Self.maxIndexBytes,
            displayPath: Self.indexFileName
        )
        guard let decoded = try? JSONDecoder().decode(LibraryIndex.self, from: data),
              decoded.schemaVersion == LibraryIndex.currentSchemaVersion else {
            return nil
        }
        return decoded
    }

    private func rebuildIndexLocked(
        rootFD: Int32,
        preservingFrom previous: LibraryIndex?
    ) throws -> (LibraryIndex, LibraryRebuildReport) {
        let presetsFD = try openSubdirectoryFD(parentFD: rootFD, name: Self.presetsDirectoryName)
        defer { close(presetsFD) }

        // Index previous entries by sha256 (for preserving metadata on unchanged files)
        var previousByFileAndHash: [String: (String, LibraryIndexEntry)] = [:]
        var previousByHash: [String: [(String, LibraryIndexEntry)]] = [:]
        if let previous {
            for (id, entry) in previous.entries {
                previousByFileAndHash["\(entry.file)|\(entry.sha256)"] = (id, entry)
                previousByHash[entry.sha256, default: []].append((id, entry))
            }
        }

        let nowStr = Self.formatISO8601(clock())
        var newEntries: [String: LibraryIndexEntry] = [:]
        var usedIDs = Set<String>()
        var folders = Set<String>(previous?.folders ?? [])
        var skipped: [String] = []
        var preservedCount = 0

        let names = listDirectoryEntryNames(dirFD: presetsFD).sorted()
        for name in names {
            if name.hasPrefix(".") || !name.hasSuffix(Self.presetFileSuffix) {
                skipped.append(name)
                continue
            }
            if Self.isForbiddenCaptureExtension(name) {
                skipped.append(name)
                continue
            }

            let relPath = "\(Self.presetsDirectoryName)/\(name)"
            let data: Data
            let mtimeMs: Int64
            do {
                (data, mtimeMs) = try readConfinedRegularFile(
                    dirFD: presetsFD,
                    name: name,
                    maxBytes: Self.maxPresetBytes,
                    displayPath: relPath
                )
            } catch {
                skipped.append(name)
                continue
            }

            let checked = checker.check(data)
            guard checked.ok, checked.kind == .preset, let json = checked.data else {
                skipped.append(name)
                continue
            }
            do {
                try Self.validatePresetContentSafety(json)
            } catch {
                skipped.append(name)
                continue
            }

            let sha = Self.sha256Hex(data)
            let summary = Self.extractSummary(from: json)
            let presetName = json["preset"]?["name"]?.stringValue ?? "Preset"

            let matched: (String, LibraryIndexEntry)? =
                previousByFileAndHash["\(relPath)|\(sha)"]
                ?? previousByHash[sha]?.first(where: { !usedIDs.contains($0.0) })

            if let (prevID, prevEntry) = matched, Self.isValidPresetID(prevID), !usedIDs.contains(prevID) {
                usedIDs.insert(prevID)
                preservedCount += 1
                let kept = LibraryIndexEntry(
                    file: relPath,
                    sha256: sha,
                    mtimeMs: mtimeMs,
                    name: prevEntry.name,
                    tags: prevEntry.tags,
                    folder: prevEntry.folder,
                    favorite: prevEntry.favorite,
                    notes: prevEntry.notes,
                    irMd5: prevEntry.irMd5,
                    addedAt: prevEntry.addedAt,
                    updatedAt: prevEntry.updatedAt,
                    summary: summary
                )
                if let f = kept.folder { folders.insert(f) }
                newEntries[prevID] = kept
            } else {
                let candidateID = Self.extractIDFromFileName(name)
                    ?? "p_\(sha.prefix(8))"
                let id: String
                if Self.isValidPresetID(candidateID), !usedIDs.contains(candidateID) {
                    id = candidateID
                } else {
                    id = Self.generateUniqueID(existingIDs: usedIDs, existingFileNames: []).id
                }
                usedIDs.insert(id)
                newEntries[id] = LibraryIndexEntry(
                    file: relPath,
                    sha256: sha,
                    mtimeMs: mtimeMs,
                    name: presetName,
                    tags: [],
                    folder: nil,
                    favorite: false,
                    notes: nil,
                    irMd5: nil,
                    addedAt: nowStr,
                    updatedAt: nowStr,
                    summary: summary
                )
            }
        }

        let sortedFolders = folders.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        let index = LibraryIndex(
            schemaVersion: LibraryIndex.currentSchemaVersion,
            updatedAt: nowStr,
            folders: sortedFolders,
            entries: newEntries
        )
        try writeIndexAtomically(rootFD: rootFD, index: index)

        let report = LibraryRebuildReport(
            indexedCount: newEntries.count,
            preservedMetadataCount: preservedCount,
            skippedFiles: skipped
        )
        return (index, report)
    }

    // MARK: - POSIX confined file I/O

    private func listDirectoryEntryNames(dirFD: Int32) -> [String] {
        let dupFD = dup(dirFD)
        guard dupFD >= 0, let dir = fdopendir(dupFD) else {
            if dupFD >= 0 { close(dupFD) }
            return []
        }
        defer { closedir(dir) }
        rewinddir(dir)
        var result: [String] = []
        while let ent = readdir(dir) {
            let name = withUnsafePointer(to: &ent.pointee.d_name) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: 1) { String(cString: $0) }
            }
            if name == "." || name == ".." { continue }
            result.append(name)
        }
        return result
    }

    private func readConfinedRegularFile(
        dirFD: Int32,
        name: String,
        maxBytes: Int,
        displayPath: String
    ) throws -> (Data, Int64) {
        try Self.validateSingleComponent(name)
        let fd = openat(dirFD, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        if fd < 0 {
            let e = errno
            if e == ELOOP { throw LibraryStoreError.symlinkRejected(displayPath) }
            throw LibraryStoreError.ioError("Failed to open \(displayPath): \(Self.errnoMessage(e))")
        }
        defer { close(fd) }

        var st = stat()
        if fstat(fd, &st) != 0 {
            throw LibraryStoreError.ioError("Failed to stat \(displayPath): \(Self.errnoMessage(errno))")
        }
        try Self.ensureRegularStat(st, displayPath: displayPath)
        if st.st_size > Int64(maxBytes) {
            throw LibraryStoreError.oversizeFile(bytes: Int(min(st.st_size, Int64(Int.max))), limit: maxBytes)
        }

        // Bounded read: read at most maxBytes + 1 bytes to guard against concurrent growth.
        var data = Data()
        let bufferSize = min(64 * 1024, maxBytes + 1)
        var buffer = [UInt8](repeating: 0, count: bufferSize)
        while true {
            let n = buffer.withUnsafeMutableBytes { ptr in
                read(fd, ptr.baseAddress, ptr.count)
            }
            if n < 0 {
                if errno == EINTR { continue }
                throw LibraryStoreError.ioError("Failed to read \(displayPath): \(Self.errnoMessage(errno))")
            }
            if n == 0 { break }
            data.append(contentsOf: buffer[0..<n])
            if data.count > maxBytes {
                throw LibraryStoreError.oversizeFile(bytes: data.count, limit: maxBytes)
            }
        }
        return (data, Self.mtimeMilliseconds(from: st))
    }

    private func writeTempFile(dirFD: Int32, prefix: String, data: Data) throws -> (String, Int64) {
        let nonce = Self.randomHex(byteCount: 6)
        let tmpName = ".\(prefix).\(nonce).tmp"
        let fd = openat(dirFD, tmpName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o644)
        if fd < 0 {
            throw LibraryStoreError.ioError("Failed to create temp file \(tmpName): \(Self.errnoMessage(errno))")
        }
        var succeeded = false
        defer {
            close(fd)
            if !succeeded { unlinkat(dirFD, tmpName, 0) }
        }

        try data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var offset = 0
            while offset < rawBuf.count {
                let written = write(fd, base.advanced(by: offset), rawBuf.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw LibraryStoreError.ioError("Failed to write \(tmpName): \(Self.errnoMessage(errno))")
                }
                offset += written
            }
        }

        if fsync(fd) != 0 {
            throw LibraryStoreError.ioError("Failed to fsync \(tmpName): \(Self.errnoMessage(errno))")
        }
        var st = stat()
        guard fstat(fd, &st) == 0 else {
            throw LibraryStoreError.ioError("Failed to stat \(tmpName): \(Self.errnoMessage(errno))")
        }
        succeeded = true
        return (tmpName, Self.mtimeMilliseconds(from: st))
    }

    private func writeNewRegularFileNoOverwrite(dirFD: Int32, name: String, data: Data) throws -> Int64 {
        try Self.validateSingleComponent(name)
        let (tmpName, mtimeMs) = try writeTempFile(dirFD: dirFD, prefix: "preset", data: data)
        defer { unlinkat(dirFD, tmpName, 0) }
        if linkat(dirFD, tmpName, dirFD, name, 0) != 0 {
            let e = errno
            if e == EEXIST {
                throw LibraryStoreError.alreadyExists("\(Self.presetsDirectoryName)/\(name)")
            }
            throw LibraryStoreError.ioError("Failed to commit \(name): \(Self.errnoMessage(e))")
        }
        return mtimeMs
    }

    private func writeIndexAtomically(rootFD: Int32, index: LibraryIndex) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        var data = try encoder.encode(index)
        data.append(0x0A)
        let (tmpName, _) = try writeTempFile(dirFD: rootFD, prefix: "index", data: data)
        if renameat(rootFD, tmpName, rootFD, Self.indexFileName) != 0 {
            unlinkat(rootFD, tmpName, 0)
            throw LibraryStoreError.ioError("Failed to replace index.json: \(Self.errnoMessage(errno))")
        }
    }

    private static func ensureRegularStat(_ st: stat, displayPath: String) throws {
        let kind = st.st_mode & S_IFMT
        if kind == S_IFLNK {
            throw LibraryStoreError.symlinkRejected(displayPath)
        }
        if kind != S_IFREG {
            throw LibraryStoreError.nonRegularFile(displayPath)
        }
    }

    private static func mtimeMilliseconds(from st: stat) -> Int64 {
        #if canImport(Darwin)
        let sec = Int64(st.st_mtimespec.tv_sec)
        let nsec = Int64(st.st_mtimespec.tv_nsec)
        #else
        let sec = Int64(st.st_mtim.tv_sec)
        let nsec = Int64(st.st_mtim.tv_nsec)
        #endif
        return sec * 1000 + nsec / 1_000_000
    }

    private static func errnoMessage(_ code: Int32) -> String {
        String(cString: strerror(code))
    }

    // MARK: - Path & safety validation

    private static func validateSingleComponent(_ name: String) throws {
        if name.isEmpty || name == "." || name == ".." || name.hasPrefix(".") {
            throw LibraryStoreError.invalidPath(name)
        }
        if name.contains("/") || name.contains("\\") || name.contains("\0") {
            throw LibraryStoreError.invalidPath(name)
        }
    }

    private static func validatePresetRelativePath(_ rel: String) throws -> String {
        guard !rel.isEmpty, !rel.hasPrefix("/"), !rel.hasSuffix("/"),
              !rel.contains("\\"), !rel.contains("\0") else {
            throw LibraryStoreError.invalidPath(rel)
        }
        let parts = rel.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 2, parts[0] == presetsDirectoryName else {
            throw LibraryStoreError.invalidPath(rel)
        }
        let fileName = parts[1]
        try validateSingleComponent(fileName)
        guard !isForbiddenCaptureExtension(fileName), fileName.hasSuffix(presetFileSuffix) else {
            throw LibraryStoreError.invalidPath(rel)
        }
        return fileName
    }

    private static func validateSourceFileName(_ fileName: String) throws {
        if fileName.contains("\0") {
            throw LibraryStoreError.invalidPath(fileName)
        }
        let parts = fileName.replacingOccurrences(of: "\\", with: "/")
            .split(separator: "/", omittingEmptySubsequences: false)
            .map(String.init)
        if parts.contains(".") || parts.contains("..") {
            throw LibraryStoreError.invalidPath(fileName)
        }
        if isForbiddenCaptureExtension(fileName) {
            throw LibraryStoreError.captureFileRejected("“\(fileName)” looks like a neural capture file.")
        }
    }

    private static func validatePresetContentSafety(_ root: JSONValue) throws {
        // Explicit dot-segment check for cab.wav.file (in addition to NanoPresetChecker.isSafeWavPath).
        if let wavFile = root["preset"]?["cab"]?["wav"]?["file"]?.stringValue {
            let parts = wavFile.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            if parts.contains(".") || parts.contains("..") || wavFile.hasPrefix("/") {
                throw LibraryStoreError.invalidPath("preset.cab.wav.file: \(wavFile)")
            }
        }
        try inspectValueForForbiddenContent(root, path: "")
    }

    private static func inspectValueForForbiddenContent(_ value: JSONValue, path: String) throws {
        switch value {
        case .object(let dict):
            for (k, v) in dict {
                let lower = k.lowercased()
                let nextPath = path.isEmpty ? k : "\(path).\(k)"
                if forbiddenCaptureKeys.contains(lower) {
                    throw LibraryStoreError.captureFileRejected("Field “\(nextPath)” is not allowed in a preset file.")
                }
                if forbiddenPrivacyKeys.contains(lower) {
                    throw LibraryStoreError.privacyViolation("Field “\(nextPath)” (serial number or pedal name) is not allowed in a preset file.")
                }
                try inspectValueForForbiddenContent(v, path: nextPath)
            }
        case .array(let arr):
            if arr.count > 64 {
                let allNumbers = arr.allSatisfy {
                    if case .number = $0 { return true }
                    return false
                }
                if allNumbers {
                    throw LibraryStoreError.captureFileRejected("Raw numeric weight array (\(arr.count) values) at “\(path)” is not allowed.")
                }
            }
            for (idx, item) in arr.enumerated() {
                try inspectValueForForbiddenContent(item, path: "\(path)[\(idx)]")
            }
        case .string(let s):
            let range = NSRange(s.startIndex..<s.endIndex, in: s)
            if serialPattern.firstMatch(in: s, range: range) != nil {
                throw LibraryStoreError.privacyViolation("Value at “\(path)” appears to contain a Nano Cortex serial number.")
            }
        case .null, .bool, .number:
            break
        }
    }

    // MARK: - Metadata validation

    private static func validatedName(_ raw: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.unicodeScalars.count <= maxNameLength else {
            throw LibraryStoreError.invalidMetadata("Name must be 1–\(maxNameLength) characters.")
        }
        return trimmed
    }

    private static func validatedTags(_ raw: [String]) throws -> [String] {
        var result: [String] = []
        var seen = Set<String>()
        for tag in raw {
            let trimmed = tag.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            guard trimmed.unicodeScalars.count <= maxTagLength else {
                throw LibraryStoreError.invalidMetadata("Tag exceeds \(maxTagLength) characters.")
            }
            let key = trimmed.lowercased()
            if !seen.contains(key) {
                seen.insert(key)
                result.append(trimmed)
            }
        }
        guard result.count <= maxTags else {
            throw LibraryStoreError.invalidMetadata("At most \(maxTags) tags are allowed.")
        }
        return result
    }

    private static func validatedFolder(_ raw: String?) throws -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return nil }
        guard trimmed.unicodeScalars.count <= maxFolderLength else {
            throw LibraryStoreError.invalidMetadata("Folder exceeds \(maxFolderLength) characters.")
        }
        return trimmed
    }

    private static func validatedNotes(_ raw: String?) throws -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return nil }
        guard trimmed.unicodeScalars.count <= maxNotesLength else {
            throw LibraryStoreError.invalidMetadata("Notes exceed \(maxNotesLength) characters.")
        }
        return trimmed
    }

    // MARK: - Summaries, IDs, sorting, hashing

    private static func extractSummary(from root: JSONValue) -> LibraryEntrySummary {
        let formatVersion = root["formatVersion"]?.stringValue ?? NanoPresetChecker.version
        let preset = root["preset"]
        let tempoBpm = preset?["tempo"]?["value"]?.numberValue

        let cap = preset?["capture"]
        let captureName = nonEmpty(cap?["name"]?.stringValue)
        let captureSource = nonEmpty(cap?["source"]?.stringValue)
        let captureHash = nonEmpty(cap?["hash"]?.stringValue)

        let cab = preset?["cab"]
        let cabName = nonEmpty(cab?["name"]?.stringValue)
        let cabSource = nonEmpty(cab?["source"]?.stringValue)
        let cabMic = nonEmpty(cab?["mic"]?.stringValue)

        func slotName(_ slot: String) -> String? {
            guard let fx = preset?["effects"]?[slot], fx != .null else { return nil }
            if let model = nonEmpty(fx["model"]?.stringValue) { return model }
            if let id = fx["id"]?.intValue { return "id:\(id)" }
            return nil
        }

        let slots = LibraryEffectSlots(
            pre1: slotName("pre1"),
            pre2: slotName("pre2"),
            post1: slotName("post1"),
            post2: slotName("post2"),
            post3: slotName("post3")
        )
        return LibraryEntrySummary(
            formatVersion: formatVersion,
            tempoBpm: tempoBpm,
            captureName: captureName,
            captureSource: captureSource,
            captureHash: captureHash,
            cabName: cabName,
            cabSource: cabSource,
            cabMic: cabMic,
            effects: slots.orderedNames,
            effectSlots: slots
        )
    }

    private static func nonEmpty(_ s: String?) -> String? {
        guard let s, !s.isEmpty else { return nil }
        return s
    }

    private static func sortEntries(
        _ entries: [String: LibraryIndexEntry],
        by sort: LibrarySortOrder
    ) -> [(key: String, value: LibraryIndexEntry)] {
        entries.sorted { a, b in
            switch sort {
            case .updated:
                if a.value.updatedAt != b.value.updatedAt { return a.value.updatedAt > b.value.updatedAt }
            case .added:
                if a.value.addedAt != b.value.addedAt { return a.value.addedAt > b.value.addedAt }
            case .name:
                let cmp = a.value.name.localizedCaseInsensitiveCompare(b.value.name)
                if cmp != .orderedSame { return cmp == .orderedAscending }
            }
            return a.key < b.key
        }
    }

    private static func slugify(_ name: String) -> String {
        var out = ""
        var lastWasDash = false
        for scalar in name.lowercased().unicodeScalars {
            if ("a"..."z").contains(scalar) || ("0"..."9").contains(scalar) {
                out.unicodeScalars.append(scalar)
                lastWasDash = false
            } else if !lastWasDash && !out.isEmpty {
                out.append("-")
                lastWasDash = true
            }
        }
        while out.hasSuffix("-") { out.removeLast() }
        if out.count > 48 {
            out = String(out.prefix(48))
            while out.hasSuffix("-") { out.removeLast() }
        }
        return out.isEmpty ? "preset" : out
    }

    private static func generateUniqueID(
        existingIDs: Set<String>,
        existingFileNames: Set<String>
    ) -> (id: String, short8: String) {
        while true {
            let short8 = randomHex(byteCount: 4)
            let id = "p_\(short8)"
            if existingIDs.contains(id) { continue }
            let suffix = "-\(short8)\(presetFileSuffix)"
            if existingFileNames.contains(where: { $0.hasSuffix(suffix) }) { continue }
            return (id, short8)
        }
    }

    private static func extractIDFromFileName(_ fileName: String) -> String? {
        let range = NSRange(fileName.startIndex..<fileName.endIndex, in: fileName)
        guard let m = shortHexSuffixPattern.firstMatch(in: fileName, range: range),
              m.numberOfRanges >= 2,
              let r = Range(m.range(at: 1), in: fileName) else {
            return nil
        }
        return "p_\(fileName[r])"
    }

    private static func randomHex(byteCount: Int) -> String {
        var rng = SystemRandomNumberGenerator()
        var hex = ""
        hex.reserveCapacity(byteCount * 2)
        for _ in 0..<byteCount {
            let b = UInt8.random(in: 0...255, using: &rng)
            hex += String(format: "%02x", b)
        }
        return hex
    }

    private static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func formatISO8601(_ date: Date) -> String {
        let fmt = ISO8601DateFormatter()
        fmt.formatOptions = [.withInternetDateTime]
        fmt.timeZone = TimeZone(secondsFromGMT: 0)
        return fmt.string(from: date)
    }

    private static func compactTimestamp(_ date: Date) -> String {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.timeZone = TimeZone(secondsFromGMT: 0)
        fmt.dateFormat = "yyyyMMdd-HHmmss"
        return fmt.string(from: date)
    }
}
