// Phase C modal sheets for Local Library:
//   - LibrarySendSheet (shared Import Summary Confirmation dialog semantics with MCP import_preset:
//     unsaved live edits ONLY, loudness warnings, missing capture/cab choices, expression OFF by default,
//     ZERO persistent shared cab-slot mic mutation checkbox!)
//   - LibraryExportSheet (Export JSON with "Include saved IR WAV" checkbox OFF by default; NEVER capture export)
//   - LibraryBackupDropSheet (Add to Backups or Extract N Presets to Library)
//   - LibraryBatchImportSummarySheet (>1 file import summary)
//   - LibraryFolderSheet, LibraryDeleteFolderSheet, LibraryDeletePresetSheet

import SwiftUI
import NanoCore

enum LibraryFolderPrompt: Identifiable {
    case create
    case rename(String)

    var id: String {
        switch self {
        case .create: "create"
        case .rename(let old): "rename:\(old)"
        }
    }
}

// MARK: - ViewModifier bundling all Phase C sheets

struct LibrarySheets: ViewModifier {
    @Environment(PedalStore.self) private var store

    private var lib: LibraryController { store.localLibrary }

    func body(content: Content) -> some View {
        @Bindable var store = store
        @Bindable var lib = lib
        return content
            .sheet(item: $store.librarySendConfirmation) { confirmation in
                LibrarySendSheet(confirmation: confirmation)
            }
            .sheet(item: $lib.exportDraft) { draft in
                LibraryExportSheet(draft: draft)
            }
            .sheet(item: $lib.pendingBackupDrop) { prompt in
                LibraryBackupDropSheet(prompt: prompt)
            }
            .sheet(isPresented: Binding(
                get: { lib.batchImportSummary != nil },
                set: { if !$0 { lib.batchImportSummary = nil } }
            )) {
                if let batch = lib.batchImportSummary {
                    LibraryBatchImportSummarySheet(batch: batch) {
                        lib.batchImportSummary = nil
                    }
                }
            }
    }
}

// MARK: - Send to Pedal Confirmation Sheet (matches MCP import_preset safety)

struct LibrarySendSheet: View {
    @Environment(PedalStore.self) private var store
    @Environment(CloudController.self) private var cloud
    @State private var draft: LibrarySendConfirmation
    @State private var applying = false

    init(confirmation: LibrarySendConfirmation) {
        _draft = State(initialValue: confirmation)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ModalTitle("Apply “\(draft.presetName)” to preset \(draft.presetNumber) as unsaved edits?")
                .padding(.bottom, 8)

            ModalText("Nothing is saved on the pedal until you click Save.")
                .padding(.bottom, 10)

            if draft.dirtyWarning {
                ModalText("Preset \(draft.presetNumber) currently has unsaved edits; applying this preset will replace them.", color: Theme.warn)
                    .padding(.bottom, 10)
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if !draft.loudnessNotices.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("LOUDNESS NOTICE")
                                .font(Theme.font(10, .semibold))
                                .tracking(Theme.em(0.12, 10))
                                .foregroundStyle(Theme.warn)
                            ForEach(draft.loudnessNotices, id: \.self) { line in
                                Text("• \(line)")
                                    .font(Theme.font(12))
                                    .foregroundStyle(Color(hex: 0xF3D6AD))
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color(hex: 0x292014), in: RoundedRectangle(cornerRadius: 6))
                        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color(hex: 0x6B4C24)))
                    }

                    if draft.captureIsMissing {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Capture “\(draft.missingCaptureName ?? "Unknown")” is not in a pedal slot:")
                                .font(Theme.font(12, .semibold))
                                .foregroundStyle(Theme.text)
                            Picker("", selection: $draft.missingCapture) {
                                Text("Keep pedal’s current capture").tag(PresetImportOptions.MissingReferencePolicy.keep)
                                Text("Turn capture block off").tag(PresetImportOptions.MissingReferencePolicy.bypass)
                            }
                            .pickerStyle(.radioGroup)
                            .labelsHidden()
                            if let uuid = draft.captureCloudUUID {
                                Button("Open Capture on Cortex Cloud") {
                                    store.librarySendConfirmation = nil
                                    _ = CaptureInfoPopover.openInCloud(uuid, store: store, cloud: cloud)
                                }
                                .buttonStyle(LinkStyle(size: 12))
                            }
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Theme.raised, in: RoundedRectangle(cornerRadius: 6))
                        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.line))
                    }

                    if draft.cabIsMissing {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Cab / IR “\(draft.missingCabName ?? "Unknown")” is not in a pedal slot:")
                                .font(Theme.font(12, .semibold))
                                .foregroundStyle(Theme.text)
                            Picker("", selection: $draft.missingCab) {
                                Text("Keep pedal’s current cab / IR").tag(PresetImportOptions.MissingReferencePolicy.keep)
                                Text("Turn cab block off").tag(PresetImportOptions.MissingReferencePolicy.bypass)
                            }
                            .pickerStyle(.radioGroup)
                            .labelsHidden()
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Theme.raised, in: RoundedRectangle(cornerRadius: 6))
                        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.line))
                    }

                    // Shared cab-slot mic difference: informational note ONLY (NO persistent mic write checkbox!).
                    if let micNote = draft.sharedCabMicDiffNote {
                        ModalText(micNote, color: Theme.warn)
                            .accessibilityIdentifier("lib-send-mic-note")
                    }

                    if draft.plan.hasExpressionInPreset {
                        Toggle(isOn: $draft.applyExpression) {
                            Text("Apply expression pedal assignments as live edits (off by default)")
                                .font(Theme.font(12))
                                .foregroundStyle(Theme.text)
                        }
                        .toggleStyle(.checkbox)
                        .accessibilityIdentifier("lib-send-expression-toggle")
                    }

                    if !draft.warnings.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("NOTES")
                                .font(Theme.font(10, .semibold))
                                .tracking(Theme.em(0.12, 10))
                                .foregroundStyle(Theme.dim)
                            ForEach(draft.warnings, id: \.self) { w in
                                Text("• \(w)")
                                    .font(Theme.font(12))
                                    .foregroundStyle(Theme.dim)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Theme.ws, in: RoundedRectangle(cornerRadius: 6))
                        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.lineSoft))
                    }
                }
            }
            .frame(maxHeight: 280)
            .padding(.bottom, 16)

            HStack(spacing: 8) {
                Spacer()
                Button("Cancel") {
                    store.librarySendConfirmation = nil
                }
                .buttonStyle(ThemedButton())
                .keyboardShortcut(.cancelAction)
                .disabled(applying)

                Button(applying ? "Applying…" : "Apply as live edits") {
                    applying = true
                    let confirmed = draft
                    Task {
                        _ = await store.confirmLibrarySend(confirmed)
                        applying = false
                    }
                }
                .buttonStyle(ThemedButton(kind: .primary))
                .keyboardShortcut(.defaultAction)
                .disabled(applying)
                .accessibilityIdentifier("lib-send-confirm-btn")
            }
        }
        .modalPanel(width: 520)
        .accessibilityIdentifier("lib-send-sheet")
    }
}

// MARK: - Export JSON Sheet (Include saved IR WAV OFF by default; NEVER capture export)

struct LibraryExportSheet: View {
    @Environment(PedalStore.self) private var store
    @State private var draft: LibraryExportDraft

    init(draft: LibraryExportDraft) {
        _draft = State(initialValue: draft)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ModalTitle("Export Preset JSON…")
                .padding(.bottom, 8)

            ModalText("Export “\(draft.presetName)” as a portable .nano-preset.json file. Local tags, folder, notes, serial numbers, and capture audio are never included.")
                .padding(.bottom, 14)

            Toggle(isOn: $draft.includeIrWav) {
                Text(draft.canIncludeIrWav
                     ? "Include saved IR WAV (off by default — copies the cached IR WAV into irs/ beside the exported JSON)"
                     : "Include saved IR WAV (unavailable: no local IR WAV is cached for this preset)")
                    .font(Theme.font(12))
                    .foregroundStyle(draft.canIncludeIrWav ? Theme.text : Theme.faint)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .toggleStyle(.checkbox)
            .disabled(!draft.canIncludeIrWav)
            .accessibilityIdentifier("lib-export-include-ir")
            .padding(.bottom, 18)

            HStack(spacing: 8) {
                Spacer()
                Button("Cancel") {
                    store.localLibrary.exportDraft = nil
                }
                .buttonStyle(ThemedButton())
                .keyboardShortcut(.cancelAction)

                Button("Export…") {
                    let selected = draft
                    store.localLibrary.exportDraft = nil
                    store.localLibrary.runExportSavePanel(for: selected) { msg in
                        store.toast(msg)
                    }
                }
                .buttonStyle(ThemedButton(kind: .primary))
                .keyboardShortcut(.defaultAction)
                .accessibilityIdentifier("lib-export-confirm-btn")
            }
        }
        .modalPanel(width: 500)
        .accessibilityIdentifier("lib-export-modal")
    }
}

// MARK: - Backup Drop / Pick Choice Sheet

struct LibraryBackupDropSheet: View {
    @Environment(PedalStore.self) private var store
    let prompt: LibraryBackupDropPrompt

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ModalTitle("Import Pedal Backup?")
                .padding(.bottom, 8)

            ModalText("“\(prompt.name)” is a Nano Cortex whole-pedal backup containing \(prompt.presetCount) non-empty preset\(prompt.presetCount == 1 ? "" : "s"). Choose how to import it:")
                .padding(.bottom, 18)

            HStack(spacing: 8) {
                Spacer()
                Button("Cancel") {
                    store.localLibrary.advanceBackupDropQueue()
                }
                .buttonStyle(ThemedButton())
                .keyboardShortcut(.cancelAction)

                Button("Add to Backups") {
                    Task {
                        if case .success(let res) = await store.localLibrary.resolveBackupDrop(prompt, mode: .addBackup),
                           let id = res.backupId {
                            store.toast("Added backup \(id) to Pedal Backups.")
                        }
                    }
                }
                .buttonStyle(ThemedButton())
                .accessibilityIdentifier("lib-backup-drop-add")

                if prompt.presetCount > 0 {
                    Button("Extract \(prompt.presetCount) Presets to Library") {
                        Task {
                            if case .success(let res) = await store.localLibrary.resolveBackupDrop(prompt, mode: .extractPresets) {
                                store.toast("Extracted \(res.extractedCount) preset\(res.extractedCount == 1 ? "" : "s") into Local Library.")
                            }
                        }
                    }
                    .buttonStyle(ThemedButton(kind: .primary))
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("lib-backup-drop-extract")
                }
            }
        }
        .modalPanel(width: 520)
        .accessibilityIdentifier("lib-backup-drop-modal")
    }
}

// MARK: - Batch Import Summary Sheet

struct LibraryBatchImportSummarySheet: View {
    let batch: LibraryImportBatchResult
    let onDone: () -> Void

    var body: some View {
        let imported = batch.results.filter { $0.status == .imported }
        let rejected = batch.results.filter { $0.status == .rejected }
        let backups = batch.results.filter { $0.status == .backup }

        VStack(alignment: .leading, spacing: 0) {
            ModalTitle("Import Summary")
                .padding(.bottom, 8)

            let bkPart = backups.isEmpty ? "" : ", found \(backups.count) backup\(backups.count == 1 ? "" : "s")"
            let rejPart = rejected.isEmpty ? "" : ", rejected \(rejected.count) file\(rejected.count == 1 ? "" : "s")"
            ModalText("Imported \(imported.count) preset\(imported.count == 1 ? "" : "s")\(bkPart)\(rejPart). Nothing was sent to the pedal.")
                .padding(.bottom, 12)

            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if !imported.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("IMPORTED (\(imported.count))")
                                .font(Theme.font(10, .semibold))
                                .tracking(Theme.em(0.12, 10))
                                .foregroundStyle(Theme.ok)
                            ForEach(imported) { item in
                                let irTag = item.hasLocalIr ? " (+ cached IR WAV)" : ""
                                let warnTag = item.warnings.isEmpty ? "" : " — \(item.warnings.joined(separator: " "))"
                                Text("• \(item.name) → \(item.presetName ?? item.name)\(irTag)\(warnTag)")
                                    .font(Theme.font(12))
                                    .foregroundStyle(Theme.text)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                    if !rejected.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("REJECTED (\(rejected.count))")
                                .font(Theme.font(10, .semibold))
                                .tracking(Theme.em(0.12, 10))
                                .foregroundStyle(Theme.danger)
                            ForEach(rejected) { item in
                                Text("• \(item.name): \(item.error ?? "Rejected")")
                                    .font(Theme.font(12))
                                    .foregroundStyle(Color(hex: 0xFFC5CE))
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
            }
            .frame(maxHeight: 240)
            .background(Theme.ws, in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.line))
            .padding(.bottom, 16)

            HStack {
                Spacer()
                Button("OK", action: onDone)
                    .buttonStyle(ThemedButton(kind: .primary))
                    .keyboardShortcut(.defaultAction)
            }
        }
        .modalPanel(width: 520)
        .accessibilityIdentifier("lib-batch-summary")
    }
}

// MARK: - Folder & Delete Confirmation Sheets

struct LibraryFolderSheet: View {
    @Environment(PedalStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let prompt: LibraryFolderPrompt
    @State private var name: String = ""
    @State private var error: String? = nil

    init(prompt: LibraryFolderPrompt) {
        self.prompt = prompt
        if case .rename(let old) = prompt {
            _name = State(initialValue: old)
        }
    }

    var body: some View {
        let isCreate: Bool = {
            if case .create = prompt { return true }
            return false
        }()
        VStack(alignment: .leading, spacing: 0) {
            ModalTitle(isCreate ? "New Folder" : "Rename Folder")
                .padding(.bottom, 8)
            ModalText(isCreate
                      ? "Folders organize presets locally in index.json without moving preset files."
                      : "Rename this folder and update all presets assigned to it.")
                .padding(.bottom, 12)

            SearchField(prompt: "Folder name (e.g. Live Set)", text: $name, onSubmit: commit)
                .padding(.bottom, 12)

            if let error {
                ModalText(error, color: Theme.danger)
                    .padding(.bottom, 12)
            }

            HStack(spacing: 8) {
                Spacer()
                Button("Cancel") { dismiss() }
                    .buttonStyle(ThemedButton())
                    .keyboardShortcut(.cancelAction)
                Button(isCreate ? "Create" : "Rename", action: commit)
                    .buttonStyle(ThemedButton(kind: .primary))
                    .keyboardShortcut(.defaultAction)
            }
        }
        .modalPanel(width: 420)
    }

    private func commit() {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            error = "Enter a folder name."
            return
        }
        Task {
            switch prompt {
            case .create:
                switch await store.localLibrary.createFolder(trimmed) {
                case .success: dismiss()
                case .failure(let err): error = err.localizedDescription
                }
            case .rename(let old):
                if trimmed == old { dismiss(); return }
                switch await store.localLibrary.renameFolder(from: old, to: trimmed) {
                case .success(let newName):
                    store.toast("Renamed folder to “\(newName)”.")
                    dismiss()
                case .failure(let err): error = err.localizedDescription
                }
            }
        }
    }
}

struct LibraryDeleteFolderSheet: View {
    @Environment(PedalStore.self) private var store
    let folderName: String
    let onDone: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ModalTitle("Delete Folder “\(folderName)”?")
                .padding(.bottom, 8)
            ModalText("The folder will be removed. All presets inside it stay safely in All Presets.")
                .padding(.bottom, 18)
            HStack(spacing: 8) {
                Spacer()
                Button("Cancel", action: onDone)
                    .buttonStyle(ThemedButton())
                    .keyboardShortcut(.cancelAction)
                Button("Delete Folder") {
                    Task {
                        if case .success = await store.localLibrary.deleteFolder(folderName) {
                            store.toast("Deleted folder “\(folderName)”. Presets kept in All Presets.")
                        }
                        onDone()
                    }
                }
                .buttonStyle(ThemedButton(kind: .primary))
                .keyboardShortcut(.defaultAction)
            }
        }
        .modalPanel(width: 420)
    }
}

struct LibraryDeletePresetSheet: View {
    @Environment(PedalStore.self) private var store
    let detail: LibraryPresetDetail
    let onDone: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ModalTitle("Move “\(detail.name)” to Trash?")
                .padding(.bottom, 8)
            ModalText("This moves the preset file into your library’s .trash/ folder. Nothing on your pedal is changed.")
                .padding(.bottom, 18)
            HStack(spacing: 8) {
                Spacer()
                Button("Cancel", action: onDone)
                    .buttonStyle(ThemedButton())
                    .keyboardShortcut(.cancelAction)
                Button("Move to Trash") {
                    Task {
                        if case .success = await store.localLibrary.trashPreset(id: detail.id) {
                            store.toast("Moved “\(detail.name)” to .trash/.")
                        }
                        onDone()
                    }
                }
                .buttonStyle(ThemedButton(kind: .primary))
                .keyboardShortcut(.defaultAction)
            }
        }
        .modalPanel(width: 420)
    }
}
