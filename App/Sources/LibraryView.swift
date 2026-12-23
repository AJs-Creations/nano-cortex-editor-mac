// Phase C: Three-pane offline Local Preset Library view.
// Visual spec: mirrors Electron's pro/ui.css & pro/library-ui.js design tokens
// (Theme.ws, Theme.panel, Theme.raised, Theme.line, Theme.accent, and Theme.category).
//
// Works 100% offline with zero Bluetooth permission or pedal connected — ConnectCard
// NEVER hides LibraryView.

import SwiftUI
import AppKit
import UniformTypeIdentifiers
import NanoCore

struct LibraryView: View {
    @Environment(PedalStore.self) private var store
    @Environment(CloudController.self) private var cloud
    @State private var isDropTargeted = false
    @State private var folderPrompt: LibraryFolderPrompt? = nil
    @State private var deleteFolderTarget: String? = nil
    @State private var deletePresetTarget: LibraryPresetDetail? = nil

    private var lib: LibraryController { store.localLibrary }

    var body: some View {
        HStack(spacing: 0) {
            LibrarySidebarPane(
                folderPrompt: $folderPrompt,
                deleteFolderTarget: $deleteFolderTarget
            )
            .frame(width: 220)

            Rectangle().fill(Theme.line).frame(width: 1)

            LibraryBrowserPane()
                .frame(minWidth: 340, maxWidth: .infinity, maxHeight: .infinity)

            Rectangle().fill(Theme.line).frame(width: 1)

            LibraryInspectorPane(
                deletePresetTarget: $deletePresetTarget
            )
            .frame(minWidth: 340, idealWidth: 380, maxWidth: 420)
        }
        .background(Theme.ws)
        .overlay {
            if isDropTargeted {
                LibraryDropOverlay()
            }
        }
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            handleFileDrop(providers)
        }
        .task {
            // Every time the tab opens. A backup that ends refreshes the list itself, whichever tab is open (`runMutedBackup`).
            await lib.refreshAll(keepSelection: true)
        }
        .sheet(item: $folderPrompt) { prompt in
            LibraryFolderSheet(prompt: prompt)
        }
        .sheet(isPresented: Binding(
            get: { deleteFolderTarget != nil },
            set: { if !$0 { deleteFolderTarget = nil } }
        )) {
            if let folderName = deleteFolderTarget {
                LibraryDeleteFolderSheet(folderName: folderName) {
                    deleteFolderTarget = nil
                }
            }
        }
        .sheet(item: $deletePresetTarget) { detail in
            LibraryDeletePresetSheet(detail: detail) {
                deletePresetTarget = nil
            }
        }
        .modifier(LibrarySheets())
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("libraryView")
    }

    private func handleFileDrop(_ providers: [NSItemProvider]) -> Bool {
        let matching = providers.filter { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }
        guard !matching.isEmpty else { return false }
        let controller = lib
        Task { @MainActor in
            var urls: [URL] = []
            for provider in matching {
                if let url = await Self.loadFileURL(from: provider) {
                    urls.append(url)
                }
            }
            if !urls.isEmpty {
                _ = await controller.importDroppedURLs(urls)
            }
        }
        return true
    }

    private static func loadFileURL(from provider: NSItemProvider) async -> URL? {
        await withCheckedContinuation { cont in
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                if let data = item as? Data, let url = URL(dataRepresentation: data, relativeTo: nil) {
                    cont.resume(returning: url)
                } else if let url = item as? URL {
                    cont.resume(returning: url)
                } else if let nsurl = item as? NSURL, let url = nsurl as URL? {
                    cont.resume(returning: url)
                } else {
                    cont.resume(returning: nil)
                }
            }
        }
    }
}

// MARK: - Category Color Mapping (matches Editor Theme.category verbatim)

extension LibraryCore {
    static func stageColor(for category: String) -> Color {
        switch category {
        case "Gate": return Theme.gate
        case "Capture": return Theme.capture
        case "Cab": return Theme.cab
        case "None": return Theme.none
        default:
            if let c = Theme.category[category] { return c }
            return Theme.none
        }
    }
}

// MARK: - Left Sidebar (~220px)

private struct LibrarySidebarPane: View {
    @Environment(PedalStore.self) private var store
    @Binding var folderPrompt: LibraryFolderPrompt?
    @Binding var deleteFolderTarget: String?

    private var lib: LibraryController { store.localLibrary }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    // Quick Views
                    VStack(alignment: .leading, spacing: 2) {
                        SectionLabel(text: "Library")
                            .padding(.horizontal, 8)
                            .padding(.bottom, 4)

                        navItem(
                            id: "all",
                            title: "All Presets",
                            count: lib.presets.count,
                            active: lib.quickView == .all && lib.selectedFolder == nil
                        ) {
                            lib.quickView = .all
                            lib.selectedFolder = nil
                        }
                        navItem(
                            id: "favorites",
                            title: "Favorites",
                            count: lib.favoriteCount,
                            active: lib.quickView == .favorites && lib.selectedFolder == nil
                        ) {
                            lib.quickView = .favorites
                            lib.selectedFolder = nil
                        }
                        navItem(
                            id: "backups",
                            title: "Pedal Backups",
                            count: lib.backups.count,
                            active: lib.quickView == .backups
                        ) {
                            lib.quickView = .backups
                            lib.selectedFolder = nil
                        }
                        navItem(
                            id: "recent",
                            title: "Recently Added",
                            count: lib.recentCount,
                            active: lib.quickView == .recent && lib.selectedFolder == nil
                        ) {
                            lib.quickView = .recent
                            lib.selectedFolder = nil
                        }
                    }

                    // Folders
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            SectionLabel(text: "Folders")
                            Spacer()
                            Button("+ New") {
                                folderPrompt = .create
                            }
                            .buttonStyle(ThemedButton(kind: .ghost, small: true))
                            .accessibilityIdentifier("lib-folder-new")
                        }
                        .padding(.horizontal, 8)

                        if lib.folders.isEmpty {
                            Text("No folders yet")
                                .font(Theme.font(12))
                                .foregroundStyle(Theme.faint)
                                .padding(.horizontal, 8)
                        } else {
                            VStack(spacing: 2) {
                                ForEach(lib.folders, id: \.self) { folder in
                                    let active = lib.quickView != .backups
                                        && lib.selectedFolder?.caseInsensitiveCompare(folder) == .orderedSame
                                    LibraryFolderRow(
                                        name: folder,
                                        count: lib.folderPresetCount(folder),
                                        active: active,
                                        onSelect: {
                                            lib.quickView = .all
                                            lib.selectedFolder = active ? nil : folder
                                        },
                                        onRename: { folderPrompt = .rename(folder) },
                                        onDelete: { deleteFolderTarget = folder }
                                    )
                                }
                            }
                        }
                    }

                    // Tags (multi-tag AND filter)
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            SectionLabel(text: "Tags")
                            Spacer()
                            if !lib.selectedTags.isEmpty {
                                Button("Clear") {
                                    lib.selectedTags = []
                                }
                                .buttonStyle(ThemedButton(kind: .ghost, small: true))
                                .accessibilityIdentifier("lib-tags-clear")
                            }
                        }
                        .padding(.horizontal, 8)

                        let tags = lib.tagCounts
                        if tags.isEmpty {
                            Text("No tags yet")
                                .font(Theme.font(12))
                                .foregroundStyle(Theme.faint)
                                .padding(.horizontal, 8)
                        } else {
                            FlowLayout(spacing: 5) {
                                ForEach(tags) { tag in
                                    let selected = lib.selectedTags.contains(tag.key)
                                    Button {
                                        if lib.quickView == .backups { lib.quickView = .all }
                                        if selected {
                                            lib.selectedTags.removeAll { $0 == tag.key }
                                        } else {
                                            lib.selectedTags.append(tag.key)
                                        }
                                    } label: {
                                        HStack(spacing: 4) {
                                            Text(tag.tag)
                                                .font(Theme.font(11.5, selected ? .semibold : .regular))
                                            Text("\(tag.count)")
                                                .font(Theme.font(10.5))
                                                .monospacedDigit()
                                                .foregroundStyle(selected ? Theme.onAccent.opacity(0.8) : Theme.faint)
                                        }
                                        .foregroundStyle(selected ? Theme.onAccent : Theme.dim)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 3)
                                        .background(selected ? Theme.accent : Theme.raised, in: Capsule())
                                        .overlay(Capsule().strokeBorder(selected ? .clear : Theme.line))
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityIdentifier("lib-tag-chip-\(tag.key)")
                                }
                            }
                            .padding(.horizontal, 6)
                        }
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 12)
            }

            Rectangle().fill(Theme.line).frame(height: 1)

            // Footer: Import JSON… + Reveal in Finder
            HStack(spacing: 6) {
                Button("Import JSON…") {
                    lib.openImportPanel()
                }
                .buttonStyle(ThemedButton(kind: .primary, small: true))
                .accessibilityIdentifier("lib-import-btn")

                Spacer(minLength: 4)

                Button("Reveal in Finder") {
                    lib.revealLibraryInFinder()
                }
                .buttonStyle(ThemedButton(kind: .ghost, small: true))
                .help("Reveal Nano Cortex Library folder in Finder")
                .accessibilityIdentifier("lib-reveal-finder-btn")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 9)
            .background(Theme.panel)
        }
        .background(Theme.panel)
    }

    private func navItem(id: String, title: String, count: Int, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Text(title)
                    .font(Theme.font(13, active ? .medium : .regular))
                    .foregroundStyle(active ? Theme.text : Theme.dim)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text("\(count)")
                    .font(Theme.font(11))
                    .monospacedDigit()
                    .foregroundStyle(active ? Theme.activeNum : Theme.faint)
            }
            .padding(.horizontal, 9)
            .frame(height: 30)
            .background {
                RoundedRectangle(cornerRadius: 5)
                    .fill(active ? Theme.activeRow : .clear)
                    .overlay(alignment: .leading) {
                        if active { Rectangle().fill(Theme.accent).frame(width: 2) }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 5))
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("lib-view-\(id)")
    }
}

private struct LibraryFolderRow: View {
    let name: String
    let count: Int
    let active: Bool
    let onSelect: () -> Void
    let onRename: () -> Void
    let onDelete: () -> Void
    @State private var hover = false

    var body: some View {
        HStack(spacing: 4) {
            Button(action: onSelect) {
                HStack(spacing: 6) {
                    Text(name)
                        .font(Theme.font(12.5, active ? .medium : .regular))
                        .foregroundStyle(active || hover ? Theme.text : Theme.dim)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 4)
                    Text("\(count)")
                        .font(Theme.font(11))
                        .monospacedDigit()
                        .foregroundStyle(active ? Theme.activeNum : Theme.faint)
                }
                .padding(.leading, 8)
                .padding(.trailing, 4)
                .frame(height: 28)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if hover || active {
                Button(action: onRename) {
                    Image(systemName: "pencil")
                        .font(.system(size: 10))
                        .foregroundStyle(Theme.dim)
                        .frame(width: 20, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Rename folder")

                Button(action: onDelete) {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Theme.danger.opacity(0.85))
                        .frame(width: 20, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Delete folder (keeps presets)")
            }
        }
        .padding(.trailing, 4)
        .background {
            RoundedRectangle(cornerRadius: 5)
                .fill(active ? Theme.activeRow : hover ? Theme.raised : .clear)
                .overlay(alignment: .leading) {
                    if active { Rectangle().fill(Theme.accent).frame(width: 2) }
                }
                .clipShape(RoundedRectangle(cornerRadius: 5))
        }
        .onHover { hover = $0 }
        .contextMenu {
            Button("Rename…", action: onRename)
            Button("Delete Folder…", role: .destructive, action: onDelete)
        }
    }
}

// MARK: - Center Browser (Toolbar + List / Grid / Backups)

private struct LibraryBrowserPane: View {
    @Environment(PedalStore.self) private var store

    private var lib: LibraryController { store.localLibrary }

    var body: some View {
        VStack(spacing: 0) {
            if lib.quickView == .backups {
                backupsToolbar
            } else {
                presetsToolbar
            }

            Rectangle().fill(Theme.line).frame(height: 1)

            if let alert = lib.dropAlert {
                LibraryDropAlertBanner(alert: alert) {
                    lib.dropAlert = nil
                }
            }

            if lib.quickView == .backups {
                backupsContent
            } else {
                presetsContent
            }
        }
        .background(Theme.ws)
    }

    private var backupsToolbar: some View {
        HStack(spacing: 8) {
            Text("Pedal Backups")
                .font(Theme.font(14, .semibold))
                .foregroundStyle(Theme.text)
            Spacer()
            Button("Import Backup…") {
                lib.openImportPanel()
            }
            .buttonStyle(ThemedButton(small: true))
            .accessibilityIdentifier("lib-backup-import-btn")

            Button("Back Up Pedal…") {
                _ = store.requestBackupPedal()
            }
            .buttonStyle(ThemedButton(kind: .primary, small: true))
            .disabled(!store.canSendLibraryPreset)
            .help(store.canSendLibraryPreset ? "Back up all 64 presets from the connected pedal" : store.sendLibraryPresetDisabledReason)
            .accessibilityIdentifier("lib-backup-now-btn")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Theme.panel)
    }

    private var presetsToolbar: some View {
        @Bindable var lib = lib
        return VStack(spacing: 8) {
            HStack(spacing: 8) {
                SearchField(prompt: "Search name, notes, tags, capture, cab, effects…", text: $lib.searchDraft) {
                    lib.commitSearchNow()
                }
                .accessibilityIdentifier("lib-search")

                HStack(spacing: 2) {
                    layoutToggleButton(.list, label: "List")
                    layoutToggleButton(.grid, label: "Grid")
                }
                .padding(2)
                .background(Theme.ws, in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.line))
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    sourceFilterMenu(title: "Capture", selection: $lib.captureSource, id: "lib-filter-cap-source")
                    sourceFilterMenu(title: "Cab", selection: $lib.cabSource, id: "lib-filter-cab-source")
                    effectFilterMenu
                    sortMenu
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Theme.panel)
    }

    private func layoutToggleButton(_ mode: LibraryLayoutMode, label: String) -> some View {
        let on = lib.layout == mode
        return Button(label) {
            lib.layout = mode
        }
        .font(Theme.font(11.5, on ? .semibold : .regular))
        .foregroundStyle(on ? Theme.text : Theme.dim)
        .padding(.horizontal, 9)
        .frame(height: 22)
        .background(on ? Theme.raisedHi : .clear, in: RoundedRectangle(cornerRadius: 4))
        .buttonStyle(.plain)
        .accessibilityIdentifier("lib-view-\(mode.rawValue)")
    }

    private func sourceFilterMenu(title: String, selection: Binding<String>, id: String) -> some View {
        let options: [(String, String)] = [
            ("", "\(title): Any"),
            ("factory", "\(title): Factory"),
            ("cloud", "\(title): Cloud"),
            ("pedal", "\(title): Pedal"),
            ("unknown", "\(title): Unknown"),
        ]
        let label = options.first(where: { $0.0 == selection.wrappedValue })?.1 ?? "\(title): Any"
        return Menu {
            ForEach(options, id: \.0) { value, text in
                Button {
                    selection.wrappedValue = value
                } label: {
                    if selection.wrappedValue == value {
                        Label(text, systemImage: "checkmark")
                    } else {
                        Text(text)
                    }
                }
            }
        } label: {
            filterChipLabel(label, active: !selection.wrappedValue.isEmpty)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityIdentifier(id)
    }

    private var effectFilterMenu: some View {
        let models = lib.effectModels
        let label = lib.effectModel.isEmpty ? "Effect: Any" : "Effect: \(lib.effectModel)"
        return Menu {
            Button {
                lib.effectModel = ""
            } label: {
                if lib.effectModel.isEmpty { Label("Effect: Any", systemImage: "checkmark") } else { Text("Effect: Any") }
            }
            if !models.isEmpty {
                Divider()
                ForEach(models, id: \.self) { model in
                    Button {
                        lib.effectModel = model
                    } label: {
                        if lib.effectModel.caseInsensitiveCompare(model) == .orderedSame {
                            Label(model, systemImage: "checkmark")
                        } else {
                            Text(model)
                        }
                    }
                }
            }
        } label: {
            filterChipLabel(label, active: !lib.effectModel.isEmpty)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityIdentifier("lib-filter-effect")
    }

    private var sortMenu: some View {
        Menu {
            ForEach(LibraryBrowseSort.allCases, id: \.self) { order in
                Button {
                    lib.sort = order
                } label: {
                    if lib.sort == order {
                        Label("Sort: \(order.title)", systemImage: "checkmark")
                    } else {
                        Text("Sort: \(order.title)")
                    }
                }
            }
        } label: {
            filterChipLabel("Sort: \(lib.sort.title)", active: false)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityIdentifier("lib-sort")
    }

    private func filterChipLabel(_ text: String, active: Bool) -> some View {
        HStack(spacing: 4) {
            Text(text)
                .font(Theme.font(11.5))
                .foregroundStyle(active ? Theme.text : Theme.dim)
                .lineLimit(1)
            Image(systemName: "chevron.down")
                .font(.system(size: 8, weight: .semibold))
                .foregroundStyle(Theme.faint)
        }
        .padding(.horizontal, 8)
        .frame(height: 24)
        .background(active ? Theme.activeRow : Theme.raised, in: RoundedRectangle(cornerRadius: 5))
        .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(active ? Theme.accent : Theme.line))
    }

    @ViewBuilder
    private var backupsContent: some View {
        if let err = lib.backupsError {
            VStack(spacing: 8) {
                Text("The pedal backups can’t be read")
                    .font(Theme.font(15, .semibold))
                    .foregroundStyle(Theme.text)
                Text(err)
                    .font(Theme.font(13))
                    .foregroundStyle(Theme.danger)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 340)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityIdentifier("lib-backups-error")
        } else if lib.backups.isEmpty {
            VStack(spacing: 10) {
                Text("No pedal backups yet")
                    .font(Theme.font(15, .semibold))
                    .foregroundStyle(Theme.text)
                Text("Use File → Back Up Pedal… when connected, or drop a .nano-backup.json file anywhere here.")
                    .font(Theme.font(12.5))
                    .foregroundStyle(Theme.dim)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 340)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityIdentifier("lib-empty")
        } else {
            ScrollView {
                LazyVStack(spacing: 6) {
                    ForEach(lib.backups, id: \.backupId) { bk in
                        LibraryBackupRow(
                            item: bk,
                            selected: lib.selectedBackupId == bk.backupId
                        ) {
                            Task { await lib.loadBackupDetail(backupId: bk.backupId) }
                        }
                    }
                }
                .padding(12)
            }
            .accessibilityIdentifier("lib-backups-list")
        }
    }

    @ViewBuilder
    private var presetsContent: some View {
        if let err = lib.loadError {
            VStack(spacing: 8) {
                Text(err)
                    .font(Theme.font(13))
                    .foregroundStyle(Theme.danger)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            let items = lib.filteredPresets
            if items.isEmpty {
                VStack(spacing: 10) {
                    Text(lib.hasActiveFilters ? "No presets match your filters" : "Your Local Library is empty")
                        .font(Theme.font(15, .semibold))
                        .foregroundStyle(Theme.text)
                    Text(lib.hasActiveFilters
                         ? "Try clearing search terms, folder, or tag filters."
                         : "Drop .nano-preset.json files, .nano-backup.json backups, or a preset folder (with irs/*.wav) anywhere here — or click Import JSON…")
                        .font(Theme.font(12.5))
                        .foregroundStyle(Theme.dim)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 360)
                    if lib.hasActiveFilters {
                        Button("Reset Filters") {
                            lib.resetFilters()
                        }
                        .buttonStyle(ThemedButton(small: true))
                        .accessibilityIdentifier("lib-reset-filters")
                    } else {
                        Button("Import JSON…") {
                            lib.openImportPanel()
                        }
                        .buttonStyle(ThemedButton(kind: .primary, small: true))
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityIdentifier("lib-empty")
            } else if lib.layout == .grid {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 220, maximum: 290), spacing: 10)], spacing: 10) {
                        ForEach(items) { item in
                            LibraryPresetCard(
                                item: item,
                                selected: lib.selectedPresetId == item.id,
                                canSend: store.canSendLibraryPreset,
                                sendDisabledReason: store.sendLibraryPresetDisabledReason,
                                onSelect: { Task { await lib.loadPresetDetail(id: item.id) } },
                                onToggleFavorite: { lib.toggleFavorite(id: item.id) },
                                onSend: { Task { _ = await store.prepareLibrarySend(id: item.id) } }
                            )
                        }
                    }
                    .padding(12)
                }
                .accessibilityIdentifier("lib-grid")
            } else {
                ScrollView {
                    LazyVStack(spacing: 5) {
                        ForEach(items) { item in
                            LibraryPresetRow(
                                item: item,
                                selected: lib.selectedPresetId == item.id,
                                onSelect: { Task { await lib.loadPresetDetail(id: item.id) } },
                                onToggleFavorite: { lib.toggleFavorite(id: item.id) }
                            )
                        }
                    }
                    .padding(12)
                }
                .accessibilityIdentifier("lib-list")
            }
        }
    }
}

private struct LibraryPresetRow: View {
    let item: LibraryBrowseItem
    let selected: Bool
    let onSelect: () -> Void
    let onToggleFavorite: () -> Void
    @State private var hover = false

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Button(action: onToggleFavorite) {
                Text(item.favorite ? "★" : "☆")
                    .font(.system(size: 14))
                    .foregroundStyle(item.favorite ? Color(hex: 0xFFD236) : Theme.faint)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(item.favorite ? "Remove from Favorites" : "Add to Favorites")
            .accessibilityIdentifier("lib-row-fav-\(item.id)")

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(item.name)
                        .font(Theme.font(13, .semibold))
                        .foregroundStyle(Theme.text)
                        .lineLimit(1)
                    if let folder = item.folder, !folder.isEmpty {
                        LibraryBadge(text: folder, tone: .subtle)
                    }
                    if item.hasLocalIr {
                        LibraryBadge(text: "IR WAV", tone: .ir)
                    }
                    Spacer(minLength: 4)
                    if let bpm = item.summary.tempoBpm {
                        Text("\(LibraryFormat.bpm(bpm)) BPM")
                            .font(Theme.font(11))
                            .monospacedDigit()
                            .foregroundStyle(Theme.faint)
                    }
                }

                HStack(spacing: 5) {
                    Text(item.summary.captureName ?? "No Capture")
                        .font(Theme.font(12))
                        .foregroundStyle(Theme.dim)
                        .lineLimit(1)
                    if let src = item.summary.captureSource, src != "unknown" {
                        LibraryBadge(text: src, tone: .subtle)
                    }
                    Text("·").foregroundStyle(Theme.faint)
                    Text(item.summary.cabName ?? "No Cab / IR")
                        .font(Theme.font(12))
                        .foregroundStyle(Theme.faint)
                        .lineLimit(1)
                }

                if !item.summary.effects.isEmpty || !item.tags.isEmpty {
                    FlowLayout(spacing: 4) {
                        ForEach(item.summary.effects, id: \.self) { fx in
                            let cat = LibraryCore.categoryForEffect(name: fx)
                            let color = LibraryCore.stageColor(for: cat)
                            Text(fx)
                                .font(Theme.font(10.5))
                                .foregroundStyle(color)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(color.opacity(0.14), in: RoundedRectangle(cornerRadius: 4))
                                .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(color.opacity(0.35)))
                        }
                        ForEach(item.tags.prefix(5), id: \.self) { tag in
                            Text("#\(tag)")
                                .font(Theme.font(10.5))
                                .foregroundStyle(Theme.dim)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Theme.raised, in: Capsule())
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(selected ? Theme.activeRow : hover ? Theme.raised : Theme.panel, in: RoundedRectangle(cornerRadius: 7))
        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(selected ? Theme.accent : Theme.lineSoft))
        .contentShape(Rectangle())
        .onHover { hover = $0 }
        .onTapGesture(perform: onSelect)
        .accessibilityIdentifier("lib-row-\(item.id)")
    }
}

private struct LibraryPresetCard: View {
    let item: LibraryBrowseItem
    let selected: Bool
    let canSend: Bool
    let sendDisabledReason: String
    let onSelect: () -> Void
    let onToggleFavorite: () -> Void
    let onSend: () -> Void
    @State private var hover = false

    private var miniDots: [(key: String, on: Bool, color: Color)] {
        let s = item.summary
        let slots = s.effectSlots
        func fxDot(_ key: String, _ name: String?) -> (String, Bool, Color) {
            guard let name, !name.isEmpty else { return (key, false, Theme.groove) }
            return (key, true, LibraryCore.stageColor(for: LibraryCore.categoryForEffect(name: name)))
        }
        return [
            ("gate", true, Theme.gate),
            fxDot("pre1", slots.pre1),
            fxDot("pre2", slots.pre2),
            ("capture", s.captureName != nil, Theme.capture),
            ("cab", s.cabName != nil, Theme.cab),
            fxDot("post1", slots.post1),
            fxDot("post2", slots.post2),
            fxDot("post3", slots.post3),
        ]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text(item.name)
                    .font(Theme.font(13, .semibold))
                    .foregroundStyle(Theme.text)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Button(action: onToggleFavorite) {
                    Text(item.favorite ? "★" : "☆")
                        .font(.system(size: 13))
                        .foregroundStyle(item.favorite ? Color(hex: 0xFFD236) : Theme.faint)
                }
                .buttonStyle(.plain)
            }

            // 8-stage signal-chain mini-strip
            HStack(spacing: 5) {
                ForEach(miniDots, id: \.key) { dot in
                    Circle()
                        .fill(dot.on ? dot.color : Theme.groove)
                        .frame(width: 7, height: 7)
                }
                Spacer()
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(item.summary.captureName ?? "No Capture")
                    .font(Theme.font(12))
                    .foregroundStyle(Theme.dim)
                    .lineLimit(1)
                Text(item.summary.cabName ?? "No Cab / IR")
                    .font(Theme.font(11.5))
                    .foregroundStyle(Theme.faint)
                    .lineLimit(1)
            }

            if !item.tags.isEmpty {
                FlowLayout(spacing: 4) {
                    ForEach(item.tags.prefix(4), id: \.self) { tag in
                        Text(tag)
                            .font(Theme.font(10.5))
                            .foregroundStyle(Theme.dim)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Theme.raised, in: Capsule())
                    }
                }
            }

            Spacer(minLength: 2)

            HStack(spacing: 6) {
                if let bpm = item.summary.tempoBpm {
                    Text("\(LibraryFormat.bpm(bpm)) BPM")
                        .font(Theme.font(11))
                        .monospacedDigit()
                        .foregroundStyle(Theme.faint)
                }
                Spacer(minLength: 4)
                Button("Inspect", action: onSelect)
                    .buttonStyle(ThemedButton(kind: .ghost, small: true))
                Button("Send", action: onSend)
                    .buttonStyle(ThemedButton(kind: .primary, small: true))
                    .disabled(!canSend)
                    .help(canSend ? "Send to connected pedal as unsaved live edits" : sendDisabledReason)
                    .accessibilityIdentifier("lib-card-send-btn-\(item.id)")
            }
        }
        .padding(11)
        .background(selected ? Theme.activeRow : hover ? Theme.raised : Theme.panel, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(selected ? Theme.accent : Theme.line))
        .contentShape(Rectangle())
        .onHover { hover = $0 }
        .onTapGesture(perform: onSelect)
        .accessibilityIdentifier("lib-card-\(item.id)")
    }
}

private struct LibraryBackupRow: View {
    let item: LibraryBackupListItem
    let selected: Bool
    let onSelect: () -> Void
    @State private var hover = false

    private var stateLabel: String {
        if !item.manifestValid { return "Invalid manifest" }
        guard let m = item.manifest else { return "Unverified" }
        switch m.state {
        case .complete: return "Complete"
        case .partial: return "Partial"
        case .interrupted: return "Interrupted"
        case .cancelled: return "Cancelled"
        case .inProgress: return "In Progress"
        case .failed: return "Failed"
        }
    }

    private var badgeTone: LibraryBadge.Tone {
        if !item.manifestValid || !item.digestVerified { return .warn }
        return item.manifest?.state == .complete ? .ok : .warn
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text(item.backupId)
                    .font(Theme.font(13, .semibold))
                    .foregroundStyle(Theme.text)
                LibraryBadge(text: stateLabel, tone: badgeTone)
                Spacer()
            }
            HStack(spacing: 6) {
                if let c = item.manifest?.counts {
                    let used = c.ok + c.partial
                    let failedPart = c.failed > 0 ? " · \(c.failed) failed" : ""
                    Text("\(used) used · \(c.empty) empty\(failedPart)")
                        .font(Theme.font(12))
                        .foregroundStyle(Theme.dim)
                } else {
                    Text(item.hasBackupFile ? "\(max(1, item.backupBytes / 1024)) KB" : "No backup file")
                        .font(Theme.font(12))
                        .foregroundStyle(Theme.dim)
                }
                if let fw = item.manifest?.firmware, !fw.isEmpty {
                    Text("· Firmware \(fw)")
                        .font(Theme.font(12))
                        .foregroundStyle(Theme.faint)
                }
            }
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 9)
        .background(selected ? Theme.activeRow : hover ? Theme.raised : Theme.panel, in: RoundedRectangle(cornerRadius: 7))
        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(selected ? Theme.accent : Theme.lineSoft))
        .contentShape(Rectangle())
        .onHover { hover = $0 }
        .onTapGesture(perform: onSelect)
        .accessibilityIdentifier("lib-backup-row-\(item.backupId)")
    }
}

// MARK: - Right Inspector / Offline Preview (works with NO pedal!)

private struct LibraryInspectorPane: View {
    @Environment(PedalStore.self) private var store
    @Environment(CloudController.self) private var cloud
    @Binding var deletePresetTarget: LibraryPresetDetail?

    private var lib: LibraryController { store.localLibrary }

    var body: some View {
        Group {
            if lib.quickView == .backups {
                backupInspector
            } else {
                presetInspector
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.panel)
    }

    @ViewBuilder
    private var backupInspector: some View {
        if lib.backupDetailLoading {
            ProgressView("Loading backup…")
                .controlSize(.small)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let err = lib.backupDetailError {
            Text(err)
                .font(Theme.font(12.5))
                .foregroundStyle(Theme.danger)
                .padding(16)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let insp = lib.selectedBackupInspection, let bk = insp.backup {
            let blocked = !insp.manifestValid || insp.manifest == nil || !insp.digestVerified
            let usedSlots = (bk["presets"]?.arrayValue ?? []).filter { $0["preset"] != nil && $0["preset"] != .null }
            let fs = bk["pedal"]?["footswitches"]?.objectValue ?? [:]

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 8) {
                        Text("Backup \(insp.backupId)")
                            .font(Theme.font(15, .semibold))
                            .foregroundStyle(Theme.text)
                            .lineLimit(1)
                        Spacer()
                        LibraryBadge(
                            text: blocked ? "Unverified" : (bk["complete"]?.boolValue == true ? "Complete" : "Partial"),
                            tone: blocked ? .warn : (bk["complete"]?.boolValue == true ? .ok : .warn)
                        )
                    }

                    if blocked {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Backup integrity unverified")
                                .font(Theme.font(12, .semibold))
                                .foregroundStyle(Color(hex: 0xF3D6AD))
                            Text((insp.manifestError ?? "Backup has no verified SHA-256 digest.") + " Extraction and export are blocked.")
                                .font(Theme.font(12))
                                .foregroundStyle(Color(hex: 0xF3D6AD))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color(hex: 0x292014), in: RoundedRectangle(cornerRadius: 6))
                        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color(hex: 0x6B4C24)))
                        .accessibilityIdentifier("lib-backup-manifest-warn")
                    }

                    VStack(spacing: 5) {
                        kvRow("Exported", LibraryFormat.dateTime(bk["origin"]?["exportedAt"]?.stringValue))
                        kvRow("Firmware", bk["origin"]?["firmware"]?.stringValue ?? "—")
                        kvRow("Presets", "\(usedSlots.count) used / \(max(0, 64 - usedSlots.count)) empty")
                        let fsText = ["IA", "IB", "IIA", "IIB"].map { key in
                            let val = fs[key]?.intValue.map(String.init) ?? "—"
                            return "\(key):\(val)"
                        }.joined(separator: "  ")
                        kvRow("Footswitches", fsText)
                    }
                    .padding(10)
                    .background(Theme.ws, in: RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.lineSoft))

                    HStack(spacing: 8) {
                        Button("Restore…") {
                            Task { _ = await store.requestRestoreBackup(backupId: insp.backupId) }
                        }
                        .buttonStyle(ThemedButton(kind: .primary, small: true))
                        .disabled(blocked || store.restore.running || store.backup.running)
                        .help(blocked ? "Restore is blocked until backup SHA-256 integrity is verified." : "Preview & restore this backup to your Nano Cortex")
                        .accessibilityIdentifier("lib-backup-restore")

                        if !usedSlots.isEmpty {
                            Button("Extract All (\(usedSlots.count))") {
                                Task {
                                    switch await lib.extractBackupAll(backupId: insp.backupId) {
                                    case .success(let res):
                                        store.toast("Extracted \(res.extractedCount) preset\(res.extractedCount == 1 ? "" : "s") into Local Library.")
                                    case .failure:
                                        break
                                    }
                                }
                            }
                            .buttonStyle(ThemedButton(small: true))
                            .disabled(blocked)
                            .accessibilityIdentifier("lib-backup-extract-all")
                        }
                        Button("Export JSON…") {
                            lib.runBackupExportSavePanel(backupId: insp.backupId) { msg in
                                store.toast(msg)
                            }
                        }
                        .buttonStyle(ThemedButton(small: true))
                        .disabled(blocked)
                        .accessibilityIdentifier("lib-backup-export")
                    }

                    SectionLabel(text: "Presets in Backup")
                        .padding(.top, 4)

                    VStack(spacing: 4) {
                        ForEach(Array(usedSlots.enumerated()), id: \.offset) { _, slot in
                            let num = slot["number"]?.intValue ?? 0
                            let name = slot["preset"]?["name"]?.stringValue ?? "Preset \(num)"
                            HStack(spacing: 8) {
                                Text("#\(num)")
                                    .font(Theme.font(11))
                                    .monospacedDigit()
                                    .foregroundStyle(Theme.faint)
                                    .frame(width: 28, alignment: .leading)
                                Text(name)
                                    .font(Theme.font(12.5))
                                    .foregroundStyle(Theme.text)
                                    .lineLimit(1)
                                Spacer()
                                Button("Extract") {
                                    Task {
                                        switch await lib.extractBackupPreset(backupId: insp.backupId, presetNumber: num) {
                                        case .success(let saved):
                                            store.toast("Extracted “\(saved.entry.name)” to Local Library.")
                                        case .failure:
                                            break
                                        }
                                    }
                                }
                                .buttonStyle(ThemedButton(kind: .ghost, small: true))
                                .disabled(blocked)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(Theme.ws, in: RoundedRectangle(cornerRadius: 5))
                            .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Theme.lineSoft))
                        }
                    }
                }
                .padding(14)
            }
            .accessibilityIdentifier("lib-backup-inspector")
        } else {
            VStack(spacing: 8) {
                Text("Select a pedal backup")
                    .font(Theme.font(14, .semibold))
                    .foregroundStyle(Theme.text)
                Text("Inspect backed-up presets, extract any preset to your library, or export backup JSON.")
                    .font(Theme.font(12.5))
                    .foregroundStyle(Theme.dim)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 280)
            }
            .padding(20)
            .accessibilityIdentifier("lib-insp-empty")
        }
    }

    @ViewBuilder
    private var presetInspector: some View {
        if lib.detailLoading {
            ProgressView("Loading preset…")
                .controlSize(.small)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let err = lib.detailError {
            Text(err)
                .font(Theme.font(12.5))
                .foregroundStyle(Theme.danger)
                .padding(16)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let detail = lib.selectedPresetDetail {
            LibraryPresetInspectorBody(
                detail: detail,
                onDelete: { deletePresetTarget = detail }
            )
        } else {
            VStack(spacing: 8) {
                Text("Offline Preset Preview")
                    .font(Theme.font(14, .semibold))
                    .foregroundStyle(Theme.text)
                Text("Select any preset to inspect its full signal chain, exact block parameters, tags, and notes — completely offline.")
                    .font(Theme.font(12.5))
                    .foregroundStyle(Theme.dim)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 280)
            }
            .padding(20)
            .accessibilityIdentifier("lib-insp-empty")
        }
    }

    private func kvRow(_ k: String, _ v: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(k).font(Theme.font(11.5)).foregroundStyle(Theme.dim)
            Spacer(minLength: 8)
            Text(v).font(Theme.font(12)).foregroundStyle(Theme.text).multilineTextAlignment(.trailing)
        }
    }
}

private struct LibraryPresetInspectorBody: View {
    @Environment(PedalStore.self) private var store
    @Environment(CloudController.self) private var cloud
    let detail: LibraryPresetDetail
    let onDelete: () -> Void

    @State private var tagInput = ""
    @State private var notesDraft = ""
    @FocusState private var notesFocused: Bool

    private var lib: LibraryController { store.localLibrary }

    var body: some View {
        let doc = detail.preset
        let preset = doc["preset"] ?? .object([:])
        let chain = LibraryCore.buildOfflineChain(presetDoc: doc)
        let block = LibraryCore.inspectOfflineBlock(presetDoc: doc, stage: lib.selectedBlock)
        let exp = LibraryCore.countExpression(presetDoc: doc)
        let cloudUUID = LibraryCore.normalizedCloudUUID(preset["capture"]?["cloudId"]?.stringValue)
        let incompleteList = preset["incomplete"]?.arrayValue?.compactMap(\.stringValue) ?? []
        let tempoVal = preset["tempo"]?["value"]?.numberValue
        let formatVersion = doc["formatVersion"]?.stringValue ?? NanoPresetChecker.version
        let metaAuthor = doc["meta"]?["author"]?.stringValue
        let metaDesc = doc["meta"]?["description"]?.stringValue

        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                // Header
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(detail.name)
                        .font(Theme.font(16, .semibold))
                        .foregroundStyle(Theme.text)
                        .lineLimit(2)
                        .accessibilityIdentifier("lib-insp-name")
                    Spacer(minLength: 4)
                    Button {
                        lib.toggleFavorite(id: detail.id)
                    } label: {
                        Text(detail.favorite ? "★" : "☆")
                            .font(.system(size: 16))
                            .foregroundStyle(detail.favorite ? Color(hex: 0xFFD236) : Theme.faint)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("lib-insp-fav")
                }

                // Overview badges
                FlowLayout(spacing: 5) {
                    LibraryBadge(text: tempoVal.map { "\(LibraryFormat.bpm($0)) BPM" } ?? "No tempo", tone: .subtle)
                    let expLabel = exp.total > 0 ? "Expression: \(exp.total) (\(exp.sweeps)s/\(exp.switches)sw)" : "Expression: 0"
                    LibraryBadge(text: expLabel, tone: .subtle)
                    LibraryBadge(text: "v\(formatVersion)", tone: .subtle)
                    if detail.hasLocalIr {
                        LibraryBadge(text: "Local IR WAV", tone: .ir)
                    }
                    ForEach(incompleteList, id: \.self) { inc in
                        LibraryBadge(text: "Incomplete: \(inc)", tone: .warn)
                    }
                }

                // Origin meta (author / description)
                if (metaAuthor?.isEmpty == false) || (metaDesc?.isEmpty == false) {
                    VStack(alignment: .leading, spacing: 4) {
                        if let author = metaAuthor, !author.isEmpty {
                            Text("By \(author)")
                                .font(Theme.font(12, .semibold))
                                .foregroundStyle(Theme.text)
                        }
                        if let desc = metaDesc, !desc.isEmpty {
                            Text(desc)
                                .font(Theme.font(12))
                                .foregroundStyle(Theme.dim)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(9)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Theme.ws, in: RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.lineSoft))
                }

                // Validation warnings
                if !detail.warnings.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Validation warnings")
                            .font(Theme.font(11.5, .semibold))
                            .foregroundStyle(Color(hex: 0xF3D6AD))
                        ForEach(Array(detail.warnings.enumerated()), id: \.offset) { _, w in
                            Text("• \(w.path.isEmpty ? "" : "\(w.path): ")\(w.message)")
                                .font(Theme.font(11.5))
                                .foregroundStyle(Color(hex: 0xF3D6AD))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(9)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(hex: 0x292014), in: RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color(hex: 0x6B4C24)))
                    .accessibilityIdentifier("lib-insp-warnings")
                }

                // Primary Actions
                FlowLayout(spacing: 6) {
                    Button("Send to Pedal") {
                        Task { _ = await store.prepareLibrarySend(id: detail.id) }
                    }
                    .buttonStyle(ThemedButton(kind: .primary))
                    .disabled(!store.canSendLibraryPreset)
                    .help(store.canSendLibraryPreset ? "Send to connected pedal as unsaved live edits" : store.sendLibraryPresetDisabledReason)
                    .accessibilityIdentifier("lib-send-btn")

                    Button("Export JSON…") {
                        lib.beginExport(for: detail)
                    }
                    .buttonStyle(ThemedButton())
                    .accessibilityIdentifier("lib-export-btn")

                    if let uuid = cloudUUID {
                        Button("Open Capture on Cortex Cloud") {
                            _ = CaptureInfoPopover.openInCloud(uuid, store: store, cloud: cloud)
                        }
                        .buttonStyle(ThemedButton(kind: .ghost, small: true))
                        .accessibilityIdentifier("lib-open-cloud-btn")
                    }

                    Button("Duplicate") {
                        Task {
                            if case .success(let res) = await lib.duplicatePreset(id: detail.id) {
                                store.toast("Duplicated as “\(res.name)”.")
                            }
                        }
                    }
                    .buttonStyle(ThemedButton(kind: .ghost, small: true))
                    .accessibilityIdentifier("lib-dup-btn")

                    Button("Delete") {
                        onDelete()
                    }
                    .buttonStyle(ThemedButton(kind: .ghost, small: true))
                    .foregroundStyle(Theme.danger)
                    .accessibilityIdentifier("lib-del-btn")
                }

                // Read-only 8-stage signal chain strip (works with NO pedal!)
                SectionLabel(text: "Signal Chain (Offline Preview)")
                    .padding(.top, 2)

                LazyVGrid(columns: [GridItem(.flexible(), spacing: 6), GridItem(.flexible(), spacing: 6)], spacing: 6) {
                    ForEach(chain) { node in
                        let selected = lib.selectedBlock == node.key
                        let color = LibraryCore.stageColor(for: node.category)
                        Button {
                            lib.selectedBlock = node.key
                        } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 5) {
                                    Circle()
                                        .fill(node.on ? color : Theme.groove)
                                        .frame(width: 6, height: 6)
                                    Text(node.label.uppercased())
                                        .font(Theme.font(9.5, .semibold))
                                        .tracking(Theme.em(0.08, 9.5))
                                        .foregroundStyle(node.empty ? Theme.faint : color)
                                    Spacer(minLength: 2)
                                }
                                Text(node.title)
                                    .font(Theme.font(12, .semibold))
                                    .foregroundStyle(node.empty || !node.on ? Theme.faint : Theme.text)
                                    .lineLimit(1)
                                if !node.sub.isEmpty {
                                    Text(node.sub)
                                        .font(Theme.font(10.5))
                                        .foregroundStyle(Theme.faint)
                                        .lineLimit(1)
                                }
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 6)
                            .frame(maxWidth: .infinity, minHeight: 52, alignment: .topLeading)
                            .background(selected ? Theme.raisedHi : Theme.ws, in: RoundedRectangle(cornerRadius: 6))
                            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(selected ? color : Theme.line))
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("lib-chain-block-\(node.key.rawValue)")
                    }
                }
                .accessibilityIdentifier("lib-chain")

                // Selected Block Details Card
                let blockColor = LibraryCore.stageColor(for: block.category)
                VStack(alignment: .leading, spacing: 7) {
                    HStack(spacing: 6) {
                        Text(block.label.uppercased())
                            .font(Theme.font(10, .semibold))
                            .tracking(Theme.em(0.1, 10))
                            .foregroundStyle(blockColor)
                        Text(block.title)
                            .font(Theme.font(13, .semibold))
                            .foregroundStyle(Theme.text)
                            .lineLimit(1)
                    }
                    Divider().overlay(Theme.lineSoft)
                    VStack(spacing: 5) {
                        ForEach(block.rows) { row in
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Text(row.label)
                                    .font(Theme.font(11.5))
                                    .foregroundStyle(Theme.dim)
                                Spacer(minLength: 6)
                                HStack(spacing: 5) {
                                    Text(row.value)
                                        .font(row.mono ? Theme.mono(11) : Theme.font(12))
                                        .foregroundStyle(Theme.text)
                                        .textSelection(.enabled)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                    if let raw = row.raw {
                                        Text("raw \(raw)")
                                            .font(Theme.mono(10))
                                            .foregroundStyle(Theme.faint)
                                            .padding(.horizontal, 4)
                                            .padding(.vertical, 1)
                                            .background(Theme.raised, in: RoundedRectangle(cornerRadius: 3))
                                    }
                                }
                            }
                        }
                    }
                    ForEach(block.notes, id: \.self) { note in
                        Text(note)
                            .font(Theme.font(11.5))
                            .foregroundStyle(Theme.warn)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(10)
                .background(Theme.ws, in: RoundedRectangle(cornerRadius: 7))
                .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(blockColor.opacity(0.45)))
                .accessibilityIdentifier("lib-block-details")

                // Local-Only Metadata Editor (stored ONLY in index.json)
                localMetadataSection(detail: detail)

                // Footer timestamps
                Text("Added \(LibraryFormat.dateShort(detail.addedAt)) · Updated \(LibraryFormat.dateShort(detail.updatedAt))")
                    .font(Theme.font(11))
                    .foregroundStyle(Theme.faint)
            }
            .padding(14)
        }
        .onAppear { notesDraft = detail.notes }
        .onChange(of: detail.id) { _, _ in
            notesDraft = detail.notes
            tagInput = ""
        }
        .onChange(of: detail.notes) { _, newNotes in
            if !notesFocused { notesDraft = newNotes }
        }
        .onChange(of: notesFocused) { _, focused in
            if !focused, notesDraft != detail.notes {
                let text = notesDraft
                Task { _ = await lib.saveNotes(id: detail.id, notes: text) }
            }
        }
        .accessibilityIdentifier("lib-preset-inspector")
    }

    private func localMetadataSection(detail: LibraryPresetDetail) -> some View {
        let suggestions = lib.tagCounts
            .map(\.tag)
            .filter { cand in
                !detail.tags.contains(where: { $0.caseInsensitiveCompare(cand) == .orderedSame })
                    && (tagInput.trimmingCharacters(in: .whitespaces).isEmpty
                        || cand.localizedCaseInsensitiveContains(tagInput.trimmingCharacters(in: .whitespaces)))
            }
            .prefix(6)

        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                SectionLabel(text: "Local Metadata")
                Spacer()
                if !lib.metaSaveStatus.isEmpty {
                    Text(lib.metaSaveStatus)
                        .font(Theme.font(11))
                        .foregroundStyle(Theme.ok)
                }
            }

            Text("Stored only in index.json — never modifies the original .nano-preset.json file.")
                .font(Theme.font(11))
                .foregroundStyle(Theme.faint)
                .fixedSize(horizontal: false, vertical: true)

            // Favorite
            HStack {
                Text("Favorite").font(Theme.font(12)).foregroundStyle(Theme.dim)
                Spacer()
                Button(detail.favorite ? "★ Favorited" : "☆ Add to Favorites") {
                    lib.toggleFavorite(id: detail.id)
                }
                .buttonStyle(ThemedButton(kind: detail.favorite ? .primary : .normal, small: true))
                .accessibilityIdentifier("lib-meta-fav")
            }

            // Folder
            HStack {
                Text("Folder").font(Theme.font(12)).foregroundStyle(Theme.dim)
                Spacer()
                Menu {
                    Button("None (All Presets)") {
                        lib.setFolder(id: detail.id, folder: nil)
                    }
                    if !lib.folders.isEmpty {
                        Divider()
                        ForEach(lib.folders, id: \.self) { folder in
                            Button {
                                lib.setFolder(id: detail.id, folder: folder)
                            } label: {
                                if detail.folder?.caseInsensitiveCompare(folder) == .orderedSame {
                                    Label(folder, systemImage: "checkmark")
                                } else {
                                    Text(folder)
                                }
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(detail.folder ?? "None (All Presets)")
                            .font(Theme.font(12))
                            .foregroundStyle(Theme.text)
                            .lineLimit(1)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 8, weight: .semibold))
                            .foregroundStyle(Theme.faint)
                    }
                    .padding(.horizontal, 9)
                    .frame(height: 26)
                    .background(Theme.ws, in: RoundedRectangle(cornerRadius: 5))
                    .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Theme.line))
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityIdentifier("lib-meta-folder")
            }

            // Tags
            VStack(alignment: .leading, spacing: 6) {
                Text("Tags").font(Theme.font(12)).foregroundStyle(Theme.dim)
                if !detail.tags.isEmpty {
                    FlowLayout(spacing: 5) {
                        ForEach(detail.tags, id: \.self) { tag in
                            HStack(spacing: 4) {
                                Text(tag).font(Theme.font(11.5)).foregroundStyle(Theme.text)
                                Button {
                                    Task { _ = await lib.removeTag(id: detail.id, tag: tag) }
                                } label: {
                                    Text("×").font(Theme.font(12, .semibold)).foregroundStyle(Theme.dim)
                                }
                                .buttonStyle(.plain)
                                .help("Remove tag \(tag)")
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Theme.raised, in: Capsule())
                            .overlay(Capsule().strokeBorder(Theme.line))
                        }
                    }
                    .accessibilityIdentifier("lib-meta-tags")
                }

                SearchField(prompt: "Add tag and press Enter…", text: $tagInput) {
                    let pending = tagInput
                    tagInput = ""
                    Task { _ = await lib.addTag(id: detail.id, rawTag: pending) }
                }
                .accessibilityIdentifier("lib-meta-tag-input")

                if !suggestions.isEmpty && !tagInput.trimmingCharacters(in: .whitespaces).isEmpty {
                    FlowLayout(spacing: 4) {
                        ForEach(Array(suggestions), id: \.self) { sug in
                            Button("+ \(sug)") {
                                tagInput = ""
                                Task { _ = await lib.addTag(id: detail.id, rawTag: sug) }
                            }
                            .font(Theme.font(10.5))
                            .foregroundStyle(Theme.dim)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Theme.ws, in: Capsule())
                            .overlay(Capsule().strokeBorder(Theme.line))
                            .buttonStyle(.plain)
                        }
                    }
                }
            }

            // Notes
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text("Notes").font(Theme.font(12)).foregroundStyle(Theme.dim)
                    Spacer()
                    if notesDraft != detail.notes {
                        Button("Save Notes") {
                            let text = notesDraft
                            Task { _ = await lib.saveNotes(id: detail.id, notes: text) }
                        }
                        .buttonStyle(ThemedButton(kind: .ghost, small: true))
                    }
                }
                TextEditor(text: $notesDraft)
                    .font(Theme.font(12.5))
                    .foregroundStyle(Theme.text)
                    .scrollContentBackground(.hidden)
                    .focused($notesFocused)
                    .frame(minHeight: 68, maxHeight: 110)
                    .padding(6)
                    .background(Theme.ws, in: RoundedRectangle(cornerRadius: 5))
                    .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(notesFocused ? Theme.focus : Theme.line))
                    .accessibilityIdentifier("lib-meta-notes")
            }
        }
        .padding(10)
        .background(Theme.raised.opacity(0.45), in: RoundedRectangle(cornerRadius: 7))
        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Theme.line))
        .accessibilityIdentifier("lib-meta-section")
    }
}

// MARK: - Small UI Helpers

struct LibraryBadge: View {
    enum Tone { case subtle, ok, warn, ir }
    let text: String
    let tone: Tone

    private var fg: Color {
        switch tone {
        case .subtle: Theme.dim
        case .ok: Theme.ok
        case .warn: Color(hex: 0xF3D6AD)
        case .ir: Color(hex: 0x87DAFF)
        }
    }

    private var bg: Color {
        switch tone {
        case .subtle: Theme.raised
        case .ok: Theme.ok.opacity(0.14)
        case .warn: Color(hex: 0x292014)
        case .ir: Color(hex: 0x162A34)
        }
    }

    private var stroke: Color {
        switch tone {
        case .subtle: Theme.line
        case .ok: Theme.ok.opacity(0.35)
        case .warn: Color(hex: 0x6B4C24)
        case .ir: Color(hex: 0x2A5468)
        }
    }

    var body: some View {
        Text(text)
            .font(Theme.font(10.5, .medium))
            .foregroundStyle(fg)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(bg, in: Capsule())
            .overlay(Capsule().strokeBorder(stroke))
            .fixedSize()
    }
}

private struct LibraryDropAlertBanner: View {
    let alert: LibraryAlert
    let onDismiss: () -> Void

    private var bg: Color {
        switch alert.tone {
        case .error: Color(hex: 0x32161B)
        case .warning: Color(hex: 0x302418)
        case .ok: Color(hex: 0x132B19)
        }
    }

    private var border: Color {
        switch alert.tone {
        case .error: Theme.danger.opacity(0.6)
        case .warning: Color(hex: 0x6B4C24)
        case .ok: Theme.ok.opacity(0.45)
        }
    }

    private var fg: Color {
        switch alert.tone {
        case .error: Color(hex: 0xFFC5CE)
        case .warning: Color(hex: 0xF7DFC0)
        case .ok: Theme.ok
        }
    }

    var body: some View {
        HStack(spacing: 10) {
            Text(alert.text)
                .font(Theme.font(12))
                .foregroundStyle(fg)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            Button("Dismiss", action: onDismiss)
                .buttonStyle(ThemedButton(kind: .ghost, small: true))
                .accessibilityIdentifier("lib-drop-alert-close")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(bg)
        .overlay(alignment: .bottom) { Rectangle().fill(border).frame(height: 1) }
        .accessibilityIdentifier("lib-drop-alert")
    }
}

private struct LibraryDropOverlay: View {
    var body: some View {
        ZStack {
            Theme.accent.opacity(0.14)
                .background(Color(hex: 0x0E0E0E).opacity(0.86))
            VStack(spacing: 6) {
                Text("Drop to import into Local Library")
                    .font(Theme.font(15, .semibold))
                    .foregroundStyle(Theme.text)
                Text("Accepts .nano-preset.json, .nano-backup.json, or a preset folder with irs/*.wav. Capture files (.cns, .nam, .bin) are rejected.")
                    .font(Theme.font(12.5))
                    .foregroundStyle(Theme.dim)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 380)
            }
            .padding(.horizontal, 28)
            .padding(.vertical, 22)
            .background(Theme.panel, in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.accent, lineWidth: 1.5))
        }
        .overlay(RoundedRectangle(cornerRadius: 2).strokeBorder(Theme.accent, style: StrokeStyle(lineWidth: 2, dash: [8, 6])))
        .allowsHitTesting(false)
        .accessibilityIdentifier("lib-drop-overlay")
    }
}

enum LibraryFormat {
    static func bpm(_ value: Double) -> String {
        value.rounded() == value ? String(Int(value)) : String(format: "%.1f", value)
    }

    static func dateShort(_ iso: String) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        guard let d = f.date(from: iso) else { return String(iso.prefix(10)) }
        return d.formatted(date: .abbreviated, time: .omitted)
    }

    static func dateTime(_ iso: String?) -> String {
        guard let iso, !iso.isEmpty else { return "—" }
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        guard let d = f.date(from: iso) else { return iso }
        return d.formatted(date: .abbreviated, time: .shortened)
    }
}
