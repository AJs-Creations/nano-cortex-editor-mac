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
    case integrityMismatch(String)
    case alreadyExists(String)
    case unsupportedIndexVersion(Int)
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
        case .integrityMismatch(let id):
            return "The stored preset file failed integrity verification (sha256 mismatch) for \(id)."
        case .alreadyExists(let path):
            return "Refused to overwrite existing file: \(path)"
        case .unsupportedIndexVersion(let version):
            return "index.json uses unsupported schemaVersion \(version); refusing to modify it."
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
    public let preservedCorruptIndex: String?

    public init(
        indexedCount: Int,
        preservedMetadataCount: Int,
        skippedFiles: [String],
        preservedCorruptIndex: String? = nil
    ) {
        self.indexedCount = indexedCount
        self.preservedMetadataCount = preservedMetadataCount
        self.skippedFiles = skippedFiles
        self.preservedCorruptIndex = preservedCorruptIndex
    }
}

public struct LibraryTrashResult: Equatable, Sendable {
    public let id: String
    public let trashedFile: String
}

// MARK: - LibraryStore

public final class LibraryStore: @unchecked Sendable {
    public static let defaultFolderName = "Nano Cortex Library"
    public static let indexFileName = "index.json"
    public static let lockFileName = ".index.lock"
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
        "cns", "weights", "modeldata", "neuralweights", "capturedata", "capturefile",
        "aidata", "namdata", "rawweights", "tensordata",
        "audiodata", "pcm", "wavdata", "rawaudio", "samples"
    ]
    private static let forbiddenPrivacyKeys: Set<String> = [
        "serial", "serialnumber", "pedalserial",
        "deviceserial", "hardwareserial", "pedalname", "devicename"
    ]
    private static let forbiddenSidecarKeys: Set<String> = [
        "tags", "folder", "favorite", "notes"
    ]
    private static let serialPattern: NSRegularExpression = {
        try! NSRegularExpression(pattern: "\\bNP[0-9]{2}[A-Z]{2}[0-9]{3,}\\b")
    }()
    private static let shortHexSuffixPattern: NSRegularExpression = {
        try! NSRegularExpression(pattern: "-([0-9a-f]{8})\\.nano-preset\\.json\\z")
    }()

    public let rootURL: URL
    public let checker: NanoPresetChecker
    public let maxIndexBytes: Int
    private let lock = NSLock()
    private let clock: @Sendable () -> Date
    private let idHexGenerator: @Sendable () -> String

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
        clock: @escaping @Sendable () -> Date = { Date() },
        maxIndexBytes: Int = LibraryStore.maxIndexBytes
    ) {
        self.rootURL = rootURL
        self.checker = checker
        self.clock = clock
        self.maxIndexBytes = maxIndexBytes
        self.idHexGenerator = { Self.randomHex(byteCount: 4) }
    }

    internal init(
        rootURL: URL = LibraryStore.defaultRootURL(),
        checker: NanoPresetChecker = .shared,
        clock: @escaping @Sendable () -> Date = { Date() },
        maxIndexBytes: Int = LibraryStore.maxIndexBytes,
        idHexGenerator: @escaping @Sendable () -> String
    ) {
        self.rootURL = rootURL
        self.checker = checker
        self.clock = clock
        self.maxIndexBytes = maxIndexBytes
        self.idHexGenerator = idHexGenerator
    }

    // MARK: - Public validators

    public static func isValidPresetID(_ id: String) -> Bool {
        let bytes = Array(id.utf8)
        guard bytes.count == 10, bytes[0] == 0x70, bytes[1] == 0x5F else { return false } // "p_"
        return bytes[2...].allSatisfy { b in
            (0x30...0x39).contains(b) || (0x61...0x66).contains(b) // '0'...'9' or 'a'...'f'
        }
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
            return try withFileLock(rootFD: rootFD) {
                switch try readIndexState(rootFD: rootFD) {
                case .valid(let previous):
                    return try rebuildIndexLocked(rootFD: rootFD, preservingFrom: previous, corruptPresent: false)
                case .corrupt:
                    return try rebuildIndexLocked(rootFD: rootFD, preservingFrom: nil, corruptPresent: true)
                case .missing:
                    return try rebuildIndexLocked(rootFD: rootFD, preservingFrom: nil, corruptPresent: false)
                }
            }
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

            try Self.validatePresetContentSafety(rootJSON, warnings: checked.warnings)

            let presetName = rootJSON["preset"]?["name"]?.stringValue ?? "Preset"
            let sidecarName = try Self.validatedName(metadata.name ?? presetName)
            let tags = try Self.validatedTags(metadata.tags)
            let folder = try Self.validatedFolder(metadata.folder)
            let notes = try Self.validatedNotes(metadata.notes)

            try ensureLayoutLocked()
            let rootFD = try openRootDirectoryFD()
            defer { close(rootFD) }
            return try withFileLock(rootFD: rootFD) {
                let presetsFD = try openSubdirectoryFD(parentFD: rootFD, name: Self.presetsDirectoryName)
                defer { close(presetsFD) }

                let index = try loadOrRebuildIndexAlreadyFileLocked(rootFD: rootFD)
                let existingFileNames = Set(try listDirectoryEntryNames(dirFD: presetsFD))
                let (id, short8) = generateUniqueID(
                    existingIDs: Set(index.entries.keys),
                    existingFileNames: existingFileNames
                )
                let slug = Self.slugify(sidecarName)
                let fileName = "\(slug)-\(short8)\(Self.presetFileSuffix)"
                let relativePath = "\(Self.presetsDirectoryName)/\(fileName)"

                let nowStr = Self.formatISO8601(clock())
                let sha = Self.sha256Hex(data)
                let summary = Self.extractSummary(from: rootJSON)
                var updatedIndex = index
                if let folder, !updatedIndex.folders.contains(where: { $0.caseInsensitiveCompare(folder) == .orderedSame }) {
                    updatedIndex.folders.append(folder)
                    updatedIndex.folders.sort { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
                }
                updatedIndex.updatedAt = nowStr

                // Pre-flight size check using worst-case 19-digit mtimeMs so real commit can never exceed maxIndexBytes.
                var probeEntry = LibraryIndexEntry(
                    file: relativePath,
                    sha256: sha,
                    mtimeMs: Int64.max,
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
                updatedIndex.entries[id] = probeEntry
                let encodedProbe = try encodeIndex(updatedIndex)
                guard encodedProbe.count <= maxIndexBytes else {
                    throw LibraryStoreError.oversizeFile(bytes: encodedProbe.count, limit: maxIndexBytes)
                }

                // Write atomically without overwriting any existing file (linkat fails with EEXIST).
                let mtimeMs = try writeNewRegularFileNoOverwrite(dirFD: presetsFD, name: fileName, data: data)
                probeEntry.mtimeMs = mtimeMs
                updatedIndex.entries[id] = probeEntry
                do {
                    try writeIndexAtomically(rootFD: rootFD, index: updatedIndex)
                } catch {
                    // Roll back newly committed preset file so a failed index write never leaves an orphan.
                    unlinkat(presetsFD, fileName, 0)
                    throw error
                }

                return LibrarySaveResult(id: id, entry: probeEntry, warnings: checked.warnings)
            }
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
            // Always re-verify sha256 integrity against index.json on getPreset (matching Electron get() parity).
            let actualSha256 = Self.sha256Hex(data)
            guard actualSha256 == entry.sha256 else {
                throw LibraryStoreError.integrityMismatch(id)
            }
            let checked = checker.check(data)
            guard checked.ok, checked.kind == .preset, let json = checked.data else {
                if checked.kind != nil && checked.kind != .preset {
                    throw LibraryStoreError.notAPreset(checked.kind)
                }
                throw LibraryStoreError.invalidPreset(checked.errors)
            }
            try Self.validatePresetContentSafety(json, warnings: checked.warnings)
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
            return try withFileLock(rootFD: rootFD) {
                var index = try loadOrRebuildIndexAlreadyFileLocked(rootFD: rootFD)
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
            return try withFileLock(rootFD: rootFD) {
                var index = try loadOrRebuildIndexAlreadyFileLocked(rootFD: rootFD)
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
                    let e = errno
                    if e == EEXIST {
                        // Another store or process created it concurrently; verify it is a real directory.
                        if fstatat(rootFD, sub, &subStat, AT_SYMLINK_NOFOLLOW) != 0 {
                            throw LibraryStoreError.ioError("Failed to inspect \(sub): \(Self.errnoMessage(errno))")
                        }
                        let kind = subStat.st_mode & S_IFMT
                        if kind == S_IFLNK { throw LibraryStoreError.symlinkRejected(sub) }
                        if kind != S_IFDIR { throw LibraryStoreError.nonRegularFile(sub) }
                    } else {
                        throw LibraryStoreError.ioError("Failed to create \(sub): \(Self.errnoMessage(e))")
                    }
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
                    let mkErr = errno
                    if mkErr != EEXIST {
                        throw LibraryStoreError.ioError("Failed to create \(name): \(Self.errnoMessage(mkErr))")
                    }
                }
                let retryFD = openat(parentFD, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
                if retryFD < 0 {
                    let re = errno
                    if re == ELOOP { throw LibraryStoreError.symlinkRejected(name) }
                    if re == ENOTDIR { throw LibraryStoreError.nonRegularFile(name) }
                    throw LibraryStoreError.ioError("Failed to open \(name): \(Self.errnoMessage(re))")
                }
                return retryFD
            }
            throw LibraryStoreError.ioError("Failed to open \(name): \(Self.errnoMessage(e))")
        }
        return fd
    }

    private func withFileLock<T>(rootFD: Int32, _ body: () throws -> T) throws -> T {
        // On Darwin/APFS, concurrent `openat(O_CREAT | O_NOFOLLOW)` can spuriously return ENOENT.
        // Use O_CREAT | O_EXCL first and fall back to opening existing on EEXIST.
        var fd: Int32 = -1
        for _ in 0..<8 {
            fd = openat(rootFD, Self.lockFileName, O_CREAT | O_EXCL | O_RDWR | O_NOFOLLOW | O_NONBLOCK, 0o600)
            if fd >= 0 { break }
            let createErr = errno
            if createErr == EEXIST {
                fd = openat(rootFD, Self.lockFileName, O_RDWR | O_NOFOLLOW | O_NONBLOCK)
                if fd >= 0 { break }
                let openErr = errno
                if openErr == ENOENT { continue }
                if openErr == ELOOP { throw LibraryStoreError.symlinkRejected(Self.lockFileName) }
                throw LibraryStoreError.ioError("Failed to open \(Self.lockFileName): \(Self.errnoMessage(openErr))")
            }
            if createErr == ENOENT { continue }
            if createErr == ELOOP { throw LibraryStoreError.symlinkRejected(Self.lockFileName) }
            throw LibraryStoreError.ioError("Failed to open \(Self.lockFileName): \(Self.errnoMessage(createErr))")
        }
        guard fd >= 0 else {
            throw LibraryStoreError.ioError("Failed to open \(Self.lockFileName): exhausted retries")
        }
        defer { close(fd) }

        var st = stat()
        if fstat(fd, &st) != 0 {
            throw LibraryStoreError.ioError("Failed to stat \(Self.lockFileName): \(Self.errnoMessage(errno))")
        }
        try Self.ensureRegularStat(st, displayPath: Self.lockFileName)

        while flock(fd, LOCK_EX) != 0 {
            if errno == EINTR { continue }
            throw LibraryStoreError.ioError("Failed to lock \(Self.lockFileName): \(Self.errnoMessage(errno))")
        }
        defer { _ = flock(fd, LOCK_UN) }
        return try body()
    }

    private enum ReadIndexState {
        case missing
        case valid(LibraryIndex)
        case corrupt
    }

    private func loadOrRebuildIndexLocked() throws -> LibraryIndex {
        try ensureLayoutLocked()
        let rootFD = try openRootDirectoryFD()
        defer { close(rootFD) }
        return try loadOrRebuildIndexLocked(rootFD: rootFD)
    }

    private func loadOrRebuildIndexLocked(rootFD: Int32) throws -> LibraryIndex {
        switch try readIndexState(rootFD: rootFD) {
        case .valid(let existing):
            return existing
        case .missing, .corrupt:
            // Acquire cross-process/cross-store file lock and re-read before rebuilding
            // so two concurrent stores don't both rebuild or clobber a freshly written index.
            return try withFileLock(rootFD: rootFD) {
                try loadOrRebuildIndexAlreadyFileLocked(rootFD: rootFD)
            }
        }
    }

    private func loadOrRebuildIndexAlreadyFileLocked(rootFD: Int32) throws -> LibraryIndex {
        switch try readIndexState(rootFD: rootFD) {
        case .valid(let existing):
            return existing
        case .corrupt:
            let (rebuilt, _) = try rebuildIndexLocked(rootFD: rootFD, preservingFrom: nil, corruptPresent: true)
            return rebuilt
        case .missing:
            let (rebuilt, _) = try rebuildIndexLocked(rootFD: rootFD, preservingFrom: nil, corruptPresent: false)
            return rebuilt
        }
    }

    private func readIndexState(rootFD: Int32) throws -> ReadIndexState {
        var st = stat()
        if fstatat(rootFD, Self.indexFileName, &st, AT_SYMLINK_NOFOLLOW) != 0 {
            let e = errno
            if e == ENOENT { return .missing }
            throw LibraryStoreError.ioError("Failed to stat index.json: \(Self.errnoMessage(e))")
        }
        // Explicitly reject symlink or non-regular index.json rather than silently following it!
        try Self.ensureRegularStat(st, displayPath: Self.indexFileName)

        let (data, _) = try readConfinedRegularFile(
            dirFD: rootFD,
            name: Self.indexFileName,
            maxBytes: maxIndexBytes,
            displayPath: Self.indexFileName
        )

        // Probe schemaVersion first so a newer schemaVersion is refused rather than overwritten/quarantined.
        if let json = try? JSONValue.parse(data),
           let version = json["schemaVersion"]?.intValue,
           version > LibraryIndex.currentSchemaVersion {
            throw LibraryStoreError.unsupportedIndexVersion(version)
        }

        guard let decoded = try? JSONDecoder().decode(LibraryIndex.self, from: data),
              decoded.schemaVersion == LibraryIndex.currentSchemaVersion else {
            return .corrupt
        }
        return .valid(decoded)
    }

    private func preserveCorruptIndex(rootFD: Int32) throws -> String {
        let stamp = Self.compactTimestamp(clock())
        var backupName = "\(Self.indexFileName).corrupt-\(stamp)"
        var attempt = 1
        var st = stat()
        while fstatat(rootFD, backupName, &st, AT_SYMLINK_NOFOLLOW) == 0 {
            attempt += 1
            backupName = "\(Self.indexFileName).corrupt-\(stamp)-\(attempt)"
        }
        if linkat(rootFD, Self.indexFileName, rootFD, backupName, 0) != 0 {
            throw LibraryStoreError.ioError("Failed to preserve corrupt index.json as \(backupName): \(Self.errnoMessage(errno))")
        }
        return backupName
    }

    private struct ScannedPresetFile {
        let name: String
        let relPath: String
        let mtimeMs: Int64
        let sha: String
        let presetName: String
        let summary: LibraryEntrySummary
    }

    private func rebuildIndexLocked(
        rootFD: Int32,
        preservingFrom previous: LibraryIndex?,
        corruptPresent: Bool
    ) throws -> (LibraryIndex, LibraryRebuildReport) {
        let presetsFD = try openSubdirectoryFD(parentFD: rootFD, name: Self.presetsDirectoryName)
        defer { close(presetsFD) }

        let nowStr = Self.formatISO8601(clock())
        var skipped: [String] = []
        var scanned: [ScannedPresetFile] = []

        // Fails immediately on directory enumeration errors instead of treating them as empty.
        let names = try listDirectoryEntryNames(dirFD: presetsFD).sorted()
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
            } catch let err as LibraryStoreError {
                // Only skip files that are structurally disallowed; abort on OS/IO read failures
                // so we never drop existing index metadata on transient or permission errors.
                switch err {
                case .symlinkRejected, .nonRegularFile, .oversizeFile, .invalidPath, .captureFileRejected:
                    skipped.append(name)
                    continue
                default:
                    throw err
                }
            }

            let checked = checker.check(data)
            guard checked.ok, checked.kind == .preset, let json = checked.data else {
                skipped.append(name)
                continue
            }
            do {
                try Self.validatePresetContentSafety(json, warnings: checked.warnings)
            } catch {
                skipped.append(name)
                continue
            }

            scanned.append(ScannedPresetFile(
                name: name,
                relPath: relPath,
                mtimeMs: mtimeMs,
                sha: Self.sha256Hex(data),
                presetName: json["preset"]?["name"]?.stringValue ?? "Preset",
                summary: Self.extractSummary(from: json)
            ))
        }

        // Index previous entries for two-pass matching: exact (file + sha256) ALWAYS wins over sha256-only.
        var previousByFileAndHash: [String: (String, LibraryIndexEntry)] = [:]
        var previousByHash: [String: [(String, LibraryIndexEntry)]] = [:]
        if let previous {
            for (id, entry) in previous.entries.sorted(by: { $0.key < $1.key }) {
                previousByFileAndHash["\(entry.file)|\(entry.sha256)"] = (id, entry)
                previousByHash[entry.sha256, default: []].append((id, entry))
            }
        }

        var newEntries: [String: LibraryIndexEntry] = [:]
        var usedIDs = Set<String>()
        var matchedIndices = Set<Int>()
        var folders = Set<String>(previous?.folders ?? [])
        var preservedCount = 0

        // Pass 1: exact path + sha256 matches so a sorted-earlier duplicate can never steal an existing entry.
        for (idx, item) in scanned.enumerated() {
            guard let (prevID, prevEntry) = previousByFileAndHash["\(item.relPath)|\(item.sha)"],
                  Self.isValidPresetID(prevID),
                  !usedIDs.contains(prevID) else { continue }
            usedIDs.insert(prevID)
            matchedIndices.insert(idx)
            preservedCount += 1
            let kept = LibraryIndexEntry(
                file: item.relPath,
                sha256: item.sha,
                mtimeMs: item.mtimeMs,
                name: prevEntry.name,
                tags: prevEntry.tags,
                folder: prevEntry.folder,
                favorite: prevEntry.favorite,
                notes: prevEntry.notes,
                irMd5: prevEntry.irMd5,
                addedAt: prevEntry.addedAt,
                updatedAt: prevEntry.updatedAt,
                summary: item.summary
            )
            if let f = kept.folder { folders.insert(f) }
            newEntries[prevID] = kept
        }

        // Pass 2: unmatched files — match unclaimed sha256 entries, else assign a fresh unique ID.
        for (idx, item) in scanned.enumerated() where !matchedIndices.contains(idx) {
            if let (prevID, prevEntry) = previousByHash[item.sha]?.first(where: { Self.isValidPresetID($0.0) && !usedIDs.contains($0.0) }) {
                usedIDs.insert(prevID)
                preservedCount += 1
                let kept = LibraryIndexEntry(
                    file: item.relPath,
                    sha256: item.sha,
                    mtimeMs: item.mtimeMs,
                    name: prevEntry.name,
                    tags: prevEntry.tags,
                    folder: prevEntry.folder,
                    favorite: prevEntry.favorite,
                    notes: prevEntry.notes,
                    irMd5: prevEntry.irMd5,
                    addedAt: prevEntry.addedAt,
                    updatedAt: prevEntry.updatedAt,
                    summary: item.summary
                )
                if let f = kept.folder { folders.insert(f) }
                newEntries[prevID] = kept
            } else {
                let candidateID = Self.extractIDFromFileName(item.name) ?? "p_\(item.sha.prefix(8))"
                let id: String
                if Self.isValidPresetID(candidateID), !usedIDs.contains(candidateID) {
                    id = candidateID
                } else {
                    id = generateUniqueID(existingIDs: usedIDs, existingFileNames: []).id
                }
                usedIDs.insert(id)
                newEntries[id] = LibraryIndexEntry(
                    file: item.relPath,
                    sha256: item.sha,
                    mtimeMs: item.mtimeMs,
                    name: item.presetName,
                    tags: [],
                    folder: nil,
                    favorite: false,
                    notes: nil,
                    irMd5: nil,
                    addedAt: nowStr,
                    updatedAt: nowStr,
                    summary: item.summary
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

        // Encode & verify size limit BEFORE preserving/replacing index.json on disk.
        let encoded = try encodeIndex(index)
        guard encoded.count <= maxIndexBytes else {
            throw LibraryStoreError.oversizeFile(bytes: encoded.count, limit: maxIndexBytes)
        }

        var preservedSidecar: String?
        if corruptPresent {
            preservedSidecar = try preserveCorruptIndex(rootFD: rootFD)
        }
        try writeEncodedIndexAtomically(rootFD: rootFD, data: encoded)

        let report = LibraryRebuildReport(
            indexedCount: newEntries.count,
            preservedMetadataCount: preservedCount,
            skippedFiles: skipped,
            preservedCorruptIndex: preservedSidecar
        )
        return (index, report)
    }

    // MARK: - POSIX confined file I/O

    private func listDirectoryEntryNames(dirFD: Int32) throws -> [String] {
        let dupFD = dup(dirFD)
        guard dupFD >= 0 else {
            throw LibraryStoreError.ioError("Failed to duplicate directory descriptor: \(Self.errnoMessage(errno))")
        }
        guard let dir = fdopendir(dupFD) else {
            let e = errno
            close(dupFD)
            throw LibraryStoreError.ioError("Failed to open directory stream: \(Self.errnoMessage(e))")
        }
        defer { closedir(dir) }
        rewinddir(dir)
        var result: [String] = []
        while true {
            errno = 0
            guard let ent = readdir(dir) else {
                let e = errno
                if e != 0 {
                    throw LibraryStoreError.ioError("Failed to read directory entry: \(Self.errnoMessage(e))")
                }
                break
            }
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

    private func encodeIndex(_ index: LibraryIndex) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        var data = try encoder.encode(index)
        data.append(0x0A)
        return data
    }

    private func writeIndexAtomically(rootFD: Int32, index: LibraryIndex) throws {
        let data = try encodeIndex(index)
        guard data.count <= maxIndexBytes else {
            throw LibraryStoreError.oversizeFile(bytes: data.count, limit: maxIndexBytes)
        }
        try writeEncodedIndexAtomically(rootFD: rootFD, data: data)
    }

    private func writeEncodedIndexAtomically(rootFD: Int32, data: Data) throws {
        guard data.count <= maxIndexBytes else {
            throw LibraryStoreError.oversizeFile(bytes: data.count, limit: maxIndexBytes)
        }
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

    /// Returns true if a valid local RIFF/WAVE IR cache file exists for `md5` inside `irs/`.
    public func hasLocalIR(md5: String?) -> Bool {
        guard let raw = md5?.lowercased(), raw.count == 32,
              raw.unicodeScalars.allSatisfy({ ("0"..."9").contains($0) || ("a"..."f").contains($0) }) else {
            return false
        }
        return (try? withLock { () -> Bool in
            let rootFD = try openRootDirectoryFD()
            defer { close(rootFD) }
            let irsFD = openat(rootFD, Self.irsDirectoryName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
            guard irsFD >= 0 else { return false }
            defer { close(irsFD) }
            let (data, _) = try readConfinedRegularFile(
                dirFD: irsFD,
                name: "\(raw).wav",
                maxBytes: 16 * 1024 * 1024,
                displayPath: "\(Self.irsDirectoryName)/\(raw).wav"
            )
            guard data.count >= 12 else { return false }
            return Array(data[0..<4]) == Array("RIFF".utf8) && Array(data[8..<12]) == Array("WAVE".utf8)
        }) ?? false
    }

    /// Removes `preset.cab.wav` from a preset document when saving into the managed library.
    public static func stripWav(from root: JSONValue) -> (json: JSONValue, stripped: Bool) {
        guard case .object(var r) = root,
              case .object(var p) = r["preset"],
              case .object(var c) = p["cab"],
              c["wav"] != nil else {
            return (root, false)
        }
        c.removeValue(forKey: "wav")
        p["cab"] = .object(c)
        r["preset"] = .object(p)
        return (.object(r), true)
    }

    /// Strips `raw` from controls that carry a non-null `value` (preserving raw-only gate values and expression sweep bounds).
    public static func stripRaw(from root: JSONValue) -> JSONValue {
        func dropRaw(_ v: JSONValue?) -> JSONValue? {
            guard case .object(var o) = v else { return v }
            if let val = o["value"], val != .null {
                o.removeValue(forKey: "raw")
            }
            return .object(o)
        }
        guard case .object(var r) = root, case .object(var p) = r["preset"] else { return root }
        if case .object(var g) = p["gate"], let red = dropRaw(g["reduction"]) {
            g["reduction"] = red
            p["gate"] = .object(g)
        }
        if case .object(var amp) = p["amp"] {
            for k in ["gain", "bass", "mid", "treble", "level"] {
                if let v = dropRaw(amp[k]) { amp[k] = v }
            }
            p["amp"] = .object(amp)
        }
        if case .object(var cap) = p["capture"], let vol = dropRaw(cap["volume"]) {
            cap["volume"] = vol
            p["capture"] = .object(cap)
        }
        if case .object(var cab) = p["cab"] {
            for k in ["level", "highPass", "lowPass"] {
                if let v = dropRaw(cab[k]) { cab[k] = v }
            }
            p["cab"] = .object(cab)
        }
        if case .object(var effects) = p["effects"] {
            for slot in NanoPresetChecker.slots {
                guard case .object(var fx) = effects[slot],
                      case .object(var params) = fx["params"] else { continue }
                for (k, v) in params {
                    if let stripped = dropRaw(v) { params[k] = stripped }
                }
                fx["params"] = .object(params)
                effects[slot] = .object(fx)
            }
            p["effects"] = .object(effects)
        }
        r["preset"] = .object(p)
        return .object(r)
    }

    private static func normalizeGuardKey(_ key: String) -> String {
        var s = key.lowercased()
        if s.hasPrefix("x-") || s.hasPrefix("x_") { s = String(s.dropFirst(2)) }
        return String(s.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) })
    }

    private static func validatePresetContentSafety(_ root: JSONValue, warnings: [PresetFormatFinding] = []) throws {
        // Explicit dot-segment check for cab.wav.file (in addition to NanoPresetChecker.isSafeWavPath).
        if let wavFile = root["preset"]?["cab"]?["wav"]?["file"]?.stringValue {
            let parts = wavFile.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            if parts.contains(".") || parts.contains("..") || wavFile.hasPrefix("/") {
                throw LibraryStoreError.invalidPath("preset.cab.wav.file: \(wavFile)")
            }
        }
        try inspectValueForForbiddenContent(root, path: "")
        let unknownFields = warnings.filter { $0.code == "field.unknown" }
        if !unknownFields.isEmpty {
            let paths = unknownFields.map(\.path).joined(separator: ", ")
            throw LibraryStoreError.invalidMetadata("Preset JSON contains unknown extra field(s) (\(paths)). Remove non-standard fields before saving or reading in the local library.")
        }
    }

    private static func inspectValueForForbiddenContent(_ value: JSONValue, path: String) throws {
        switch value {
        case .object(let dict):
            for (k, v) in dict {
                let norm = normalizeGuardKey(k)
                let nextPath = path.isEmpty ? k : "\(path).\(k)"
                if forbiddenCaptureKeys.contains(norm) {
                    throw LibraryStoreError.captureFileRejected("Field “\(nextPath)” is not allowed in a preset file.")
                }
                if forbiddenPrivacyKeys.contains(norm) {
                    if v != .null, (v.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != true) {
                        throw LibraryStoreError.privacyViolation("Field “\(nextPath)” (serial number or pedal name) is not allowed in a preset file.")
                    }
                }
                if forbiddenSidecarKeys.contains(norm) {
                    throw LibraryStoreError.invalidMetadata("Local sidecar field “\(nextPath)” belongs in index.json only, never inside a .nano-preset.json file.")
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
            if isForbiddenCaptureExtension(s.trimmingCharacters(in: .whitespacesAndNewlines)) {
                throw LibraryStoreError.captureFileRejected("Capture file reference at “\(path)” is not allowed in the preset library.")
            }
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

    private func generateUniqueID(
        existingIDs: Set<String>,
        existingFileNames: Set<String>
    ) -> (id: String, short8: String) {
        while true {
            let short8 = idHexGenerator().lowercased()
            let id = "p_\(short8)"
            if !Self.isValidPresetID(id) { continue }
            if existingIDs.contains(id) { continue }
            let suffix = "-\(short8)\(Self.presetFileSuffix)"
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
