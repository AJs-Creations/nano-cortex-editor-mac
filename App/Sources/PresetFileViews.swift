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
    static func importPreset(store: PedalStore) {
        if let refusal = store.presetFileRefusal {
            store.toast(refusal)
            return
        }
        let panel = NSOpenPanel()
        panel.title = "Import Preset"
        panel.message = "Load a nano-preset JSON file as unsaved live edits on the current preset. Nothing is saved to the pedal automatically."
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let fileName = url.lastPathComponent
        Task {
            do {
                let data = try await PresetFileReader.readBounded(url: url)
                _ = await store.importPreset(data: data, fileName: fileName)
            } catch let err as PresetFileReadError {
                let msg = err.message
                store.append("Import failed: \(msg)")
                store.toast(msg)
                let findings: [PresetFormatFinding] = {
                    if case .tooLarge = err { return [PresetFormatFinding(code: "file.tooLarge", path: "", message: msg)] }
                    return []
                }()
                store.presetImportReport = PresetImportReport(
                    status: .failed,
                    presetName: fileName,
                    fileName: fileName,
                    summary: msg,
                    errors: findings,
                    warnings: [],
                    unapplied: [],
                    mismatches: []
                )
            } catch {
                let msg = "Could not read \(fileName): \(error.localizedDescription)"
                store.append("Import failed: \(msg)")
                store.toast(msg)
                store.presetImportReport = PresetImportReport(
                    status: .failed,
                    presetName: fileName,
                    fileName: fileName,
                    summary: msg,
                    errors: [],
                    warnings: [],
                    unapplied: [],
                    mismatches: []
                )
            }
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
