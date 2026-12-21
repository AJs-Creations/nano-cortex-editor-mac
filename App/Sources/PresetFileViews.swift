// Native macOS Save/Open panels and report sheet for single-preset JSON export & import.

import SwiftUI
import AppKit
import UniformTypeIdentifiers
import NanoCore

enum PresetFileReadError: Error, Equatable {
    case tooLarge(maxBytes: Int)
    case unreadable(String)

    var message: String {
        switch self {
        case .tooLarge(let maxBytes):
            "The file is larger than \(maxBytes / 1024) KB."
        case .unreadable(let detail):
            detail
        }
    }
}

enum PresetFileReader {
    /// Reads a preset file off the main thread while enforcing a strict byte bound BEFORE loading
    /// the whole file into memory (prevents main-thread hangs or OOM on huge/untrusted files).
    static func readBounded(url: URL, maxBytes: Int = NanoPresetChecker.maxBytesBackup) async throws -> Data {
        try await Task.detached(priority: .userInitiated) {
            if let values = try? url.resourceValues(forKeys: [.fileSizeKey]),
               let size = values.fileSize, size > maxBytes {
                throw PresetFileReadError.tooLarge(maxBytes: maxBytes)
            }
            let handle: FileHandle
            do {
                handle = try FileHandle(forReadingFrom: url)
            } catch {
                throw PresetFileReadError.unreadable("Could not open \(url.lastPathComponent): \(error.localizedDescription)")
            }
            defer { try? handle.close() }
            let data: Data
            do {
                data = try handle.read(upToCount: maxBytes + 1) ?? Data()
            } catch {
                throw PresetFileReadError.unreadable("Could not read \(url.lastPathComponent): \(error.localizedDescription)")
            }
            if data.count > maxBytes {
                throw PresetFileReadError.tooLarge(maxBytes: maxBytes)
            }
            return data
        }.value
    }
}

@MainActor
enum PresetFilePanels {
    /// Opens a native macOS save panel defaulting to `<sanitized-preset-name>.nano-preset.json`
    /// and writes the exported preset JSON.
    static func exportCurrentPreset(store: PedalStore) {
        if let refusal = store.presetFileRefusal {
            store.toast(refusal)
            return
        }
        let panel = NSSavePanel()
        panel.title = "Export Preset"
        panel.message = "Export the current preset as a nano-preset JSON file (captures are referenced only)."
        panel.allowedContentTypes = [.json]
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        panel.nameFieldStringValue = store.suggestedExportFileName()
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { _ = await store.exportCurrentPreset(to: url) }
    }

    /// Opens a native macOS open panel for `.json` preset files and imports the chosen file
    /// as unsaved live edits onto the current preset (never auto-saves).
    /// Pins the target preset identity BEFORE file I/O so a preset switch or reconnect while
    /// reading a slow file aborts cleanly instead of retargeting onto another preset.
    static func importPreset(store: PedalStore) {
        if let refusal = store.presetFileRefusal {
            store.toast(refusal)
            return
        }
        Task {
            guard let target = await store.captureImportTarget() else {
                store.toast(store.presetFileRefusal ?? "Connect your Nano Cortex to import a preset.")
                return
            }
            let panel = NSOpenPanel()
            panel.title = "Import Preset"
            panel.message = "Load a nano-preset JSON file as unsaved live edits on the current preset. Nothing is saved to the pedal automatically."
            panel.allowedContentTypes = [.json]
            panel.allowsMultipleSelection = false
            panel.canChooseDirectories = false
            guard panel.runModal() == .OK, let url = panel.url else { return }
            _ = await store.importPreset(from: url, target: target)
        }
    }
}

/// Sheet presenting validation errors, warnings, unapplied fields, mismatches, or mid-import abort details.
struct PresetImportReportSheet: View {
    @Environment(PedalStore.self) private var store
    let report: PresetImportReport

    private var title: String {
        switch report.status {
        case .applied: "Preset imported"
        case .appliedWithWarnings: "Preset imported with notes"
        case .aborted: "Import cancelled"
        case .failed: "Could not import preset"
        }
    }

    private var accentColor: Color {
        switch report.status {
        case .applied: Theme.ok
        case .appliedWithWarnings: Theme.warn
        case .aborted, .failed: Theme.danger
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Circle().fill(accentColor).frame(width: 8, height: 8)
                ModalTitle(title)
            }
            .padding(.bottom, 8)

            ModalText(report.summary).padding(.bottom, 12)

            if report.hasDetails {
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        if !report.errors.isEmpty {
                            section("Errors", color: Theme.danger, lines: report.errors.prefix(20).map {
                                $0.path.isEmpty ? $0.message : "\($0.path): \($0.message)"
                            })
                        }
                        if !report.mismatches.isEmpty {
                            section("Read-back mismatches", color: Theme.warn, lines: report.mismatches.map(\.description))
                        }
                        if !report.unapplied.isEmpty {
                            section("Not applied", color: Theme.warn, lines: report.unapplied)
                        }
                        let extraWarnings = report.warnings.filter { !report.unapplied.contains($0) }
                        if !extraWarnings.isEmpty {
                            section("Notes", color: Theme.dim, lines: extraWarnings)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                }
                .frame(maxHeight: 240)
                .background(Theme.raised, in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.line))
                .padding(.bottom, 14)
            }

            HStack(spacing: 8) {
                Spacer()
                if report.status == .applied || report.status == .appliedWithWarnings {
                    Button("Save as…") {
                        store.presetImportReport = nil
                        store.openSaveAs()
                    }
                    .buttonStyle(ThemedButton())
                }
                Button("Done") { store.presetImportReport = nil }
                    .buttonStyle(ThemedButton(kind: .primary))
                    .keyboardShortcut(.defaultAction)
                Button("") { store.presetImportReport = nil }
                    .keyboardShortcut(.cancelAction)
                    .opacity(0)
                    .frame(width: 0, height: 0)
            }
        }
        .modalPanel(width: 520)
        .accessibilityIdentifier("presetImportReportSheet")
    }

    private func section(_ heading: String, color: Color, lines: [String]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(heading.uppercased())
                .font(Theme.font(10, .semibold))
                .tracking(Theme.em(0.12, 10))
                .foregroundStyle(color)
            ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                Text("• \(line)")
                    .font(Theme.font(12))
                    .foregroundStyle(Theme.text)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
