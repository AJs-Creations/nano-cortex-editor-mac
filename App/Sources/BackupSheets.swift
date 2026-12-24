// Phase B UI: Interrupted/mute recovery banner, mandatory pre-flight confirmation sheet
// (with explicit firmware cab-relink warning), live progress/cancel sheet, blocked sheet,
// and backup result summary sheet. Styled to match Electron's pro/ui.css.

import SwiftUI
import NanoCore

/// Persistent amber warning strip under the header when a previous backup was interrupted or
/// Mute Guitar Output could not be confirmed restored. Never silently unmutes on reconnect.
struct BackupRecoveryBanner: View {
    @Environment(PedalStore.self) private var store
    let marker: BackupInterruptedMarker

    private var hasKnownOriginalMute: Bool { marker.originalMuteOutput != nil }

    private var bannerText: String {
        let originSuffix = marker.originPreset.map { " (Origin preset: \($0).)" } ?? ""
        return BackupPlan.interruptedBannerText + originSuffix
    }

    private var restoreLabel: String {
        if !hasKnownOriginalMute { return "Check Mute in Settings" }
        if store.backup.restoringMute { return "Restoring…" }
        return store.connected ? "Restore Mute Output" : "Reconnect to Restore Mute"
    }

    var body: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(Theme.warn)
                .frame(width: 7, height: 7)
            Text(bannerText)
                .font(Theme.font(12))
                .foregroundStyle(Color(hex: 0xF7DFC0))
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("backupRecoveryText")
            Spacer(minLength: 8)
            Button(restoreLabel) {
                guard hasKnownOriginalMute, store.canRestoreInterruptedMute else { return }
                Task { _ = await store.restoreInterruptedBackupMute() }
            }
            .buttonStyle(ThemedButton(kind: .primary, small: true))
            .disabled(!hasKnownOriginalMute || !store.canRestoreInterruptedMute)
            .accessibilityIdentifier("backupRecoveryRestore")
            Button("Dismiss") {
                store.dismissInterruptedBackupBanner()
            }
            .buttonStyle(ThemedButton(kind: .ghost, small: true))
            .accessibilityIdentifier("backupRecoveryDismiss")
        }
        .padding(.leading, 16)
        .padding(.trailing, 12)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(hex: 0x302418))
        .overlay(alignment: .bottom) { Rectangle().fill(Color(hex: 0x6B4C24)).frame(height: 1) }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("backupRecoveryBanner")
    }
}

/// Mandatory pre-flight confirmation sheet before switching a single preset.
/// Explicitly warns about Nano Cortex firmware cab-slot relinking (`cabSlot -1 -> N`).
struct BackupPreflightSheet: View {
    @Environment(PedalStore.self) private var store
    let info: BackupPreflightResult

    private var originName: String {
        let idx = max(0, info.originPreset - 1)
        return store.presetName(idx)
    }

    private var muteStep: String {
        if info.originalMuteOutput == true {
            return "Mute Guitar Output is already ON and will stay ON after the backup."
        }
        return "Turns Mute Guitar Output ON (confirmed from the pedal before switching anything) and restores it to OFF afterward."
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ModalTitle("Back Up Pedal (64 Presets)?")
                .padding(.bottom, 10)

            ModalText("Back up all 64 presets, footswitch assignments, and slot references into Nano Cortex Library/backups/.")
                .padding(.bottom, 12)

            VStack(alignment: .leading, spacing: 6) {
                bullet("Reads the full 64-preset list, footswitches, and pedal library first.")
                bullet(muteStep)
                bullet("Steps through \(info.usedCount) non-empty preset\(info.usedCount == 1 ? "" : "s") and returns to Preset \(info.originPreset) · “\(originName)”. \(info.emptyCount) empty slot\(info.emptyCount == 1 ? "" : "s") will be recorded as empty without loading them.")
                bullet("Never queries switched-off effects, and never saves capture files or serial numbers.")
            }
            .padding(.bottom, 14)

            VStack(alignment: .leading, spacing: 4) {
                Text("Firmware cab-slot relink notice")
                    .font(Theme.font(12, .semibold))
                    .foregroundStyle(Color(hex: 0xF3D6AD))
                Text(BackupPlan.cabRelinkWarning)
                    .font(Theme.font(12))
                    .foregroundStyle(Color(hex: 0xF3D6AD))
                    .lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(11)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(hex: 0x292014), in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color(hex: 0x6B4C24)))
            .accessibilityIdentifier("backupCabRelinkWarning")
            .padding(.bottom, 18)

            HStack(spacing: 8) {
                Spacer()
                Button("Cancel") {
                    store.backup.preflightOpen = false
                    store.backup.preflightInfo = nil
                }
                .buttonStyle(ThemedButton())
                .keyboardShortcut(.cancelAction)
                Button("Start Muted Backup") {
                    store.confirmAndStartBackup()
                }
                .buttonStyle(ThemedButton(kind: .primary))
                .keyboardShortcut(.defaultAction)
                .accessibilityIdentifier("backupStartButton")
            }
        }
        .modalPanel(width: 520)
        .accessibilityIdentifier("backupPreflightSheet")
    }

    private func bullet(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text("•").font(Theme.font(13)).foregroundStyle(Theme.dim)
            Text(text).font(Theme.font(12.5)).foregroundStyle(Theme.dim).lineSpacing(2).fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// Live progress sheet with Cancel button (stops after current preset and restores origin + Mute).
struct BackupProgressSheet: View {
    @Environment(PedalStore.self) private var store

    private var progress: BackupProgress {
        store.backup.progress ?? BackupProgress(phase: store.backup.phase, message: "Preparing backup…")
    }

    private var fraction: Double {
        guard progress.total > 0 else { return 0 }
        return min(1.0, max(0.0, Double(progress.done) / Double(progress.total)))
    }

    private var countText: String {
        guard progress.total > 0 else { return "Reading…" }
        let pct = Int((fraction * 100).rounded())
        return "\(progress.done) / \(progress.total) (\(pct)%)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ModalTitle("Backing Up Nano Cortex")
                .padding(.bottom, 10)

            if let muteStatus = progress.muteStatus, !muteStatus.isEmpty {
                Text(muteStatus)
                    .font(Theme.font(12))
                    .foregroundStyle(Theme.text)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(Theme.raised, in: Capsule())
                    .overlay(Capsule().strokeBorder(Theme.line))
                    .accessibilityIdentifier("backupMutePill")
                    .padding(.bottom, 10)
            }

            ModalText(progress.message.isEmpty ? "Preparing backup…" : progress.message)
                .accessibilityIdentifier("backupProgressText")
                .padding(.bottom, 12)

            HStack(spacing: 10) {
                GeometryReader { g in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Theme.raisedHi)
                        Capsule()
                            .fill(Theme.accent)
                            .frame(width: max(0, g.size.width * fraction))
                            .animation(.easeOut(duration: 0.15), value: fraction)
                    }
                }
                .frame(height: 8)

                Text(countText)
                    .font(Theme.font(12))
                    .monospacedDigit()
                    .foregroundStyle(Theme.dim)
                    .fixedSize()
                    .accessibilityIdentifier("backupProgressCount")
            }
            .padding(.bottom, 18)

            HStack(spacing: 8) {
                Spacer()
                Button(store.backup.cancelRequested ? "Cancelling after current preset…" : "Cancel Backup") {
                    store.cancelBackup()
                }
                .buttonStyle(ThemedButton())
                .disabled(store.backup.cancelRequested)
                .accessibilityIdentifier("backupCancelButton")
            }
        }
        .modalPanel(width: 480)
        .interactiveDismissDisabled(true)
        .accessibilityIdentifier("backupProgressSheet")
    }
}

/// Sheet shown when pre-flight blocks starting a backup (dirty edits, disconnected, busy, mute unreadable, etc.).
struct BackupBlockedSheet: View {
    @Environment(PedalStore.self) private var store
    let message: String

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ModalTitle("Cannot start backup")
                .padding(.bottom, 10)
            ModalText(message)
                .padding(.bottom, 18)
            HStack {
                Spacer()
                Button("OK") { store.backup.blockedMessage = nil }
                    .buttonStyle(ThemedButton(kind: .primary))
                    .keyboardShortcut(.defaultAction)
                Button("") { store.backup.blockedMessage = nil }
                    .keyboardShortcut(.cancelAction)
                    .opacity(0)
                    .frame(width: 0, height: 0)
            }
        }
        .modalPanel(width: 440)
        .accessibilityIdentifier("backupBlockedSheet")
    }
}

/// Summary sheet displayed when a backup completes, finishes with warnings/partial slots, is cancelled, or fails.
struct BackupResultSheet: View {
    @Environment(PedalStore.self) private var store
    let result: BackupRunResult

    private var title: String {
        switch result.phase {
        case .done: "Backup Complete"
        case .partial: "Backup Finished with Notes"
        case .cancelled: "Backup Cancelled (Incomplete)"
        case .interrupted: "Backup Interrupted"
        default: "Backup Failed"
        }
    }

    private var dotColor: Color {
        switch result.phase {
        case .done: Theme.ok
        case .partial, .cancelled: Theme.warn
        default: Theme.danger
        }
    }

    private var bypassedSlotCount: Int {
        result.bypassedUnreadSlots.reduce(0) { $0 + $1.slots.count }
    }

    private func savedSummaryLine(id: String, counts c: BackupCounts, complete: Bool) -> String {
        var parts = ["\(c.ok) ok", "\(c.empty) empty"]
        if c.partial > 0 { parts.append("\(c.partial) partial") }
        if c.failed > 0 { parts.append("\(c.failed) failed") }
        return "Saved to Nano Cortex Library/backups/\(id)/ (\(parts.joined(separator: ", ")) — \(complete ? "complete backup" : "incomplete"))."
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Circle().fill(dotColor).frame(width: 8, height: 8)
                ModalTitle(title)
            }
            .padding(.bottom, 10)

            VStack(alignment: .leading, spacing: 8) {
                if let err = result.error, !err.isEmpty {
                    ModalText(err, color: Theme.warn)
                }

                if let id = result.backupId {
                    ModalText(savedSummaryLine(id: id, counts: result.counts, complete: result.complete))
                }

                if bypassedSlotCount > 0 {
                    ModalText(
                        "\(bypassedSlotCount) switched-off effect\(bypassedSlotCount == 1 ? "" : "s") across \(result.bypassedUnreadSlots.count) preset\(result.bypassedUnreadSlots.count == 1 ? "" : "s") were not queried for pedal safety and are recorded transparently as unread (status: ok).",
                        color: Theme.dim
                    )
                }

                if let warn = result.originRestoreWarning {
                    ModalText(warn, color: Theme.warn)
                } else if let warn = result.muteRestoreWarning {
                    ModalText(warn, color: Theme.warn)
                } else if result.phase == .interrupted {
                    ModalText(BackupPlan.interruptedBannerText, color: Theme.warn)
                } else if result.originSkippedEmpty {
                    let origNote = result.originNote ?? "Origin Preset \(result.originPreset) is empty and was not reloaded."
                    let muteNote = result.originalMuteOutput == true
                        ? "Kept Mute Guitar Output ON."
                        : (result.muteRestored ? "Restored Mute Guitar Output to OFF." : "Mute Guitar Output may still be ON.")
                    ModalText("\(origNote) \(muteNote)", color: Theme.dim)
                } else if result.switchedAny || result.muteWasForcedOn {
                    let origPart = result.originRestored ? "Returned to Preset \(result.originPreset)" : "Could not return to Preset \(result.originPreset)"
                    let mutePart = result.originalMuteOutput == true
                        ? "kept Mute Guitar Output ON."
                        : (result.muteRestored ? "restored Mute Guitar Output to OFF." : "Mute Guitar Output may still be ON.")
                    ModalText("\(origPart) and \(mutePart)", color: (result.originRestored && result.muteRestored) ? Theme.dim : Theme.warn)
                }

                if !result.errors.isEmpty, result.error == nil {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(Array(result.errors.prefix(10).enumerated()), id: \.offset) { _, e in
                                let prefix = e.preset.map { "Preset \($0): " } ?? ""
                                Text("• \(prefix)\(e.message)")
                                    .font(Theme.font(12))
                                    .foregroundStyle(Theme.danger)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                    }
                    .frame(maxHeight: 160)
                    .background(Theme.raised, in: RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.line))
                }
            }
            .padding(.bottom, 18)

            HStack {
                Spacer()
                Button("Done") { store.backup.result = nil }
                    .buttonStyle(ThemedButton(kind: .primary))
                    .keyboardShortcut(.defaultAction)
                Button("") { store.backup.result = nil }
                    .keyboardShortcut(.cancelAction)
                    .opacity(0)
                    .frame(width: 0, height: 0)
            }
        }
        .modalPanel(width: 520)
        .accessibilityIdentifier("backupResultSheet")
    }
}

/// ViewModifier bundling all Phase B backup sheets cleanly so `ContentView` stays readable.
struct BackupSheets: ViewModifier {
    @Environment(PedalStore.self) private var store

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: Binding(
                get: { store.backup.preflightOpen && store.backup.preflightInfo != nil },
                set: { if !$0 { store.backup.preflightOpen = false; store.backup.preflightInfo = nil } }
            )) {
                if let info = store.backup.preflightInfo {
                    BackupPreflightSheet(info: info)
                }
            }
            .sheet(isPresented: Binding(
                get: { store.backup.running },
                set: { _ in }
            )) {
                BackupProgressSheet()
            }
            .sheet(isPresented: Binding(
                get: { store.backup.blockedMessage != nil },
                set: { if !$0 { store.backup.blockedMessage = nil } }
            )) {
                if let msg = store.backup.blockedMessage {
                    BackupBlockedSheet(message: msg)
                }
            }
            .sheet(isPresented: Binding(
                get: { store.backup.result != nil },
                set: { if !$0 { store.backup.result = nil } }
            )) {
                if let res = store.backup.result {
                    BackupResultSheet(result: res)
                }
            }
    }
}
