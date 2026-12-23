// Phase C local library operations (item 332):
//   - Offline browse (all entries + folders + verified local IR cache flags)
//   - Folder CRUD (create, rename, delete keeping presets in All Presets)
//   - Duplicate preset (re-verifies sha256, no-overwrite linkat, preserves metadata)
//   - Backup inspection + strict verified-digest extraction (single & Extract All) + backup export
//   - Non-destructive preset JSON export with opt-in IR WAV (OFF by default, never clobbers sibling WAVs)
//   - Batch drag-and-drop & file-picker import with capture-file guard (.cns/.nam/.bin/.aidata),
//     referenced-only sibling WAV reading, shared WAV deduplication, 32 MiB cumulative WAV cap,
//     and strict RIFF/WAVE chunk validation.
//
// All library mutations execute under the persistent `.index.lock` OS flock.

import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// MARK: - Phase C Result & Input Types

public struct LibraryFolderCreateResult: Equatable, Sendable {
    public let name: String
    public let existed: Bool
    public let folders: [String]
}

public struct LibraryFolderRenameResult: Equatable, Sendable {
    public let oldName: String
    public let newName: String
    public let updatedCount: Int
    public let folders: [String]
}

public struct LibraryFolderDeleteResult: Equatable, Sendable {
    public let name: String
    public let clearedCount: Int
    public let folders: [String]
}

public struct LibraryDuplicateResult: Equatable, Sendable {
    public let id: String
    public let name: String
    public let item: LibraryBrowseItem
    /// What the check said about the original, e.g. `format.newer` (the copy itself says the current version).
    public let warnings: [PresetFormatFinding]
}

public struct LibraryBackupInspection: Equatable, Sendable {
    public let backupId: String
    public let backup: JSONValue?
    public let manifest: BackupManifest?
    public let manifestValid: Bool
    public let manifestError: String?
    public let digestVerified: Bool
    public let warnings: [PresetFormatFinding]
}

public enum LibraryBackupImportMode: String, Equatable, Sendable {
    case addBackup = "add-backup"
    case extractPresets = "extract-presets"
}

public struct LibraryBackupImportResult: Equatable, Sendable {
    public let mode: LibraryBackupImportMode
    public let backupId: String?
    public let counts: BackupCounts?
    public let manifest: BackupManifest?
    public let extractedCount: Int
    public let rejectedCount: Int
    public let extractedIds: [String]
    /// What the check said about the backup as it came, e.g. `format.newer`.
    public let warnings: [PresetFormatFinding]
}

public struct LibraryBackupExtractAllResult: Equatable, Sendable {
    public let backupId: String
    public let extractedCount: Int
    public let rejectedCount: Int
    public let extractedIds: [String]
    public let warnings: [PresetFormatFinding]
}

public struct LibraryBackupExportResult: Equatable, Sendable {
    public let fileName: String
    public let bytes: Int
}

public struct LibraryPresetExportResult: Equatable, Sendable {
    public let fileName: String
    public let includedIrWav: Bool
    public let irWavFile: String?
}

public struct LibraryImportIRRef: Equatable, Sendable {
    public var relPath: String
    public var assetKey: String?
    public var inlineBytes: Data?
    public var tooLarge: Bool
    public var error: String?

    public init(
        relPath: String,
        assetKey: String? = nil,
        inlineBytes: Data? = nil,
        tooLarge: Bool = false,
        error: String? = nil
    ) {
        self.relPath = relPath
        self.assetKey = assetKey
        self.inlineBytes = inlineBytes
        self.tooLarge = tooLarge
        self.error = error
    }
}

public struct LibraryImportPayload: Equatable, Sendable {
    public var name: String
    public var bytes: Data
    public var tooLarge: Bool
    public var preRejectedCode: String?
    public var preRejectedError: String?
    public var irRefs: [LibraryImportIRRef]

    public init(
        name: String,
        bytes: Data = Data(),
        tooLarge: Bool = false,
        preRejectedCode: String? = nil,
        preRejectedError: String? = nil,
        irRefs: [LibraryImportIRRef] = []
    ) {
        self.name = name
        self.bytes = bytes
        self.tooLarge = tooLarge
        self.preRejectedCode = preRejectedCode
        self.preRejectedError = preRejectedError
        self.irRefs = irRefs
    }
}

public struct LibraryImportItemResult: Equatable, Sendable, Identifiable {
    public enum Status: String, Equatable, Sendable {
        case imported
        case backup
        case rejected
    }

    public let id = UUID()
    public let name: String
    public let status: Status
    public let code: String
    public let presetId: String?
    public let presetName: String?
    public let hasLocalIr: Bool
    public let backupData: Data?
    public let backupPresetCount: Int
    public let backupComplete: Bool
    public let warnings: [String]
    public let error: String?

    public init(
        name: String,
        status: Status,
        code: String,
        presetId: String?,
        presetName: String?,
        hasLocalIr: Bool,
        backupData: Data?,
        backupPresetCount: Int,
        backupComplete: Bool,
        warnings: [String],
        error: String?
    ) {
        self.name = name
        self.status = status
        self.code = code
        self.presetId = presetId
        self.presetName = presetName
        self.hasLocalIr = hasLocalIr
        self.backupData = backupData
        self.backupPresetCount = backupPresetCount
        self.backupComplete = backupComplete
        self.warnings = warnings
        self.error = error
    }
}

public struct LibraryImportBatchResult: Equatable, Sendable {
    public let results: [LibraryImportItemResult]
    public let importedCount: Int
    public let backupCount: Int
    public let rejectedCount: Int
    public let truncatedCount: Int

    public init(
        results: [LibraryImportItemResult],
        importedCount: Int,
        backupCount: Int,
        rejectedCount: Int,
        truncatedCount: Int = 0
    ) {
        self.results = results
        self.importedCount = importedCount
        self.backupCount = backupCount
        self.rejectedCount = rejectedCount
        self.truncatedCount = truncatedCount
    }
}

// MARK: - LibraryStore Phase C Operations

extension LibraryStore {

    // MARK: - Offline Browse

    /// Returns all library presets and folders for offline UI browsing (verifying local IR cache flags).
    public func browsePresets() throws -> LibraryBrowseResult {
        try withLock {
            let rootFD = try openRootDirectoryFD()
            defer { close(rootFD) }
            let index = try loadOrRebuildIndexLocked(rootFD: rootFD)
            let cachedIrs = verifiedCachedIrMd5Set(rootFD: rootFD)
            let items = index.entries
                .sorted { a, b in
                    if a.value.updatedAt != b.value.updatedAt { return a.value.updatedAt > b.value.updatedAt }
                    return a.key < b.key
                }
                .map { id, entry in
                    let hasIr = entry.irMd5.map { cachedIrs.contains($0.lowercased()) } ?? false
                    return LibraryBrowseItem(id: id, entry: entry, hasLocalIr: hasIr)
                }
            return LibraryBrowseResult(folders: index.folders, presets: items)
        }
    }

    // MARK: - Folder CRUD (under persistent .index.lock)

    @discardableResult
    public func createFolder(_ name: String) throws -> LibraryFolderCreateResult {
        guard let clean = try Self.validatedFolder(name) else {
            throw LibraryStoreError.invalidMetadata("Folder name must be 1 to \(Self.maxFolderLength) characters.")
        }
        return try withLock {
            try ensureLayoutLocked()
            let rootFD = try openRootDirectoryFD()
            defer { close(rootFD) }
            return try withFileLock(rootFD: rootFD) {
                var index = try loadOrRebuildIndexAlreadyFileLocked(rootFD: rootFD)
                if let existing = index.folders.first(where: { $0.caseInsensitiveCompare(clean) == .orderedSame }) {
                    return LibraryFolderCreateResult(name: existing, existed: true, folders: index.folders)
                }
                index.folders.append(clean)
                index.folders.sort { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
                index.updatedAt = Self.formatISO8601(clock())
                try writeIndexAtomically(rootFD: rootFD, index: index)
                return LibraryFolderCreateResult(name: clean, existed: false, folders: index.folders)
            }
        }
    }

    @discardableResult
    public func renameFolder(from oldName: String, to newName: String) throws -> LibraryFolderRenameResult {
        guard let oldClean = try Self.validatedFolder(oldName),
              let newClean = try Self.validatedFolder(newName) else {
            throw LibraryStoreError.invalidMetadata("Folder names must be 1 to \(Self.maxFolderLength) characters.")
        }
        return try withLock {
            try ensureLayoutLocked()
            let rootFD = try openRootDirectoryFD()
            defer { close(rootFD) }
            return try withFileLock(rootFD: rootFD) {
                var index = try loadOrRebuildIndexAlreadyFileLocked(rootFD: rootFD)
                guard let idx = index.folders.firstIndex(where: { $0.caseInsensitiveCompare(oldClean) == .orderedSame }) else {
                    throw LibraryStoreError.invalidMetadata("Folder “\(oldClean)” was not found.")
                }
                let prevName = index.folders[idx]
                if let collision = index.folders.enumerated().first(where: { $0.offset != idx && $0.element.caseInsensitiveCompare(newClean) == .orderedSame })?.element {
                    throw LibraryStoreError.alreadyExists("A folder named “\(collision)” already exists.")
                }
                let nowStr = Self.formatISO8601(clock())
                index.folders[idx] = newClean
                index.folders.sort { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
                var updatedCount = 0
                for (id, var entry) in index.entries {
                    if let f = entry.folder, f.caseInsensitiveCompare(prevName) == .orderedSame {
                        entry.folder = newClean
                        entry.updatedAt = nowStr
                        index.entries[id] = entry
                        updatedCount += 1
                    }
                }
                index.updatedAt = nowStr
                try writeIndexAtomically(rootFD: rootFD, index: index)
                return LibraryFolderRenameResult(
                    oldName: prevName,
                    newName: newClean,
                    updatedCount: updatedCount,
                    folders: index.folders
                )
            }
        }
    }

    @discardableResult
    public func deleteFolder(_ name: String) throws -> LibraryFolderDeleteResult {
        guard let clean = try Self.validatedFolder(name) else {
            throw LibraryStoreError.invalidMetadata("Folder name is required.")
        }
        return try withLock {
            try ensureLayoutLocked()
            let rootFD = try openRootDirectoryFD()
            defer { close(rootFD) }
            return try withFileLock(rootFD: rootFD) {
                var index = try loadOrRebuildIndexAlreadyFileLocked(rootFD: rootFD)
                guard let idx = index.folders.firstIndex(where: { $0.caseInsensitiveCompare(clean) == .orderedSame }) else {
                    throw LibraryStoreError.invalidMetadata("Folder “\(clean)” was not found.")
                }
                let removed = index.folders.remove(at: idx)
                let nowStr = Self.formatISO8601(clock())
                var clearedCount = 0
                for (id, var entry) in index.entries {
                    if let f = entry.folder, f.caseInsensitiveCompare(removed) == .orderedSame {
                        entry.folder = nil
                        entry.updatedAt = nowStr
                        index.entries[id] = entry
                        clearedCount += 1
                    }
                }
                index.updatedAt = nowStr
                try writeIndexAtomically(rootFD: rootFD, index: index)
                return LibraryFolderDeleteResult(name: removed, clearedCount: clearedCount, folders: index.folders)
            }
        }
    }

    // MARK: - Duplicate Preset

    @discardableResult
    public func duplicatePreset(id: String) throws -> LibraryDuplicateResult {
        guard Self.isValidPresetID(id) else {
            throw LibraryStoreError.invalidPresetID(id)
        }
        return try withLock {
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

                let (rawBytes, _) = try readConfinedRegularFile(
                    dirFD: presetsFD,
                    name: fileName,
                    maxBytes: Self.maxPresetBytes,
                    displayPath: entry.file
                )
                guard Self.sha256Hex(rawBytes) == entry.sha256 else {
                    throw LibraryStoreError.integrityMismatch(id)
                }
                let checked = checker.check(rawBytes)
                guard checked.ok, checked.kind == .preset, var rootObj = checked.data else {
                    throw LibraryStoreError.invalidPreset(checked.errors)
                }
                try Self.validatePresetContentSafety(rootObj, warnings: checked.warnings)

                let baseName = (rootObj["preset"]?["name"]?.stringValue ?? "Preset").trimmingCharacters(in: .whitespacesAndNewlines)
                let suffix = " Copy"
                let trimmedBase = Self.trimUTF8(baseName, maxBytes: 64 - suffix.utf8.count).trimmingCharacters(in: .whitespacesAndNewlines)
                let copyName = (trimmedBase.isEmpty ? "Preset" : trimmedBase) + suffix

                if case .object(var r) = rootObj, case .object(var p) = r["preset"] {
                    p["name"] = .string(copyName)
                    r["preset"] = .object(p)
                    rootObj = .object(r)
                }
                let copyData = Data((NanoPresetChecker.asCurrentVersion(rootObj).pretty + "\n").utf8)
                guard copyData.count <= Self.maxPresetBytes else {
                    throw LibraryStoreError.oversizeFile(bytes: copyData.count, limit: Self.maxPresetBytes)
                }
                let recheck = checker.check(copyData)
                guard recheck.ok, recheck.kind == .preset, let validCopy = recheck.data else {
                    throw LibraryStoreError.invalidPreset(recheck.errors)
                }
                try Self.validatePresetContentSafety(validCopy, warnings: recheck.warnings)

                let existingFileNames = Set(try listDirectoryEntryNames(dirFD: presetsFD))
                let (newId, short8) = generateUniqueID(existingIDs: Set(index.entries.keys), existingFileNames: existingFileNames)
                let newFileName = "\(Self.slugify(copyName))-\(short8)\(Self.presetFileSuffix)"
                let mtimeMs = try writeNewRegularFileNoOverwrite(dirFD: presetsFD, name: newFileName, data: copyData)

                let nowStr = Self.formatISO8601(clock())
                let newEntry = LibraryIndexEntry(
                    file: "\(Self.presetsDirectoryName)/\(newFileName)",
                    sha256: Self.sha256Hex(copyData),
                    mtimeMs: mtimeMs,
                    name: copyName,
                    tags: entry.tags,
                    folder: entry.folder,
                    favorite: false,
                    notes: entry.notes,
                    irMd5: entry.irMd5,
                    addedAt: nowStr,
                    updatedAt: nowStr,
                    summary: Self.extractSummary(from: validCopy)
                )
                index.entries[newId] = newEntry
                index.updatedAt = nowStr
                do {
                    try writeIndexAtomically(rootFD: rootFD, index: index)
                } catch {
                    unlinkat(presetsFD, newFileName, 0)
                    throw error
                }
                let cachedIrs = verifiedCachedIrMd5Set(rootFD: rootFD)
                let hasIr = newEntry.irMd5.map { cachedIrs.contains($0.lowercased()) } ?? false
                return LibraryDuplicateResult(
                    id: newId,
                    name: copyName,
                    item: LibraryBrowseItem(id: newId, entry: newEntry, hasLocalIr: hasIr),
                    warnings: checked.warnings
                )
            }
        }
    }

    // MARK: - Backup Inspection, Verified Extraction & Export

    /// Inspects a stored backup folder for the Backup Inspector UI without bypassing integrity flags.
    /// Rejects symlinked manifests; marks `manifestValid = false` and `digestVerified = false` when
    /// manifest is missing, malformed, has a malformed digest, or is an `in_progress` backup with null digest.
    public func inspectBackup(backupId: String) throws -> LibraryBackupInspection {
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

                // Refuse symlinked or non-regular manifest.json explicitly.
                let manifestDisplay = "\(Self.backupsDirectoryName)/\(backupId)/\(Self.manifestFileName)"
                var mst = stat()
                var manifest: BackupManifest? = nil
                var manifestValid = false
                var manifestError: String? = nil

                if fstatat(dirFD, Self.manifestFileName, &mst, AT_SYMLINK_NOFOLLOW) == 0 {
                    try Self.ensureRegularStat(mst, displayPath: manifestDisplay)
                    do {
                        manifest = try readValidatedExistingManifestIfPresent(backupDirFD: dirFD, backupId: backupId)
                        manifestValid = (manifest != nil)
                    } catch {
                        manifestValid = false
                        manifestError = error.localizedDescription
                    }
                } else if errno == ENOENT {
                    manifestValid = false
                    manifestError = "manifest.json is missing; sha256 integrity cannot be verified."
                } else {
                    throw LibraryStoreError.ioError("Failed to inspect \(manifestDisplay): \(Self.errnoMessage(errno))")
                }

                let relBackup = "\(Self.backupsDirectoryName)/\(backupId)/\(Self.backupFileName)"
                let (bytes, _) = try readConfinedRegularFile(
                    dirFD: dirFD,
                    name: Self.backupFileName,
                    maxBytes: Self.maxBackupBytes,
                    displayPath: relBackup
                )

                // Finalized backups without a valid backupSha256 are invalid.
                if let m = manifest, !m.inProgress, !BackupManifestValidator.isValidSHA256(m.backupSha256) {
                    manifest = nil
                    manifestValid = false
                    manifestError = "manifest.json is missing a valid backupSha256 digest; integrity cannot be verified."
                }

                var digestVerified = false
                if let m = manifest, let expected = m.backupSha256, BackupManifestValidator.isValidSHA256(expected) {
                    let actual = Self.sha256Hex(bytes)
                    guard actual == expected else {
                        throw LibraryStoreError.integrityMismatch(backupId)
                    }
                    digestVerified = true
                }

                let checked = try validateBackupPayload(bytes)
                var warnings = checked.warnings
                if !manifestValid, let err = manifestError {
                    warnings.append(PresetFormatFinding(code: "manifest.invalid", path: "manifest.json", message: err))
                } else if !digestVerified {
                    warnings.append(PresetFormatFinding(
                        code: "manifest.unverified",
                        path: "manifest.json",
                        message: "Backup has no verified sha256 digest (in-progress or missing manifest); extraction and export are blocked."
                    ))
                }
                return LibraryBackupInspection(
                    backupId: backupId,
                    backup: checked.data,
                    manifest: manifest,
                    manifestValid: manifestValid,
                    manifestError: manifestError,
                    digestVerified: digestVerified,
                    warnings: warnings
                )
            }
        }
    }

    /// Requires a valid manifest AND verified SHA-256 digest (fails closed on malformed digests,
    /// `manifestInvalid`, AND `in_progress` null-digest backups).
    private func requireVerifiedBackupRecord(backupId: String) throws -> LibraryBackupRecord {
        let record = try getBackup(backupId: backupId)
        guard let sha = record.manifest.backupSha256,
              BackupManifestValidator.isValidSHA256(sha),
              Self.sha256Hex(record.rawData) == sha else {
            throw LibraryStoreError.invalidManifest("Backup “\(backupId)” has no verified sha256 digest.")
        }
        return record
    }

    /// Extracts one non-empty preset slot (1...64) from a verified backup into the local library.
    /// Fails closed on malformed digests, invalid manifests, or `in_progress` null-digest backups.
    @discardableResult
    public func extractBackupPreset(backupId: String, presetNumber: Int, folder: String? = nil) throws -> LibrarySaveResult {
        guard (1...64).contains(presetNumber) else {
            throw LibraryStoreError.invalidMetadata("presetNumber must be an integer between 1 and 64.")
        }
        let record = try requireVerifiedBackupRecord(backupId: backupId)
        guard let slots = record.backup["presets"]?.arrayValue,
              let slot = slots.first(where: { $0["number"]?.intValue == presetNumber }),
              let presetObj = slot["preset"], presetObj != .null else {
            throw LibraryStoreError.entryNotFound("Preset \(presetNumber) in backup \(backupId)")
        }
        let wrapped = Self.wrapBackupSlotAsPresetDoc(backupDoc: record.backup, slotPreset: presetObj)
        let (clean, _) = Self.stripWav(from: wrapped)
        let saved = try savePreset(json: clean, metadata: LibraryPresetMetadata(folder: folder))
        // The version belongs to the backup, not to the preset taken out of it.
        let newer = record.warnings.filter { $0.code == "format.newer" }
        return LibrarySaveResult(id: saved.id, entry: saved.entry, warnings: newer + saved.warnings)
    }

    /// Extracts all non-empty presets from a verified backup into the local library.
    /// Fails closed on malformed digests, invalid manifests, or `in_progress` null-digest backups.
    @discardableResult
    public func extractBackupAll(backupId: String, folder: String? = nil) throws -> LibraryBackupExtractAllResult {
        let record = try requireVerifiedBackupRecord(backupId: backupId)
        let imported = try importBackup(data: record.rawData, mode: .extractPresets, folder: folder)
        return LibraryBackupExtractAllResult(
            backupId: backupId,
            extractedCount: imported.extractedCount,
            rejectedCount: imported.rejectedCount,
            extractedIds: imported.extractedIds,
            warnings: imported.warnings
        )
    }

    /// Exports `backup.nano-backup.json` ONLY (never `manifest.json`) after verifying SHA-256 integrity.
    /// Fails closed on malformed digests, invalid manifests, or `in_progress` null-digest backups.
    @discardableResult
    public func exportBackup(backupId: String, to targetURL: URL) throws -> LibraryBackupExportResult {
        let record = try requireVerifiedBackupRecord(backupId: backupId)
        try Self.ensureSafeExternalWriteTarget(targetURL)
        let outData = Data((NanoPresetChecker.asCurrentVersion(record.backup).pretty + "\n").utf8)
        guard outData.count <= Self.maxBackupBytes else {
            throw LibraryStoreError.oversizeFile(bytes: outData.count, limit: Self.maxBackupBytes)
        }
        try FileManager.default.createDirectory(at: targetURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let dirFD = try Self.openExternalDirectoryFD(targetURL.deletingLastPathComponent())
        defer { close(dirFD) }
        try writeAtomicRegularFile(dirFD: dirFD, name: targetURL.lastPathComponent, prefix: "backup-export", data: outData)
        return LibraryBackupExportResult(fileName: targetURL.lastPathComponent, bytes: outData.count)
    }

    /// Imports an external `.nano-backup.json` either into `backups/<ts>/` (`.addBackup`)
    /// or by extracting all non-empty presets into `presets/` (`.extractPresets`).
    @discardableResult
    public func importBackup(
        data: Data,
        mode: LibraryBackupImportMode,
        folder: String? = nil
    ) throws -> LibraryBackupImportResult {
        let checked = try validateBackupPayload(data)
        guard let givenDoc = checked.data else {
            throw LibraryStoreError.invalidBackup(checked.errors)
        }
        let validDoc = NanoPresetChecker.asCurrentVersion(givenDoc)

        if mode == .addBackup {
            return try withLock {
                try ensureLayoutLocked()
                let rootFD = try openRootDirectoryFD()
                defer { close(rootFD) }
                return try withFileLock(rootFD: rootFD) {
                    let backupsFD = try openSubdirectoryFD(parentFD: rootFD, name: Self.backupsDirectoryName)
                    defer { close(backupsFD) }

                    let startedIso = validDoc["origin"]?["exportedAt"]?.stringValue ?? Self.formatISO8601(clock())
                    let iso = ISO8601DateFormatter()
                    iso.formatOptions = [.withInternetDateTime]
                    let startedDate = iso.date(from: startedIso) ?? clock()

                    let (backupId, dirFD) = try allocateBackupDirectory(backupsFD: backupsFD, startedAt: startedDate)
                    defer { close(dirFD) }

                    var counts = BackupCounts()
                    for slot in validDoc["presets"]?.arrayValue ?? [] {
                        switch slot["status"]?.stringValue {
                        case "ok": counts.ok += 1
                        case "empty": counts.empty += 1
                        case "partial": counts.partial += 1
                        case "failed": counts.failed += 1
                        default: break
                        }
                    }
                    let complete = validDoc["complete"]?.boolValue == true
                    let outBuf = Data((validDoc.pretty + "\n").utf8)
                    let sha = Self.sha256Hex(outBuf)
                    let manifest = BackupManifestValidator.sanitizeManifest(
                        BackupManifest(
                            backupId: backupId,
                            state: complete ? .complete : .partial,
                            inProgress: false,
                            interrupted: false,
                            incomplete: !complete,
                            startedAt: startedIso,
                            finishedAt: startedIso,
                            counts: counts,
                            backupSha256: sha,
                            appVersion: validDoc["origin"]?["appVersion"]?.stringValue,
                            firmware: validDoc["origin"]?["firmware"]?.stringValue
                        ),
                        backupID: backupId,
                        now: clock()
                    )
                    let manifestData = try encodeJSONModel(manifest, maxBytes: Self.maxManifestBytes)
                    do {
                        _ = try writeNewRegularFileNoOverwrite(dirFD: dirFD, name: Self.backupFileName, data: outBuf)
                        try writeAtomicRegularFile(dirFD: dirFD, name: Self.manifestFileName, prefix: "manifest", data: manifestData)
                    } catch {
                        let backupPath = rootURL
                            .appendingPathComponent(Self.backupsDirectoryName, isDirectory: true)
                            .appendingPathComponent(backupId, isDirectory: true)
                        try? FileManager.default.removeItem(at: backupPath)
                        throw error
                    }
                    return LibraryBackupImportResult(
                        mode: .addBackup,
                        backupId: backupId,
                        counts: counts,
                        manifest: manifest,
                        extractedCount: 0,
                        rejectedCount: 0,
                        extractedIds: [],
                        warnings: checked.warnings
                    )
                }
            }
        }

        // .extractPresets
        let cleanFolder = try Self.validatedFolder(folder)
        let slots = (validDoc["presets"]?.arrayValue ?? []).filter { slot in
            let st = slot["status"]?.stringValue
            return (st == "ok" || st == "partial") && slot["preset"] != nil && slot["preset"] != .null
        }
        guard !slots.isEmpty else {
            throw LibraryStoreError.invalidMetadata("This backup contains no non-empty presets to extract.")
        }
        var payloads: [LibraryImportPayload] = []
        for slot in slots {
            guard let presetObj = slot["preset"] else { continue }
            let doc = Self.wrapBackupSlotAsPresetDoc(backupDoc: validDoc, slotPreset: presetObj)
            let name = doc["preset"]?["name"]?.stringValue ?? "preset-\(slot["number"]?.intValue ?? 0)"
            let bytes = Data((doc.pretty + "\n").utf8)
            payloads.append(LibraryImportPayload(name: "\(Self.slugify(name))\(Self.presetFileSuffix)", bytes: bytes))
        }
        let batch = try importPayloads(payloads, folder: cleanFolder)
        let ids = batch.results.compactMap { $0.status == .imported ? $0.presetId : nil }
        return LibraryBackupImportResult(
            mode: .extractPresets,
            backupId: nil,
            counts: nil,
            manifest: nil,
            extractedCount: batch.importedCount,
            rejectedCount: batch.rejectedCount,
            extractedIds: ids,
            warnings: checked.warnings
        )
    }

    // MARK: - Non-Destructive Export Preset JSON (opt-in IR WAV, OFF by default)

    /// Exports a library preset to `targetURL`.
    /// - `includeIrWav` defaults to `false` (and NEVER exports capture weights).
    /// - When `includeIrWav == true`: never clobbers an existing different sibling WAV in `<dir>/irs/`
    ///   (reuses identical MD5 files without rewriting, falls back to `<stem>-<md5_8>.wav`, writes newly
    ///   created WAVs with no-overwrite `linkat`, and unlinks any newly created WAV if writing the JSON fails!).
    @discardableResult
    public func exportPreset(
        id: String,
        to targetURL: URL,
        includeIrWav: Bool = false
    ) throws -> LibraryPresetExportResult {
        guard Self.isValidPresetID(id) else {
            throw LibraryStoreError.invalidPresetID(id)
        }
        try Self.ensureSafeExternalWriteTarget(targetURL)

        return try withLock {
            try ensureLayoutLocked()
            let rootFD = try openRootDirectoryFD()
            defer { close(rootFD) }
            return try withFileLock(rootFD: rootFD) {
                let index = try loadOrRebuildIndexAlreadyFileLocked(rootFD: rootFD)
                guard let entry = index.entries[id] else {
                    throw LibraryStoreError.entryNotFound(id)
                }
                let fileName = try Self.validatePresetRelativePath(entry.file)
                let presetsFD = try openSubdirectoryFD(parentFD: rootFD, name: Self.presetsDirectoryName)
                defer { close(presetsFD) }

                let (rawBytes, _) = try readConfinedRegularFile(
                    dirFD: presetsFD,
                    name: fileName,
                    maxBytes: Self.maxPresetBytes,
                    displayPath: entry.file
                )
                guard Self.sha256Hex(rawBytes) == entry.sha256 else {
                    throw LibraryStoreError.integrityMismatch(id)
                }
                let checked = checker.check(rawBytes)
                guard checked.ok, checked.kind == .preset, var doc = checked.data else {
                    throw LibraryStoreError.invalidPreset(checked.errors)
                }
                try Self.validatePresetContentSafety(doc, warnings: checked.warnings)

                var includedIrWav = false
                var irWavRelPath: String? = nil
                var irWavBytes: Data? = nil
                var irDstURL: URL? = nil
                var irAlreadyIdentical = false

                if includeIrWav {
                    guard let rawMd5 = entry.irMd5?.lowercased(), Self.isValidMD5(rawMd5) else {
                        throw LibraryStoreError.invalidMetadata("No cached local IR WAV is associated with this preset.")
                    }
                    let irsFD = try openSubdirectoryFD(parentFD: rootFD, name: Self.irsDirectoryName)
                    defer { close(irsFD) }
                    let (wavBytes, _) = try readConfinedRegularFile(
                        dirFD: irsFD,
                        name: "\(rawMd5).wav",
                        maxBytes: Self.maxWavBytes,
                        displayPath: "\(Self.irsDirectoryName)/\(rawMd5).wav"
                    )
                    _ = try Self.validateIrWav(wavBytes)
                    guard Transfer.md5Hex([UInt8](wavBytes)) == rawMd5 else {
                        throw LibraryStoreError.integrityMismatch("\(Self.irsDirectoryName)/\(rawMd5).wav")
                    }

                    let exportDir = targetURL.deletingLastPathComponent()
                    let exportIrsDir = exportDir.appendingPathComponent(Self.irsDirectoryName, isDirectory: true)
                    try Self.ensureSafeExternalDirectoryOrMissing(exportIrsDir)

                    let cabName = doc["preset"]?["cab"]?["name"]?.stringValue
                    let baseWavName = Self.sanitizeWavFilename(cabName?.isEmpty == false ? cabName! : entry.name)
                    let stem = baseWavName.replacingOccurrences(of: #"\.wav$"#, with: "", options: [.regularExpression, .caseInsensitive])
                    let candidates = [baseWavName, "\(stem)-\(rawMd5.prefix(8)).wav"]

                    var chosenName: String? = nil
                    var chosenURL: URL? = nil
                    for cand in candidates {
                        let candURL = exportIrsDir.appendingPathComponent(cand, isDirectory: false)
                        var st = stat()
                        if lstat(candURL.path, &st) == 0 {
                            try Self.ensureRegularStat(st, displayPath: "irs/\(cand)")
                            let existingFD = open(candURL.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
                            guard existingFD >= 0 else {
                                throw LibraryStoreError.ioError("Could not open existing irs/\(cand): \(Self.errnoMessage(errno))")
                            }
                            let existingData = Self.readBoundedFD(existingFD, maxBytes: Self.maxWavBytes)
                            close(existingFD)
                            if let existingData, Transfer.md5Hex([UInt8](existingData)) == rawMd5 {
                                chosenName = cand
                                chosenURL = candURL
                                irAlreadyIdentical = true
                                break
                            }
                            // Different content exists at this path — try collision-free suffix instead of clobbering!
                        } else if errno == ENOENT {
                            chosenName = cand
                            chosenURL = candURL
                            irAlreadyIdentical = false
                            break
                        } else {
                            throw LibraryStoreError.ioError("Could not inspect irs/\(cand): \(Self.errnoMessage(errno))")
                        }
                    }

                    guard let finalName = chosenName, let finalURL = chosenURL else {
                        throw LibraryStoreError.alreadyExists("Could not export IR WAV without overwriting an existing different file in irs/.")
                    }

                    if case .object(var root) = doc,
                       case .object(var presetObj) = root["preset"],
                       case .object(var cabObj) = presetObj["cab"] {
                        cabObj["wav"] = .object([
                            "file": .string("irs/\(finalName)"),
                            "md5": .string(rawMd5),
                        ])
                        presetObj["cab"] = .object(cabObj)
                        root["preset"] = .object(presetObj)
                        doc = .object(root)
                    }
                    includedIrWav = true
                    irWavRelPath = "irs/\(finalName)"
                    irWavBytes = wavBytes
                    irDstURL = finalURL
                }

                let outData = Data((NanoPresetChecker.asCurrentVersion(doc).pretty + "\n").utf8)
                guard outData.count <= Self.maxPresetBytes else {
                    throw LibraryStoreError.oversizeFile(bytes: outData.count, limit: Self.maxPresetBytes)
                }
                let selfCheck = checker.check(outData)
                guard selfCheck.ok else {
                    throw LibraryStoreError.invalidPreset(selfCheck.errors)
                }

                try FileManager.default.createDirectory(at: targetURL.deletingLastPathComponent(), withIntermediateDirectories: true)

                // Stage private temp files first; NEVER publish or unlink any public WAV path before JSON commits.
                // This eliminates any TOCTOU window between stat and unlink on public paths.
                var stagedWav: (dirFD: Int32, tmpName: String, publicName: String)? = nil
                defer {
                    if let staged = stagedWav {
                        _ = unlinkat(staged.dirFD, staged.tmpName, 0)
                        close(staged.dirFD)
                    }
                }
                if includedIrWav, let dstURL = irDstURL, let wavBytes = irWavBytes, !irAlreadyIdentical {
                    let irsDir = dstURL.deletingLastPathComponent()
                    try FileManager.default.createDirectory(at: irsDir, withIntermediateDirectories: true)
                    let irsDirFD = try Self.openExternalDirectoryFD(irsDir)
                    do {
                        let publicName = dstURL.lastPathComponent
                        try Self.validateSingleComponent(publicName)
                        let (tmpName, _) = try writeTempFile(dirFD: irsDirFD, prefix: "preset-ir", data: wavBytes)
                        stagedWav = (irsDirFD, tmpName, publicName)
                    } catch {
                        close(irsDirFD)
                        throw error
                    }
                }

                let targetDirFD = try Self.openExternalDirectoryFD(targetURL.deletingLastPathComponent())
                defer { close(targetDirFD) }
                let targetName = targetURL.lastPathComponent
                try Self.validateSingleComponent(targetName)
                let (jsonTmpName, _) = try writeTempFile(dirFD: targetDirFD, prefix: "preset-export", data: outData)
                var jsonCommitted = false
                defer {
                    if !jsonCommitted {
                        _ = unlinkat(targetDirFD, jsonTmpName, 0)
                    }
                }

                if let hook = onBeforePresetExportWrite { try hook() }
                if renameat(targetDirFD, jsonTmpName, targetDirFD, targetName) != 0 {
                    throw LibraryStoreError.ioError("Failed to commit \(targetName): \(Self.errnoMessage(errno))")
                }
                jsonCommitted = true

                if let staged = stagedWav {
                    if let hook = onBeforeExportWavPublish { try hook() }
                    if linkat(staged.dirFD, staged.tmpName, staged.dirFD, staged.publicName, 0) != 0 {
                        let e = errno
                        if e == EEXIST {
                            throw LibraryStoreError.alreadyExists(
                                "Exported \(targetName), but irs/\(staged.publicName) already exists on disk; left the existing WAV untouched."
                            )
                        }
                        throw LibraryStoreError.ioError(
                            "Exported \(targetName), but failed to publish irs/\(staged.publicName): \(Self.errnoMessage(e))"
                        )
                    }
                }

                return LibraryPresetExportResult(
                    fileName: targetURL.lastPathComponent,
                    includedIrWav: includedIrWav,
                    irWavFile: irWavRelPath
                )
            }
        }
    }

    // MARK: - Batch Import (Disk URLs & Payloads) with Dedup & 32 MiB WAV Cap

    /// Imports files and/or folders selected via file picker or drag-and-drop.
    /// - Rejects `.cns`, `.nam`, `.bin`, `.aidata` (case-insensitive & symlink-safe) BEFORE reading bytes.
    /// - Only reads sibling WAV files actually referenced by `preset.cab.wav.file` inside the JSON file's own folder.
    /// - Deduplicates shared WAV reads across multiple presets and enforces the 32 MiB cumulative WAV cap
    ///   BEFORE validation/import.
    public func importFromDiskURLs(
        _ urls: [URL],
        folder: String? = nil,
        requireExistingFolder: Bool = false
    ) throws -> LibraryImportBatchResult {
        struct FileIdentity: Hashable { let dev: UInt64; let ino: UInt64 }

        var collectedFiles: [URL] = []
        var skippedIrsWavNames: [String] = []
        var preRejected: [LibraryImportPayload] = []
        var truncatedCount = 0

        // Canonical path AND (dev, ino) inode set of ALL files inside the managed library's `backups/`
        // directory so managed backups (including hard-linked aliases outside `backups/`!) can NEVER
        // re-enter as unchecked external imports bypassing manifest + SHA-256 verification.
        let managedBackupsCanonical: String = {
            let backupsURL = rootURL.appendingPathComponent(Self.backupsDirectoryName, isDirectory: true)
            let resolved = backupsURL.resolvingSymlinksInPath().standardizedFileURL.path
            return resolved.hasSuffix("/") ? String(resolved.dropLast()) : resolved
        }()
        let managedBackupsStd: String = {
            let backupsURL = rootURL.appendingPathComponent(Self.backupsDirectoryName, isDirectory: true)
            let std = backupsURL.standardizedFileURL.path
            return std.hasSuffix("/") ? String(std.dropLast()) : std
        }()
        struct ManagedBackupInventory {
            let inodes: Set<FileIdentity>
            let complete: Bool
        }
        let managedBackupInventory: ManagedBackupInventory = {
            var set = Set<FileIdentity>()
            var complete = true
            let backupsPath = rootURL.appendingPathComponent(Self.backupsDirectoryName, isDirectory: true).path
            let backupsFD = open(backupsPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
            if backupsFD < 0 {
                // ENOENT means no backups/ directory exists yet (empty & complete);
                // any other error (EACCES, ELOOP, etc.) marks inventory incomplete -> fail closed!
                return ManagedBackupInventory(inodes: set, complete: errno == ENOENT)
            }
            defer { close(backupsFD) }

            func walk(dirFD: Int32, depth: Int) {
                if depth > 16 {
                    complete = false
                    return
                }
                guard let names = try? listDirectoryEntryNames(dirFD: dirFD) else {
                    complete = false
                    return
                }
                for name in names {
                    var st = stat()
                    guard fstatat(dirFD, name, &st, AT_SYMLINK_NOFOLLOW) == 0 else {
                        complete = false
                        continue
                    }
                    let kind = st.st_mode & S_IFMT
                    if kind == S_IFREG {
                        set.insert(FileIdentity(dev: UInt64(st.st_dev), ino: UInt64(st.st_ino)))
                    } else if kind == S_IFDIR {
                        let subFD = openat(dirFD, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
                        guard subFD >= 0 else {
                            complete = false
                            continue
                        }
                        defer { close(subFD) }
                        walk(dirFD: subFD, depth: depth + 1)
                    } else if kind == S_IFLNK {
                        complete = false
                    }
                }
            }

            walk(dirFD: backupsFD, depth: 0)
            return ManagedBackupInventory(inodes: set, complete: complete)
        }()

        func isManagedOrUnverifiableHardLink(_ st: stat) -> Bool {
            let ident = FileIdentity(dev: UInt64(st.st_dev), ino: UInt64(st.st_ino))
            if managedBackupInventory.inodes.contains(ident) {
                return true
            }
            // Fail closed: if backups/ inventory enumeration was incomplete (e.g. an unreadable
            // backup subdirectory), reject any multiply-linked external candidate (st_nlink > 1).
            if !managedBackupInventory.complete && st.st_nlink > 1 {
                return true
            }
            return false
        }

        let managedBackupRejectMessage =
            "Files inside or linked to the managed Nano Cortex Library/backups/ folder cannot be re-imported as external files. Open them under Pedal Backups to inspect or extract after integrity verification."

        func isInsideManagedBackups(_ url: URL) -> Bool {
            let rawResolved = url.resolvingSymlinksInPath().standardizedFileURL.path
            let resolved = rawResolved.hasSuffix("/") ? String(rawResolved.dropLast()) : rawResolved
            let rawStd = url.standardizedFileURL.path
            let std = rawStd.hasSuffix("/") ? String(rawStd.dropLast()) : rawStd
            return resolved == managedBackupsCanonical
                || resolved.hasPrefix(managedBackupsCanonical + "/")
                || std == managedBackupsStd
                || std.hasPrefix(managedBackupsStd + "/")
        }

        func inspectAndCollect(_ url: URL, depth: Int, truncated: inout Int) {
            if collectedFiles.count + preRejected.count >= Self.maxImportBatch {
                truncated += 1
                return
            }
            let path = url.path
            let displayName = url.lastPathComponent
            if isInsideManagedBackups(url) {
                preRejected.append(LibraryImportPayload(
                    name: displayName,
                    preRejectedCode: "backup.managed",
                    preRejectedError: managedBackupRejectMessage
                ))
                return
            }
            if Self.isForbiddenCaptureExtension(displayName) {
                preRejected.append(LibraryImportPayload(
                    name: displayName,
                    preRejectedCode: "capture.forbidden",
                    preRejectedError: LibraryCore.captureRejectMessage
                ))
                return
            }
            var st = stat()
            guard lstat(path, &st) == 0 else {
                preRejected.append(LibraryImportPayload(
                    name: displayName,
                    preRejectedCode: "file.read",
                    preRejectedError: "Could not access \(displayName): \(Self.errnoMessage(errno))"
                ))
                return
            }
            let kind = st.st_mode & S_IFMT
            if kind == S_IFLNK {
                // Symlink-safe capture guard: if link target ends with a capture extension, report capture.forbidden.
                if let target = Self.readSymlinkTarget(path), Self.isForbiddenCaptureExtension(target) {
                    preRejected.append(LibraryImportPayload(
                        name: displayName,
                        preRejectedCode: "capture.forbidden",
                        preRejectedError: LibraryCore.captureRejectMessage
                    ))
                } else {
                    preRejected.append(LibraryImportPayload(
                        name: displayName,
                        preRejectedCode: "file.unsafe",
                        preRejectedError: "Refused symbolic link: \(displayName)"
                    ))
                }
                return
            }
            if kind == S_IFDIR {
                guard depth < Self.maxDropDepth else { return }
                let dirFD = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
                guard dirFD >= 0 else { return }
                defer { close(dirFD) }
                guard let names = try? listDirectoryEntryNames(dirFD: dirFD).sorted() else { return }
                for childName in names {
                    if childName.hasPrefix(".") { continue }
                    // Skip `irs` subdirectory at top traversal — sibling WAVs are resolved strictly on-demand
                    // ONLY when referenced by a preset JSON's `preset.cab.wav.file`!
                    if childName.lowercased() == Self.irsDirectoryName {
                        var cst = stat()
                        if fstatat(dirFD, childName, &cst, AT_SYMLINK_NOFOLLOW) == 0,
                           (cst.st_mode & S_IFMT) == S_IFDIR {
                            let irsFD = openat(dirFD, childName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
                            if irsFD >= 0 {
                                defer { close(irsFD) }
                                if let wavs = try? listDirectoryEntryNames(dirFD: irsFD).sorted() {
                                    for w in wavs where w.lowercased().hasSuffix(".wav") {
                                        if skippedIrsWavNames.count < Self.maxImportBatch {
                                            skippedIrsWavNames.append(w)
                                        }
                                    }
                                }
                            }
                            continue
                        }
                    }
                    inspectAndCollect(url.appendingPathComponent(childName), depth: depth + 1, truncated: &truncated)
                }
                return
            }
            if kind == S_IFREG {
                if isManagedOrUnverifiableHardLink(st) {
                    preRejected.append(LibraryImportPayload(
                        name: displayName,
                        preRejectedCode: "backup.managed",
                        preRejectedError: managedBackupRejectMessage
                    ))
                    return
                }
                collectedFiles.append(url)
            } else {
                preRejected.append(LibraryImportPayload(
                    name: displayName,
                    preRejectedCode: "file.unsafe",
                    preRejectedError: "Refused non-regular file: \(displayName)"
                ))
            }
        }

        for url in urls {
            inspectAndCollect(url, depth: 0, truncated: &truncatedCount)
        }

        if collectedFiles.isEmpty && preRejected.isEmpty && !skippedIrsWavNames.isEmpty {
            for wavName in skippedIrsWavNames {
                preRejected.append(LibraryImportPayload(name: wavName))
            }
        }

        var payloads: [LibraryImportPayload] = preRejected
        var irAssets: [String: Data] = [:]
        // Dedup cache keyed by canonical (device, inode) so shared sibling WAVs are read & counted ONCE.
        enum CachedWav {
            case asset(String)
            case failure(tooLarge: Bool, error: String)
        }
        var diskWavCacheByPath: [String: CachedWav] = [:]
        var diskWavCacheByInode: [FileIdentity: CachedWav] = [:]
        var nextAssetId = 0
        var totalWavBytes = 0

        for fileURL in collectedFiles.prefix(Self.maxImportBatch) {
            let displayName = fileURL.lastPathComponent
            let cls = LibraryCore.classifyFilename(displayName)
            if !cls.allowed {
                payloads.append(LibraryImportPayload(name: displayName))
                continue
            }

            // Bounded, no-follow read of the JSON file.
            let fd = open(fileURL.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
            guard fd >= 0 else {
                let e = errno
                payloads.append(LibraryImportPayload(
                    name: displayName,
                    preRejectedCode: e == ELOOP ? "file.unsafe" : "file.read",
                    preRejectedError: e == ELOOP ? "Refused symbolic link: \(displayName)" : "Could not open \(displayName): \(Self.errnoMessage(e))"
                ))
                continue
            }
            var fst = stat()
            guard fstat(fd, &fst) == 0, (fst.st_mode & S_IFMT) == S_IFREG else {
                close(fd)
                payloads.append(LibraryImportPayload(
                    name: displayName,
                    preRejectedCode: "file.unsafe",
                    preRejectedError: "Refused non-regular file: \(displayName)"
                ))
                continue
            }
            // Re-verify post-open fd inode & link count against managed backups to eliminate TOCTOU hard-link swaps.
            if isManagedOrUnverifiableHardLink(fst) {
                close(fd)
                payloads.append(LibraryImportPayload(
                    name: displayName,
                    preRejectedCode: "backup.managed",
                    preRejectedError: managedBackupRejectMessage
                ))
                continue
            }
            if fst.st_size > Int64(Self.maxBackupBytes) {
                close(fd)
                payloads.append(LibraryImportPayload(name: displayName, tooLarge: true))
                continue
            }
            let readBytes = Self.readBoundedFD(fd, maxBytes: Self.maxBackupBytes)
            close(fd)
            guard let jsonBytes = readBytes else {
                payloads.append(LibraryImportPayload(name: displayName, tooLarge: true))
                continue
            }

            // Resolve ONLY the single sibling WAV explicitly referenced by `preset.cab.wav.file`.
            var irRefs: [LibraryImportIRRef] = []
            if let parsed = try? JSONValue.parse(jsonBytes),
               let rawWavRel = parsed["preset"]?["cab"]?["wav"]?["file"]?.stringValue {
                let wavRel = rawWavRel.trimmingCharacters(in: .whitespacesAndNewlines)
                    .replacingOccurrences(of: #"^\./"#, with: "", options: .regularExpression)
                if Self.isSafeSiblingWavRelPath(wavRel) {
                    let baseDir = fileURL.deletingLastPathComponent()
                    let candURL = baseDir.appendingPathComponent(wavRel, isDirectory: false).standardizedFileURL
                    let baseStd = baseDir.standardizedFileURL.path
                    let candPath = candURL.path
                    if candPath.hasPrefix(baseStd + "/") {
                        if let cached = diskWavCacheByPath[candPath] {
                            switch cached {
                            case .asset(let key):
                                irRefs.append(LibraryImportIRRef(relPath: wavRel, assetKey: key))
                            case .failure(let tooLarge, let err):
                                irRefs.append(LibraryImportIRRef(relPath: wavRel, tooLarge: tooLarge, error: err))
                            }
                        } else {
                            // Verify EVERY path component from baseDir to candURL has no symlink!
                            switch Self.openConfinedSiblingFile(baseDir: baseDir, relPath: wavRel) {
                            case .notFound:
                                break
                            case .unsafe(let reason):
                                let entry = CachedWav.failure(tooLarge: false, error: reason)
                                diskWavCacheByPath[candPath] = entry
                                irRefs.append(LibraryImportIRRef(relPath: wavRel, tooLarge: false, error: reason))
                            case .opened(let wavFD, let wst):
                                defer { close(wavFD) }
                                let ident = FileIdentity(dev: UInt64(wst.st_dev), ino: UInt64(wst.st_ino))
                                if let cached = diskWavCacheByInode[ident] {
                                    diskWavCacheByPath[candPath] = cached
                                    switch cached {
                                    case .asset(let key):
                                        irRefs.append(LibraryImportIRRef(relPath: wavRel, assetKey: key))
                                    case .failure(let tooLarge, let err):
                                        irRefs.append(LibraryImportIRRef(relPath: wavRel, tooLarge: tooLarge, error: err))
                                    }
                                } else if wst.st_size > Int64(Self.maxWavBytes) {
                                    let entry = CachedWav.failure(tooLarge: true, error: "IR WAV file exceeds the 16 MB limit.")
                                    diskWavCacheByPath[candPath] = entry
                                    diskWavCacheByInode[ident] = entry
                                    irRefs.append(LibraryImportIRRef(relPath: wavRel, tooLarge: true, error: "IR WAV file exceeds the 16 MB limit."))
                                } else {
                                    let remaining = Self.maxImportTotalWavBytes - totalWavBytes
                                    if remaining <= 0 || wst.st_size > Int64(remaining) {
                                        let msg = "Total IR WAV size in this import exceeds the 32 MB batch limit."
                                        let entry = CachedWav.failure(tooLarge: true, error: msg)
                                        diskWavCacheByPath[candPath] = entry
                                        diskWavCacheByInode[ident] = entry
                                        irRefs.append(LibraryImportIRRef(relPath: wavRel, tooLarge: true, error: msg))
                                    } else if let wavData = Self.readBoundedFD(wavFD, maxBytes: min(Self.maxWavBytes, remaining)) {
                                        totalWavBytes += wavData.count
                                        let key = "d\(nextAssetId)"
                                        nextAssetId += 1
                                        irAssets[key] = wavData
                                        let entry = CachedWav.asset(key)
                                        diskWavCacheByPath[candPath] = entry
                                        diskWavCacheByInode[ident] = entry
                                        irRefs.append(LibraryImportIRRef(relPath: wavRel, assetKey: key))
                                    } else {
                                        let msg = "Total IR WAV size in this import exceeds the 32 MB batch limit."
                                        let entry = CachedWav.failure(tooLarge: true, error: msg)
                                        diskWavCacheByPath[candPath] = entry
                                        diskWavCacheByInode[ident] = entry
                                        irRefs.append(LibraryImportIRRef(relPath: wavRel, tooLarge: true, error: msg))
                                    }
                                }
                            }
                        }
                    }
                }
            }

            payloads.append(LibraryImportPayload(name: displayName, bytes: jsonBytes, irRefs: irRefs))
        }

        var batch = try importPayloads(
            payloads,
            irAssets: irAssets,
            folder: folder,
            requireExistingFolder: requireExistingFolder
        )
        if truncatedCount > 0 {
            let overflowItem = LibraryImportItemResult(
                name: "\(truncatedCount) additional file\(truncatedCount == 1 ? "" : "s")",
                status: .rejected,
                code: "batch.limitExceeded",
                presetId: nil,
                presetName: nil,
                hasLocalIr: false,
                backupData: nil,
                backupPresetCount: 0,
                backupComplete: false,
                warnings: [],
                error: "Skipped \(truncatedCount) additional file\(truncatedCount == 1 ? "" : "s"): at most \(Self.maxImportBatch) files can be imported at once."
            )
            batch = LibraryImportBatchResult(
                results: batch.results + [overflowItem],
                importedCount: batch.importedCount,
                backupCount: batch.backupCount,
                rejectedCount: batch.rejectedCount + 1,
                truncatedCount: truncatedCount
            )
        }
        return batch
    }

    /// Imports in-memory preset/backup payloads with optional deduplicated `irAssets` under persistent `.index.lock`.
    /// Enforces the 32 MiB cumulative WAV cap across `irAssets` + ALL inline `irRefs` uniformly BEFORE validation/import.
    public func importPayloads(
        _ files: [LibraryImportPayload],
        irAssets: [String: Data] = [:],
        folder: String? = nil,
        requireExistingFolder: Bool = false
    ) throws -> LibraryImportBatchResult {
        guard !files.isEmpty else {
            throw LibraryStoreError.invalidMetadata("No files were provided to import.")
        }
        guard files.count <= Self.maxImportBatch else {
            throw LibraryStoreError.invalidMetadata("At most \(Self.maxImportBatch) files can be imported at once.")
        }
        let defaultFolder = try Self.validatedFolder(folder)

        // Pre-flight cumulative WAV cap across deduplicated irAssets + ALL inline irRefs BEFORE validation/import!
        var cumulativeWavBytes = 0
        for (_, data) in irAssets {
            if data.count > Self.maxWavBytes {
                throw LibraryStoreError.oversizeFile(bytes: data.count, limit: Self.maxWavBytes)
            }
            cumulativeWavBytes += data.count
            if cumulativeWavBytes > Self.maxImportTotalWavBytes {
                throw LibraryStoreError.oversizeFile(bytes: cumulativeWavBytes, limit: Self.maxImportTotalWavBytes)
            }
        }
        for item in files {
            for ref in item.irRefs where !ref.tooLarge && ref.error == nil {
                if let inline = ref.inlineBytes {
                    if inline.count > Self.maxWavBytes {
                        throw LibraryStoreError.oversizeFile(bytes: inline.count, limit: Self.maxWavBytes)
                    }
                    cumulativeWavBytes += inline.count
                    if cumulativeWavBytes > Self.maxImportTotalWavBytes {
                        throw LibraryStoreError.oversizeFile(bytes: cumulativeWavBytes, limit: Self.maxImportTotalWavBytes)
                    }
                }
            }
        }

        return try withLock {
            try ensureLayoutLocked()
            let rootFD = try openRootDirectoryFD()
            defer { close(rootFD) }
            return try withFileLock(rootFD: rootFD) {
                var index = try loadOrRebuildIndexAlreadyFileLocked(rootFD: rootFD)
                let presetsFD = try openSubdirectoryFD(parentFD: rootFD, name: Self.presetsDirectoryName)
                defer { close(presetsFD) }
                var existingFileNames = Set(try listDirectoryEntryNames(dirFD: presetsFD))

                var results: [LibraryImportItemResult] = []
                var writtenFileNames: [String] = []
                var importedCount = 0
                var backupCount = 0
                var rejectedCount = 0
                var indexDirty = false
                let nowStr = Self.formatISO8601(clock())

                let canonicalFolder: String? = defaultFolder.flatMap { want -> String? in
                    if let existing = index.folders.first(where: { $0.caseInsensitiveCompare(want) == .orderedSame }) {
                        return existing
                    }
                    // When importing into the UI's selected folder (`requireExistingFolder == true`),
                    // if that folder was deleted while import was in flight, import into All (folder: nil)
                    // instead of resurrecting the deleted folder!
                    return requireExistingFolder ? nil : want
                }

                for item in files {
                    let displayName = item.name.replacingOccurrences(of: "\\", with: "/")
                        .split(separator: "/").last.map(String.init) ?? "unnamed"

                    if let preErr = item.preRejectedError {
                        rejectedCount += 1
                        results.append(LibraryImportItemResult(
                            name: displayName, status: .rejected, code: item.preRejectedCode ?? "file.invalid",
                            presetId: nil, presetName: nil, hasLocalIr: false,
                            backupData: nil, backupPresetCount: 0, backupComplete: false,
                            warnings: [], error: preErr
                        ))
                        continue
                    }

                    let cls = LibraryCore.classifyFilename(displayName)
                    if !cls.allowed {
                        rejectedCount += 1
                        results.append(LibraryImportItemResult(
                            name: displayName, status: .rejected, code: cls.code,
                            presetId: nil, presetName: nil, hasLocalIr: false,
                            backupData: nil, backupPresetCount: 0, backupComplete: false,
                            warnings: [], error: cls.message
                        ))
                        continue
                    }

                    if item.tooLarge || item.bytes.count > Self.maxBackupBytes {
                        rejectedCount += 1
                        results.append(LibraryImportItemResult(
                            name: displayName, status: .rejected, code: "file.tooLarge",
                            presetId: nil, presetName: nil, hasLocalIr: false,
                            backupData: nil, backupPresetCount: 0, backupComplete: false,
                            warnings: [], error: "File exceeds the size limit."
                        ))
                        continue
                    }

                    let checked = checker.check(item.bytes)
                    guard checked.ok, let rootData = checked.data else {
                        rejectedCount += 1
                        let msg = checked.errors.isEmpty
                            ? "This is not a valid Nano Cortex preset or backup JSON file."
                            : checked.errors.map { ($0.path.isEmpty ? "" : "\($0.path): ") + $0.message }.joined(separator: " ")
                        results.append(LibraryImportItemResult(
                            name: displayName, status: .rejected, code: checked.errors.first?.code ?? "format.invalid",
                            presetId: nil, presetName: nil, hasLocalIr: false,
                            backupData: nil, backupPresetCount: 0, backupComplete: false,
                            warnings: [], error: msg
                        ))
                        continue
                    }

                    if checked.kind == .backup {
                        do {
                            let safeBackup = try validateBackupPayload(item.bytes)
                            let usedCount = (safeBackup.data?["presets"]?.arrayValue ?? []).filter { slot in
                                let st = slot["status"]?.stringValue
                                return (st == "ok" || st == "partial") && slot["preset"] != nil && slot["preset"] != .null
                            }.count
                            backupCount += 1
                            results.append(LibraryImportItemResult(
                                name: displayName, status: .backup, code: "ok",
                                presetId: nil, presetName: nil, hasLocalIr: false,
                                backupData: item.bytes,
                                backupPresetCount: usedCount,
                                backupComplete: safeBackup.data?["complete"]?.boolValue == true,
                                warnings: safeBackup.warnings.map { ($0.path.isEmpty ? "" : "\($0.path): ") + $0.message },
                                error: nil
                            ))
                        } catch {
                            rejectedCount += 1
                            results.append(LibraryImportItemResult(
                                name: displayName, status: .rejected, code: "backup.invalid",
                                presetId: nil, presetName: nil, hasLocalIr: false,
                                backupData: nil, backupPresetCount: 0, backupComplete: false,
                                warnings: [], error: error.localizedDescription
                            ))
                        }
                        continue
                    }

                    guard checked.kind == .preset else {
                        rejectedCount += 1
                        results.append(LibraryImportItemResult(
                            name: displayName, status: .rejected, code: "format.unknown",
                            presetId: nil, presetName: nil, hasLocalIr: false,
                            backupData: nil, backupPresetCount: 0, backupComplete: false,
                            warnings: [], error: "Unrecognized JSON format."
                        ))
                        continue
                    }

                    guard item.bytes.count <= Self.maxPresetBytes else {
                        rejectedCount += 1
                        results.append(LibraryImportItemResult(
                            name: displayName, status: .rejected, code: "file.tooLarge",
                            presetId: nil, presetName: nil, hasLocalIr: false,
                            backupData: nil, backupPresetCount: 0, backupComplete: false,
                            warnings: [], error: "The preset JSON exceeds the 256 KB limit."
                        ))
                        continue
                    }

                    do {
                        try Self.validatePresetContentSafety(rootData, warnings: checked.warnings)
                    } catch {
                        rejectedCount += 1
                        results.append(LibraryImportItemResult(
                            name: displayName, status: .rejected, code: "preset.invalid",
                            presetId: nil, presetName: nil, hasLocalIr: false,
                            backupData: nil, backupPresetCount: 0, backupComplete: false,
                            warnings: [], error: error.localizedDescription
                        ))
                        continue
                    }

                    var doc = rootData
                    var itemWarnings = checked.warnings.map { ($0.path.isEmpty ? "" : "\($0.path): ") + $0.message }
                    var irMd5: String? = nil

                    // Validate and cache referenced IR WAV if present in cab.wav.
                    if let wavObj = doc["preset"]?["cab"]?["wav"], wavObj != .null {
                        let relTarget = (wavObj["file"]?.stringValue ?? "")
                            .replacingOccurrences(of: "\\", with: "/")
                            .replacingOccurrences(of: #"^\./"#, with: "", options: .regularExpression)
                        let expectedMd5 = wavObj["md5"]?.stringValue
                        let matchedRef = item.irRefs.first { ref in
                            let norm = ref.relPath.replacingOccurrences(of: "\\", with: "/")
                                .replacingOccurrences(of: #"^\./"#, with: "", options: .regularExpression)
                            return norm == relTarget || norm.caseInsensitiveCompare(relTarget) == .orderedSame
                        }

                        if let matchedRef {
                            if matchedRef.tooLarge {
                                rejectedCount += 1
                                results.append(LibraryImportItemResult(
                                    name: displayName, status: .rejected, code: "wav.tooLarge",
                                    presetId: nil, presetName: nil, hasLocalIr: false,
                                    backupData: nil, backupPresetCount: 0, backupComplete: false,
                                    warnings: [], error: matchedRef.error ?? "IR WAV file exceeds the size limit."
                                ))
                                continue
                            }
                            if let refErr = matchedRef.error {
                                rejectedCount += 1
                                results.append(LibraryImportItemResult(
                                    name: displayName, status: .rejected, code: "wav.invalid",
                                    presetId: nil, presetName: nil, hasLocalIr: false,
                                    backupData: nil, backupPresetCount: 0, backupComplete: false,
                                    warnings: [], error: refErr
                                ))
                                continue
                            }
                            let wavBytes: Data? = matchedRef.assetKey.flatMap { irAssets[$0] } ?? matchedRef.inlineBytes
                            if let wavBytes {
                                do {
                                    irMd5 = try cacheVerifiedIrWavLocked(rootFD: rootFD, wavBytes: wavBytes, expectedMd5: expectedMd5)
                                } catch {
                                    rejectedCount += 1
                                    results.append(LibraryImportItemResult(
                                        name: displayName, status: .rejected, code: "wav.invalid",
                                        presetId: nil, presetName: nil, hasLocalIr: false,
                                        backupData: nil, backupPresetCount: 0, backupComplete: false,
                                        warnings: [], error: error.localizedDescription
                                    ))
                                    continue
                                }
                            } else {
                                itemWarnings.append("Referenced IR WAV (“\(relTarget)”) was not included; imported preset without local IR WAV.")
                            }
                        } else {
                            itemWarnings.append("Referenced IR WAV (“\(relTarget)”) was not included; imported preset without local IR WAV.")
                        }
                        let (stripped, _) = Self.stripWav(from: doc)
                        doc = stripped
                    }

                    let cleanBuf = Data((NanoPresetChecker.asCurrentVersion(doc).pretty + "\n").utf8)
                    guard cleanBuf.count <= Self.maxPresetBytes else {
                        rejectedCount += 1
                        results.append(LibraryImportItemResult(
                            name: displayName, status: .rejected, code: "file.tooLarge",
                            presetId: nil, presetName: nil, hasLocalIr: false,
                            backupData: nil, backupPresetCount: 0, backupComplete: false,
                            warnings: [], error: "The preset JSON exceeds the 256 KB limit."
                        ))
                        continue
                    }

                    let finalCheck = checker.check(cleanBuf)
                    guard finalCheck.ok, finalCheck.kind == .preset, let finalDoc = finalCheck.data else {
                        rejectedCount += 1
                        results.append(LibraryImportItemResult(
                            name: displayName, status: .rejected, code: "preset.invalid",
                            presetId: nil, presetName: nil, hasLocalIr: false,
                            backupData: nil, backupPresetCount: 0, backupComplete: false,
                            warnings: [], error: finalCheck.errors.first?.message ?? "Preset validation failed."
                        ))
                        continue
                    }
                    do {
                        try Self.validatePresetContentSafety(finalDoc, warnings: finalCheck.warnings)
                    } catch {
                        rejectedCount += 1
                        results.append(LibraryImportItemResult(
                            name: displayName, status: .rejected, code: "preset.invalid",
                            presetId: nil, presetName: nil, hasLocalIr: false,
                            backupData: nil, backupPresetCount: 0, backupComplete: false,
                            warnings: [], error: error.localizedDescription
                        ))
                        continue
                    }

                    let presetName = finalDoc["preset"]?["name"]?.stringValue ?? "Preset"
                    let (id, short8) = generateUniqueID(existingIDs: Set(index.entries.keys), existingFileNames: existingFileNames)
                    let fileName = "\(Self.slugify(presetName))-\(short8)\(Self.presetFileSuffix)"
                    let mtimeMs: Int64
                    do {
                        mtimeMs = try writeNewRegularFileNoOverwrite(dirFD: presetsFD, name: fileName, data: cleanBuf)
                    } catch {
                        rejectedCount += 1
                        results.append(LibraryImportItemResult(
                            name: displayName, status: .rejected, code: "io.write",
                            presetId: nil, presetName: nil, hasLocalIr: false,
                            backupData: nil, backupPresetCount: 0, backupComplete: false,
                            warnings: [], error: error.localizedDescription
                        ))
                        continue
                    }
                    existingFileNames.insert(fileName)
                    writtenFileNames.append(fileName)

                    index.entries[id] = LibraryIndexEntry(
                        file: "\(Self.presetsDirectoryName)/\(fileName)",
                        sha256: Self.sha256Hex(cleanBuf),
                        mtimeMs: mtimeMs,
                        name: presetName,
                        tags: [],
                        folder: canonicalFolder,
                        favorite: false,
                        notes: nil,
                        irMd5: irMd5,
                        addedAt: nowStr,
                        updatedAt: nowStr,
                        summary: Self.extractSummary(from: finalDoc)
                    )
                    if let canonicalFolder,
                       !index.folders.contains(where: { $0.caseInsensitiveCompare(canonicalFolder) == .orderedSame }) {
                        index.folders.append(canonicalFolder)
                        index.folders.sort { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
                    }
                    indexDirty = true
                    importedCount += 1
                    results.append(LibraryImportItemResult(
                        name: displayName, status: .imported, code: "ok",
                        presetId: id, presetName: presetName, hasLocalIr: irMd5 != nil,
                        backupData: nil, backupPresetCount: 0, backupComplete: false,
                        warnings: itemWarnings, error: nil
                    ))
                }

                if indexDirty {
                    index.updatedAt = nowStr
                    do {
                        try writeIndexAtomically(rootFD: rootFD, index: index)
                    } catch {
                        for name in writtenFileNames { unlinkat(presetsFD, name, 0) }
                        throw error
                    }
                }

                return LibraryImportBatchResult(
                    results: results,
                    importedCount: importedCount,
                    backupCount: backupCount,
                    rejectedCount: rejectedCount
                )
            }
        }
    }

    // MARK: - Internal Phase C Helpers

    private func verifiedCachedIrMd5Set(rootFD: Int32) -> Set<String> {
        let irsFD = openat(rootFD, Self.irsDirectoryName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard irsFD >= 0 else { return [] }
        defer { close(irsFD) }
        guard let names = try? listDirectoryEntryNames(dirFD: irsFD) else { return [] }
        var out = Set<String>()
        for name in names where name.lowercased().hasSuffix(".wav") {
            let stem = String(name.dropLast(4)).lowercased()
            guard Self.isValidMD5(stem) else { continue }
            if let (data, _) = try? readConfinedRegularFile(
                dirFD: irsFD, name: name, maxBytes: Self.maxWavBytes, displayPath: "\(Self.irsDirectoryName)/\(name)"
            ),
               (try? Self.validateIrWav(data)) != nil,
               Transfer.md5Hex([UInt8](data)) == stem {
                out.insert(stem)
            }
        }
        return out
    }

    private func cacheVerifiedIrWavLocked(rootFD: Int32, wavBytes: Data, expectedMd5: String?) throws -> String {
        _ = try Self.validateIrWav(wavBytes)
        let actualMd5 = Transfer.md5Hex([UInt8](wavBytes))
        if let expected = expectedMd5?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !expected.isEmpty {
            guard Self.isValidMD5(expected), expected == actualMd5 else {
                throw LibraryStoreError.integrityMismatch("IR WAV MD5 mismatch (expected \(expected), got \(actualMd5)).")
            }
        }
        let irsFD = try openSubdirectoryFD(parentFD: rootFD, name: Self.irsDirectoryName)
        defer { close(irsFD) }
        let wavName = "\(actualMd5).wav"
        var st = stat()
        if fstatat(irsFD, wavName, &st, AT_SYMLINK_NOFOLLOW) == 0 {
            try Self.ensureRegularStat(st, displayPath: "\(Self.irsDirectoryName)/\(wavName)")
            let (existing, _) = try readConfinedRegularFile(
                dirFD: irsFD, name: wavName, maxBytes: Self.maxWavBytes, displayPath: "\(Self.irsDirectoryName)/\(wavName)"
            )
            _ = try Self.validateIrWav(existing)
            guard Transfer.md5Hex([UInt8](existing)) == actualMd5 else {
                throw LibraryStoreError.integrityMismatch("\(Self.irsDirectoryName)/\(wavName)")
            }
            return actualMd5
        }
        _ = try writeNewRegularFileNoOverwrite(dirFD: irsFD, name: wavName, data: wavBytes)
        return actualMd5
    }

    private static func wrapBackupSlotAsPresetDoc(backupDoc: JSONValue, slotPreset: JSONValue) -> JSONValue {
        let origin = backupDoc["origin"]?.objectValue ?? [:]
        let nowIso = formatISO8601(Date())
        return .object([
            "format": .string("nano-preset"),
            "formatVersion": .string(NanoPresetChecker.version),
            "origin": .object([
                "app": origin["app"] ?? .string("Nano Cortex Editor"),
                "appVersion": origin["appVersion"] ?? .null,
                "firmware": origin["firmware"] ?? .null,
                "exportedAt": origin["exportedAt"] ?? .string(nowIso),
            ]),
            "preset": slotPreset,
        ])
    }

    private static func isValidMD5(_ s: String) -> Bool {
        s.count == 32 && s.unicodeScalars.allSatisfy { ("0"..."9").contains($0) || ("a"..."f").contains($0) }
    }

    private static func trimUTF8(_ text: String, maxBytes: Int) -> String {
        guard text.utf8.count > maxBytes else { return text }
        var out = ""
        for ch in text {
            if (out + String(ch)).utf8.count > maxBytes { break }
            out.append(ch)
        }
        return out
    }

    private static func sanitizeWavFilename(_ name: String) -> String {
        let slug = slugify(name)
        return "\(slug).wav"
    }

    private static func isSafeSiblingWavRelPath(_ rel: String) -> Bool {
        guard !rel.isEmpty, !rel.hasPrefix("/"), !rel.contains("\\"), !rel.contains("\0") else { return false }
        let parts = rel.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !parts.isEmpty, parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { return false }
        return rel.lowercased().hasSuffix(".wav")
    }

    private enum SiblingOpenResult {
        case opened(Int32, stat)
        case notFound
        case unsafe(String)
    }

    /// Walks path components inside `baseDir` with `O_NOFOLLOW` so symlinks inside `irs/` can never escape.
    private static func openConfinedSiblingFile(baseDir: URL, relPath: String) -> SiblingOpenResult {
        let parts = relPath.split(separator: "/").map(String.init)
        guard !parts.isEmpty else { return .unsafe("Invalid sibling WAV path.") }
        var curFD = open(baseDir.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        if curFD < 0 { return .notFound }
        for (idx, comp) in parts.enumerated() {
            let isLast = idx == parts.count - 1
            if isLast {
                let fd = openat(curFD, comp, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
                let e = errno
                close(curFD)
                if fd < 0 {
                    if e == ENOENT { return .notFound }
                    if e == ELOOP { return .unsafe("Refused symbolic link at \(relPath).") }
                    return .unsafe("Could not open \(relPath): \(errnoMessage(e))")
                }
                var st = stat()
                if fstat(fd, &st) != 0 || (st.st_mode & S_IFMT) != S_IFREG {
                    close(fd)
                    return .unsafe("Refused non-regular file at \(relPath).")
                }
                return .opened(fd, st)
            } else {
                let nextFD = openat(curFD, comp, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
                let e = errno
                close(curFD)
                if nextFD < 0 {
                    if e == ENOENT { return .notFound }
                    if e == ELOOP { return .unsafe("Refused symbolic link folder in \(relPath).") }
                    return .unsafe("Could not open folder \(comp) for \(relPath): \(errnoMessage(e))")
                }
                curFD = nextFD
            }
        }
        close(curFD)
        return .notFound
    }

    private static func readBoundedFD(_ fd: Int32, maxBytes: Int) -> Data? {
        var data = Data()
        let chunk = min(64 * 1024, maxBytes + 1)
        var buf = [UInt8](repeating: 0, count: chunk)
        while true {
            let n = buf.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if n < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if n == 0 { break }
            data.append(contentsOf: buf[0..<n])
            if data.count > maxBytes { return nil }
        }
        return data
    }

    private static func readSymlinkTarget(_ path: String) -> String? {
        var buf = [CChar](repeating: 0, count: Int(PATH_MAX))
        let n = readlink(path, &buf, buf.count - 1)
        guard n > 0 else { return nil }
        buf[n] = 0
        return buf.withUnsafeBufferPointer { ptr in
            ptr.baseAddress.map { String(cString: $0) }
        }
    }

    private static func ensureSafeExternalWriteTarget(_ url: URL) throws {
        let name = url.lastPathComponent
        try validateSingleComponent(name)
        try ensureSafeExternalDirectoryOrMissing(url.deletingLastPathComponent())
        var st = stat()
        if lstat(url.path, &st) == 0 {
            try ensureRegularStat(st, displayPath: name)
        } else if errno != ENOENT {
            throw LibraryStoreError.ioError("Failed to inspect \(name): \(errnoMessage(errno))")
        }
    }

    private static func ensureSafeExternalDirectoryOrMissing(_ dirURL: URL) throws {
        var st = stat()
        if lstat(dirURL.path, &st) == 0 {
            let kind = st.st_mode & S_IFMT
            if kind == S_IFLNK { throw LibraryStoreError.symlinkRejected(dirURL.path) }
            if kind != S_IFDIR { throw LibraryStoreError.nonRegularFile(dirURL.path) }
        } else if errno != ENOENT {
            throw LibraryStoreError.ioError("Failed to inspect folder \(dirURL.lastPathComponent): \(errnoMessage(errno))")
        }
    }

    private static func openExternalDirectoryFD(_ dirURL: URL) throws -> Int32 {
        var st = stat()
        if lstat(dirURL.path, &st) == 0 {
            let kind = st.st_mode & S_IFMT
            if kind == S_IFLNK { throw LibraryStoreError.symlinkRejected(dirURL.path) }
            if kind != S_IFDIR { throw LibraryStoreError.nonRegularFile(dirURL.path) }
        }
        let fd = open(dirURL.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        if fd < 0 {
            let e = errno
            if e == ELOOP { throw LibraryStoreError.symlinkRejected(dirURL.path) }
            throw LibraryStoreError.ioError("Failed to open folder \(dirURL.lastPathComponent): \(errnoMessage(e))")
        }
        return fd
    }
}
