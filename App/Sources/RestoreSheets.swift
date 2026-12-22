// Phase D UI: Mid-restore recovery banner (Resume Remaining / Restore Mute & Stop),
// verified backup picker sheet, Pre-flight Dry-Run & Conflict Resolution sheet,
// live progress/cancel sheet, unexpected pedal changes sheet, blocked sheet,
// and exportable plain-text Restore Report sheet.

import SwiftUI
import AppKit
import UniformTypeIdentifiers
import NanoCore

// MARK: - Mid-Restore Recovery Banner

/// Persistent amber warning strip when a restore is paused/interrupted or Mute could not be restored.
/// NEVER auto-resumes or auto-unmutes on reconnect. Disables AND guards Restore Mute & Stop when
/// `originalMuteOutput` is unknown (`nil`).
struct RestoreRecoveryBanner: View {
    @Environment(PedalStore.self) private var store
    let journal: RestoreJournal

    private var hasKnownOriginalMute: Bool { journal.originalMuteOutput != nil }

    private var bannerText: String {
        let total = journal.targetSlots.count
        let done = journal.completedSlots.count
        let slotText = journal.currentSlot.map { " at Preset \($0)" } ?? ""
        if !hasKnownOriginalMute {
            return "Restore stopped\(slotText) (\(done) of \(total) done). Original Mute Guitar Output state was unknown — check Settings → Device → Monitoring before playing."
        }
        return "Restore paused\(slotText) (\(done) of \(total) done). \(RestorePlan.pausedBannerText)"
    }

    private var stopButtonLabel: String {
        if !hasKnownOriginalMute { return "Check Mute in Settings" }
        if store.restore.restoringMute { return "Restoring Mute…" }
        return store.connected ? "Restore Mute & Stop" : "Reconnect to Restore Mute"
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
                .accessibilityIdentifier("restoreRecoveryText")
            Spacer(minLength: 8)
            if !journal.pendingSlots.isEmpty {
                Button("Resume Remaining (\(journal.pendingSlots.count))") {
                    guard store.canResumePausedRestore else { return }
                    store.resumePausedRestore(allowUnexpectedChanges: false)
                }
                .buttonStyle(ThemedButton(kind: .primary, small: true))
                .disabled(!store.canResumePausedRestore)
                .accessibilityIdentifier("restoreRecoveryResume")
            }
            if hasKnownOriginalMute {
                Button(stopButtonLabel) {
                    guard store.canRestorePausedMute else { return }
                    Task { _ = await store.restorePausedMuteAndStop() }
                }
                .buttonStyle(ThemedButton(kind: .ghost, small: true))
                .disabled(!store.canRestorePausedMute)
                .accessibilityIdentifier("restoreRecoveryStop")
            } else {
                // Unknown originalMuteOutput: ZERO mute writes allowed; provide safe explicit Dismiss after user checks Settings!
                Button("I Checked Mute — Dismiss") {
                    _ = store.dismissUnknownMuteRestoreJournal()
                }
                .buttonStyle(ThemedButton(kind: .ghost, small: true))
                .disabled(store.restore.running || store.restore.restoringMute || store.backup.running)
                .accessibilityIdentifier("restoreRecoveryDismissUnknownMute")
            }
        }
        .padding(.leading, 16)
        .padding(.trailing, 12)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(hex: 0x302418))
        .overlay(alignment: .bottom) { Rectangle().fill(Color(hex: 0x6B4C24)).frame(height: 1) }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("restoreRecoveryBanner")
    }
}

struct RestoreJournalInvalidBanner: View {
    let message: String
    var body: some View {
        HStack(spacing: 10) {
            Circle().fill(Theme.danger).frame(width: 7, height: 7)
            Text(message)
                .font(Theme.font(12))
                .foregroundStyle(Color(hex: 0xFFC5CE))
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
        }
        .padding(.leading, 16)
        .padding(.trailing, 12)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(hex: 0x32161B))
        .overlay(alignment: .bottom) { Rectangle().fill(Theme.danger.opacity(0.6)).frame(height: 1) }
        .accessibilityIdentifier("restoreJournalInvalidBanner")
    }
}

// MARK: - Verified Backup Picker Sheet (File -> Restore from Backup…)

struct RestoreBackupPickerSheet: View {
    @Environment(PedalStore.self) private var store
    @State private var selectedId: String? = nil

    private func isVerified(_ item: LibraryBackupListItem) -> Bool {
        guard item.manifestValid, item.digestVerified, item.hasBackupFile, let m = item.manifest else { return false }
        return m.state != .inProgress && !m.inProgress
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ModalTitle("Choose a Backup to Restore")
                .padding(.bottom, 8)
            ModalText("Select a verified backup from Nano Cortex Library/backups/ to preview changes before writing anything to the pedal.")
                .padding(.bottom, 12)

            ScrollView {
                VStack(spacing: 6) {
                    ForEach(store.restore.pickerBackups, id: \.backupId) { bk in
                        let verified = isVerified(bk)
                        let picked = selectedId == bk.backupId
                        Button {
                            if verified { selectedId = bk.backupId }
                        } label: {
                            HStack(spacing: 10) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(bk.backupId)
                                        .font(Theme.font(13, .semibold))
                                        .foregroundStyle(verified ? Theme.text : Theme.faint)
                                    let countsText: String = {
                                        if let c = bk.manifest?.counts {
                                            return "\(c.ok + c.partial) used · \(c.empty) empty" + (bk.manifest?.firmware.map { " · FW \($0)" } ?? "")
                                        }
                                        return bk.hasBackupFile ? "Unverified" : "No backup file"
                                    }()
                                    Text(countsText)
                                        .font(Theme.font(11.5))
                                        .foregroundStyle(Theme.dim)
                                }
                                Spacer()
                                let badge: String = !bk.manifestValid ? "Invalid manifest"
                                    : !verified ? "Unverified / In Progress"
                                    : (bk.manifest?.state == .complete ? "Complete" : (bk.manifest?.state.rawValue.capitalized ?? "Partial"))
                                LibraryBadge(text: badge, tone: (verified && bk.manifest?.state == .complete) ? .ok : .warn)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 9)
                            .background(picked ? Theme.activeRow : Theme.ws, in: RoundedRectangle(cornerRadius: 6))
                            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(picked ? Theme.accent : Theme.line))
                        }
                        .buttonStyle(.plain)
                        .disabled(!verified)
                        .accessibilityIdentifier("restore-pick-backup-\(bk.backupId)")
                    }
                }
            }
            .frame(maxHeight: 280)
            .padding(.bottom, 16)

            HStack(spacing: 8) {
                Spacer()
                Button("Cancel") {
                    store.restore.pickerOpen = false
                }
                .buttonStyle(ThemedButton())
                .keyboardShortcut(.cancelAction)

                Button("Review Restore…") {
                    guard let id = selectedId else { return }
                    Task { _ = await store.requestRestoreBackup(backupId: id) }
                }
                .buttonStyle(ThemedButton(kind: .primary))
                .disabled(selectedId == nil)
                .keyboardShortcut(.defaultAction)
                .accessibilityIdentifier("restorePickerConfirm")
            }
        }
        .modalPanel(width: 540)
        .onAppear {
            if selectedId == nil {
                selectedId = store.restore.pickerBackups.first(where: isVerified)?.backupId
            }
        }
        .accessibilityIdentifier("restoreBackupPickerSheet")
    }
}

// MARK: - Pre-flight Dry-Run & Conflict Resolution Sheet

struct RestoreReviewSheet: View {
    @Environment(PedalStore.self) private var store
    @Environment(CloudController.self) private var cloud
    @State private var localIrAlertError: String? = nil

    private var reviewBinding: Binding<RestoreReviewSession?> {
        Binding(
            get: { store.restore.reviewSession },
            set: { store.restore.reviewSession = $0 }
        )
    }

    var body: some View {
        if let rev = store.restore.reviewSession {
            let dry = RestorePlan.analyzeDryRun(
                backup: rev.validatedBackup.backup,
                pedal: store.buildRestorePedalSnapshot(),
                localIrMap: rev.localIrMap,
                mode: rev.mode,
                selectedSlots: rev.selectedSlots,
                formatWarnings: rev.validatedBackup.summary.warnings
            )
            let targetCount = dry.targetSlots.count
            let slotDiffCount = dry.captureSlotDiffs.count + dry.cabSlotDiffs.count

            VStack(alignment: .leading, spacing: 0) {
                ModalTitle("Restore from Backup · \(rev.validatedBackup.backupId)")
                    .padding(.bottom, 10)

                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        // Backup Summary
                        summaryBox(dry: dry, backupId: rev.validatedBackup.backupId)

                        // Mode Switcher + Back Up Current Pedal First + Re-check Pedal
                        HStack(spacing: 8) {
                            HStack(spacing: 2) {
                                modeButton(title: "Full Restore (64)", selected: rev.mode == .full, id: "restore-mode-full") {
                                    store.restore.reviewSession?.mode = .full
                                    store.restore.reviewSession?.restoreFootswitches = true
                                }
                                modeButton(title: "Selected Presets Only", selected: rev.mode == .selected, id: "restore-mode-selected") {
                                    store.restore.reviewSession?.mode = .selected
                                    store.restore.reviewSession?.restoreFootswitches = false
                                }
                            }
                            .padding(2)
                            .background(Theme.ws, in: RoundedRectangle(cornerRadius: 6))
                            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.line))

                            Spacer()

                            Button("Back Up Current Pedal First") {
                                // Close review sheet cleanly and launch the standard muted backup preflight!
                                store.restore.reviewSession = nil
                                _ = store.requestBackupPedal()
                            }
                            .buttonStyle(ThemedButton(small: true))
                            .accessibilityIdentifier("restore-backup-first-btn")

                            Button("Re-check Pedal") {
                                Task { await store.recheckPedalForRestoreReview() }
                            }
                            .buttonStyle(ThemedButton(kind: .ghost, small: true))
                            .accessibilityIdentifier("restore-recheck-btn")
                        }

                        if let msg = rev.statusMessage, !msg.isEmpty {
                            Text(msg)
                                .font(Theme.font(11.5))
                                .foregroundStyle(Theme.ok)
                        }
                        if let err = localIrAlertError {
                            Text(err)
                                .font(Theme.font(11.5))
                                .foregroundStyle(Theme.danger)
                        }

                        // Selected presets picker
                        if rev.mode == .selected {
                            selectedSlotsPicker(rev: rev)
                        }

                        // Missing Captures table (zero capture files ever stored!)
                        if !dry.missingCaptures.isEmpty {
                            missingCapturesSection(items: dry.missingCaptures, rev: rev)
                        }

                        // Missing Cabs / IRs table (with optional verified local IR WAV upload!)
                        if !dry.missingCabs.isEmpty {
                            missingCabsSection(items: dry.missingCabs, rev: rev)
                        }

                        // Options (shared slots OFF by default; expression OFF by default)
                        VStack(alignment: .leading, spacing: 8) {
                            SectionLabel(text: "Restore Options")
                            optionToggle(
                                isOn: Binding(
                                    get: { store.restore.reviewSession?.restoreSlots ?? false },
                                    set: { store.restore.reviewSession?.restoreSlots = $0 }
                                ),
                                text: "Restore capture & cab slot assignments (\(slotDiffCount) difference\(slotDiffCount == 1 ? "" : "s") — OFF by default; changing a shared slot or factory cab mic affects every preset using it)",
                                id: "restore-slots-opt"
                            )
                            optionToggle(
                                isOn: Binding(
                                    get: { store.restore.reviewSession?.restoreFootswitches ?? false },
                                    set: { store.restore.reviewSession?.restoreFootswitches = $0 }
                                ),
                                text: "Restore footswitch assignments (IA / IB / IIA / IIB; \(dry.footswitchDiffs.count) difference\(dry.footswitchDiffs.count == 1 ? "" : "s"))",
                                id: "restore-footswitches-opt"
                            )
                            optionToggle(
                                isOn: Binding(
                                    get: { store.restore.reviewSession?.ensureEmptyCleared ?? true },
                                    set: { store.restore.reviewSession?.ensureEmptyCleared = $0 }
                                ),
                                text: "Clear pedal slots marked empty in backup (\(dry.emptySlotsToDelete.count) currently used)",
                                id: "restore-clear-empty-opt"
                            )
                            optionToggle(
                                isOn: Binding(
                                    get: { store.restore.reviewSession?.applyExpression ?? false },
                                    set: { store.restore.reviewSession?.applyExpression = $0 }
                                ),
                                text: "Restore expression pedal assignments (OFF by default)",
                                id: "restore-expression-opt"
                            )
                        }
                        .padding(10)
                        .background(Theme.ws, in: RoundedRectangle(cornerRadius: 6))
                        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.lineSoft))

                        // Explicit firmware cab-relink warning
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Firmware cab-slot relink notice")
                                .font(Theme.font(12, .semibold))
                                .foregroundStyle(Color(hex: 0xF3D6AD))
                            Text(dry.cabRelinkWarning)
                                .font(Theme.font(12))
                                .foregroundStyle(Color(hex: 0xF3D6AD))
                                .lineSpacing(2)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color(hex: 0x292014), in: RoundedRectangle(cornerRadius: 6))
                        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color(hex: 0x6B4C24)))
                        .accessibilityIdentifier("restoreCabRelinkWarning")

                        // Backup format warnings
                        if !dry.summary.warnings.isEmpty {
                            VStack(alignment: .leading, spacing: 4) {
                                SectionLabel(text: "Backup Warnings")
                                ForEach(dry.summary.warnings.prefix(8), id: \.self) { w in
                                    Text("• \(w)")
                                        .font(Theme.font(11.5))
                                        .foregroundStyle(Theme.warn)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                        }

                        // Mandatory explicit safety acknowledgement checkbox on BOTH Full AND Selected modes!
                        let safetyText = rev.mode == .full
                            ? "I understand this will overwrite presets on my Nano Cortex (recommended: take a fresh backup first)."
                            : "I understand this will overwrite the \(targetCount) selected preset\(targetCount == 1 ? "" : "s") on my Nano Cortex (recommended: take a fresh backup first)."
                        Toggle(isOn: Binding(
                            get: { store.restore.reviewSession?.safetyAcked ?? false },
                            set: { store.restore.reviewSession?.safetyAcked = $0 }
                        )) {
                            Text(safetyText)
                                .font(Theme.font(12.5, .medium))
                                .foregroundStyle(Theme.text)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .toggleStyle(.checkbox)
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Theme.raised, in: RoundedRectangle(cornerRadius: 6))
                        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.accent.opacity(0.5)))
                        .accessibilityIdentifier("restoreSafetyConfirm")
                    }
                    .padding(.trailing, 4)
                }
                .frame(maxHeight: 500)
                .padding(.bottom, 14)

                HStack(spacing: 8) {
                    Spacer()
                    Button("Cancel") {
                        store.restore.reviewSession = nil
                    }
                    .buttonStyle(ThemedButton())
                    .keyboardShortcut(.cancelAction)

                    Button("Restore \(targetCount) Preset\(targetCount == 1 ? "" : "s")") {
                        store.confirmAndStartRestore()
                    }
                    .buttonStyle(ThemedButton(kind: .primary))
                    .disabled(targetCount == 0 || !rev.safetyAcked)
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("restoreStartButton")
                }
            }
            .modalPanel(width: 680)
            .accessibilityIdentifier("restoreReviewSheet")
            .alert(
                "Send Local IR WAV to Pedal?",
                isPresented: Binding(
                    get: { store.restore.reviewSession?.localIrConfirmTarget != nil },
                    set: { if !$0 { store.restore.reviewSession?.localIrConfirmTarget = nil } }
                ),
                presenting: store.restore.reviewSession?.localIrConfirmTarget
            ) { target in
                Button("Cancel", role: .cancel) {
                    store.restore.reviewSession?.localIrConfirmTarget = nil
                }
                Button("Send IR WAV") {
                    store.restore.reviewSession?.localIrConfirmTarget = nil
                    Task {
                        store.restore.reviewSession?.uploadingLocalIrKey = target.key
                        localIrAlertError = nil
                        switch await store.uploadVerifiedLocalIrForRestore(target) {
                        case .success(let msg):
                            store.restore.reviewSession?.statusMessage = msg
                        case .failure(let err):
                            localIrAlertError = err.message
                        }
                        store.restore.reviewSession?.uploadingLocalIrKey = nil
                    }
                }
            } message: { target in
                let kb = String(format: "%.1f", Double(target.localIr?.bytes ?? 0) / 1024.0)
                let md5Short = String((target.localIr?.md5 ?? "").prefix(12))
                Text("Send verified local IR WAV “\(target.localIr?.filename ?? target.name)” (\(kb) KB, MD5 \(md5Short)…) to your Nano Cortex IR library? This adds it to “IRs on pedal” so the restore can use it.")
            }
        }
    }

    private func summaryBox(dry: RestoreDryRunResult, backupId: String) -> some View {
        let c = dry.summary.counts
        let presetSummary = "\(c.ok) ok · \(c.empty) empty"
            + (c.partial > 0 ? " · \(c.partial) partial" : "")
            + (c.failed > 0 ? " · \(c.failed) failed" : "")
        return VStack(spacing: 5) {
            kv("Backup date", LibraryFormat.dateTime(dry.summary.exportedAt ?? backupId))
            kv("Firmware", dry.summary.firmware ?? "—")
            kv("Presets", presetSummary)
            kv("Empty slots to clear", "\(dry.emptySlotsToDelete.count) used slot\(dry.emptySlotsToDelete.count == 1 ? "" : "s") on pedal")
        }
        .padding(10)
        .background(Theme.ws, in: RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.lineSoft))
    }

    private func kv(_ k: String, _ v: String) -> some View {
        HStack {
            Text(k).font(Theme.font(11.5)).foregroundStyle(Theme.dim)
            Spacer()
            Text(v).font(Theme.font(12, .medium)).foregroundStyle(Theme.text)
        }
    }

    private func modeButton(title: String, selected: Bool, id: String, action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .font(Theme.font(12, selected ? .semibold : .regular))
            .foregroundStyle(selected ? Theme.text : Theme.dim)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(selected ? Theme.raisedHi : .clear, in: RoundedRectangle(cornerRadius: 5))
            .buttonStyle(.plain)
            .accessibilityIdentifier(id)
    }

    private func selectedSlotsPicker(rev: RestoreReviewSession) -> some View {
        let allNums = rev.allRestorableSlots
        let byNum: [Int: JSONValue] = Dictionary(uniqueKeysWithValues: (rev.validatedBackup.backup["presets"]?.arrayValue ?? []).compactMap { e in
            guard let n = e["number"]?.intValue else { return nil }
            return (n, e)
        })
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("\(rev.selectedSlots.count) selected")
                    .font(Theme.font(12, .medium))
                    .foregroundStyle(Theme.dim)
                Spacer()
                Button("Used Only") { store.restore.reviewSession?.selectedSlots = Set(rev.usedSlots) }
                    .buttonStyle(ThemedButton(kind: .ghost, small: true))
                Button("All 64") { store.restore.reviewSession?.selectedSlots = Set(allNums) }
                    .buttonStyle(ThemedButton(kind: .ghost, small: true))
                Button("None") { store.restore.reviewSession?.selectedSlots = [] }
                    .buttonStyle(ThemedButton(kind: .ghost, small: true))
            }
            ScrollView {
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())], alignment: .leading, spacing: 4) {
                    ForEach(allNums, id: \.self) { n in
                        let entry = byNum[n]
                        let isEmpty = entry?["status"]?.stringValue == "empty"
                        let label = isEmpty ? "(empty)" : (entry?["preset"]?["name"]?.stringValue ?? "Preset \(n)")
                        Toggle(isOn: Binding(
                            get: { store.restore.reviewSession?.selectedSlots.contains(n) ?? false },
                            set: { on in
                                if on { store.restore.reviewSession?.selectedSlots.insert(n) }
                                else { store.restore.reviewSession?.selectedSlots.remove(n) }
                            }
                        )) {
                            Text("#\(n) \(label)")
                                .font(Theme.font(11.5))
                                .foregroundStyle(isEmpty ? Theme.faint : Theme.text)
                                .lineLimit(1)
                        }
                        .toggleStyle(.checkbox)
                        .accessibilityIdentifier("restore-slot-cb-\(n)")
                    }
                }
            }
            .frame(maxHeight: 140)
        }
        .padding(10)
        .background(Theme.ws, in: RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.lineSoft))
        .accessibilityIdentifier("restoreSlotPicker")
    }

    private func missingCapturesSection(items: [RestoreMissingCapture], rev: RestoreReviewSession) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            SectionLabel(text: "Missing Captures (\(items.count))")
            Text("Capture files are never stored in backups. Choose how to handle presets referencing missing captures:")
                .font(Theme.font(11.5))
                .foregroundStyle(Theme.dim)
            ForEach(items) { mc in
                HStack(spacing: 8) {
                    let presetList = mc.usedByPresets.map { "#\($0)" }.joined(separator: ", ")
                    let subtitle = "Presets: \(presetList)" + (mc.inLibrary ? " · In pedal library (not in a slot)" : "")
                    VStack(alignment: .leading, spacing: 2) {
                        Text(mc.name).font(Theme.font(12.5, .medium)).foregroundStyle(Theme.text)
                        Text(subtitle)
                            .font(Theme.font(11)).foregroundStyle(Theme.dim)
                    }
                    Spacer()
                    Picker("", selection: Binding(
                        get: { store.restore.reviewSession?.missingCaptureChoices[mc.key] ?? mc.defaultChoice },
                        set: { store.restore.reviewSession?.missingCaptureChoices[mc.key] = $0 }
                    )) {
                        Text("Keep current").tag(RestoreMissingChoice.keep)
                        Text("Skip presets").tag(RestoreMissingChoice.skip)
                        Text("Disable block").tag(RestoreMissingChoice.disable)
                    }
                    .labelsHidden()
                    .frame(width: 135)
                    if let cid = mc.cloudId, let url = CaptureText.cloudURL(cid) {
                        Button("Cortex Cloud") {
                            store.restore.reviewSession = nil
                            store.tab = .cloud
                            cloud.go(url)
                        }
                        .buttonStyle(ThemedButton(kind: .ghost, small: true))
                    }
                }
                .padding(8)
                .background(Theme.ws, in: RoundedRectangle(cornerRadius: 5))
                .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Theme.lineSoft))
            }
        }
    }

    private func missingCabsSection(items: [RestoreMissingCab], rev: RestoreReviewSession) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            SectionLabel(text: "Missing Cabs / IRs (\(items.count))")
            ForEach(items) { mb in
                HStack(spacing: 8) {
                    let presetList = mb.usedByPresets.map { "#\($0)" }.joined(separator: ", ")
                    let subtitle = "Presets: \(presetList)" + (mb.inLibrary ? " · In pedal IR library (not in a slot)" : "")
                    VStack(alignment: .leading, spacing: 2) {
                        Text(mb.name).font(Theme.font(12.5, .medium)).foregroundStyle(Theme.text)
                        Text(subtitle)
                            .font(Theme.font(11)).foregroundStyle(Theme.dim)
                    }
                    Spacer()
                    Picker("", selection: Binding(
                        get: { store.restore.reviewSession?.missingCabChoices[mb.key] ?? mb.defaultChoice },
                        set: { store.restore.reviewSession?.missingCabChoices[mb.key] = $0 }
                    )) {
                        Text("Keep current").tag(RestoreMissingChoice.keep)
                        Text("Skip presets").tag(RestoreMissingChoice.skip)
                        Text("Disable block").tag(RestoreMissingChoice.disable)
                    }
                    .labelsHidden()
                    .frame(width: 135)
                    if mb.localIr != nil {
                        Button(rev.uploadingLocalIrKey == mb.key ? "Sending…" : "Load Local IR WAV") {
                            store.restore.reviewSession?.localIrConfirmTarget = mb
                        }
                        .buttonStyle(ThemedButton(small: true))
                        .disabled(rev.uploadingLocalIrKey != nil)
                        .accessibilityIdentifier("restore-missing-cab-wav-\(mb.key)")
                    }
                    if let cid = mb.cloudId, let url = CaptureText.cloudURL(cid) {
                        Button("Cortex Cloud") {
                            store.restore.reviewSession = nil
                            store.tab = .cloud
                            cloud.go(url)
                        }
                        .buttonStyle(ThemedButton(kind: .ghost, small: true))
                    }
                }
                .padding(8)
                .background(Theme.ws, in: RoundedRectangle(cornerRadius: 5))
                .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Theme.lineSoft))
            }
        }
    }

    private func optionToggle(isOn: Binding<Bool>, text: String, id: String) -> some View {
        Toggle(isOn: isOn) {
            Text(text)
                .font(Theme.font(12))
                .foregroundStyle(Theme.dim)
                .fixedSize(horizontal: false, vertical: true)
        }
        .toggleStyle(.checkbox)
        .accessibilityIdentifier(id)
    }
}

// MARK: - Live Progress / Cancel Sheet

struct RestoreProgressSheet: View {
    @Environment(PedalStore.self) private var store

    private var progress: RestoreProgress {
        store.restore.progress ?? RestoreProgress(phase: store.restore.phase, message: "Preparing restore…")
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
            ModalTitle("Restoring Nano Cortex from Backup")
                .padding(.bottom, 10)

            if let muteStatus = progress.muteStatus, !muteStatus.isEmpty {
                Text(muteStatus)
                    .font(Theme.font(12))
                    .foregroundStyle(Theme.text)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(Theme.raised, in: Capsule())
                    .overlay(Capsule().strokeBorder(Theme.line))
                    .accessibilityIdentifier("restoreMutePill")
                    .padding(.bottom, 10)
            }

            ModalText(progress.message.isEmpty ? "Preparing restore…" : progress.message)
                .accessibilityIdentifier("restoreProgressText")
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
                    .accessibilityIdentifier("restoreProgressCount")
            }
            .padding(.bottom, 18)

            HStack {
                Spacer()
                Button(store.restore.cancelRequested ? "Pausing after current preset…" : "Cancel Restore") {
                    store.cancelRestore()
                }
                .buttonStyle(ThemedButton())
                .disabled(store.restore.cancelRequested)
                .accessibilityIdentifier("restoreCancelButton")
            }
        }
        .modalPanel(width: 480)
        .interactiveDismissDisabled(true)
        .accessibilityIdentifier("restoreProgressSheet")
    }
}

// MARK: - Blocked & Unexpected Changes Sheets

struct RestoreBlockedSheet: View {
    @Environment(PedalStore.self) private var store
    let message: String

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ModalTitle("Cannot Start Restore")
                .padding(.bottom, 10)
            ModalText(message)
                .padding(.bottom, 18)
            HStack {
                Spacer()
                Button("OK") { store.restore.blockedMessage = nil }
                    .buttonStyle(ThemedButton(kind: .primary))
                    .keyboardShortcut(.defaultAction)
                Button("") { store.restore.blockedMessage = nil }
                    .keyboardShortcut(.cancelAction)
                    .opacity(0)
                    .frame(width: 0, height: 0)
            }
        }
        .modalPanel(width: 460)
        .accessibilityIdentifier("restoreBlockedSheet")
    }
}

struct RestoreUnexpectedChangesSheet: View {
    @Environment(PedalStore.self) private var store
    let prompt: RestoreUnexpectedChangesPrompt

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ModalTitle("Pedal Changed While Restore Was Paused")
                .padding(.bottom, 8)
            ModalText("One or more remaining preset slots on the pedal changed since the restore paused. Review the differences before continuing:")
                .padding(.bottom, 12)

            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(prompt.changes) { ch in
                        Text("• Preset #\(ch.slot): expected “\(ch.expected)”, pedal now has “\(ch.actual)”")
                            .font(Theme.font(12))
                            .foregroundStyle(Theme.warn)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
            }
            .frame(maxHeight: 160)
            .background(Theme.ws, in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.line))
            .padding(.bottom, 16)

            HStack(spacing: 8) {
                Spacer()
                Button("Cancel") { store.restore.unexpectedChangesPrompt = nil }
                    .buttonStyle(ThemedButton())
                    .keyboardShortcut(.cancelAction)
                Button("Resume Anyway") {
                    store.resumePausedRestore(allowUnexpectedChanges: true)
                }
                .buttonStyle(ThemedButton(kind: .primary))
                .accessibilityIdentifier("restoreResumeAnywayButton")
            }
        }
        .modalPanel(width: 520)
        .accessibilityIdentifier("restoreUnexpectedChangesSheet")
    }
}

// MARK: - Restore Report Sheet (with plain-text export)

struct RestoreReportSheet: View {
    @Environment(PedalStore.self) private var store
    let result: RestoreRunResult

    private var title: String {
        switch result.phase {
        case .done: "Restore Complete"
        case .partial: "Restore Finished with Notes"
        case .pausedDisconnected: "Restore Paused (Disconnected)"
        case .pausedCancelled: "Restore Paused"
        default: "Restore Failed"
        }
    }

    private var dotColor: Color {
        switch result.phase {
        case .done: Theme.ok
        case .partial, .pausedDisconnected, .pausedCancelled: Theme.warn
        default: Theme.danger
        }
    }

    private var notableRows: [RestoreSlotOutcomeRow] {
        result.slotOutcomes.filter { $0.outcome.status != .verified && $0.outcome.status != .skippedAlreadyEmpty }
    }

    var body: some View {
        let c = result.counts
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Circle().fill(dotColor).frame(width: 8, height: 8)
                ModalTitle(title)
            }
            .padding(.bottom, 10)

            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if let err = result.error, !err.isEmpty {
                        ModalText(err, color: Theme.warn)
                    }

                    FlowLayout(spacing: 6) {
                        LibraryBadge(text: "Verified: \(c.verified)", tone: .ok)
                        if c.verifiedWithWarnings > 0 { LibraryBadge(text: "Verified w/ warnings: \(c.verifiedWithWarnings)", tone: .warn) }
                        if c.skipped > 0 { LibraryBadge(text: "Skipped: \(c.skipped)", tone: .subtle) }
                        if c.skippedAlreadyEmpty > 0 { LibraryBadge(text: "Already empty: \(c.skippedAlreadyEmpty)", tone: .subtle) }
                        if c.mismatch > 0 { LibraryBadge(text: "Mismatches: \(c.mismatch)", tone: .warn) }
                        if c.failed > 0 { LibraryBadge(text: "Failed: \(c.failed)", tone: .warn) }
                    }

                    if let w = result.originWarning, !w.isEmpty {
                        ModalText(w, color: Theme.warn)
                    }
                    if let w = result.muteRestoreWarning, !w.isEmpty {
                        ModalText(w, color: Theme.warn)
                    }
                    if let r = result.pauseReason, !r.isEmpty {
                        ModalText(r, color: Theme.warn)
                    }
                    if !result.pendingSlots.isEmpty {
                        ModalText("\(result.pendingSlots.count) preset\(result.pendingSlots.count == 1 ? "" : "s") remaining in restore-journal.json. Use the recovery banner to Resume Remaining or Restore Mute & Stop.", color: Theme.dim)
                    }

                    if !result.slotResults.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            SectionLabel(text: "Shared Slots")
                            ForEach(result.slotResults) { sr in
                                Text("• \(sr.kind.rawValue.capitalized) slot \(sr.slot) (“\(sr.name)”): \(sr.ok ? "OK" : "FAILED — \(sr.error ?? "")")")
                                    .font(Theme.font(11.5))
                                    .foregroundStyle(sr.ok ? Theme.dim : Theme.danger)
                            }
                        }
                    }

                    if !result.footswitchResults.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            SectionLabel(text: "Footswitches")
                            ForEach(result.footswitchResults) { fr in
                                Text("• \(fr.label) → Preset \(fr.preset): \(fr.ok ? "OK" : "FAILED — \(fr.error ?? "")")")
                                    .font(Theme.font(11.5))
                                    .foregroundStyle(fr.ok ? Theme.dim : Theme.danger)
                            }
                        }
                    }

                    if !notableRows.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            SectionLabel(text: "Preset Details")
                            ForEach(notableRows) { row in
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack {
                                        Text("Preset #\(row.number)" + (row.outcome.name.map { " · “\($0)”" } ?? ""))
                                            .font(Theme.font(12, .semibold))
                                            .foregroundStyle(Theme.text)
                                        Spacer()
                                        LibraryBadge(
                                            text: row.outcome.status.rawValue,
                                            tone: (row.outcome.status == .mismatch || row.outcome.status == .failed) ? .warn : .subtle
                                        )
                                    }
                                    if let err = row.outcome.error, !err.isEmpty {
                                        Text(err).font(Theme.font(11.5)).foregroundStyle(Theme.danger)
                                    }
                                    ForEach(row.outcome.warnings, id: \.self) { w in
                                        Text("• \(w)").font(Theme.font(11.5)).foregroundStyle(Theme.warn)
                                    }
                                    ForEach(row.outcome.diffs, id: \.self) { d in
                                        Text("• \(d)").font(Theme.font(11.5)).foregroundStyle(Theme.danger)
                                    }
                                }
                                .padding(8)
                                .background(Theme.ws, in: RoundedRectangle(cornerRadius: 5))
                                .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Theme.lineSoft))
                            }
                        }
                    } else if result.phase == .done {
                        ModalText("All processed presets verified cleanly with zero diffs.", color: Theme.dim)
                    }
                }
            }
            .frame(maxHeight: 380)
            .padding(.bottom, 16)

            HStack(spacing: 8) {
                Button("Export Report (.txt)…") {
                    exportReportPanel()
                }
                .buttonStyle(ThemedButton(small: true))
                .accessibilityIdentifier("restoreExportReportButton")

                Spacer()

                Button("Done") { store.restore.result = nil }
                    .buttonStyle(ThemedButton(kind: .primary))
                    .keyboardShortcut(.defaultAction)
                Button("") { store.restore.result = nil }
                    .keyboardShortcut(.cancelAction)
                    .opacity(0)
                    .frame(width: 0, height: 0)
            }
        }
        .modalPanel(width: 580)
        .accessibilityIdentifier("restoreReportSheet")
    }

    private func exportReportPanel() {
        let panel = NSSavePanel()
        panel.title = "Export Restore Report"
        panel.allowedContentTypes = [.plainText]
        panel.nameFieldStringValue = "restore-report-\(result.backupId ?? "backup").txt"
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let text = RestorePlan.formatReportText(result)
        do {
            _ = try store.libraryStore.exportRestoreReport(text: text, to: url)
            store.toast("Exported restore report to \(url.lastPathComponent).")
        } catch {
            store.toast("Could not export restore report: \(error.localizedDescription)")
        }
    }
}

// MARK: - ViewModifier Bundling All Restore Sheets

struct RestoreSheets: ViewModifier {
    @Environment(PedalStore.self) private var store

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: Binding(
                get: { store.restore.pickerOpen },
                set: { if !$0 { store.restore.pickerOpen = false } }
            )) {
                RestoreBackupPickerSheet()
            }
            .sheet(isPresented: Binding(
                get: { store.restore.reviewSession != nil },
                set: { if !$0 { store.restore.reviewSession = nil } }
            )) {
                RestoreReviewSheet()
            }
            .sheet(isPresented: Binding(
                get: { store.restore.running },
                set: { _ in }
            )) {
                RestoreProgressSheet()
            }
            .sheet(isPresented: Binding(
                get: { store.restore.blockedMessage != nil },
                set: { if !$0 { store.restore.blockedMessage = nil } }
            )) {
                if let msg = store.restore.blockedMessage {
                    RestoreBlockedSheet(message: msg)
                }
            }
            .sheet(item: Binding(
                get: { store.restore.unexpectedChangesPrompt },
                set: { store.restore.unexpectedChangesPrompt = $0 }
            )) { prompt in
                RestoreUnexpectedChangesSheet(prompt: prompt)
            }
            .sheet(isPresented: Binding(
                get: { store.restore.result != nil },
                set: { if !$0 { store.restore.result = nil } }
            )) {
                if let res = store.restore.result {
                    RestoreReportSheet(result: res)
                }
            }
    }
}
