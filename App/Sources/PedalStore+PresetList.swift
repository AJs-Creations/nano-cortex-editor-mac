// What goes by the preset list: Save as, Delete, Rename, moving and assigning presets. Without the list every preset looks
// empty, so nothing of that opens or goes out before the list is complete and the current preset is known, both read on
// this connection (DECISIONS #57).

import Foundation
import NanoCore

extension PedalStore {
    /// The first read of a connection: the lists and the current preset.
    enum FirstRead: Equatable {
        case reading, failed(String)
        /// Done. The number is another one for every connection, so a sheet opened on the last one can tell.
        case done(Int)
        var number: Int? { if case .done(let n) = self { n } else { nil } }
    }

    /// Why nothing at all may be done or told yet; nil once this connection's first read is complete.
    var firstReadRefusal: String? {
        guard link == .connected, rawSession != nil else { return "Not connected. Nothing was changed." }
        switch firstRead {
        case .reading: return "The editor is still reading the presets from the pedal. Try again in a moment."
        case .failed: return "The presets have not been read from the pedal. Press Refresh to try again."
        case .done: return nil
        }
    }
    /// The same after a wait, for something that was begun when the list had `number`.
    func firstReadRefusal(since number: Int?) -> String? { firstReadRefusal ?? (number == nil || number != firstRead.number ? Self.connectedAgain : nil) }
    private static let connectedAgain = "The pedal was connected again meanwhile. Nothing was changed."

    /// Why nothing that goes by the preset list may be done right now; nil when it may.
    var presetListRefusal: String? {
        if let why = firstReadRefusal { return why }
        guard state != nil, metadata != nil, !loads.loading else { return "The preset is still loading. Try again in a moment." }
        return reorder.knowledge.unknown ? PresetKnowledge.message : nil
    }
    /// The same at the moment something goes out that was begun when the list had `number`.
    func presetListRefusal(since number: Int?) -> String? {
        presetListRefusal ?? firstReadRefusal(since: number)
    }
    /// Before an action that goes by the list: stops a preview that plays, and looks at the list after that, because the stop
    /// takes a moment. nil: it may go out now, with the list and for the preset that were there when it began.
    func beginByTheList(_ action: String) async -> String? {
        let list = firstRead.number, from = presetIndex
        if let why = await auditionRefusal(action) { return why }
        return presetListRefusal(since: list) ?? (presetIndex == from ? nil : "The pedal went to another preset. Nothing was changed.")
    }
    /// True when there is a refusal; the user is told why.
    func told(_ refusal: String?) -> Bool { if let refusal { append("Refused: " + refusal); toast(refusal) }; return refusal != nil }

    /// Every way to these sheets: the buttons, the menu, the keyboard, an assistant. True when it opens.
    @discardableResult
    func openSaveAs(into index: Int? = nil) -> Bool {
        if told(presetListRefusal) { return false }
        saveAsTarget = index; saveAsOpen = true
        return true
    }
    @discardableResult
    func openDelete(_ index: Int) -> Bool {
        if told(presetListRefusal) { return false }
        deleteTarget = index
        return true
    }
    @discardableResult
    func openRename() -> Bool {
        if told(presetListRefusal) { return false }
        renameRequested = true
        return true
    }
    /// "Rename…" on a row: another preset than the current one is loaded first.
    func requestRename(_ index: Int) {
        if index == presetIndex, firstRead.number != nil { openRename(); return }
        renameAfterLoad = nil
        selectPreset(index)
        if firstRead.number != nil, pendingPreset == nil { renameAfterLoad = index }
    }
    /// That preset has been loaded (or another one: then the name field stays closed).
    func presetShown(_ index: Int) {
        let wanted = renameAfterLoad == index; renameAfterLoad = nil
        if wanted { openRename() }
    }
    /// The link is gone: what these show, and the library's item numbers, are from the last connection. The next one may be to
    /// another pedal.
    func closePresetSheets() {
        library = nil; usage = nil; slotChooser = nil; offerSlot = nil; pendingSend = nil; libraryTarget = nil
        saveAsOpen = false; deleteTarget = nil; renameOpen = false; renameRequested = false
        pendingAssignment = nil; footswitchPicker = nil; pendingPreset = nil; renameAfterLoad = nil
        // Written back whole, or by number, so never to the next pedal.
        deviceInfo = nil; deviceSettings = nil; devicePending = nil; captureInfoAnchor = nil; captureInfo = nil
        expression = nil; expressionPreset = nil; expressionQueued = nil; cab.libraryIndex = nil
    }

    /// Reads the lists and the current preset for the first time on this connection, `read` being how.
    func readFirst(_ s: Session, _ read: () async throws -> (Metadata, StateDump)) async {
        loads.began(expecting: nil)
        firstRead = .reading; error = nil
        do {
            let (meta, st) = try await read()
            guard rawSession === s else { return }   // another connection meanwhile
            metadata = meta; library = nil
            await applyState(st, presetLoad: true)
            guard rawSession === s else { return }
            assignments = .known   // as just read, whatever was under way on the last connection
            firstReads += 1; firstRead = .done(firstReads)
            append("Synced: \(meta.presetNames.filter { !$0.isEmpty }.count) presets, firmware \(st.firmware ?? "?"), preset \(st.presetIndex + 1)")
            checkFirmware(st.firmware)
            metronome?.pedalTabChanged()   // a 2.3+ pedal adds the metronome window's Pedal tab
            await readMonitoring()   // the header's Mute needs the pedal's settings
        } catch {
            append("Sync failed: \(error)")
            guard rawSession === s else { return }
            firstRead = .failed(Self.why(error))
            self.error = "The presets could not be read from the pedal. " + Self.why(error)
            state = nil; metadata = nil   // a reconnect: the last link's preset and names are not this one's
        }
    }
    /// After a first read that failed: the connect card's "Try again", and Refresh.
    func readFirstAgain() {
        guard let session = rawSession, case .failed = firstRead else { return }
        firstRead = .reading   // right away: a second click does nothing
        Task { await readFirst(session) { try await session.readAll() } }
    }
    private static func why(_ e: Error) -> String {
        switch e as? TransportError {
        case .timeout?: "It did not answer in time."
        case .notConnected?: "The connection was lost."
        case .refused(let what)?: "Its answer could not be used: \(what)."
        case nil: "\(e)"
        }
    }
}
