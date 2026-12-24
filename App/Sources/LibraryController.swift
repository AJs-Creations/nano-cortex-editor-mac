// Phase C: @MainActor @Observable controller for the offline Local Library tab.
//
// Works 100% offline with zero pedal connected. All disk writes run off the main thread
// through `LibraryStore` (which coordinates under persistent `.index.lock` OS flock),
// and rapid consecutive local metadata edits (tags, favorites, folders, notes) are
// strictly serialized through an async queue so no rapid edits are ever lost.

import Foundation
import Observation
import AppKit
import NanoCore

struct LibraryPresetDetail: Equatable, Identifiable {
    let id: String
    let name: String
    var tags: [String]
    var folder: String?
    var favorite: Bool
    var notes: String
    let addedAt: String
    var updatedAt: String
    let hasLocalIr: Bool
    let preset: JSONValue
    let rawData: Data
    let warnings: [PresetFormatFinding]

    var isCloudIr: Bool {
        preset["preset"]?["cab"]?["source"]?.stringValue == "cloud"
    }

    var canExportIrWav: Bool {
        hasLocalIr && isCloudIr
    }
}

struct LibraryAlert: Equatable, Identifiable {
    enum Tone: Equatable { case error, warning, ok }
    let id = UUID()
    let tone: Tone
    let text: String
}

struct LibraryBackupDropPrompt: Equatable, Identifiable {
    let id = UUID()
    let name: String
    let backupData: Data
    let presetCount: Int
    let complete: Bool
}

struct LibraryExportDraft: Equatable, Identifiable {
    let id = UUID()
    let libraryId: String
    let presetName: String
    let hasLocalIr: Bool
    let isCloudIr: Bool
    /// Strictly OFF by default (Phase C parity rule; never offers capture export).
    var includeIrWav: Bool = false

    var canIncludeIrWav: Bool { hasLocalIr && isCloudIr }
}

struct LibraryMetaPatch: Equatable, Sendable {
    var favorite: Bool? = nil
    var folder: String?? = nil
    var tags: [String]? = nil
    var notes: String?? = nil
}

@MainActor @Observable
final class LibraryController {
    let libraryStore: LibraryStore

    // Loaded library data
    var loaded = false
    var loading = false
    /// Why the presets, or the backups, could not be read. Each belongs to the lists shown beside it.
    var loadError: String? = nil
    var backupsError: String? = nil
    var presets: [LibraryBrowseItem] = []
    var folders: [String] = []
    var backups: [LibraryBackupListItem] = []

    // Navigation & filters
    var quickView: LibraryQuickView = .all
    var selectedFolder: String? = nil
    var selectedTags: [String] = []        // lowercase keys (multi-tag AND filter)
    var searchDraft: String = "" {
        didSet { scheduleSearchDebounce() }
    }
    var debouncedQuery: String = ""
    var captureSource: String = ""
    var cabSource: String = ""
    var effectModel: String = ""
    var sort: LibraryBrowseSort = .updated
    var layout: LibraryLayoutMode = .list

    // Selection & inspector
    var selectedPresetId: String? = nil
    var selectedPresetDetail: LibraryPresetDetail? = nil
    var selectedBlock: LibraryStageKey = .capture
    var detailLoading = false
    var detailError: String? = nil

    var selectedBackupId: String? = nil
    var selectedBackupInspection: LibraryBackupInspection? = nil
    var backupDetailLoading = false
    var backupDetailError: String? = nil

    // Alerts, modals & status
    var dropAlert: LibraryAlert? = nil
    var metaSaveStatus: String = ""
    var pendingBackupDrop: LibraryBackupDropPrompt? = nil
    var pendingBackupQueue: [LibraryBackupDropPrompt] = []
    var batchImportSummary: LibraryImportBatchResult? = nil
    var exportDraft: LibraryExportDraft? = nil

    @ObservationIgnored private var searchDebounceTask: Task<Void, Never>? = nil
    @ObservationIgnored private var refreshSeq: UInt64 = 0
    @ObservationIgnored private var presetsShown: UInt64 = 0
    @ObservationIgnored private var backupsShown: UInt64 = 0
    @ObservationIgnored private var detailReqSeq: UInt64 = 0
    @ObservationIgnored private var backupReqSeq: UInt64 = 0
    /// Serializes rapid consecutive metadata mutations so overlapping tag/favorite/folder/note edits never clobber one another.
    @ObservationIgnored private var metaQueueTail: Task<Void, Never>? = nil
    /// Test hook: artificial delay inside metadata persistence to deterministically test rapid consecutive updates.
    @ObservationIgnored var metaWriteDelayMs: UInt64 = 0
    /// Test hook: artificial delay before disk import commits to deterministically test folder deletion racing an in-flight import.
    @ObservationIgnored var diskImportDelayMs: UInt64 = 0

    /// Test hook: awaited just before the disk is read, to put overlapping reads in a fixed order.
    enum DiskRead: Equatable, Sendable { case refresh(UInt64), backupDetail(String) }
    @ObservationIgnored var beforeDiskRead: (@Sendable (DiskRead) async -> Void)? = nil

    init(libraryStore: LibraryStore) {
        self.libraryStore = libraryStore
    }

    // MARK: - Derived filtering & counts

    var filteredPresets: [LibraryBrowseItem] {
        LibraryCore.filterAndSort(
            presets,
            options: LibraryFilterOptions(
                view: quickView == .backups ? .all : quickView,
                folder: selectedFolder,
                tags: selectedTags,
                query: debouncedQuery,
                captureSource: captureSource,
                cabSource: cabSource,
                effectModel: effectModel,
                sort: sort
            )
        )
    }

    var tagCounts: [LibraryTagCount] {
        LibraryCore.extractTagCounts(presets)
    }

    var effectModels: [String] {
        LibraryCore.extractEffectModels(presets)
    }

    var favoriteCount: Int {
        presets.filter(\.favorite).count
    }

    var recentCount: Int {
        LibraryCore.filterAndSort(presets, options: LibraryFilterOptions(view: .recent)).count
    }

    var hasActiveFilters: Bool {
        !debouncedQuery.isEmpty
            || !captureSource.isEmpty
            || !cabSource.isEmpty
            || !effectModel.isEmpty
            || !selectedTags.isEmpty
            || selectedFolder != nil
            || (quickView != .all && quickView != .backups)
    }

    func folderPresetCount(_ folderName: String) -> Int {
        presets.filter { $0.folder?.caseInsensitiveCompare(folderName) == .orderedSame }.count
    }

    func resetFilters() {
        quickView = .all
        selectedFolder = nil
        selectedTags = []
        searchDraft = ""
        commitSearchNow()
        captureSource = ""
        cabSource = ""
        effectModel = ""
    }

    func commitSearchNow() {
        searchDebounceTask?.cancel()
        searchDebounceTask = nil
        debouncedQuery = searchDraft
    }

    private func scheduleSearchDebounce() {
        searchDebounceTask?.cancel()
        let next = searchDraft
        searchDebounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled, let self else { return }
            self.debouncedQuery = next
        }
    }

    // MARK: - Refresh & Load Details (100% Offline)

    /// Reads the presets and the backups, each with its own error. Refreshes can overlap (a tab that opens while a backup ends):
    /// a read that began earlier never replaces a later one, and only the last one started can report a failure.
    func refreshAll(keepSelection: Bool = true) async {
        refreshSeq &+= 1
        let seq = refreshSeq
        loading = true
        let store = self.libraryStore, before = beforeDiskRead
        let (browse, backupList) = await Task.detached(priority: .userInitiated) {
            await before?(.refresh(seq))
            return (Result { try store.browsePresets() }, Result { try store.listBackups() })
        }.value

        if seq > presetsShown {
            switch browse {
            case .success(let read):
                presetsShown = seq
                loadError = nil
                showPresets(read, keepSelection: keepSelection)
            case .failure(let error) where seq == refreshSeq:
                presetsShown = seq
                loadError = error.localizedDescription
            case .failure: break   // a later refresh is on its way
            }
        }
        if seq > backupsShown {
            switch backupList {
            case .success(let read):
                backupsShown = seq
                backupsError = nil
                showBackups(read)
            case .failure(let error) where seq == refreshSeq:
                backupsShown = seq
                backupsError = error.localizedDescription
                showBackups([])
            case .failure: break
            }
        }
        guard seq == refreshSeq else { return }
        loaded = true
        loading = false

        if let id = selectedPresetId {
            await loadPresetDetail(id: id)
        }
        if quickView == .backups, let bkId = selectedBackupId {
            await loadBackupDetail(backupId: bkId)
        }
    }

    private func showPresets(_ browse: LibraryBrowseResult, keepSelection: Bool) {
        presets = browse.presets
        folders = browse.folders
        if let sel = selectedFolder,
           !folders.contains(where: { $0.caseInsensitiveCompare(sel) == .orderedSame }) {
            selectedFolder = nil
        }
        if !keepSelection || (selectedPresetId != nil && !presets.contains(where: { $0.id == selectedPresetId })) {
            selectedPresetId = nil
            selectedPresetDetail = nil
        }
    }

    private func showBackups(_ list: [LibraryBackupListItem]) {
        backups = list
        guard let bkId = selectedBackupId, !list.contains(where: { $0.backupId == bkId }) else { return }
        backupReqSeq &+= 1   // its details may still be on their way
        selectedBackupId = nil
        selectedBackupInspection = nil
        backupDetailLoading = false
        backupDetailError = nil
    }

    func loadPresetDetail(id: String) async {
        detailReqSeq &+= 1
        let seq = detailReqSeq
        selectedPresetId = id
        detailLoading = true
        detailError = nil
        metaSaveStatus = ""
        let store = self.libraryStore
        do {
            let (record, hasIr) = try await Task.detached(priority: .userInitiated) {
                let rec = try store.getPreset(id: id)
                let ir = store.hasLocalIR(md5: rec.entry.irMd5)
                return (rec, ir)
            }.value
            guard seq == detailReqSeq else { return }
            selectedPresetDetail = LibraryPresetDetail(
                id: record.id,
                name: record.entry.name,
                tags: record.entry.tags,
                folder: record.entry.folder,
                favorite: record.entry.favorite,
                notes: record.entry.notes ?? "",
                addedAt: record.entry.addedAt,
                updatedAt: record.entry.updatedAt,
                hasLocalIr: hasIr,
                preset: record.preset,
                rawData: record.rawData,
                warnings: record.warnings
            )
            detailError = nil
        } catch {
            guard seq == detailReqSeq else { return }
            selectedPresetDetail = nil
            detailError = error.localizedDescription
        }
        if seq == detailReqSeq {
            detailLoading = false
        }
    }

    func loadBackupDetail(backupId: String) async {
        backupReqSeq &+= 1
        let seq = backupReqSeq
        selectedBackupId = backupId
        backupDetailLoading = true
        backupDetailError = nil
        let store = self.libraryStore, before = beforeDiskRead
        do {
            let insp = try await Task.detached(priority: .userInitiated) {
                await before?(.backupDetail(backupId))
                return try store.inspectBackup(backupId: backupId)
            }.value
            guard seq == backupReqSeq else { return }
            selectedBackupInspection = insp
            backupDetailError = nil
        } catch {
            guard seq == backupReqSeq else { return }
            selectedBackupInspection = nil
            backupDetailError = error.localizedDescription
        }
        if seq == backupReqSeq {
            backupDetailLoading = false
        }
    }

    // MARK: - Serialized Local Metadata Updates (never mutates original .nano-preset.json)

    /// Enqueues a metadata mutation so rapid consecutive edits (e.g. adding multiple tags quickly)
    /// execute strictly in order, always reading the latest entry state before persisting under `.index.lock`.
    @discardableResult
    func enqueueMetaUpdate(
        id: String,
        buildPatch: @escaping @MainActor (LibraryBrowseItem?) -> LibraryMetaPatch?
    ) async -> Bool {
        let prev = metaQueueTail
        let task = Task<Bool, Never> { @MainActor in
            if let prev { await prev.value }
            let latest = self.presets.first(where: { $0.id == id })
            guard let patch = buildPatch(latest) else { return true }
            return await self.persistMetaPatch(id: id, patch: patch)
        }
        metaQueueTail = Task<Void, Never> { _ = await task.value }
        return await task.value
    }

    func waitForPendingMetaUpdates() async {
        if let tail = metaQueueTail {
            await tail.value
        }
    }

    private func persistMetaPatch(id: String, patch: LibraryMetaPatch) async -> Bool {
        let store = self.libraryStore
        let delayMs = self.metaWriteDelayMs
        do {
            let (updatedEntry, browseFolders, hasIr) = try await Task.detached(priority: .userInitiated) {
                if delayMs > 0 {
                    try? await Task.sleep(for: .milliseconds(delayMs))
                }
                let entry = try store.updateMetadata(
                    id: id,
                    tags: patch.tags,
                    folder: patch.folder,
                    notes: patch.notes,
                    favorite: patch.favorite,
                    requireExistingFolder: true
                )
                let idx = try store.loadIndex()
                let ir = store.hasLocalIR(md5: entry.irMd5)
                return (entry, idx.folders, ir)
            }.value

            folders = browseFolders
            let newItem = LibraryBrowseItem(id: id, entry: updatedEntry, hasLocalIr: hasIr)
            if let idx = presets.firstIndex(where: { $0.id == id }) {
                presets[idx] = newItem
            }
            if var detail = selectedPresetDetail, detail.id == id {
                detail.favorite = updatedEntry.favorite
                detail.folder = updatedEntry.folder
                detail.tags = updatedEntry.tags
                detail.notes = updatedEntry.notes ?? ""
                detail.updatedAt = updatedEntry.updatedAt
                selectedPresetDetail = detail
            }
            metaSaveStatus = "Saved"
            return true
        } catch {
            dropAlert = LibraryAlert(tone: .error, text: error.localizedDescription)
            return false
        }
    }

    func toggleFavorite(id: String) {
        Task {
            _ = await enqueueMetaUpdate(id: id) { latest in
                let cur = latest?.favorite ?? (self.selectedPresetDetail?.id == id ? self.selectedPresetDetail?.favorite : nil) ?? false
                return LibraryMetaPatch(favorite: !cur)
            }
        }
    }

    func setFolder(id: String, folder: String?) {
        Task {
            _ = await enqueueMetaUpdate(id: id) { _ in
                if let folder,
                   !self.folders.contains(where: { $0.caseInsensitiveCompare(folder) == .orderedSame }) {
                    // Folder was deleted while this assignment was queued — do not resurrect it!
                    return nil
                }
                return LibraryMetaPatch(folder: .some(folder))
            }
        }
    }

    @discardableResult
    func addTag(id: String, rawTag: String) async -> Bool {
        let clean = rawTag.replacingOccurrences(of: ",", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return false }
        return await enqueueMetaUpdate(id: id) { latest in
            let cur = latest?.tags ?? (self.selectedPresetDetail?.id == id ? self.selectedPresetDetail?.tags : nil) ?? []
            if cur.contains(where: { $0.caseInsensitiveCompare(clean) == .orderedSame }) { return nil }
            return LibraryMetaPatch(tags: cur + [clean])
        }
    }

    @discardableResult
    func removeTag(id: String, tag: String) async -> Bool {
        return await enqueueMetaUpdate(id: id) { latest in
            let cur = latest?.tags ?? (self.selectedPresetDetail?.id == id ? self.selectedPresetDetail?.tags : nil) ?? []
            let next = cur.filter { $0.caseInsensitiveCompare(tag) != .orderedSame }
            if next == cur { return nil }
            return LibraryMetaPatch(tags: next)
        }
    }

    @discardableResult
    func saveNotes(id: String, notes: String) async -> Bool {
        return await enqueueMetaUpdate(id: id) { latest in
            let existing = latest?.notes ?? ""
            if existing == notes { return nil }
            return LibraryMetaPatch(notes: .some(notes))
        }
    }

    // MARK: - Folders CRUD (serialized on metaQueueTail with preset metadata updates)

    private func enqueueSerializedOp<T: Sendable>(
        _ op: @escaping @MainActor () async -> T
    ) async -> T {
        let prev = metaQueueTail
        let task = Task<T, Never> { @MainActor in
            if let prev { await prev.value }
            return await op()
        }
        metaQueueTail = Task<Void, Never> { _ = await task.value }
        return await task.value
    }

    @discardableResult
    func createFolder(_ name: String) async -> Result<String, Error> {
        await enqueueSerializedOp {
            let store = self.libraryStore
            do {
                let res = try await Task.detached(priority: .userInitiated) {
                    try store.createFolder(name)
                }.value
                self.folders = res.folders
                return .success(res.name)
            } catch {
                self.dropAlert = LibraryAlert(tone: .error, text: error.localizedDescription)
                return .failure(error)
            }
        }
    }

    @discardableResult
    func renameFolder(from oldName: String, to newName: String) async -> Result<String, Error> {
        await enqueueSerializedOp {
            let store = self.libraryStore
            do {
                let res = try await Task.detached(priority: .userInitiated) {
                    try store.renameFolder(from: oldName, to: newName)
                }.value
                if let sel = self.selectedFolder, sel.caseInsensitiveCompare(oldName) == .orderedSame {
                    self.selectedFolder = res.newName
                }
                await self.refreshAll(keepSelection: true)
                return .success(res.newName)
            } catch {
                self.dropAlert = LibraryAlert(tone: .error, text: error.localizedDescription)
                return .failure(error)
            }
        }
    }

    @discardableResult
    func deleteFolder(_ name: String) async -> Result<Int, Error> {
        await enqueueSerializedOp {
            let store = self.libraryStore
            do {
                let res = try await Task.detached(priority: .userInitiated) {
                    try store.deleteFolder(name)
                }.value
                if let sel = self.selectedFolder, sel.caseInsensitiveCompare(name) == .orderedSame {
                    self.selectedFolder = nil
                }
                await self.refreshAll(keepSelection: true)
                return .success(res.clearedCount)
            } catch {
                self.dropAlert = LibraryAlert(tone: .error, text: error.localizedDescription)
                return .failure(error)
            }
        }
    }

    // MARK: - Duplicate & Soft-Delete (to .trash/)

    @discardableResult
    func duplicatePreset(id: String) async -> Result<LibraryDuplicateResult, Error> {
        let store = self.libraryStore
        do {
            let res = try await Task.detached(priority: .userInitiated) {
                try store.duplicatePreset(id: id)
            }.value
            selectedPresetId = res.id
            await refreshAll(keepSelection: true)
            return .success(res)
        } catch {
            dropAlert = LibraryAlert(tone: .error, text: error.localizedDescription)
            return .failure(error)
        }
    }

    @discardableResult
    func trashPreset(id: String) async -> Result<LibraryTrashResult, Error> {
        let store = self.libraryStore
        do {
            let res = try await Task.detached(priority: .userInitiated) {
                try store.trashPreset(id: id)
            }.value
            if selectedPresetId == id {
                selectedPresetId = nil
                selectedPresetDetail = nil
            }
            await refreshAll(keepSelection: false)
            return .success(res)
        } catch {
            dropAlert = LibraryAlert(tone: .error, text: error.localizedDescription)
            return .failure(error)
        }
    }

    // MARK: - Import (Drag-and-Drop & File Picker — ZERO pedal writes!)

    /// Direct file-picker import path (wired directly to `NSOpenPanel` and directly testable in App tests).
    @discardableResult
    func importFromPickerURLs(_ urls: [URL]) async -> LibraryImportBatchResult {
        await runDiskImport(urls: urls)
    }

    /// Drag-and-drop import path (never writes to the pedal).
    @discardableResult
    func importDroppedURLs(_ urls: [URL]) async -> LibraryImportBatchResult {
        await runDiskImport(urls: urls)
    }

    private func runDiskImport(urls: [URL]) async -> LibraryImportBatchResult {
        guard !urls.isEmpty else {
            return LibraryImportBatchResult(results: [], importedCount: 0, backupCount: 0, rejectedCount: 0)
        }

        // Fast capture-file guard (case-insensitive) for pure capture drops/picks with clear inline message.
        if urls.allSatisfy({ LibraryStore.isForbiddenCaptureExtension($0.lastPathComponent) }) {
            let items = urls.map { url in
                LibraryImportItemResult(
                    name: url.lastPathComponent,
                    status: .rejected,
                    code: "capture.forbidden",
                    presetId: nil,
                    presetName: nil,
                    hasLocalIr: false,
                    backupData: nil,
                    backupPresetCount: 0,
                    backupComplete: false,
                    warnings: [],
                    error: LibraryCore.captureRejectMessage
                )
            }
            dropAlert = LibraryAlert(tone: .error, text: LibraryCore.captureRejectMessage)
            return LibraryImportBatchResult(results: items, importedCount: 0, backupCount: 0, rejectedCount: items.count)
        }

        let store = self.libraryStore
        let targetFolder = self.selectedFolder
        let delayMs = self.diskImportDelayMs
        do {
            let batch = try await Task.detached(priority: .userInitiated) {
                if delayMs > 0 {
                    try? await Task.sleep(for: .milliseconds(delayMs))
                }
                return try store.importFromDiskURLs(urls, folder: targetFolder, requireExistingFolder: true)
            }.value
            await handleImportBatchResult(batch)
            return batch
        } catch {
            dropAlert = LibraryAlert(tone: .error, text: error.localizedDescription)
            let fallback = LibraryImportItemResult(
                name: urls.first?.lastPathComponent ?? "import",
                status: .rejected,
                code: "import.failed",
                presetId: nil,
                presetName: nil,
                hasLocalIr: false,
                backupData: nil,
                backupPresetCount: 0,
                backupComplete: false,
                warnings: [],
                error: error.localizedDescription
            )
            return LibraryImportBatchResult(results: [fallback], importedCount: 0, backupCount: 0, rejectedCount: 1)
        }
    }

    private func handleImportBatchResult(_ batch: LibraryImportBatchResult) async {
        let items = batch.results
        let capRejected = items.filter { $0.code == "capture.forbidden" }
        let backupsFound = items.filter { $0.status == .backup }

        if !capRejected.isEmpty {
            dropAlert = LibraryAlert(tone: .error, text: LibraryCore.captureRejectMessage)
            if capRejected.count == items.count { return }
        }

        if items.count > 1 {
            if batch.importedCount > 0 {
                await refreshAll(keepSelection: true)
            }
            batchImportSummary = batch
            enqueueBackupDropPrompts(backupsFound)
            return
        }

        guard let only = items.first else { return }
        switch only.status {
        case .backup:
            enqueueBackupDropPrompts([only])
        case .rejected:
            dropAlert = LibraryAlert(tone: .error, text: "\(only.name): \(only.error ?? "Import failed.")")
        case .imported:
            selectedPresetId = only.presetId
            quickView = .all
            await refreshAll(keepSelection: true)
            if let firstWarn = only.warnings.first {
                dropAlert = LibraryAlert(tone: .warning, text: "Imported “\(only.presetName ?? only.name)” with note: \(firstWarn)")
            } else {
                dropAlert = nil
            }
        }
    }

    private func enqueueBackupDropPrompts(_ items: [LibraryImportItemResult]) {
        let prompts = items.compactMap { item -> LibraryBackupDropPrompt? in
            guard let data = item.backupData else { return nil }
            return LibraryBackupDropPrompt(
                name: item.name,
                backupData: data,
                presetCount: item.backupPresetCount,
                complete: item.backupComplete
            )
        }
        guard !prompts.isEmpty else { return }
        pendingBackupQueue.append(contentsOf: prompts)
        if pendingBackupDrop == nil {
            pendingBackupDrop = pendingBackupQueue.removeFirst()
        }
    }

    func advanceBackupDropQueue() {
        pendingBackupDrop = pendingBackupQueue.isEmpty ? nil : pendingBackupQueue.removeFirst()
    }

    @discardableResult
    func resolveBackupDrop(_ prompt: LibraryBackupDropPrompt, mode: LibraryBackupImportMode) async -> Result<LibraryBackupImportResult, Error> {
        let store = self.libraryStore
        let folderName: String? = {
            guard mode == .extractPresets else { return nil }
            let isoDate = ISO8601DateFormatter().string(from: Date()).prefix(10)
            return "Backup \(isoDate)"
        }()
        do {
            let res = try await Task.detached(priority: .userInitiated) {
                try store.importBackup(data: prompt.backupData, mode: mode, folder: folderName)
            }.value
            await refreshAll(keepSelection: true)
            advanceBackupDropQueue()
            return .success(res)
        } catch {
            dropAlert = LibraryAlert(tone: .error, text: error.localizedDescription)
            advanceBackupDropQueue()
            return .failure(error)
        }
    }

    // MARK: - Export Preset JSON & Backup Extract / Export

    /// Opens the Export JSON sheet draft with `includeIrWav` strictly OFF by default.
    func beginExport(for detail: LibraryPresetDetail) {
        exportDraft = LibraryExportDraft(
            libraryId: detail.id,
            presetName: detail.name,
            hasLocalIr: detail.hasLocalIr,
            isCloudIr: detail.isCloudIr,
            includeIrWav: false
        )
    }

    @discardableResult
    func exportPreset(id: String, to url: URL, includeIrWav: Bool = false) async -> Result<LibraryPresetExportResult, Error> {
        let store = self.libraryStore
        do {
            let res = try await Task.detached(priority: .userInitiated) {
                try store.exportPreset(id: id, to: url, includeIrWav: includeIrWav)
            }.value
            return .success(res)
        } catch {
            dropAlert = LibraryAlert(tone: .error, text: error.localizedDescription)
            return .failure(error)
        }
    }

    @discardableResult
    func extractBackupPreset(backupId: String, presetNumber: Int) async -> Result<LibrarySaveResult, Error> {
        let store = self.libraryStore
        do {
            let res = try await Task.detached(priority: .userInitiated) {
                try store.extractBackupPreset(backupId: backupId, presetNumber: presetNumber)
            }.value
            await refreshAll(keepSelection: true)
            return .success(res)
        } catch {
            dropAlert = LibraryAlert(tone: .error, text: error.localizedDescription)
            return .failure(error)
        }
    }

    @discardableResult
    func extractBackupAll(backupId: String) async -> Result<LibraryBackupExtractAllResult, Error> {
        let store = self.libraryStore
        let folderName = "Backup \(backupId.prefix(10))"
        do {
            let res = try await Task.detached(priority: .userInitiated) {
                try store.extractBackupAll(backupId: backupId, folder: folderName)
            }.value
            await refreshAll(keepSelection: true)
            return .success(res)
        } catch {
            dropAlert = LibraryAlert(tone: .error, text: error.localizedDescription)
            return .failure(error)
        }
    }

    @discardableResult
    func exportBackup(backupId: String, to url: URL) async -> Result<LibraryBackupExportResult, Error> {
        let store = self.libraryStore
        do {
            let res = try await Task.detached(priority: .userInitiated) {
                try store.exportBackup(backupId: backupId, to: url)
            }.value
            return .success(res)
        } catch {
            dropAlert = LibraryAlert(tone: .error, text: error.localizedDescription)
            return .failure(error)
        }
    }

    // MARK: - Native Panels & Finder

    func revealLibraryInFinder() {
        try? libraryStore.ensureLayout()
        NSWorkspace.shared.activateFileViewerSelecting([libraryStore.rootURL])
    }

    func openImportPanel() {
        let panel = NSOpenPanel()
        panel.title = "Import into Local Library"
        panel.message = "Select .nano-preset.json files, .nano-backup.json backups, or a preset folder (with irs/*.wav). Capture files (.cns, .nam, .bin) are rejected."
        panel.allowsMultipleSelection = true
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        let urls = panel.urls
        Task { _ = await importFromPickerURLs(urls) }
    }

    func runExportSavePanel(for draft: LibraryExportDraft, onSuccess: ((String) -> Void)? = nil) {
        let panel = NSSavePanel()
        panel.title = "Export Preset JSON"
        panel.message = draft.includeIrWav && draft.canIncludeIrWav
            ? "Saves .nano-preset.json and copies the cached IR WAV into irs/ beside it (without overwriting different files)."
            : "Saves a portable .nano-preset.json file (no tags, notes, serial numbers, or capture files)."
        panel.allowedContentTypes = [.json]
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        panel.nameFieldStringValue = PresetFileName.suggested(for: draft.presetName)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let wantIr = draft.includeIrWav && draft.canIncludeIrWav
        Task {
            switch await exportPreset(id: draft.libraryId, to: url, includeIrWav: wantIr) {
            case .success(let res):
                let suffix = res.includedIrWav ? " (with \(res.irWavFile ?? "IR WAV"))" : ""
                onSuccess?("Exported “\(draft.presetName)” to \(res.fileName)\(suffix).")
            case .failure:
                break
            }
        }
    }

    func runBackupExportSavePanel(backupId: String, onSuccess: ((String) -> Void)? = nil) {
        let panel = NSSavePanel()
        panel.title = "Export Pedal Backup JSON"
        panel.message = "Saves backup.nano-backup.json (never includes local manifest.json)."
        panel.allowedContentTypes = [.json]
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        panel.nameFieldStringValue = "nano-backup-\(backupId).nano-backup.json"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task {
            switch await exportBackup(backupId: backupId, to: url) {
            case .success(let res):
                onSuccess?("Exported backup to \(res.fileName).")
            case .failure:
                break
            }
        }
    }
}
