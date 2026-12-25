import SwiftUI
import AppKit
import NanoCore

@main
struct NanoCortexEditorApp: App {
    /// Quitting stops an audition that plays first (QuitGuard).
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var store: PedalStore
    @State private var cloud: CloudController
    @State private var metro: Metronome
    /// Held here so the menus observe it (Developer tools show or hide View → Activity Log).
    @State private var settings = AppSettings.shared
    /// "Check for Updates…" and Settings → Advanced (Sparkle, DECISIONS #23).
    @State private var updates = Updates.shared
    /// AI assistants (MCP): the private socket for the helper and the bridge onto the store (AgentServer.swift).
    @State private var agent: AgentServer
    #if DEBUG
    @State private var remote: DevRemote?
    #endif

    init() {
        #if DEBUG
        let libraryStore: LibraryStore = {
            if let custom = ProcessInfo.processInfo.environment["NANO_LIBRARY_DIR"], !custom.isEmpty {
                return LibraryStore(rootURL: URL(fileURLWithPath: custom, isDirectory: true))
            }
            return LibraryStore()
        }()
        let store = PedalStore(libraryStore: libraryStore), cloud = CloudController(), metro = Metronome()
        #else
        let store = PedalStore(), cloud = CloudController(), metro = Metronome()
        #endif
        _store = State(initialValue: store); _cloud = State(initialValue: cloud); _metro = State(initialValue: metro)
        let agent = AgentServer(bridge: AgentBridge(store: store, cloud: cloud, library: store.libraryStore))   // listens only while Settings → AI assistants is on
        _agent = State(initialValue: agent)
        AppDelegate.store = store
        AppDelegate.agent = agent
        // Wired here as well as in the window: a test instance launched hidden has no window, and without this it has
        // no Pedal tab in the metronome and no preset-tempo sync (seen while taking the 1.2.4 manual screenshots).
        store.attach(metro)
        #if DEBUG
        // The dev remote starts with the app, not with its window: a test instance launched hidden in the background
        // (`open -n -g -j`) gets no window until it is activated, and must not be activated on the owner's screen.
        if !ProcessInfo.processInfo.arguments.contains("-no-dev-remote") { _remote = State(initialValue: DevRemote(store: store, cloud: cloud, metro: metro, agent: agent)) }
        #endif
        Theme.registerFonts()
        // Grayscale antialiasing without stem darkening, like the Electron app's -webkit-font-smoothing: antialiased
        // (light text on near-black otherwise renders a weight heavier than the reference).
        UserDefaults.standard.register(defaults: ["AppleFontSmoothing": 0])
        SparkleUpdater.shared.start()   // daily checks plus one a few seconds after launch (not started under -demo)
    }

    var body: some Scene {
        let devTools = settings.devTools   // read here so a change rebuilds the menus
        WindowGroup("Nano Cortex Editor", id: "main") {
            ContentView()
                .environment(store)
                .environment(cloud)
                .environment(metro)
                .environment(agent)
                .frame(minWidth: 1000, minHeight: 640)
                .preferredColorScheme(.dark)
                .ignoresSafeArea()
                .background(SettingsOpener())
                .task {
                    let args = ProcessInfo.processInfo.arguments
                    AppIcon.apply()   // the Dock icon in the accent (Settings → Appearance)
                    store.attach(metro)   // metronome ↔ preset tempo (Settings → Metronome)
                    CloudIRBridge.install(store: store, cloud: cloud)   // Send to Nano on the Cloud's IR list (CloudIR.swift)
                    AppSettings.shared.onDevToolsChanged = { [weak store] on in store?.devToolsChanged(on) }
                    SparkleUpdater.shared.log = { [weak store] line in store?.append(line) }   // update checks in the Activity log
                    #if DEBUG
                    if remote == nil, !args.contains("-no-dev-remote") { remote = DevRemote(store: store, cloud: cloud, metro: metro, agent: agent) }
                    #endif
                    // `-window 1000x660` sizes the window (UI tests on small CI displays, screenshots).
                    if let i = args.firstIndex(of: "-window"), i + 1 < args.count, let x = args[i + 1].firstIndex(of: "x"),
                       let w = Double(args[i + 1][..<x]), let h = Double(args[i + 1][args[i + 1].index(after: x)...]) {
                        NSApp.windows.first { $0.canBecomeMain }?.setContentSize(NSSize(width: w, height: h))
                        // Window restoration can apply the saved frame after this first pass; size it again once that's done.
                        try? await Task.sleep(for: .milliseconds(400))
                        NSApp.windows.first { $0.canBecomeMain }?.setContentSize(NSSize(width: w, height: h))
                    }
                    if args.contains("-demo") {
                        if store.link == .off { await store.connect(demo: true) }   // UI tests and screenshots
                    } else if AppSettings.shared.connectAtLaunch, AppSettings.shared.hasRememberedPedal, store.link == .off {
                        await store.connect()   // Settings → Connection; only a pedal we have connected to before, never a fresh scan
                    }
                }
        }
        .windowStyle(.hiddenTitleBar)
        Settings {
            SettingsView().environment(store).environment(metro).environment(agent)
        }
        MenuBarExtra("Nano Cortex", systemImage: store.connected ? "waveform.circle.fill" : "waveform.circle") {
            MenuBarContent().environment(store).environment(metro)
        }
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Import Preset…") { PresetFilePanels.importPreset(store: store) }
                    .keyboardShortcut("o", modifiers: .command)
                    .disabled(store.presetFileRefusal != nil)
                Button("Export Preset…") { PresetFilePanels.exportCurrentPreset(store: store) }
                    .keyboardShortcut("e", modifiers: [.command, .shift])
                    .disabled(store.presetFileRefusal != nil)
                Divider()
                Button("Back Up Pedal…") { _ = store.requestBackupPedal() }
                    .keyboardShortcut("b", modifiers: [.command, .shift])
                    .disabled(store.backup.running || store.restore.running)
                Button("Restore from Backup…") { store.openRestoreBackupPicker() }
                    .disabled(store.backup.running || store.restore.running)
            }
            // The standard About panel, with a credits line and the links (they open the browser).
            CommandGroup(replacing: .appInfo) {
                Button("About Nano Cortex Editor") { AboutPanel.show() }
                // Sparkle's standard check: the update alert, "You're up to date", or an error (DECISIONS #23).
                Button("Check for Updates…") { updates.checkForUpdates() }.disabled(!updates.canCheck)
            }
            CommandGroup(replacing: .help) {
                Button("Nano Cortex Editor Manual") { Links.open(Links.manual) }
                Button("GitHub Repository") { Links.open(Links.repository) }
                Button("Report an Issue") { Links.open(Links.newIssue) }
                Button("Show Log File") { store.revealLogFile() }   // everyone: attach activity.log to a bug report
                Divider()
                Button("Support the Project…") { Links.open(Links.support) }
            }
            // Explicit app-menu entry: SwiftUI's automatic "Settings…" did not show up in every build.
            CommandGroup(replacing: .appSettings) {
                Button("Settings…") { AppSettings.shared.openSettings?() }.keyboardShortcut(",", modifiers: .command)
            }
            CommandMenu("View") {
                Button("Editor") { store.tab = .editor }.keyboardShortcut("1")
                Button("Library") { store.tab = .library }.keyboardShortcut("2")
                Button("Cortex Cloud") { store.tab = .cloud }.keyboardShortcut("3")
                Divider()
                if devTools { Button("Activity Log") { if settings.devTools { store.showLog.toggle() } }.keyboardShortcut("l") }   // Developer tools only
                Button("Keyboard Shortcuts") { store.shortcutsOpen = true }
            }
            CommandMenu("Pedal") {
                Button(store.link == .off ? "Connect" : "Disconnect") { Task { if store.link == .off { await store.connect() } else { await store.disconnect() } } }.keyboardShortcut("k")
                Button("Demo mode") { Task { await store.connect(demo: true) } }.disabled(store.link != .off)
                Divider()
                Button("Discard Edits…") { store.discardRequested = true }.disabled(!store.connected || !store.dirty || store.reorder.knowledge.unknown)
                Button("Save As…") { store.openSaveAs() }.keyboardShortcut("s", modifiers: [.command, .shift]).disabled(store.presetListRefusal != nil)
                Button("Export Preset…") { PresetFilePanels.exportCurrentPreset(store: store) }.disabled(store.presetFileRefusal != nil)
                Button("Import Preset…") { PresetFilePanels.importPreset(store: store) }.disabled(store.presetFileRefusal != nil)
                Button("Back Up Pedal…") { _ = store.requestBackupPedal() }.disabled(store.backup.running || store.restore.running)
                Button("Restore from Backup…") { store.openRestoreBackupPicker() }.disabled(store.backup.running || store.restore.running)
                Button("Previous preset") { store.stepPreset(-1) }.keyboardShortcut(.upArrow).disabled(!store.connected)
                Button("Next preset") { store.stepPreset(+1) }.keyboardShortcut(.downArrow).disabled(!store.connected)
                Button("Delete Preset…") { store.openDelete(store.presetIndex) }.disabled(store.presetListRefusal != nil || store.presetIsEmpty(store.presetIndex))
                Divider()
                Button("Refresh from the pedal") { store.refresh() }.keyboardShortcut("r", modifiers: [.command, .shift]).disabled(!store.connected)
                Button("Tuner") { store.tuner(on: !store.tunerOn) }.keyboardShortcut("t").disabled(!store.connected)
                Button("Metronome") { metro.open.toggle(); if !metro.open { metro.stop() } }.keyboardShortcut("m")
            }
        }
    }
}

/// Quitting while a Live Preview (150) or a library IR audition (158) plays: AppKit waits (`.terminateLater`) while the
/// app stops it (148 → 149), then quits on the pedal's answer or after 1.5 s, whichever comes first (QuitGuard). With
/// nothing playing it quits at once; a quit is never refused.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    static var store: PedalStore?
    static var agent: AgentServer?
    private var stopping = false

    /// Quitting closes the assistants' connections and removes the socket and the token (PROTOCOL.md §1).
    func applicationWillTerminate(_ notification: Notification) { Self.agent?.stop() }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let store = Self.store, store.auditioning, !stopping else { return .terminateNow }
        stopping = true
        QuitGuard.run(stop: { await store.stopAuditionsForQuit() }) { outcome, took in
            store.append(QuitGuard.line(outcome, after: took))
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

/// "About Nano Cortex Editor": AppKit's standard panel plus credits (made by, the links, the support link).
@MainActor
enum AboutPanel {
    static var credits: NSAttributedString {
        let para = NSMutableParagraphStyle()
        para.alignment = .center
        let base: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize), .foregroundColor: NSColor.secondaryLabelColor, .paragraphStyle: para]
        let s = NSMutableAttributedString(string: "Made by AJs Creations. Free and open source (MIT).\n", attributes: base)
        func link(_ title: String, _ url: URL) { var a = base; a[.link] = url; s.append(NSAttributedString(string: title, attributes: a)) }
        link("GitHub", Links.repository)
        s.append(NSAttributedString(string: " · ", attributes: base))
        link("Manual", Links.manual)
        s.append(NSAttributedString(string: "\nIf this editor saves you time, you can ", attributes: base))
        link("buy me a coffee", Links.support)
        s.append(NSAttributedString(string: ".", attributes: base))
        return s
    }
    static func show() {
        NSApp.activate(ignoringOtherApps: true)
        NSApp.orderFrontStandardAboutPanel(options: [.credits: credits])
    }
}

/// Hands SwiftUI's openSettings action to AppSettings so the dev remote can open the Settings window.
private struct SettingsOpener: View {
    @Environment(\.openSettings) private var openSettings
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        Color.clear.frame(width: 0, height: 0).onAppear {
            AppSettings.shared.openSettings = { openSettings() }
            AppSettings.shared.openMainWindow = { openWindow(id: "main") }
        }
    }
}

/// The menu bar extra: link state, current preset with previous/next, tuner and metronome.
struct MenuBarContent: View {
    @Environment(PedalStore.self) private var store
    @Environment(Metronome.self) private var metro
    var body: some View {
        Text(store.connected ? (store.demo ? "Demo pedal" : store.pedalName) : "Not connected")
        if store.state != nil {
            Text("\(store.presetIndex + 1)  \(store.presetName(store.presetIndex))" + (store.dirty ? "  •" : ""))
            Button("Previous preset") { store.stepPreset(-1) }.keyboardShortcut("[")
            Button("Next preset") { store.stepPreset(+1) }.keyboardShortcut("]")
            Divider()
            Button(store.tunerOn ? "Tuner off" : "Tuner") { store.tuner(on: !store.tunerOn) }
        } else {
            Button("Connect") { Task { await store.connect() } }.disabled(store.link != .off)
        }
        Button(metro.running ? "Stop metronome (\(metro.bpm) BPM)" : "Start metronome (\(metro.bpm) BPM)") { metro.toggle() }
        Divider()
        Button("Show Nano Cortex Editor") { NSApp.activate(ignoringOtherApps: true); NSApp.windows.first { $0.canBecomeMain }?.makeKeyAndOrderFront(nil) }
        Button("Quit") { NSApp.terminate(nil) }.keyboardShortcut("q")
    }
}
