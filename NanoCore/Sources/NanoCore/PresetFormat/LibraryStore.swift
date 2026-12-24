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
    case invalidBackupID(String)
    case invalidPath(String)
    case symlinkRejected(String)
    case nonRegularFile(String)
    case oversizeFile(bytes: Int, limit: Int)
    case captureFileRejected(String)
    case privacyViolation(String)
    case notAPreset(NanoPresetFileKind?)
    case notABackup(NanoPresetFileKind?)
    case invalidPreset([PresetFormatFinding])
    case invalidBackup([PresetFormatFinding])
    case invalidManifest(String)
    case invalidRestoreJournal(String)
    case restoreJournalConflict(String)
    case restoreJournalIdentityMismatch(String)
    case backupFinalized(String)
    case backupNotFound(String)
    case unresolvedRecoveryMarker(String)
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
        case .invalidBackupID(let id):
            return "Invalid backup ID: \(id)"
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
        case .notABackup(let kind):
            return "Expected a nano-backup file, got \(kind?.rawValue ?? "unknown")."
        case .invalidPreset(let errors):
            return errors.first?.message ?? "Preset validation failed."
        case .invalidBackup(let errors):
            return errors.first?.message ?? "Backup validation failed."
        case .invalidManifest(let reason):
            return "Invalid backup manifest: \(reason)"
        case .invalidRestoreJournal(let reason):
            return "Invalid restore journal: \(reason)"
        case .restoreJournalConflict(let reason):
            return reason
        case .restoreJournalIdentityMismatch(let reason):
            return reason
        case .backupFinalized(let id):
            return "Backup folder “\(id)” is already finalized and cannot be overwritten."
        case .backupNotFound(let id):
            return "Backup not found: \(id)"
        case .unresolvedRecoveryMarker(let id):
            return "An unresolved backup recovery marker exists for “\(id)”; resolve or dismiss it first."
        case .invalidMetadata(let reason):
            return "Invalid library metadata: \(reason)"
        case .entryNotFound(let id):
            return "Preset not found in library: \(id)"
        case .integrityMismatch(let id):
            return "The stored file failed integrity verification (sha256 mismatch) for \(id)."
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

public struct LibraryBackupCreateResult: Equatable, Sendable {
    public let backupId: String
    public let relDir: String
    public let manifest: BackupManifest
}

public struct LibraryBackupSaveResult: Equatable, Sendable {
    public let backupId: String
    public let bytes: Int
    public let sha256: String?
    public let manifest: BackupManifest?
    public let warnings: [PresetFormatFinding]
}

public struct LibraryBackupListItem: Equatable, Sendable {
    public let backupId: String
    public let relDir: String
    public let hasBackupFile: Bool
    public let backupBytes: Int
    public let manifest: BackupManifest?
    public let manifestValid: Bool
    public let manifestError: String?
    public let digestVerified: Bool

    public init(
        backupId: String,
        relDir: String,
        hasBackupFile: Bool,
        backupBytes: Int,
        manifest: BackupManifest?,
        manifestValid: Bool,
        manifestError: String?,
        digestVerified: Bool = false
    ) {
        self.backupId = backupId
        self.relDir = relDir
        self.hasBackupFile = hasBackupFile
        self.backupBytes = backupBytes
        self.manifest = manifest
        self.manifestValid = manifestValid
        self.manifestError = manifestError
        self.digestVerified = digestVerified
    }
}

public struct LibraryBackupRecord: Equatable, Sendable {
    public let backupId: String
    public let backup: JSONValue
    public let rawData: Data
    public let manifest: BackupManifest
    public let warnings: [PresetFormatFinding]
}

public struct LibraryRestoreJournalLookup: Equatable, Sendable {
    public let journal: RestoreJournal?
    public let count: Int
    public let journalInvalid: Bool
    public let invalidBackupId: String?
    public let error: String?

    public init(
        journal: RestoreJournal? = nil,
        count: Int = 0,
        journalInvalid: Bool = false,
        invalidBackupId: String? = nil,
        error: String? = nil
    ) {
        self.journal = journal
        self.count = count
        self.journalInvalid = journalInvalid
        self.invalidBackupId = invalidBackupId
        self.error = error
    }
}

public struct LibraryRestoreJournalVerifyResult: Equatable, Sendable {
    public let ok: Bool
    public let mismatch: Bool
    public let notFound: Bool
    public let unknownMute: Bool
    public let journal: RestoreJournal?
    public let error: String?

    public init(
        ok: Bool,
        mismatch: Bool = false,
        notFound: Bool = false,
        unknownMute: Bool = false,
        journal: RestoreJournal? = nil,
        error: String? = nil
    ) {
        self.ok = ok
        self.mismatch = mismatch
        self.notFound = notFound
        self.unknownMute = unknownMute
        self.journal = journal
        self.error = error
    }
}

public struct LibraryVerifiedLocalIR: Equatable, Sendable {
    public let info: RestoreLocalIRInfo
    public let wavBytes: Data

    public init(info: RestoreLocalIRInfo, wavBytes: Data) {
        self.info = info
        self.wavBytes = wavBytes
    }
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
    public static let backupFileName = "backup.nano-backup.json"
    public static let manifestFileName = "manifest.json"
    public static let interruptedBackupFileName = "interrupted-backup.json"
    public static let restoreJournalFileName = "restore-journal.json"

    public static let maxPresetBytes = NanoPresetChecker.maxBytesPreset // 256 KB
    public static let maxBackupBytes = NanoPresetChecker.maxBytesBackup // 4 MB
    public static let maxManifestBytes = 1 * 1024 * 1024                // 1 MB
    public static let maxIndexBytes = 16 * 1024 * 1024
    public static let maxWavBytes = 16 * 1024 * 1024                    // 16 MiB per IR WAV
    public static let maxImportTotalWavBytes = 32 * 1024 * 1024         // 32 MiB cumulative WAV cap per batch
    public static let maxImportBatch = 200
    public static let maxDropDepth = 4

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
    internal let lock = NSLock()
    internal let clock: @Sendable () -> Date
    private let idHexGenerator: @Sendable () -> String
    /// Test hook invoked immediately before `renameat` commits `manifest.json` during `saveBackup`.
    var onBeforeBackupManifestRename: (@Sendable () throws -> Void)? = nil
    /// Test hook invoked immediately before rollback `renameat` restores `backup.nano-backup.json` after a failed manifest rename.
    var onBeforeBackupRollbackRename: (@Sendable () throws -> Void)? = nil
    /// Test hook invoked immediately before committing exported preset JSON in `exportPreset` (after staging private temp files).
    var onBeforePresetExportWrite: (@Sendable () throws -> Void)? = nil
    /// Test hook invoked immediately after committing exported preset JSON and before non-clobbering `linkat` publishes the staged IR WAV.
    var onBeforeExportWavPublish: (@Sendable () throws -> Void)? = nil
    /// Test hook invoked immediately before committing `index.json` during `trashPreset` (after moving file to `.trash/`).
    var onBeforeTrashIndexWrite: (@Sendable () throws -> Void)? = nil
    /// Test hook invoked immediately before writing `restore-journal.json`.
    public var onBeforeRestoreJournalWrite: (@Sendable () throws -> Void)? = nil
    /// Test hook invoked immediately before unlinking `restore-journal.json`.
    public var onBeforeRestoreJournalClear: (@Sendable () throws -> Void)? = nil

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

    /// Stores `data` byte for byte when it says the current format version, otherwise as the same document in that version.
    /// The warnings are about the file as it came.
    public func savePreset(
        data given: Data,
        sourceFileName: String? = nil,
        metadata: LibraryPresetMetadata = .init()
    ) throws -> LibrarySaveResult {
        try withLock {
            if let sourceFileName {
                try Self.validateSourceFileName(sourceFileName)
            }
            guard given.count <= Self.maxPresetBytes else {
                throw LibraryStoreError.oversizeFile(bytes: given.count, limit: Self.maxPresetBytes)
            }

            let checked = checker.check(given)
            if checked.kind == .backup {
                throw LibraryStoreError.notAPreset(.backup)
            }
            guard checked.ok, let givenJSON = checked.data else {
                throw LibraryStoreError.invalidPreset(checked.errors)
            }
            guard checked.kind == .preset else {
                throw LibraryStoreError.notAPreset(checked.kind)
            }

            try Self.validatePresetContentSafety(givenJSON, warnings: checked.warnings)
            let (rootJSON, data) = try Self.inCurrentVersion(givenJSON, bytes: given, maxBytes: Self.maxPresetBytes)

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
        favorite: Bool? = nil,
        requireExistingFolder: Bool = false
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
                    if let normalized {
                        if let existing = index.folders.first(where: { $0.caseInsensitiveCompare(normalized) == .orderedSame }) {
                            entry.folder = existing
                        } else if requireExistingFolder {
                            throw LibraryStoreError.invalidMetadata("Folder “\(normalized)” no longer exists.")
                        } else {
                            entry.folder = normalized
                            index.folders.append(normalized)
                            index.folders.sort { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
                        }
                    } else {
                        entry.folder = nil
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
                let fileExistsInPresets: Bool
                if fstatat(presetsFD, fileName, &st, AT_SYMLINK_NOFOLLOW) != 0 {
                    let e = errno
                    if e != ENOENT {
                        throw LibraryStoreError.ioError("Failed to stat \(entry.file): \(Self.errnoMessage(e))")
                    }
                    fileExistsInPresets = false
                } else {
                    try Self.ensureRegularStat(st, displayPath: entry.file)
                    fileExistsInPresets = true
                }

                // Pre-flight index encoding & size check BEFORE moving the preset file to `.trash/`.
                index.entries.removeValue(forKey: id)
                index.updatedAt = Self.formatISO8601(clock())
                let encodedIndex = try encodeIndex(index)
                guard encodedIndex.count <= maxIndexBytes else {
                    throw LibraryStoreError.oversizeFile(bytes: encodedIndex.count, limit: maxIndexBytes)
                }

                let stamp = Self.compactTimestamp(clock())
                var trashName = "\(stamp)-\(id)-\(fileName)"
                // Ensure unique trash name if called twice within the same second.
                var attempt = 1
                while fstatat(trashFD, trashName, &st, AT_SYMLINK_NOFOLLOW) == 0 {
                    attempt += 1
                    trashName = "\(stamp)-\(attempt)-\(id)-\(fileName)"
                }

                var movedToTrash = false
                if fileExistsInPresets {
                    if renameat(presetsFD, fileName, trashFD, trashName) != 0 {
                        throw LibraryStoreError.ioError("Failed to move \(entry.file) to trash: \(Self.errnoMessage(errno))")
                    }
                    movedToTrash = true
                }

                do {
                    if let hook = onBeforeTrashIndexWrite { try hook() }
                    try writeEncodedIndexAtomically(rootFD: rootFD, data: encodedIndex)
                } catch {
                    // Non-clobbering rollback: `linkat` fails with EEXIST if a concurrent replacement
                    // appeared at `presets/<fileName>`, so it NEVER overwrites a replacement file!
                    if movedToTrash {
                        if linkat(trashFD, trashName, presetsFD, fileName, 0) != 0 {
                            let linkErr = errno
                            let detail = linkErr == EEXIST
                                ? "a replacement file already exists at \(entry.file)"
                                : Self.errnoMessage(linkErr)
                            throw LibraryStoreError.ioError(
                                "Failed to update index.json (\(error.localizedDescription)); rollback of \(entry.file) from \(Self.trashDirectoryName)/\(trashName) failed (\(detail)). The original file remains preserved in \(Self.trashDirectoryName)/\(trashName)."
                            )
                        }
                        if unlinkat(trashFD, trashName, 0) != 0 {
                            let unlinkErr = errno
                            throw LibraryStoreError.ioError(
                                "Failed to update index.json (\(error.localizedDescription)); restored \(entry.file) but could not remove temporary copy \(Self.trashDirectoryName)/\(trashName) (\(Self.errnoMessage(unlinkErr)))."
                            )
                        }
                    }
                    throw error
                }
                return LibraryTrashResult(id: id, trashedFile: "\(Self.trashDirectoryName)/\(trashName)")
            }
        }
    }

    // MARK: - Phase B: Muted 64-preset backup storage (backups/<id>/)

    /// Allocates a unique `backups/<YYYY-MM-DD-HHmmss>/` folder under persistent `.index.lock`,
    /// writes the initial `manifest.json`, and optionally writes `backups/interrupted-backup.json`.
    @discardableResult
    public func createBackup(
        startedAt: Date? = nil,
        manifest: BackupManifest? = nil,
        interruptedMarker: BackupInterruptedMarker? = nil
    ) throws -> LibraryBackupCreateResult {
        try withLock {
            try ensureLayoutLocked()
            let rootFD = try openRootDirectoryFD()
            defer { close(rootFD) }
            return try withFileLock(rootFD: rootFD) {
                let backupsFD = try openSubdirectoryFD(parentFD: rootFD, name: Self.backupsDirectoryName)
                defer { close(backupsFD) }

                let now = clock()
                let baseDate = startedAt ?? now
                let (backupID, backupDirFD) = try allocateBackupDirectory(backupsFD: backupsFD, startedAt: baseDate)
                defer { close(backupDirFD) }

                let rawManifest = manifest ?? BackupManifest(
                    backupId: backupID,
                    state: .inProgress,
                    inProgress: true,
                    startedAt: BackupManifestValidator.formatISO8601(baseDate)
                )
                let cleanManifest = BackupManifestValidator.sanitizeManifest(rawManifest, backupID: backupID, now: now)
                let manifestData = try encodeJSONModel(cleanManifest, maxBytes: Self.maxManifestBytes)
                try validateEncodedMetadataSafety(manifestData)

                var markerData: Data? = nil
                if let marker = interruptedMarker {
                    if let existingMarker = try readExistingInterruptedMarkerIfPresent(backupsFD: backupsFD),
                       existingMarker.backupId != backupID {
                        throw LibraryStoreError.unresolvedRecoveryMarker(existingMarker.backupId)
                    }
                    var withID = marker
                    withID.backupId = backupID
                    guard let cleanMarker = BackupManifestValidator.sanitizeInterruptedMarker(withID, fallbackBackupID: backupID, now: now) else {
                        throw LibraryStoreError.invalidManifest("Invalid interrupted backup marker.")
                    }
                    let encoded = try encodeJSONModel(cleanMarker, maxBytes: Self.maxManifestBytes)
                    try validateEncodedMetadataSafety(encoded)
                    markerData = encoded
                }

                try writeAtomicRegularFile(dirFD: backupDirFD, name: Self.manifestFileName, prefix: "manifest", data: manifestData)
                if let markerData {
                    try writeAtomicRegularFile(dirFD: backupsFD, name: Self.interruptedBackupFileName, prefix: "interrupted", data: markerData)
                }

                return LibraryBackupCreateResult(
                    backupId: backupID,
                    relDir: "\(Self.backupsDirectoryName)/\(backupID)",
                    manifest: cleanManifest
                )
            }
        }
    }

    /// Saves `backup.nano-backup.json`, `manifest.json`, and/or `backups/interrupted-backup.json` atomically
    /// under persistent `.index.lock`. Refuses overwriting finalized, corrupt, or invalid-shape manifests,
    /// validates ALL payloads before writing ANY file, and keeps `backup.nano-backup.json` and `manifest.backupSha256`
    /// strictly consistent.
    @discardableResult
    public func saveBackup(
        backupId: String,
        backupData: Data? = nil,
        manifest: BackupManifest? = nil,
        interruptedMarker: BackupMarkerUpdate = .unchanged
    ) throws -> LibraryBackupSaveResult {
        guard BackupManifestValidator.isValidBackupID(backupId) else {
            throw LibraryStoreError.invalidBackupID(backupId)
        }
        return try withLock {
            try ensureLayoutLocked()
            let rootFD = try openRootDirectoryFD()
            defer { close(rootFD) }
            return try withFileLock(rootFD: rootFD) {
                let backupsFD = try openSubdirectoryFD(parentFD: rootFD, name: Self.backupsDirectoryName)
                defer { close(backupsFD) }

                let backupDirFD = try openExistingSubdirectoryFD(
                    parentFD: backupsFD,
                    name: backupId,
                    displayPath: "\(Self.backupsDirectoryName)/\(backupId)"
                )
                defer { close(backupDirFD) }

                // Finalized-folder & strict shape guard BEFORE ANY WRITE:
                // Never turn `{}` or malformed JSON into `inProgress: true` or permit silent overwrite!
                let existingManifest = try readValidatedExistingManifestIfPresent(
                    backupDirFD: backupDirFD,
                    backupId: backupId
                )
                if let existingManifest {
                    if existingManifest.isFinalized {
                        throw LibraryStoreError.backupFinalized(backupId)
                    }
                } else {
                    // Refuse overwriting a folder that already has backup.nano-backup.json without a valid in-progress manifest.
                    var bst = stat()
                    if fstatat(backupDirFD, Self.backupFileName, &bst, AT_SYMLINK_NOFOLLOW) == 0 {
                        throw LibraryStoreError.backupFinalized(backupId)
                    } else if errno != ENOENT {
                        throw LibraryStoreError.ioError("Failed to inspect \(Self.backupFileName): \(Self.errnoMessage(errno))")
                    }
                }

                let now = clock()

                // Phase 1: Validate ALL inputs before writing ANY file!
                var validatedBackupBytes: Data? = nil
                var computedSHA256: String? = nil
                var backupWarnings: [PresetFormatFinding] = []

                if let rawBackup = backupData {
                    let checked = try validateBackupPayload(rawBackup)
                    guard let document = checked.data else { throw LibraryStoreError.invalidBackup(checked.errors) }
                    let (_, bytes) = try Self.inCurrentVersion(document, bytes: rawBackup, maxBytes: Self.maxBackupBytes)
                    validatedBackupBytes = bytes
                    computedSHA256 = Self.sha256Hex(bytes)
                    backupWarnings = checked.warnings
                }

                // P1 (6a): On manifest-only updates (`backupData == nil`), VERIFY existing backup.nano-backup.json
                // SHA-256 against `existingManifest.backupSha256` instead of blessing changed/tampered bytes!
                var verifiedExistingDiskSHA: String? = nil
                if validatedBackupBytes == nil {
                    var bst = stat()
                    if fstatat(backupDirFD, Self.backupFileName, &bst, AT_SYMLINK_NOFOLLOW) == 0 {
                        let (diskBytes, _) = try readConfinedRegularFile(
                            dirFD: backupDirFD,
                            name: Self.backupFileName,
                            maxBytes: Self.maxBackupBytes,
                            displayPath: "\(Self.backupsDirectoryName)/\(backupId)/\(Self.backupFileName)"
                        )
                        let diskSHA = Self.sha256Hex(diskBytes)
                        guard let expectedSHA = existingManifest?.backupSha256,
                              BackupManifestValidator.isValidSHA256(expectedSHA),
                              diskSHA == expectedSHA else {
                            throw LibraryStoreError.integrityMismatch(backupId)
                        }
                        verifiedExistingDiskSHA = diskSHA
                    } else if errno == ENOENT {
                        if existingManifest?.backupSha256 != nil {
                            throw LibraryStoreError.integrityMismatch(backupId)
                        }
                    } else {
                        throw LibraryStoreError.ioError("Failed to inspect \(Self.backupFileName): \(Self.errnoMessage(errno))")
                    }
                }

                var savedManifest: BackupManifest? = nil
                var manifestBytesToWrite: Data? = nil
                if var incoming = manifest {
                    if let sha = computedSHA256 {
                        incoming.backupSha256 = sha
                    } else if let diskSHA = verifiedExistingDiskSHA {
                        incoming.backupSha256 = diskSHA
                    } else {
                        incoming.backupSha256 = nil
                    }
                    let clean = BackupManifestValidator.sanitizeManifest(incoming, backupID: backupId, now: now)
                    let encoded = try encodeJSONModel(clean, maxBytes: Self.maxManifestBytes)
                    try validateEncodedMetadataSafety(encoded)
                    savedManifest = clean
                    manifestBytesToWrite = encoded
                } else if let sha = computedSHA256 {
                    // Backup-only save: ALWAYS update manifest.json so backup.nano-backup.json and backupSha256 never diverge!
                    var base = existingManifest ?? BackupManifest(
                        backupId: backupId,
                        state: .inProgress,
                        inProgress: true,
                        startedAt: BackupManifestValidator.formatISO8601(now)
                    )
                    base.backupSha256 = sha
                    let clean = BackupManifestValidator.sanitizeManifest(base, backupID: backupId, now: now)
                    let encoded = try encodeJSONModel(clean, maxBytes: Self.maxManifestBytes)
                    try validateEncodedMetadataSafety(encoded)
                    savedManifest = clean
                    manifestBytesToWrite = encoded
                }

                // P1 (5): Inspect existing interrupted-backup.json under .index.lock so a later run
                // can NEVER clear or clobber an earlier backup's unresolved recovery marker!
                let existingMarker = try readExistingInterruptedMarkerIfPresent(backupsFD: backupsFD)
                var markerBytesToWrite: Data? = nil
                var shouldClearMarker = false
                switch interruptedMarker {
                case .unchanged:
                    break
                case .clear:
                    if let existingMarker, existingMarker.backupId != backupId {
                        throw LibraryStoreError.unresolvedRecoveryMarker(existingMarker.backupId)
                    }
                    shouldClearMarker = true
                case .set(var m):
                    if let existingMarker, existingMarker.backupId != backupId {
                        throw LibraryStoreError.unresolvedRecoveryMarker(existingMarker.backupId)
                    }
                    m.backupId = backupId
                    guard let clean = BackupManifestValidator.sanitizeInterruptedMarker(m, fallbackBackupID: backupId, now: now) else {
                        throw LibraryStoreError.invalidManifest("Invalid interrupted backup marker.")
                    }
                    let encoded = try encodeJSONModel(clean, maxBytes: Self.maxManifestBytes)
                    try validateEncodedMetadataSafety(encoded)
                    markerBytesToWrite = encoded
                }

                // Phase 2: Publish atomically ONLY after every payload has passed validation!
                // P1 (6b): When writing BOTH backup.nano-backup.json and manifest.json, stage+fsync BOTH temps
                // first and hard-link rollback the previous backup file so a failed second rename can NEVER
                // leave backup.nano-backup.json and manifest.json with mismatched hashes!
                if let backupBytes = validatedBackupBytes, let manifestBytes = manifestBytesToWrite {
                    try writePairedBackupAndManifestAtomically(
                        dirFD: backupDirFD,
                        backupData: backupBytes,
                        manifestData: manifestBytes
                    )
                } else {
                    if let backupBytes = validatedBackupBytes {
                        try writeAtomicRegularFile(dirFD: backupDirFD, name: Self.backupFileName, prefix: "backup", data: backupBytes)
                    }
                    if let manifestBytes = manifestBytesToWrite {
                        if let hook = onBeforeBackupManifestRename { try hook() }
                        try writeAtomicRegularFile(dirFD: backupDirFD, name: Self.manifestFileName, prefix: "manifest", data: manifestBytes)
                    }
                }
                if shouldClearMarker {
                    try unlinkConfinedRegularFileIfPresent(
                        dirFD: backupsFD,
                        name: Self.interruptedBackupFileName,
                        displayPath: "\(Self.backupsDirectoryName)/\(Self.interruptedBackupFileName)"
                    )
                } else if let markerBytes = markerBytesToWrite {
                    try writeAtomicRegularFile(dirFD: backupsFD, name: Self.interruptedBackupFileName, prefix: "interrupted", data: markerBytes)
                }

                return LibraryBackupSaveResult(
                    backupId: backupId,
                    bytes: validatedBackupBytes?.count ?? 0,
                    sha256: computedSHA256 ?? savedManifest?.backupSha256,
                    manifest: savedManifest,
                    warnings: backupWarnings
                )
            }
        }
    }

    /// Lists all backup folders in reverse chronological order, flagging invalid/corrupt manifests cleanly.
    public func listBackups() throws -> [LibraryBackupListItem] {
        try withLock {
            try ensureLayoutLocked()
            let rootFD = try openRootDirectoryFD()
            defer { close(rootFD) }
            return try withFileLock(rootFD: rootFD) {
                let backupsFD = try openSubdirectoryFD(parentFD: rootFD, name: Self.backupsDirectoryName)
                defer { close(backupsFD) }

                let names = try listDirectoryEntryNames(dirFD: backupsFD).sorted(by: >)
                var items: [LibraryBackupListItem] = []
                for name in names {
                    guard BackupManifestValidator.isValidBackupID(name) else { continue }
                    var st = stat()
                    guard fstatat(backupsFD, name, &st, AT_SYMLINK_NOFOLLOW) == 0 else { continue }
                    let kind = st.st_mode & S_IFMT
                    guard kind == S_IFDIR else { continue }

                    let dirFD = openat(backupsFD, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
                    guard dirFD >= 0 else { continue }
                    defer { close(dirFD) }

                    var manifest: BackupManifest? = nil
                    var manifestValid = false
                    var manifestError: String? = nil
                    do {
                        if let m = try readValidatedExistingManifestIfPresent(backupDirFD: dirFD, backupId: name) {
                            manifest = m
                            manifestValid = true
                        } else {
                            manifestError = "manifest.json is missing."
                        }
                    } catch {
                        manifestError = error.localizedDescription
                    }

                    var hasBackupFile = false
                    var backupBytes = 0
                    var bst = stat()
                    if fstatat(dirFD, Self.backupFileName, &bst, AT_SYMLINK_NOFOLLOW) == 0,
                       (bst.st_mode & S_IFMT) == S_IFREG {
                        hasBackupFile = true
                        backupBytes = Int(min(bst.st_size, Int64(Int.max)))
                    }
                    // Finalized backups without a valid backupSha256 are flagged invalid.
                    if let m = manifest, !m.inProgress, !BackupManifestValidator.isValidSHA256(m.backupSha256) {
                        manifest = nil
                        manifestValid = false
                        manifestError = "manifest.json is missing a valid backupSha256 digest; integrity cannot be verified."
                    }
                    // Verify actual SHA-256 of backup.nano-backup.json bytes against manifest.backupSha256
                    // (never report digestVerified=true based solely on hex syntax).
                    var digestVerified = false
                    if manifestValid,
                       hasBackupFile,
                       let expectedSha = manifest?.backupSha256,
                       BackupManifestValidator.isValidSHA256(expectedSha) {
                        let relBackup = "\(Self.backupsDirectoryName)/\(name)/\(Self.backupFileName)"
                        if let (bytes, _) = try? readConfinedRegularFile(
                            dirFD: dirFD,
                            name: Self.backupFileName,
                            maxBytes: Self.maxBackupBytes,
                            displayPath: relBackup
                        ), Self.sha256Hex(bytes) == expectedSha {
                            digestVerified = true
                        } else {
                            digestVerified = false
                            manifestError = "Stored backup failed SHA-256 integrity verification."
                        }
                    }

                    items.append(LibraryBackupListItem(
                        backupId: name,
                        relDir: "\(Self.backupsDirectoryName)/\(name)",
                        hasBackupFile: hasBackupFile,
                        backupBytes: backupBytes,
                        manifest: manifest,
                        manifestValid: manifestValid,
                        manifestError: manifestError,
                        digestVerified: digestVerified
                    ))
                }
                return items
            }
        }
    }

    /// Reads and validates a stored backup, strictly enforcing manifest shape AND SHA-256 verification
    /// (flags missing/corrupt/invalid manifests cleanly instead of skipping the hash check).
    public func getBackup(backupId: String) throws -> LibraryBackupRecord {
        guard BackupManifestValidator.isValidBackupID(backupId) else {
            throw LibraryStoreError.invalidBackupID(backupId)
        }
        return try withLock {
            try ensureLayoutLocked()
            let rootFD = try openRootDirectoryFD()
            defer { close(rootFD) }
            return try withFileLock(rootFD: rootFD) {
                let backupsFD = try openSubdirectoryFD(parentFD: rootFD, name: Self.backupsDirectoryName)
                defer { close(backupsFD) }

                let dirFD = try openExistingSubdirectoryFD(
                    parentFD: backupsFD,
                    name: backupId,
                    displayPath: "\(Self.backupsDirectoryName)/\(backupId)"
                )
                defer { close(dirFD) }

                // Strictly require a valid manifest.json with a recorded SHA-256 — NEVER skip hash check!
                guard let manifest = try readValidatedExistingManifestIfPresent(backupDirFD: dirFD, backupId: backupId) else {
                    throw LibraryStoreError.invalidManifest("manifest.json is missing for backup “\(backupId)”.")
                }
                guard let expectedSHA = manifest.backupSha256, BackupManifestValidator.isValidSHA256(expectedSHA) else {
                    throw LibraryStoreError.invalidManifest("manifest.json for backup “\(backupId)” is missing a valid backupSha256.")
                }

                let relBackup = "\(Self.backupsDirectoryName)/\(backupId)/\(Self.backupFileName)"
                let (bytes, _) = try readConfinedRegularFile(
                    dirFD: dirFD,
                    name: Self.backupFileName,
                    maxBytes: Self.maxBackupBytes,
                    displayPath: relBackup
                )

                let actualSHA = Self.sha256Hex(bytes)
                guard actualSHA == expectedSHA else {
                    throw LibraryStoreError.integrityMismatch(backupId)
                }

                let checked = try validateBackupPayload(bytes)
                guard let dataObj = checked.data else {
                    throw LibraryStoreError.invalidBackup(checked.errors)
                }
                return LibraryBackupRecord(
                    backupId: backupId,
                    backup: dataObj,
                    rawData: bytes,
                    manifest: manifest,
                    warnings: checked.warnings
                )
            }
        }
    }

    /// Returns the active interrupted-backup / unrestored-mute recovery marker, or falls back to
    /// scanning newest valid manifests for leftover `in_progress` or unrestored forced-mute states.
    public func interruptedBackup() throws -> BackupInterruptedMarker? {
        try withLock {
            try ensureLayoutLocked()
            let rootFD = try openRootDirectoryFD()
            defer { close(rootFD) }
            return try withFileLock(rootFD: rootFD) {
                let backupsFD = try openSubdirectoryFD(parentFD: rootFD, name: Self.backupsDirectoryName)
                defer { close(backupsFD) }
                let now = clock()

                var mst = stat()
                if fstatat(backupsFD, Self.interruptedBackupFileName, &mst, AT_SYMLINK_NOFOLLOW) == 0 {
                    try Self.ensureRegularStat(mst, displayPath: "\(Self.backupsDirectoryName)/\(Self.interruptedBackupFileName)")
                    let (bytes, _) = try readConfinedRegularFile(
                        dirFD: backupsFD,
                        name: Self.interruptedBackupFileName,
                        maxBytes: Self.maxManifestBytes,
                        displayPath: "\(Self.backupsDirectoryName)/\(Self.interruptedBackupFileName)"
                    )
                    if let parsed = try? JSONValue.parse(bytes),
                       let clean = BackupManifestValidator.sanitizeInterruptedMarker(from: parsed, now: now) {
                        return clean
                    }
                    // Corrupt marker JSON falls through to newest valid manifest scan.
                } else if errno != ENOENT {
                    throw LibraryStoreError.ioError("Failed to inspect interrupted backup marker: \(Self.errnoMessage(errno))")
                }

                let names = try listDirectoryEntryNames(dirFD: backupsFD).sorted(by: >)
                for name in names {
                    guard BackupManifestValidator.isValidBackupID(name) else { continue }
                    var st = stat()
                    guard fstatat(backupsFD, name, &st, AT_SYMLINK_NOFOLLOW) == 0,
                          (st.st_mode & S_IFMT) == S_IFDIR else { continue }
                    let dirFD = openat(backupsFD, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
                    guard dirFD >= 0 else { continue }
                    defer { close(dirFD) }

                    guard let manifest = try? readValidatedExistingManifestIfPresent(backupDirFD: dirFD, backupId: name) else {
                        continue
                    }
                    if !manifest.recoveryDismissed && (manifest.inProgress || (manifest.interrupted && manifest.muteWasForcedOn && !manifest.muteRestored)) {
                        return BackupInterruptedMarker(
                            backupId: name,
                            state: manifest.inProgress ? .inProgress : .interrupted,
                            startedAt: manifest.startedAt,
                            updatedAt: manifest.finishedAt ?? manifest.startedAt,
                            originPreset: manifest.originPreset,
                            originSkippedEmpty: manifest.originSkippedEmpty,
                            originalMuteOutput: manifest.originalMuteOutput,
                            muteConfirmed: manifest.muteConfirmed,
                            muteWasForcedOn: manifest.muteWasForcedOn,
                            muteRestored: manifest.muteRestored,
                            lastCompletedPreset: manifest.lastCompletedPreset,
                            reason: manifest.inProgress
                                ? "The previous backup did not finish cleanly."
                                : "The previous backup was interrupted."
                        )
                    }
                }
                return nil
            }
        }
    }

    /// Clears `backups/interrupted-backup.json` and updates the referenced backup's valid `manifest.json`
    /// (`muteRestored` / `recoveryDismissed` / `inProgress = false`) atomically under `.index.lock`.
    public func clearInterruptedBackup(
        backupId: String? = nil,
        muteRestored: Bool = false,
        dismissed: Bool = false
    ) throws {
        try withLock {
            try ensureLayoutLocked()
            let rootFD = try openRootDirectoryFD()
            defer { close(rootFD) }
            try withFileLock(rootFD: rootFD) {
                let backupsFD = try openSubdirectoryFD(parentFD: rootFD, name: Self.backupsDirectoryName)
                defer { close(backupsFD) }

                // Round-2 P1 (4): Compare marker identity inside `.index.lock` BEFORE unlinking so a stale banner
                // from an older run A can NEVER delete a newer recovery marker created by run B!
                let existingMarker = try readExistingInterruptedMarkerIfPresent(backupsFD: backupsFD)
                let shouldUnlinkMarker: Bool
                if let existingMarker {
                    if let targetId = backupId, existingMarker.backupId == targetId {
                        shouldUnlinkMarker = true
                    } else {
                        shouldUnlinkMarker = false
                    }
                } else {
                    // Missing or corrupt marker file; safe to clean up if present.
                    shouldUnlinkMarker = true
                }
                if shouldUnlinkMarker {
                    try unlinkConfinedRegularFileIfPresent(
                        dirFD: backupsFD,
                        name: Self.interruptedBackupFileName,
                        displayPath: "\(Self.backupsDirectoryName)/\(Self.interruptedBackupFileName)"
                    )
                }

                guard let backupId, BackupManifestValidator.isValidBackupID(backupId) else { return }
                var st = stat()
                guard fstatat(backupsFD, backupId, &st, AT_SYMLINK_NOFOLLOW) == 0,
                      (st.st_mode & S_IFMT) == S_IFDIR else { return }
                let dirFD = openat(backupsFD, backupId, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
                guard dirFD >= 0 else { return }
                defer { close(dirFD) }

                guard var prev = try? readValidatedExistingManifestIfPresent(backupDirFD: dirFD, backupId: backupId) else {
                    return
                }
                if prev.state == .inProgress {
                    prev.state = .interrupted
                    prev.inProgress = false
                    prev.interrupted = true
                }
                if muteRestored { prev.muteRestored = true }
                if dismissed { prev.recoveryDismissed = true }
                let clean = BackupManifestValidator.sanitizeManifest(prev, backupID: backupId, now: clock())
                let encoded = try encodeJSONModel(clean, maxBytes: Self.maxManifestBytes)
                try writeAtomicRegularFile(dirFD: dirFD, name: Self.manifestFileName, prefix: "manifest", data: encoded)
            }
        }
    }

    // MARK: - Phase D: Restore Journal, Verified Local IR WAV, and Report Export

    private struct RestoreJournalScanResult {
        var journals: [RestoreJournal]
        var invalid: [(backupId: String, error: String)]
    }

    private func scanRestoreJournalsLocked(backupsFD: Int32) throws -> RestoreJournalScanResult {
        let names = try listDirectoryEntryNames(dirFD: backupsFD).sorted(by: >)
        var journals: [RestoreJournal] = []
        var invalid: [(backupId: String, error: String)] = []

        for name in names {
            guard BackupManifestValidator.isValidBackupID(name) else { continue }
            var dst = stat()
            guard fstatat(backupsFD, name, &dst, AT_SYMLINK_NOFOLLOW) == 0,
                  (dst.st_mode & S_IFMT) == S_IFDIR else { continue }
            let dirFD = openat(backupsFD, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
            guard dirFD >= 0 else { continue }
            defer { close(dirFD) }

            let relPath = "\(Self.backupsDirectoryName)/\(name)/\(Self.restoreJournalFileName)"
            var jst = stat()
            if fstatat(dirFD, Self.restoreJournalFileName, &jst, AT_SYMLINK_NOFOLLOW) != 0 {
                let e = errno
                if e == ENOENT { continue }
                invalid.append((name, "Could not inspect restore-journal.json: \(Self.errnoMessage(e))"))
                continue
            }
            // Refuse symlink or non-regular restore-journal.json immediately!
            try Self.ensureRegularStat(jst, displayPath: relPath)

            let bytes: Data
            do {
                (bytes, _) = try readConfinedRegularFile(
                    dirFD: dirFD,
                    name: Self.restoreJournalFileName,
                    maxBytes: Self.maxManifestBytes,
                    displayPath: relPath
                )
            } catch {
                invalid.append((name, "Could not read restore-journal.json: \(error.localizedDescription)"))
                continue
            }

            switch RestoreJournalValidator.parseStrict(from: bytes, expectedBackupId: name) {
            case .success(let j):
                journals.append(j)
            case .failure(let err):
                invalid.append((name, err.message))
            }
        }

        journals.sort { a, b in
            if a.updatedAt != b.updatedAt { return a.updatedAt > b.updatedAt }
            return a.backupId > b.backupId
        }
        return RestoreJournalScanResult(journals: journals, invalid: invalid)
    }

    /// Reads an active restore journal (either for a specific `backupId` or scanning all `backups/*/restore-journal.json`).
    /// Strictly refuses symlinks, validates schema & strict booleans, and reports corrupt journals cleanly.
    public func getRestoreJournal(backupId: String? = nil) throws -> LibraryRestoreJournalLookup {
        if let backupId, !BackupManifestValidator.isValidBackupID(backupId) {
            throw LibraryStoreError.invalidBackupID(backupId)
        }
        return try withLock {
            try ensureLayoutLocked()
            let rootFD = try openRootDirectoryFD()
            defer { close(rootFD) }
            return try withFileLock(rootFD: rootFD) {
                let backupsFD = try openSubdirectoryFD(parentFD: rootFD, name: Self.backupsDirectoryName)
                defer { close(backupsFD) }

                if let backupId {
                    let dirFD = try openExistingSubdirectoryFD(
                        parentFD: backupsFD,
                        name: backupId,
                        displayPath: "\(Self.backupsDirectoryName)/\(backupId)"
                    )
                    defer { close(dirFD) }

                    let relPath = "\(Self.backupsDirectoryName)/\(backupId)/\(Self.restoreJournalFileName)"
                    var jst = stat()
                    if fstatat(dirFD, Self.restoreJournalFileName, &jst, AT_SYMLINK_NOFOLLOW) != 0 {
                        let e = errno
                        if e == ENOENT { return LibraryRestoreJournalLookup() }
                        throw LibraryStoreError.ioError("Could not inspect restore-journal.json: \(Self.errnoMessage(e))")
                    }
                    try Self.ensureRegularStat(jst, displayPath: relPath)
                    let (bytes, _) = try readConfinedRegularFile(
                        dirFD: dirFD,
                        name: Self.restoreJournalFileName,
                        maxBytes: Self.maxManifestBytes,
                        displayPath: relPath
                    )
                    switch RestoreJournalValidator.parseStrict(from: bytes, expectedBackupId: backupId) {
                    case .success(let j):
                        return LibraryRestoreJournalLookup(journal: j, count: 1)
                    case .failure(let err):
                        return LibraryRestoreJournalLookup(journal: nil, count: 0, journalInvalid: true, invalidBackupId: backupId, error: err.message)
                    }
                }

                let scanned = try scanRestoreJournalsLocked(backupsFD: backupsFD)
                if let first = scanned.journals.first {
                    return LibraryRestoreJournalLookup(journal: first, count: scanned.journals.count)
                }
                if let bad = scanned.invalid.first {
                    return LibraryRestoreJournalLookup(journal: nil, count: 0, journalInvalid: true, invalidBackupId: bad.backupId, error: bad.error)
                }
                return LibraryRestoreJournalLookup()
            }
        }
    }

    /// Persists `backups/<backupId>/restore-journal.json` atomically under persistent `.index.lock`.
    /// - When `create == true`, refuses if ANY other active or corrupt restore journal exists on disk.
    /// - When `create == false`, requires an existing valid journal with matching `(backupId, runToken)`.
    /// - Validates strict schema, strict booleans, `pendingSlots ⊆ targetSlots ⊆ 1...64`, and privacy/capture guards.
    @discardableResult
    public func writeRestoreJournal(
        backupId: String,
        runToken: String,
        journal: RestoreJournal,
        create: Bool
    ) throws -> RestoreJournal {
        guard BackupManifestValidator.isValidBackupID(backupId) else {
            throw LibraryStoreError.invalidBackupID(backupId)
        }
        guard RestoreJournalValidator.isValidRunToken(runToken) else {
            throw LibraryStoreError.invalidRestoreJournal("runToken is not a valid restore run identifier.")
        }
        var normalized = journal
        normalized.backupId = backupId
        normalized.runToken = runToken
        if let err = RestoreJournalValidator.validate(normalized, expectedBackupId: backupId) {
            throw LibraryStoreError.invalidRestoreJournal(err)
        }

        let encoded: Data
        do {
            encoded = try RestoreJournalValidator.encodeStrict(normalized)
        } catch {
            throw LibraryStoreError.invalidRestoreJournal(error.localizedDescription)
        }
        try validateEncodedMetadataSafety(encoded)

        return try withLock {
            try ensureLayoutLocked()
            let rootFD = try openRootDirectoryFD()
            defer { close(rootFD) }
            return try withFileLock(rootFD: rootFD) {
                let backupsFD = try openSubdirectoryFD(parentFD: rootFD, name: Self.backupsDirectoryName)
                defer { close(backupsFD) }

                let dirFD = try openExistingSubdirectoryFD(
                    parentFD: backupsFD,
                    name: backupId,
                    displayPath: "\(Self.backupsDirectoryName)/\(backupId)"
                )
                defer { close(dirFD) }

                let relPath = "\(Self.backupsDirectoryName)/\(backupId)/\(Self.restoreJournalFileName)"

                if create {
                    let scanned = try scanRestoreJournalsLocked(backupsFD: backupsFD)
                    if let other = scanned.journals.first(where: { $0.backupId != backupId || $0.runToken != runToken }) {
                        throw LibraryStoreError.restoreJournalConflict(
                            "Another restore session (\(other.backupId)) is already paused or in progress. Resume or stop it first."
                        )
                    }
                    if let bad = scanned.invalid.first {
                        throw LibraryStoreError.restoreJournalConflict(
                            "A corrupt restore journal exists (\(bad.backupId)). Clear or inspect it before starting a new restore."
                        )
                    }
                    // Also refuse overwriting a symlink at the target path even if scan skipped it.
                    var jst = stat()
                    if fstatat(dirFD, Self.restoreJournalFileName, &jst, AT_SYMLINK_NOFOLLOW) == 0 {
                        try Self.ensureRegularStat(jst, displayPath: relPath)
                    } else if errno != ENOENT {
                        throw LibraryStoreError.ioError("Failed to inspect restore-journal.json: \(Self.errnoMessage(errno))")
                    }
                } else {
                    var jst = stat()
                    if fstatat(dirFD, Self.restoreJournalFileName, &jst, AT_SYMLINK_NOFOLLOW) != 0 {
                        let e = errno
                        if e == ENOENT {
                            throw LibraryStoreError.restoreJournalIdentityMismatch("Existing restore journal not found for update.")
                        }
                        throw LibraryStoreError.ioError("Failed to inspect restore-journal.json: \(Self.errnoMessage(errno))")
                    }
                    try Self.ensureRegularStat(jst, displayPath: relPath)
                    let (prevBytes, _) = try readConfinedRegularFile(
                        dirFD: dirFD,
                        name: Self.restoreJournalFileName,
                        maxBytes: Self.maxManifestBytes,
                        displayPath: relPath
                    )
                    switch RestoreJournalValidator.parseStrict(from: prevBytes, expectedBackupId: backupId) {
                    case .failure:
                        throw LibraryStoreError.restoreJournalIdentityMismatch("Existing restore journal is corrupt; refusing to overwrite.")
                    case .success(let prev):
                        guard prev.runToken == runToken else {
                            throw LibraryStoreError.restoreJournalIdentityMismatch(
                                "Refused: restore journal identity (runToken) does not match; refusing to overwrite a newer journal."
                            )
                        }
                    }
                }

                if let hook = onBeforeRestoreJournalWrite { try hook() }
                try writeAtomicRegularFile(
                    dirFD: dirFD,
                    name: Self.restoreJournalFileName,
                    prefix: "restore-journal",
                    data: encoded
                )
                return normalized
            }
        }
    }

    /// Re-validates active restore journal identity `(backupId, runToken)` AND known boolean `originalMuteOutput`
    /// inside persistent `.index.lock` BEFORE every Mute OFF attempt/retry during "Restore Mute & Stop"!
    public func verifyRestoreJournal(
        backupId: String,
        runToken: String
    ) throws -> LibraryRestoreJournalVerifyResult {
        guard BackupManifestValidator.isValidBackupID(backupId) else {
            return LibraryRestoreJournalVerifyResult(ok: false, mismatch: true, error: "backupId is not a valid backup folder id.")
        }
        guard RestoreJournalValidator.isValidRunToken(runToken) else {
            return LibraryRestoreJournalVerifyResult(ok: false, mismatch: true, error: "runToken is required to verify a restore journal.")
        }
        return try withLock {
            try ensureLayoutLocked()
            let rootFD = try openRootDirectoryFD()
            defer { close(rootFD) }
            return try withFileLock(rootFD: rootFD) {
                let backupsFD = try openSubdirectoryFD(parentFD: rootFD, name: Self.backupsDirectoryName)
                defer { close(backupsFD) }

                let scanned = try scanRestoreJournalsLocked(backupsFD: backupsFD)
                guard let active = scanned.journals.first else {
                    return LibraryRestoreJournalVerifyResult(
                        ok: false,
                        mismatch: true,
                        notFound: true,
                        error: "No active restore journal exists on disk; no Mute write was sent."
                    )
                }
                guard active.backupId == backupId && active.runToken == runToken else {
                    return LibraryRestoreJournalVerifyResult(
                        ok: false,
                        mismatch: true,
                        journal: active,
                        error: "Refused: a newer or different restore journal is active on disk; no Mute write was sent."
                    )
                }
                guard active.originalMuteOutput != nil else {
                    return LibraryRestoreJournalVerifyResult(
                        ok: false,
                        unknownMute: true,
                        journal: active,
                        error: "Refused: original Mute Guitar Output state in the restore journal is unknown; no Mute write was sent."
                    )
                }
                return LibraryRestoreJournalVerifyResult(ok: true, journal: active)
            }
        }
    }

    /// Identity-checked removal of `backups/<backupId>/restore-journal.json` inside persistent `.index.lock`.
    /// Refuses clearing if `(backupId, runToken)` does not match or if the file is a symlink/corrupt.
    @discardableResult
    public func clearRestoreJournal(backupId: String, runToken: String) throws -> Bool {
        guard BackupManifestValidator.isValidBackupID(backupId) else {
            throw LibraryStoreError.invalidBackupID(backupId)
        }
        guard RestoreJournalValidator.isValidRunToken(runToken) else {
            throw LibraryStoreError.invalidRestoreJournal("runToken is required to clear a restore journal.")
        }
        return try withLock {
            try ensureLayoutLocked()
            let rootFD = try openRootDirectoryFD()
            defer { close(rootFD) }
            return try withFileLock(rootFD: rootFD) {
                let backupsFD = try openSubdirectoryFD(parentFD: rootFD, name: Self.backupsDirectoryName)
                defer { close(backupsFD) }

                let dirFD = try openExistingSubdirectoryFD(
                    parentFD: backupsFD,
                    name: backupId,
                    displayPath: "\(Self.backupsDirectoryName)/\(backupId)"
                )
                defer { close(dirFD) }

                let relPath = "\(Self.backupsDirectoryName)/\(backupId)/\(Self.restoreJournalFileName)"
                var jst = stat()
                if fstatat(dirFD, Self.restoreJournalFileName, &jst, AT_SYMLINK_NOFOLLOW) != 0 {
                    let e = errno
                    if e == ENOENT { return false }
                    throw LibraryStoreError.ioError("Failed to inspect restore-journal.json: \(Self.errnoMessage(e))")
                }
                try Self.ensureRegularStat(jst, displayPath: relPath)
                let (bytes, _) = try readConfinedRegularFile(
                    dirFD: dirFD,
                    name: Self.restoreJournalFileName,
                    maxBytes: Self.maxManifestBytes,
                    displayPath: relPath
                )
                switch RestoreJournalValidator.parseStrict(from: bytes, expectedBackupId: backupId) {
                case .failure:
                    throw LibraryStoreError.restoreJournalIdentityMismatch("Restore journal is corrupt; refusing identity-mismatched clear.")
                case .success(let parsed):
                    guard parsed.backupId == backupId && parsed.runToken == runToken else {
                        throw LibraryStoreError.restoreJournalIdentityMismatch(
                            "Refused: restore journal identity (backupId/runToken) does not match; preserving newer restore journal."
                        )
                    }
                }
                if let hook = onBeforeRestoreJournalClear { try hook() }
                try unlinkConfinedRegularFileIfPresent(
                    dirFD: dirFD,
                    name: Self.restoreJournalFileName,
                    displayPath: relPath
                )
                return true
            }
        }
    }

    /// Looks up and validates a cached local IR WAV inside `irs/<md5>.wav` under `.index.lock`.
    /// Requires regular file (no symlink), size <= 1 MB (`IRTransfer.maxBytes`), exact MD5 match,
    /// AND full RIFF/WAVE chunk validation via `WAVCheck.check`.
    public func readVerifiedLocalIR(md5: String? = nil, name: String? = nil) throws -> LibraryVerifiedLocalIR? {
        try withLock {
            try ensureLayoutLocked()
            let rootFD = try openRootDirectoryFD()
            defer { close(rootFD) }
            return try withFileLock(rootFD: rootFD) {
                var targetMd5 = RestorePlan.normalizeMD5(md5)
                let suggestedName = name?.trimmingCharacters(in: .whitespacesAndNewlines)

                if targetMd5 == nil, let suggestedName, !suggestedName.isEmpty {
                    let index = try loadOrRebuildIndexAlreadyFileLocked(rootFD: rootFD)
                    let want = suggestedName.lowercased()
                    for entry in index.entries.values {
                        guard let irMd5 = RestorePlan.normalizeMD5(entry.irMd5),
                              let cabName = entry.summary.cabName?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                              cabName == want else { continue }
                        targetMd5 = irMd5
                        break
                    }
                }
                guard let resolvedMd5 = targetMd5 else { return nil }

                let irsFD = try openSubdirectoryFD(parentFD: rootFD, name: Self.irsDirectoryName)
                defer { close(irsFD) }

                let fileName = "\(resolvedMd5).wav"
                let relPath = "\(Self.irsDirectoryName)/\(fileName)"
                var st = stat()
                if fstatat(irsFD, fileName, &st, AT_SYMLINK_NOFOLLOW) != 0 {
                    let e = errno
                    if e == ENOENT { return nil }
                    throw LibraryStoreError.ioError("Could not inspect cached IR WAV \(relPath): \(Self.errnoMessage(e))")
                }
                try Self.ensureRegularStat(st, displayPath: relPath)
                let (data, _) = try readConfinedRegularFile(
                    dirFD: irsFD,
                    name: fileName,
                    maxBytes: IRTransfer.maxBytes,
                    displayPath: relPath
                )
                let bytes = [UInt8](data)
                let actualMd5 = Transfer.md5Hex(bytes)
                guard actualMd5 == resolvedMd5 else {
                    throw LibraryStoreError.integrityMismatch("Local IR WAV \(fileName) MD5 mismatch (expected \(resolvedMd5), got \(actualMd5)).")
                }
                let fmt = try Self.validateIrWav(data)
                let outFilename = IRTransfer.filename(for: suggestedName?.isEmpty == false ? suggestedName! : resolvedMd5)
                let info = RestoreLocalIRInfo(md5: resolvedMd5, filename: outFilename, bytes: data.count, format: fmt)
                return LibraryVerifiedLocalIR(info: info, wavBytes: data)
            }
        }
    }

    public func findVerifiedLocalIR(md5: String? = nil, name: String? = nil) -> RestoreLocalIRInfo? {
        try? readVerifiedLocalIR(md5: md5, name: name)?.info
    }

    /// Exports a plain-text restore report atomically to `destinationURL` without following symlinks.
    @discardableResult
    public func exportRestoreReport(text: String, to destinationURL: URL) throws -> Int {
        let data = Data(text.utf8)
        guard data.count <= RestorePlan.maxReportBytes else {
            throw LibraryStoreError.oversizeFile(bytes: data.count, limit: RestorePlan.maxReportBytes)
        }
        let parentURL = destinationURL.deletingLastPathComponent()
        let fileName = destinationURL.lastPathComponent
        guard !fileName.isEmpty, fileName != ".", fileName != "..", !fileName.contains("/") else {
            throw LibraryStoreError.invalidPath(destinationURL.path)
        }
        try FileManager.default.createDirectory(at: parentURL, withIntermediateDirectories: true)
        let dirFD = open(parentURL.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard dirFD >= 0 else {
            let e = errno
            if e == ELOOP { throw LibraryStoreError.symlinkRejected(parentURL.path) }
            throw LibraryStoreError.ioError("Failed to open destination directory: \(Self.errnoMessage(e))")
        }
        defer { close(dirFD) }

        var st = stat()
        if fstatat(dirFD, fileName, &st, AT_SYMLINK_NOFOLLOW) == 0 {
            try Self.ensureRegularStat(st, displayPath: destinationURL.path)
        } else if errno != ENOENT {
            throw LibraryStoreError.ioError("Failed to inspect destination file: \(Self.errnoMessage(errno))")
        }
        try writeAtomicRegularFile(dirFD: dirFD, name: fileName, prefix: "restore-report", data: data)
        return data.count
    }

    // MARK: - Internal locking & layout

    internal func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    internal func ensureLayoutLocked() throws {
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

    internal func openRootDirectoryFD() throws -> Int32 {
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

    internal func openSubdirectoryFD(parentFD: Int32, name: String) throws -> Int32 {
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

    internal func withFileLock<T>(rootFD: Int32, _ body: () throws -> T) throws -> T {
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

    internal func loadOrRebuildIndexLocked(rootFD: Int32) throws -> LibraryIndex {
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

    internal func loadOrRebuildIndexAlreadyFileLocked(rootFD: Int32) throws -> LibraryIndex {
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

    internal func listDirectoryEntryNames(dirFD: Int32) throws -> [String] {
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

    internal func readConfinedRegularFile(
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

    internal func writeTempFile(dirFD: Int32, prefix: String, data: Data) throws -> (String, Int64) {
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

    internal func writeNewRegularFileNoOverwrite(dirFD: Int32, name: String, data: Data) throws -> Int64 {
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

    internal func encodeIndex(_ index: LibraryIndex) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        var data = try encoder.encode(index)
        data.append(0x0A)
        return data
    }

    internal func writeIndexAtomically(rootFD: Int32, index: LibraryIndex) throws {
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

    // MARK: - Backup POSIX & validation helpers

    internal func allocateBackupDirectory(backupsFD: Int32, startedAt: Date) throws -> (String, Int32) {
        let base = BackupManifestValidator.formatBackupID(date: startedAt)
        for i in 0...99 {
            let candidate = i == 0 ? base : "\(base)-\(String(format: "%02d", i))"
            guard BackupManifestValidator.isValidBackupID(candidate) else { continue }
            if mkdirat(backupsFD, candidate, 0o755) == 0 {
                let fd = openat(backupsFD, candidate, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
                if fd < 0 {
                    let e = errno
                    if e == ELOOP { throw LibraryStoreError.symlinkRejected("\(Self.backupsDirectoryName)/\(candidate)") }
                    throw LibraryStoreError.ioError("Failed to open created backup directory \(candidate): \(Self.errnoMessage(e))")
                }
                return (candidate, fd)
            }
            let e = errno
            if e == EEXIST { continue }
            throw LibraryStoreError.ioError("Failed to create backup directory \(candidate): \(Self.errnoMessage(e))")
        }
        throw LibraryStoreError.ioError("Could not allocate a unique backup folder name.")
    }

    internal func openExistingSubdirectoryFD(parentFD: Int32, name: String, displayPath: String) throws -> Int32 {
        try Self.validateSingleComponent(name)
        var st = stat()
        if fstatat(parentFD, name, &st, AT_SYMLINK_NOFOLLOW) != 0 {
            let e = errno
            if e == ENOENT { throw LibraryStoreError.backupNotFound(name) }
            throw LibraryStoreError.ioError("Failed to inspect \(displayPath): \(Self.errnoMessage(e))")
        }
        let kind = st.st_mode & S_IFMT
        if kind == S_IFLNK { throw LibraryStoreError.symlinkRejected(displayPath) }
        if kind != S_IFDIR { throw LibraryStoreError.nonRegularFile(displayPath) }

        let fd = openat(parentFD, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        if fd < 0 {
            let e = errno
            if e == ELOOP { throw LibraryStoreError.symlinkRejected(displayPath) }
            if e == ENOTDIR { throw LibraryStoreError.nonRegularFile(displayPath) }
            throw LibraryStoreError.ioError("Failed to open \(displayPath): \(Self.errnoMessage(e))")
        }
        return fd
    }

    internal func readValidatedExistingManifestIfPresent(backupDirFD: Int32, backupId: String) throws -> BackupManifest? {
        let display = "\(Self.backupsDirectoryName)/\(backupId)/\(Self.manifestFileName)"
        var st = stat()
        if fstatat(backupDirFD, Self.manifestFileName, &st, AT_SYMLINK_NOFOLLOW) != 0 {
            let e = errno
            if e == ENOENT { return nil }
            throw LibraryStoreError.ioError("Failed to inspect \(display): \(Self.errnoMessage(e))")
        }
        try Self.ensureRegularStat(st, displayPath: display)
        let (bytes, _) = try readConfinedRegularFile(
            dirFD: backupDirFD,
            name: Self.manifestFileName,
            maxBytes: Self.maxManifestBytes,
            displayPath: display
        )
        let parsed: JSONValue
        do {
            parsed = try JSONValue.parse(bytes)
        } catch {
            throw LibraryStoreError.invalidManifest("\(display) is corrupt JSON; refusing to use or overwrite it.")
        }
        guard let manifest = BackupManifestValidator.parseExistingManifest(parsed, expectedBackupID: backupId, now: clock()) else {
            throw LibraryStoreError.invalidManifest("\(display) failed shape validation; refusing to use or overwrite it.")
        }
        return manifest
    }

    internal func writeAtomicRegularFile(dirFD: Int32, name: String, prefix: String, data: Data) throws {
        try Self.validateSingleComponent(name)
        var st = stat()
        if fstatat(dirFD, name, &st, AT_SYMLINK_NOFOLLOW) == 0 {
            try Self.ensureRegularStat(st, displayPath: name)
        } else if errno != ENOENT {
            throw LibraryStoreError.ioError("Failed to inspect \(name): \(Self.errnoMessage(errno))")
        }
        let (tmpName, _) = try writeTempFile(dirFD: dirFD, prefix: prefix, data: data)
        if renameat(dirFD, tmpName, dirFD, name) != 0 {
            unlinkat(dirFD, tmpName, 0)
            throw LibraryStoreError.ioError("Failed to replace \(name): \(Self.errnoMessage(errno))")
        }
    }

    /// Reads `backups/interrupted-backup.json` if present and valid (rejects symlink/non-regular file).
    private func readExistingInterruptedMarkerIfPresent(backupsFD: Int32) throws -> BackupInterruptedMarker? {
        let display = "\(Self.backupsDirectoryName)/\(Self.interruptedBackupFileName)"
        var st = stat()
        if fstatat(backupsFD, Self.interruptedBackupFileName, &st, AT_SYMLINK_NOFOLLOW) != 0 {
            let e = errno
            if e == ENOENT { return nil }
            throw LibraryStoreError.ioError("Failed to inspect \(display): \(Self.errnoMessage(e))")
        }
        try Self.ensureRegularStat(st, displayPath: display)
        let (bytes, _) = try readConfinedRegularFile(
            dirFD: backupsFD,
            name: Self.interruptedBackupFileName,
            maxBytes: Self.maxManifestBytes,
            displayPath: display
        )
        guard let parsed = try? JSONValue.parse(bytes) else { return nil }
        return BackupManifestValidator.sanitizeInterruptedMarker(from: parsed, now: clock())
    }

    /// Stages and fsyncs BOTH `backup.nano-backup.json` and `manifest.json` temp files before renaming either,
    /// creating a hard-link rollback of any existing `backup.nano-backup.json`. If the second rename (`manifest.json`)
    /// fails, rolls back `backup.nano-backup.json` so disk state and recorded SHA-256 remain strictly consistent!
    private func writePairedBackupAndManifestAtomically(
        dirFD: Int32,
        backupData: Data,
        manifestData: Data
    ) throws {
        var existingBackupStat = stat()
        let hadPreviousBackup: Bool
        if fstatat(dirFD, Self.backupFileName, &existingBackupStat, AT_SYMLINK_NOFOLLOW) == 0 {
            try Self.ensureRegularStat(existingBackupStat, displayPath: Self.backupFileName)
            hadPreviousBackup = true
        } else if errno == ENOENT {
            hadPreviousBackup = false
        } else {
            throw LibraryStoreError.ioError("Failed to inspect \(Self.backupFileName): \(Self.errnoMessage(errno))")
        }

        var existingManifestStat = stat()
        if fstatat(dirFD, Self.manifestFileName, &existingManifestStat, AT_SYMLINK_NOFOLLOW) == 0 {
            try Self.ensureRegularStat(existingManifestStat, displayPath: Self.manifestFileName)
        } else if errno != ENOENT {
            throw LibraryStoreError.ioError("Failed to inspect \(Self.manifestFileName): \(Self.errnoMessage(errno))")
        }

        // 1. Stage + fsync BOTH temp files BEFORE mutating either live file.
        let (tmpBackup, _) = try writeTempFile(dirFD: dirFD, prefix: "backup", data: backupData)
        var tmpBackupAlive = true
        defer { if tmpBackupAlive { unlinkat(dirFD, tmpBackup, 0) } }

        let (tmpManifest, _) = try writeTempFile(dirFD: dirFD, prefix: "manifest", data: manifestData)
        var tmpManifestAlive = true
        defer { if tmpManifestAlive { unlinkat(dirFD, tmpManifest, 0) } }

        // 2. Snapshot previous backup file via same-directory hard link for instant rollback.
        var rollbackName: String? = nil
        if hadPreviousBackup {
            let candidate = ".backup-rollback.\(Self.randomHex(byteCount: 6)).tmp"
            if linkat(dirFD, Self.backupFileName, dirFD, candidate, 0) != 0 {
                throw LibraryStoreError.ioError("Failed to snapshot previous \(Self.backupFileName) for rollback: \(Self.errnoMessage(errno))")
            }
            rollbackName = candidate
        }
        var backupReplaced = false
        defer {
            // Round-2 P1 (5): ONLY unlink the rollback hard link if Step 3 never replaced `backup.nano-backup.json`!
            // If Step 3 replaced `backup.nano-backup.json` and Step 4 + rollback BOTH failed, `rollbackName` is the
            // ONLY surviving directory entry pointing to the old valid backup inode — NEVER delete it!
            if !backupReplaced, let rb = rollbackName {
                unlinkat(dirFD, rb, 0)
            }
        }

        // 3. First rename: commit backup.nano-backup.json
        if renameat(dirFD, tmpBackup, dirFD, Self.backupFileName) != 0 {
            throw LibraryStoreError.ioError("Failed to replace \(Self.backupFileName): \(Self.errnoMessage(errno))")
        }
        tmpBackupAlive = false
        backupReplaced = true

        // 4. Second rename: commit manifest.json (roll back backup.nano-backup.json on ANY failure!)
        do {
            if let hook = onBeforeBackupManifestRename { try hook() }
            if renameat(dirFD, tmpManifest, dirFD, Self.manifestFileName) != 0 {
                throw LibraryStoreError.ioError("Failed to replace \(Self.manifestFileName): \(Self.errnoMessage(errno))")
            }
            tmpManifestAlive = false
            // Both renames succeeded — now safe to unlink the rollback link.
            if let rb = rollbackName {
                _ = unlinkat(dirFD, rb, 0)
                rollbackName = nil
            }
        } catch {
            // Roll back backup.nano-backup.json so on-disk bytes and manifest.backupSha256 NEVER diverge!
            if let rb = rollbackName {
                let hookOk: Bool
                if let hook = onBeforeBackupRollbackRename {
                    hookOk = (try? hook()) != nil
                } else {
                    hookOk = true
                }
                if hookOk && renameat(dirFD, rb, dirFD, Self.backupFileName) == 0 {
                    rollbackName = nil
                }
                // On failed rollback, deliberately leave `rb` intact on disk so the old valid backup is preserved!
            } else {
                _ = unlinkat(dirFD, Self.backupFileName, 0)
            }
            throw error
        }
    }

    private func unlinkConfinedRegularFileIfPresent(dirFD: Int32, name: String, displayPath: String) throws {
        try Self.validateSingleComponent(name)
        var st = stat()
        if fstatat(dirFD, name, &st, AT_SYMLINK_NOFOLLOW) != 0 {
            let e = errno
            if e == ENOENT { return }
            throw LibraryStoreError.ioError("Failed to inspect \(displayPath): \(Self.errnoMessage(e))")
        }
        try Self.ensureRegularStat(st, displayPath: displayPath)
        if unlinkat(dirFD, name, 0) != 0 {
            let e = errno
            if e != ENOENT {
                throw LibraryStoreError.ioError("Failed to remove \(displayPath): \(Self.errnoMessage(e))")
            }
        }
    }

    internal func encodeJSONModel<T: Encodable>(_ model: T, maxBytes: Int) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        var data = try encoder.encode(model)
        data.append(0x0A)
        guard data.count <= maxBytes else {
            throw LibraryStoreError.oversizeFile(bytes: data.count, limit: maxBytes)
        }
        return data
    }

    private func validateEncodedMetadataSafety(_ data: Data) throws {
        let parsed = try JSONValue.parse(data)
        try Self.inspectValueForForbiddenContent(parsed, path: "")
    }

    /// What to write for a checked `document` read from `bytes`: both as they are when it says the current format version,
    /// else the same document in that version.
    private static func inCurrentVersion(_ document: JSONValue, bytes: Data, maxBytes: Int) throws -> (JSONValue, Data) {
        if document["formatVersion"]?.stringValue == NanoPresetChecker.version { return (document, bytes) }
        let current = NanoPresetChecker.asCurrentVersion(document)
        let data = Data((current.pretty + "\n").utf8)
        guard data.count <= maxBytes else { throw LibraryStoreError.oversizeFile(bytes: data.count, limit: maxBytes) }
        return (current, data)
    }

    internal func validateBackupPayload(_ data: Data) throws -> PresetFormatCheckResult {
        guard data.count <= Self.maxBackupBytes else {
            throw LibraryStoreError.oversizeFile(bytes: data.count, limit: Self.maxBackupBytes)
        }
        let checked = checker.check(data)
        if !checked.ok {
            if checked.kind == .preset {
                throw LibraryStoreError.notABackup(.preset)
            }
            throw LibraryStoreError.invalidBackup(checked.errors)
        }
        guard checked.kind == .backup, let root = checked.data else {
            throw LibraryStoreError.notABackup(checked.kind)
        }
        if let presets = root["presets"]?.arrayValue {
            for (idx, item) in presets.enumerated() {
                if let wavFile = item["preset"]?["cab"]?["wav"]?["file"]?.stringValue {
                    let parts = wavFile.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
                    if parts.contains(".") || parts.contains("..") || wavFile.hasPrefix("/") {
                        throw LibraryStoreError.invalidPath("presets[\(idx)].preset.cab.wav.file: \(wavFile)")
                    }
                }
            }
        }
        try Self.inspectValueForForbiddenContent(root, path: "")
        let unknownFields = checked.warnings.filter { $0.code == "field.unknown" }
        if !unknownFields.isEmpty {
            let paths = unknownFields.map(\.path).joined(separator: ", ")
            throw LibraryStoreError.invalidMetadata("Backup JSON contains unknown extra field(s) (\(paths)).")
        }
        return checked
    }

    internal static func ensureRegularStat(_ st: stat, displayPath: String) throws {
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

    internal static func errnoMessage(_ code: Int32) -> String {
        String(cString: strerror(code))
    }

    // MARK: - Path & safety validation

    internal static func validateSingleComponent(_ name: String) throws {
        if name.isEmpty || name == "." || name == ".." || name.hasPrefix(".") {
            throw LibraryStoreError.invalidPath(name)
        }
        if name.contains("/") || name.contains("\\") || name.contains("\0") {
            throw LibraryStoreError.invalidPath(name)
        }
    }

    internal static func validatePresetRelativePath(_ rel: String) throws -> String {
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

    /// Validates a RIFF/WAVE IR buffer strictly: size bounds, consistent RIFF chunk length,
    /// `fmt ` / `data` chunk structure (PCM 16/24/32-bit or IEEE float 32/64-bit, 1–2 ch, 8–192 kHz,
    /// non-empty data), and whole sample-frame alignment. Rejects non-audio payloads even if MD5 matches!
    public static func validateIrWav(_ data: Data) throws -> WAVFormat {
        guard data.count >= 44 else {
            throw LibraryStoreError.invalidMetadata("IR file is not a valid RIFF/WAVE (.wav) file.")
        }
        guard data.count <= maxWavBytes else {
            throw LibraryStoreError.oversizeFile(bytes: data.count, limit: maxWavBytes)
        }
        let bytes = [UInt8](data)
        guard Array(bytes[0..<4]) == Array("RIFF".utf8),
              Array(bytes[8..<12]) == Array("WAVE".utf8) else {
            throw LibraryStoreError.invalidMetadata("IR file is not a valid RIFF/WAVE (.wav) file.")
        }
        let riffSize = Int(LE.u32(bytes, 4))
        guard riffSize >= 36, 8 + riffSize <= bytes.count, bytes.count - (8 + riffSize) <= 1 else {
            throw LibraryStoreError.invalidMetadata("IR WAV header size does not match file length.")
        }
        let bounded = Array(bytes[0..<(8 + riffSize)])
        let info: WAVFormat
        do {
            info = try WAVCheck.check(bounded)
        } catch let err as IRError {
            throw LibraryStoreError.invalidMetadata(err.message)
        } catch {
            throw LibraryStoreError.invalidMetadata("IR WAV chunk validation failed.")
        }
        let frameBytes = info.channels * (info.bits / 8)
        guard frameBytes > 0, (info.dataBytes % frameBytes) == 0 else {
            throw LibraryStoreError.invalidMetadata("IR WAV audio data is not aligned to whole sample frames.")
        }
        return info
    }

    /// Returns true if a valid local RIFF/WAVE IR cache file exists for `md5` inside `irs/`
    /// with valid chunk structure and matching MD5 digest.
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
                maxBytes: Self.maxWavBytes,
                displayPath: "\(Self.irsDirectoryName)/\(raw).wav"
            )
            _ = try Self.validateIrWav(data)
            return Transfer.md5Hex([UInt8](data)) == raw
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

    internal static func validatePresetContentSafety(_ root: JSONValue, warnings: [PresetFormatFinding] = []) throws {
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

    internal static func validatedFolder(_ raw: String?) throws -> String? {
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

    internal static func extractSummary(from root: JSONValue) -> LibraryEntrySummary {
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

    internal static func slugify(_ name: String) -> String {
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

    internal func generateUniqueID(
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

    internal static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    internal static func formatISO8601(_ date: Date) -> String {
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
