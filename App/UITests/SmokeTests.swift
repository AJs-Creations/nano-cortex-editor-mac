// Demo-mode smoke test: the app launched with -demo connects to the fake pedal;
// we switch a preset, select a chain stage, toggle it, and save. Developer tools are off (the default), so the
// status bar has no Record or Activity; a second launch with them on shows both.
import XCTest

@MainActor final class SmokeTests: XCTestCase {
    /// Every launch: demo pedal, no dev remote, a window that fits the CI display (1024×768), and no window
    /// restoration. Each launch is killed by the next one, and AppKit saves the window state about 30 s into a run;
    /// restoring that state gave the next launch no window at all (seen 2026-10-20), so each test starts fresh.
    static let base = ["-demo", "-no-dev-remote", "-window", "1000x660", "-ApplePersistenceIgnoreState", "YES"]

    func testDemoRoundTrip() {
        let app = XCUIApplication()
        // `-ui.devTools NO` pins the default whatever this Mac's own setting is (argument domain, nothing is written).
        app.launchArguments = Self.base + ["-ui.devTools", "NO"]
        app.launch()
        print("UITEST screen \(XCUIScreen.main.screenshot().image.size) window \(app.windows.firstMatch.frame)")

        let chain = app.descendants(matching: .any)["node-capture"].firstMatch
        XCTAssertTrue(chain.waitForExistence(timeout: 15), "demo pedal should sync and show the chain")

        // Switch to preset 3 from the sidebar.
        let row = app.descendants(matching: .any)["preset-2"].firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        row.click()
        let name = app.descendants(matching: .any)["presetName"].firstMatch
        XCTAssertTrue(name.waitForExistence(timeout: 5))
        let deadline = Date().addingTimeInterval(5)
        func current() -> String { (name.value as? String).flatMap { $0.isEmpty ? nil : $0 } ?? name.label }
        while current() != "Jubilee Crunch", Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.1)) }
        XCTAssertEqual(current(), "Jubilee Crunch")

        // Inspect Pre 1 and bypass it, then enable it again.
        let node = app.descendants(matching: .any)["node-pre1"].firstMatch
        XCTAssertTrue(node.waitForExistence(timeout: 5))
        node.click()
        XCTAssertTrue(app.staticTexts["Pre FX 1"].waitForExistence(timeout: 5))
        let toggle = app.descendants(matching: .any)["stageToggle"].firstMatch
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        toggle.click()
        XCTAssertTrue(app.staticTexts["Bypassed"].firstMatch.waitForExistence(timeout: 5))
        toggle.click()

        // Save (⌘S): the status line goes back to "matches".
        app.typeKey("s", modifierFlags: .command)
        XCTAssertTrue(app.staticTexts["Preset matches the pedal."].waitForExistence(timeout: 5))

        // The quiet support link sits in the status bar (not clicked: it would open a browser on the runner).
        XCTAssertTrue(app.descendants(matching: .any)["supportButton"].firstMatch.waitForExistence(timeout: 5), "status bar should show ♥ Support")

        // Developer tools off: no Record or Activity in the status bar.
        XCTAssertFalse(app.descendants(matching: .any)["recordButton"].firstMatch.exists, "Record needs Developer tools")
        XCTAssertFalse(app.descendants(matching: .any)["activityButton"].firstMatch.exists, "Activity needs Developer tools")

        // The shortcuts sheet: the status bar button opens it, Done closes it; `?` opens it again.
        app.buttons["Shortcuts"].firstMatch.click()
        XCTAssertTrue(app.staticTexts["Keyboard shortcuts"].waitForExistence(timeout: 5))
        app.buttons["Done"].firstMatch.click()
        XCTAssertTrue(app.staticTexts["Keyboard shortcuts"].waitForNonExistence(timeout: 5))
        app.typeKey("?", modifierFlags: .shift)
        XCTAssertTrue(app.staticTexts["Keyboard shortcuts"].waitForExistence(timeout: 5))
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(app.staticTexts["Keyboard shortcuts"].waitForNonExistence(timeout: 5))

        // Settings (⌘,) opens on Appearance with the accent swatches; ⌘W closes it.
        app.typeKey(",", modifierFlags: .command)
        XCTAssertTrue(app.staticTexts["ACCENT COLOUR"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.descendants(matching: .any)["accent-purple"].firstMatch.exists)
        // Metronome → Sounds: one row per role with its sound menu and ▶ (picking a sample needs the open panel: not on CI).
        app.descendants(matching: .any)["settings-metronome"].firstMatch.click()
        XCTAssertTrue(app.staticTexts["Main beat"].firstMatch.waitForExistence(timeout: 5), "Settings → Metronome → Sounds")
        for role in ["accent", "main", "sub"] {
            XCTAssertTrue(app.descendants(matching: .any)["sound-\(role)"].firstMatch.exists, "sound menu: \(role)")
            XCTAssertTrue(app.descendants(matching: .any)["sound-\(role)-play"].firstMatch.exists, "▶: \(role)")
        }
        app.descendants(matching: .any)["settings-appearance"].firstMatch.click()
        XCTAssertTrue(app.staticTexts["ACCENT COLOUR"].waitForExistence(timeout: 5))
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(app.staticTexts["ACCENT COLOUR"].waitForNonExistence(timeout: 5))
    }

    /// Updates (Sparkle): "Check for Updates…" in the app menu and the Settings → Advanced switch. Under -demo the
    /// updater is not started (no check, no Sparkle window), so the item exists but is greyed out.
    func testUpdatesMenuAndSettings() {
        let app = XCUIApplication()
        app.launchArguments = Self.base + ["-ui.devTools", "NO"]
        app.launch()
        app.activate()
        XCTAssertTrue(app.descendants(matching: .any)["node-capture"].firstMatch.waitForExistence(timeout: 40), "demo pedal should sync")
        XCTAssertTrue(app.menuBars.menuItems["Check for Updates…"].firstMatch.waitForExistence(timeout: 5), "app menu: Check for Updates…")
        app.typeKey(",", modifierFlags: .command)
        XCTAssertTrue(app.staticTexts["ACCENT COLOUR"].waitForExistence(timeout: 5))
        app.descendants(matching: .any)["settings-advanced"].firstMatch.click()
        XCTAssertTrue(app.staticTexts["Check for updates automatically"].firstMatch.waitForExistence(timeout: 5), "Settings → Advanced: updates switch")
        XCTAssertTrue(app.descendants(matching: .any)["settings-auto-updates"].firstMatch.exists)
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(app.staticTexts["Check for updates automatically"].firstMatch.waitForNonExistence(timeout: 5), "Settings closed")
        app.terminate()
    }

    /// The one AI control (mcp/PROTOCOL.md §4): Settings → Advanced → AI assistants, off by default (`-ai.enabled NO`
    /// pins it for this launch, nothing written). Off: no AI section, nothing under the switch, no indicator.
    func testAIAssistantsOffShowsOnlyTheSwitch() {
        let app = XCUIApplication()
        app.launchArguments = Self.base + ["-ui.devTools", "NO", "-ai.enabled", "NO"]
        app.launch()
        app.activate()
        XCTAssertTrue(app.descendants(matching: .any)["node-capture"].firstMatch.waitForExistence(timeout: 40), "demo pedal should sync")
        XCTAssertFalse(app.descendants(matching: .any)["assistantPill"].firstMatch.exists, "no indicator")
        app.typeKey(",", modifierFlags: .command)
        XCTAssertTrue(app.staticTexts["ACCENT COLOUR"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.descendants(matching: .any)["settings-assistants"].firstMatch.exists, "no AI assistants section")
        app.descendants(matching: .any)["settings-advanced"].firstMatch.click()
        XCTAssertTrue(app.staticTexts["AI assistants"].firstMatch.waitForExistence(timeout: 5), "Settings → Advanced: the switch's title")
        XCTAssertTrue(app.descendants(matching: .any)["settings-ai-enabled"].firstMatch.exists, "the switch")
        XCTAssertFalse(app.descendants(matching: .any)["ai-status"].firstMatch.exists, "no status line while off")
        XCTAssertFalse(app.descendants(matching: .any)["ai-claude-desktop"].firstMatch.exists, "no buttons while off")
        app.typeKey("w", modifierFlags: .command)
        app.terminate()
    }

    /// On (`-ai.enabled YES` for this launch only): under the switch the status line, Add to Claude Desktop…,
    /// Add to ChatGPT… and the line pointing at the manual; no Copy rows or install links, and still no AI section.
    /// The buttons are not clicked (they write the user's real config files).
    func testAIAssistantsOnShowsTheTwoButtons() {
        let app = XCUIApplication()
        app.launchArguments = Self.base + ["-ui.devTools", "NO", "-ai.enabled", "YES", "-ai.noActivate", "YES"]
        app.launchEnvironment = ["NANO_MCP_DIR": NSTemporaryDirectory() + "ncmcp-uitest"]   // never the real socket folder
        app.launch()
        app.activate()
        XCTAssertTrue(app.descendants(matching: .any)["node-capture"].firstMatch.waitForExistence(timeout: 40), "demo pedal should sync")
        app.typeKey(",", modifierFlags: .command)
        XCTAssertTrue(app.staticTexts["ACCENT COLOUR"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.descendants(matching: .any)["settings-assistants"].firstMatch.exists, "no AI assistants section")
        app.descendants(matching: .any)["settings-advanced"].firstMatch.click()
        XCTAssertTrue(app.descendants(matching: .any)["ai-status"].firstMatch.waitForExistence(timeout: 5), "the status line")
        XCTAssertTrue(app.buttons["Add to Claude Desktop…"].firstMatch.exists, "Add to Claude Desktop…")
        XCTAssertTrue(app.buttons["Add to ChatGPT…"].firstMatch.exists, "Add to ChatGPT…")
        XCTAssertTrue(app.descendants(matching: .any)["ai-other"].firstMatch.exists, "Other assistants: see the manual")
        for gone in ["ai-copy-claude-code", "ai-copy-codex", "ai-copy-json", "ai-cursor", "ai-vscode"] {
            XCTAssertFalse(app.descendants(matching: .any)[gone].firstMatch.exists, gone)
        }
        // House style of the page: the AI block (explanation, buttons, the manual line) starts at the same left edge
        // as the neighbouring toggles' explanations ("Checks GitHub for new versions.").
        let edge = app.staticTexts["Checks GitHub for new versions."].firstMatch.frame.minX
        let explain = app.staticTexts.matching(NSPredicate(format: "value BEGINSWITH 'Lets the Claude and ChatGPT desktop apps'")).firstMatch
        for (name, el) in [("explanation", explain), ("Add to Claude Desktop…", app.buttons["Add to Claude Desktop…"].firstMatch),
                           ("Other assistants", app.descendants(matching: .any)["ai-other"].firstMatch)] {
            XCTAssertTrue(el.exists, name)
            XCTAssertEqual(el.frame.minX, edge, accuracy: 2, "\(name) aligns with the other toggles' explanations")
        }
        app.typeKey("w", modifierFlags: .command)
        app.terminate()
    }

    /// A demo pedal on a newer firmware with an effect id the editor doesn't know: the one-time notice shows under the
    /// header (demo mode remembers it in memory only), and Post FX 2 reads "Unknown effect" with the inspector note.
    func testNewerFirmwareAndUnknownEffect() {
        let app = XCUIApplication()
        app.launchArguments = Self.base + ["-ui.devTools", "NO",
                               "-demo.firmware", "2.4.0", "-demo.unknownFX", "post2=7E"]
        app.launch()
        app.activate()
        XCTAssertTrue(app.descendants(matching: .any)["node-capture"].firstMatch.waitForExistence(timeout: 40), "demo pedal should sync")
        let notice = "This firmware is newer than the editor has been tested with. Some new effects may not be editable until this app is updated."
        XCTAssertTrue(app.staticTexts[notice].firstMatch.waitForExistence(timeout: 10), "newer-firmware notice")

        XCTAssertTrue(app.staticTexts["Unknown effect"].firstMatch.waitForExistence(timeout: 5), "unknown model in the chain")
        XCTAssertTrue(app.staticTexts["Newer firmware?"].firstMatch.exists)
        XCTAssertTrue(clickSettled(app.descendants(matching: .any)["node-post2"].firstMatch,
                                   until: app.descendants(matching: .any)["unknownEffectNote"].firstMatch), "inspector note instead of knobs")

        app.descendants(matching: .any)["firmwareNoticeDismiss"].firstMatch.click()
        XCTAssertTrue(app.staticTexts[notice].firstMatch.waitForNonExistence(timeout: 5), "dismissed")
        app.terminate()
    }

    /// A preset whose gate value lies outside the range the editor shows as 0–100 % (the official app stores such values):
    /// the chain and the knob show the raw value, never the 50 % that was on screen before, and the inspector says why.
    func testGateOutsideTheKnownRange() {
        let app = XCUIApplication()
        app.launchArguments = Self.base + ["-ui.devTools", "NO", "-demo.gateRaw", "82", "-demo.stage", "gate"]
        app.launch()
        app.activate()
        XCTAssertTrue(app.descendants(matching: .any)["node-capture"].firstMatch.waitForExistence(timeout: 40), "demo pedal should sync")
        XCTAssertTrue(app.staticTexts["Raw value 82"].firstMatch.waitForExistence(timeout: 10), "the chain's gate node")
        XCTAssertTrue(app.staticTexts["raw 82"].firstMatch.exists, "the knob's value")
        XCTAssertTrue(app.descendants(matching: .any)["gateOutsideRange"].firstMatch.exists, "the inspector's explanation")
        XCTAssertFalse(app.staticTexts["Reduction 50%"].firstMatch.exists, "no left-over percentage")

        // Opening the value and leaving it without typing sends nothing; a typed number does; so does a drag.
        let value = app.staticTexts["raw 82"].firstMatch
        XCTAssertTrue(clickSettled(value, until: app.textFields.matching(NSPredicate(format: "value == 'raw 82'")).firstMatch), "the value field opens")
        app.typeKey(.return, modifierFlags: [])
        XCTAssertTrue(value.waitForExistence(timeout: 5), "still the pedal's value")
        XCTAssertTrue(app.staticTexts["Raw value 82"].firstMatch.exists)
        let field = app.textFields.matching(NSPredicate(format: "value == 'raw 82'")).firstMatch
        XCTAssertTrue(clickSettled(value, until: field))
        field.click(); field.typeKey("a", modifierFlags: .command); field.typeText("40%\r")
        XCTAssertTrue(app.staticTexts["Reduction 40%"].firstMatch.waitForExistence(timeout: 5), "a typed value is sent")
        let knob = app.staticTexts["40%"].firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: -1.6))
        knob.press(forDuration: 0.1, thenDragTo: knob.withOffset(CGVector(dx: 0, dy: -60)))
        XCTAssertTrue(app.staticTexts["Reduction 40%"].firstMatch.waitForNonExistence(timeout: 5), "a drag turns the knob")
        XCTAssertFalse(app.staticTexts["Raw value 82"].firstMatch.exists)
        app.terminate()
    }

    /// Ported from the Electron edition's #14: the header's Mute (Mute Input) turns on and off, Settings → Device has
    /// both Monitoring switches, and a preset row dragged onto another moves that preset there (the demo pedal answers
    /// 143 with 144, and the list is read back from it).
    func testMuteMonitoringAndPresetMove() {
        let app = XCUIApplication()
        app.launchArguments = Self.base + ["-ui.devTools", "NO"]
        app.launch()
        app.activate()
        XCTAssertTrue(app.descendants(matching: .any)["node-capture"].firstMatch.waitForExistence(timeout: 40), "demo pedal should sync")

        let mute = app.descendants(matching: .any)["muteButton"].firstMatch
        XCTAssertTrue(mute.waitForExistence(timeout: 10), "header Mute beside Tuner")
        XCTAssertTrue(waitFor(10) { mute.isEnabled }, "Mute is ready once the pedal's settings were read at connect")
        mute.click()
        XCTAssertTrue(waitFor(5) { (mute.value as? String) == "on" }, "Mute Input on")
        mute.click()
        XCTAssertTrue(waitFor(5) { (mute.value as? String) == "off" }, "Mute Input off again")

        app.typeKey(",", modifierFlags: .command)
        XCTAssertTrue(app.staticTexts["ACCENT COLOUR"].waitForExistence(timeout: 5))
        app.descendants(matching: .any)["settings-device"].firstMatch.click()
        XCTAssertTrue(app.staticTexts["Mute Guitar Input"].firstMatch.waitForExistence(timeout: 5), "Settings → Device → Monitoring")
        XCTAssertTrue(app.staticTexts["Mute Guitar Output"].firstMatch.exists)
        XCTAssertTrue(app.descendants(matching: .any)["device-mute-input"].firstMatch.exists, "Mute Input switch")
        XCTAssertTrue(app.descendants(matching: .any)["device-mute-output"].firstMatch.exists, "Mute Outputs 1L/2R switch")
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(app.staticTexts["Mute Guitar Input"].firstMatch.waitForNonExistence(timeout: 5), "Settings closed")

        // Drag "5 VH4 Ambient Lead" onto "2 JP2C Lead": it becomes preset 2 and 2…4 shift down by one.
        let from = app.descendants(matching: .any)["preset-4"].firstMatch, to = app.descendants(matching: .any)["preset-1"].firstMatch
        XCTAssertTrue(from.waitForExistence(timeout: 5) && to.exists, "preset rows")
        XCTAssertTrue(app.staticTexts["Preset 2"].firstMatch.exists, "the current preset is 2, JP2C Lead")
        from.click(forDuration: 0.6, thenDragTo: to)
        // The current preset (JP2C Lead) moved down one place, as the pedal's state read says.
        XCTAssertTrue(app.staticTexts["Preset 3"].firstMatch.waitForExistence(timeout: 10), "the current preset moved with it (read back from the pedal)")
        // Row 2 now loads the dragged preset.
        let name = app.descendants(matching: .any)["presetName"].firstMatch
        func current() -> String { (name.value as? String).flatMap { $0.isEmpty ? nil : $0 } ?? name.label }
        XCTAssertEqual(current(), "JP2C Lead")
        to.click()
        XCTAssertTrue(waitFor(5) { current() == "VH4 Ambient Lead" }, "row 2 is the moved preset: \(current())")
        app.terminate()
    }

    /// NanOS 2.3.0 (the demo pedal's firmware): the inspector's tempo has the pedal's Global | Preset switch (Preset on;
    /// a click switches the demo pedal and the re-read shows it), and the metronome window (⌘M) opens on its Pedal tab
    /// with the pedal's controls and the one-line note; the Computer tab is today's metronome. A demo pedal on 2.2.1 has
    /// neither. Demo mode keeps the pedal metronome's copy in memory (nothing is written to the defaults).
    func testPedalTempoAndMetronomeTabs() {
        let app = XCUIApplication()
        app.launchArguments = Self.base + ["-ui.devTools", "NO"]
        app.launch()
        app.activate()
        XCTAssertTrue(app.descendants(matching: .any)["node-capture"].firstMatch.waitForExistence(timeout: 40), "demo pedal should sync")
        let global = app.descendants(matching: .any)["tempo-scope-global"].firstMatch, preset = app.descendants(matching: .any)["tempo-scope-preset"].firstMatch
        XCTAssertTrue(preset.waitForExistence(timeout: 10) && global.exists, "Global | Preset beside the tempo")
        XCTAssertTrue(waitFor(5) { (preset.value as? String) == "on" }, "the demo pedal is in Preset mode")
        XCTAssertFalse(app.descendants(matching: .any)["tempo-clock"].firstMatch.exists, "no MIDI clock note")
        global.click()
        XCTAssertTrue(waitFor(5) { (global.value as? String) == "on" }, "switched to Global (written, then read back)")
        preset.click()
        XCTAssertTrue(waitFor(5) { (preset.value as? String) == "on" }, "back to Preset")

        app.typeKey("m", modifierFlags: .command)
        let pedalTab = app.descendants(matching: .any)["metro-tab-pedal"].firstMatch
        XCTAssertTrue(pedalTab.waitForExistence(timeout: 5), "Pedal | Computer tabs")
        XCTAssertTrue(waitFor(5) { (pedalTab.value as? String) == "on" }, "the window opens on Pedal")
        for id in ["pmetro-bpm", "pmetro-tap", "pmetro-scope-global", "pmetro-scope-preset", "pmetro-on", "pmetro-vol", "pmetro-sound-0", "pmetro-sound-1",
                   "pmetro-note-0", "pmetro-note-3", "pmetro-sig"] {
            XCTAssertTrue(app.descendants(matching: .any)[id].firstMatch.exists, "Pedal tab: \(id)")
        }
        XCTAssertTrue(app.staticTexts["The pedal doesn’t report these settings, so they show what this editor last sent; a tempo change sends them along."].firstMatch.exists, "the one-line note")
        XCTAssertFalse(app.buttons["Start"].firstMatch.exists, "no computer Start on the Pedal tab")
        app.descendants(matching: .any)["metro-tab-computer"].firstMatch.click()
        XCTAssertTrue(app.buttons["Start"].firstMatch.waitForExistence(timeout: 5), "the Computer tab is today's metronome")
        XCTAssertFalse(app.descendants(matching: .any)["pmetro-on"].firstMatch.exists)
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(pedalTab.waitForNonExistence(timeout: 5), "Esc closes the window")
        app.terminate()

        // Firmware 2.2.1: today's window (no tabs) and no Global | Preset switch.
        let old = XCUIApplication()
        old.launchArguments = Self.base + ["-ui.devTools", "NO", "-demo.firmware", "2.2.1"]
        old.launch()
        old.activate()
        XCTAssertTrue(old.descendants(matching: .any)["node-capture"].firstMatch.waitForExistence(timeout: 40), "demo pedal should sync")
        XCTAssertTrue(old.descendants(matching: .any)["tempoField"].firstMatch.waitForExistence(timeout: 10))
        XCTAssertFalse(old.descendants(matching: .any)["tempo-scope-preset"].firstMatch.exists, "2.2.1: no Global | Preset")
        old.typeKey("m", modifierFlags: .command)
        XCTAssertTrue(old.buttons["Start"].firstMatch.waitForExistence(timeout: 5), "2.2.1: the computer metronome")
        XCTAssertFalse(old.descendants(matching: .any)["metro-tab-pedal"].firstMatch.exists, "2.2.1: no Pedal tab")
        old.typeKey(.escape, modifierFlags: [])
        old.terminate()
    }

    /// Polls `condition` (UI state that changes after an async round trip) until it holds or `seconds` pass.
    private func waitFor(_ seconds: TimeInterval, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        }
        return condition()
    }

    func testDeveloperToolsShowRecordAndActivity() {
        let app = XCUIApplication()
        app.launchArguments = Self.base + ["-ui.devTools", "YES"]
        app.launch()
        app.activate()
        // A second launch in the same run is slower on CI runners: give the demo sync more time (flaked at 15 s).
        XCTAssertTrue(app.descendants(matching: .any)["node-capture"].firstMatch.waitForExistence(timeout: 40), "demo pedal should sync")
        XCTAssertTrue(app.descendants(matching: .any)["recordButton"].firstMatch.waitForExistence(timeout: 10), "Record with Developer tools on")
        XCTAssertTrue(app.descendants(matching: .any)["activityButton"].firstMatch.waitForExistence(timeout: 10), "Activity with Developer tools on")
        app.terminate()
    }

    /// The Cab / IR inspector's "From the library": the search box and the demo pedal's factory cabs and IRs, each with
    /// its ▶ audition button (the audition itself is checked over the dev remote and in the core tests).
    func testCabLibrarySection() {
        let app = XCUIApplication()
        app.launchArguments = Self.base + ["-ui.devTools", "NO"]
        app.launch()
        app.activate()
        XCTAssertTrue(app.descendants(matching: .any)["node-capture"].firstMatch.waitForExistence(timeout: 40), "demo pedal should sync")
        XCTAssertTrue(clickSettled(app.descendants(matching: .any)["node-cab"].firstMatch,
                                   until: app.descendants(matching: .any)["cabLibrary"].firstMatch), "Cab / IR inspector with its library section")
        XCTAssertTrue(app.staticTexts["FROM THE LIBRARY"].firstMatch.exists)
        XCTAssertTrue(app.descendants(matching: .any)["cab-lib-search"].firstMatch.exists, "search box")
        XCTAssertTrue(app.descendants(matching: .any)["libitem-factory-0"].firstMatch.waitForExistence(timeout: 10), "the library is read and listed")
        XCTAssertTrue(app.descendants(matching: .any)["libpreview-factory-0"].firstMatch.exists, "▶ on a factory cab")
        XCTAssertTrue(app.descendants(matching: .any)["libpreview-user-0"].firstMatch.exists, "▶ on one of your IRs")
        app.terminate()
    }

    /// Capture Info on a capture whose description is its Cortex Cloud ID (the demo pedal's slot 5, 1E): no ID text, an
    /// "Open in Cortex Cloud" button that switches to the Cortex Cloud tab. Nothing is written to the pedal.
    func testOpenInCortexCloudFromCaptureInfo() {
        let app = XCUIApplication()
        app.launchArguments = Self.base + ["-ui.devTools", "NO"]
        app.launch()
        app.activate()
        XCTAssertTrue(app.descendants(matching: .any)["node-capture"].firstMatch.waitForExistence(timeout: 40), "demo pedal should sync")
        let slot = app.descendants(matching: .any)["slot-capture-5"].firstMatch
        XCTAssertTrue(clickSettled(app.descendants(matching: .any)["node-capture"].firstMatch, until: slot), "Capture inspector with its slots")
        slot.rightClick()
        let info = app.menuItems["Info…"].firstMatch
        XCTAssertTrue(info.waitForExistence(timeout: 5), "the slot's context menu")
        info.click()
        let open = app.descendants(matching: .any)["captureInfo-cloud"].firstMatch
        XCTAssertTrue(open.waitForExistence(timeout: 10), "Open in Cortex Cloud in place of the description")
        XCTAssertFalse(app.staticTexts["5D3E0C10-0D00-4A11-8C55-0000000000A5"].exists, "the bare ID isn't shown")
        open.click()
        XCTAssertTrue(app.buttons["Send to Nano Cortex"].firstMatch.waitForExistence(timeout: 10), "the Cortex Cloud tab is showing")
        XCTAssertTrue(open.waitForNonExistence(timeout: 5), "the popover closed")
        app.typeKey("1", modifierFlags: .command)
        XCTAssertTrue(app.descendants(matching: .any)["node-capture"].firstMatch.waitForExistence(timeout: 10), "back on the editor")
        app.terminate()
    }

    /// Clicks `element` once its frame has stopped moving, and again (up to three times) until `done` appears. The
    /// chain can still shift while the firmware notice settles; a click on the frame read a moment earlier once
    /// selected Post FX 3 instead of Post FX 2 (CI, 2026-10-20).
    private func clickSettled(_ element: XCUIElement, until done: XCUIElement) -> Bool {
        for _ in 0..<3 {
            var last = element.frame
            for _ in 0..<10 {
                RunLoop.current.run(until: Date().addingTimeInterval(0.2))
                let now = element.frame
                if now == last { break }
                last = now
            }
            element.click()
            if done.waitForExistence(timeout: 3) { return true }
        }
        return false
    }
}
