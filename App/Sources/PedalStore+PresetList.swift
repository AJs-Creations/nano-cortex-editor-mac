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
        if let why = positionsRefusal { return why }
        if reorder.knowledge.unknown { return PresetKnowledge.message }
        return state != nil && metadata != nil && !loads.loading ? nil : "The preset is still loading. Try again in a moment."
    }
    /// The same at the moment something goes out that was begun when the list had `number`.
    func presetListRefusal(since number: Int?) -> String? {
        presetListRefusal ?? firstReadRefusal(since: number)
    }
    func presetListRefusal(since seen: ListSeen) -> String? { presetListRefusal ?? positionsRefusal(since: seen) }
    /// Before an action that goes by the list: lets a change that is on its way end, stops a preview that plays, and looks at
    /// the list after that, because both take a moment. nil: it may go out now, with the list and for the preset that were
    /// there when it began.
    func beginByTheList(_ action: String) async -> String? {
        let seen = listSeen, from = presetIndex
        await changeEnds()
        if let why = await auditionRefusal(action) { return why }
        return presetListRefusal(since: seen) ?? (presetIndex == from ? nil : Self.otherPreset)
    }
    static let otherPreset = "The pedal went to another preset. Nothing was changed."

    // MARK: which preset is where (DECISIONS #59)

    /// `changing`: something went out that can change the list (save, delete, rename, move), and the pedal has not said yet what
    /// came of it. `unknown`: no whole list came after it. Both end with a list that was asked for afterwards, or, for a save or a
    /// rename, with the pedal's confirmation: that one preset is in use then, and nothing else has changed.
    enum Positions { case known, changing, unknown }
    static let positionsUnknown = "Which preset is where is not known: the pedal’s list could not be read after the last change. Press Try again in the preset list."
    static let positionsChanging = "The presets are just being changed on the pedal. Try again in a moment."
    /// Why nothing may be done that goes by the place of a preset. While the number of the loaded one is still to come, nothing
    /// either: what was shown as loaded, or on a footswitch, may be another preset.
    var positionsRefusal: String? {
        switch positions {
        case .known: reorder.knowledge.changing ? Self.positionsChanging : nil
        case .changing: Self.positionsChanging
        case .unknown: Self.positionsUnknown
        }
    }
    /// Something is on its way that can change which preset is where, or which one is loaded.
    var presetsChanging: Bool { positions == .changing || reorder.knowledge.changing }
    /// The list that something was begun with: the connection's, and which one of them.
    struct ListSeen { let connection: Int?; let number: Int }
    var listSeen: ListSeen { .init(connection: firstRead.number, number: listNumber) }
    /// The same after a wait, also when the list is another one by then: the number chosen may be another preset's.
    func positionsRefusal(since seen: ListSeen) -> String? {
        firstReadRefusal(since: seen.connection) ?? positionsRefusal ?? (seen.number == listNumber ? nil : "The presets have changed meanwhile, so nothing was done. Look at the list and try again.")
    }

    /// Right before something goes out that can change the list. Its end is one of the next two, or `readTheList`.
    func changeBegins() -> Int { listChanges += 1; positions = .changing; return listChanges }
    /// Right before a move or the delete of the loaded preset goes out. It is a load (DECISIONS #59): the list settles the places
    /// only. The number of the loaded preset, its sound and the assignments are known again with a state asked for after it.
    /// Nothing known of the sound before counts, the waiting tempo, the values of the effects and the assignments of the expression
    /// pedal included (DECISIONS #56).
    func shiftBegins() -> Int {
        abandonTempo()
        for slot in blocks.keys { blocks[slot]?.preset = nil }
        expressionPreset = nil
        reorder.knowledge.changeBegins()
        return loads.began(expecting: nil)
    }
    /// Reads that state. When it doesn't come, it stays unknown until Refresh, or until the tries of every load bring one.
    func shiftEnds(_ load: Int) async -> Bool {
        defer { finishLoad(load) }
        do {
            guard let session else { return false }
            if await applyState(try await session.requestState(), presetLoad: true) { return true }
        } catch { append("State read after the change failed: \(error)") }
        if loads.load == load { reorder.knowledge.readFailed() }
        return false
    }

    /// The pedal has confirmed a save or a rename of that one preset.
    func changeConfirmed(_ change: Int, preset i: Int, name: String) {
        guard change == listChanges, positions == .changing else { return }
        if metadata?.presetNames.indices.contains(i) == true { metadata?.presetNames[i] = name; metadata?.emptyPresets.remove(i) }
        positions = .known
    }
    /// It refused, or there was no answer: the list tells. `preset`: in use as far as anybody knows.
    func changeUnsure(_ change: Int, preset i: Int? = nil) {
        guard change == listChanges else { return }
        if let i { metadata?.emptyPresets.remove(i) }
        Task { await readTheList() }
    }
    /// The only way a list comes in after the first read. True when it did; one that was asked for before the last change
    /// doesn't count, and is asked for again.
    @discardableResult
    func readTheList(_ read: ((Session) async throws -> Metadata)? = nil) async -> Bool {
        guard let session else { return false }
        while true {
            let change = listChanges
            do {
                let now = if let read { try await read(session) } else { try await session.requestMetadata() }
                guard self.session === session else { return false }
                guard change == listChanges else { await changeEnds(); continue }
                if now != metadata { listNumber += 1 }
                metadata = now; positions = .known
                return true
            } catch {
                append("Reading the preset list failed: \(error)")
                if self.session === session, change == listChanges, positions == .changing { positions = .unknown }
                return false
            }
        }
    }
    /// The name the pedal has stored there, by its own list; nil for a free preset, whatever label that has on screen.
    func storedName(_ i: Int) -> String? {
        guard positions == .known, let m = metadata, m.presetNames.indices.contains(i), !m.emptyPresets.contains(i) else { return nil }
        return m.presetNames[i]
    }
    /// After an answer that decides nothing (DECISIONS #60): whether the list, asked for now on the same connection, shows `what`.
    func listShows(_ s: Session, _ what: () -> Bool) async -> Bool { await readTheList() && session === s && what() }
    /// A moment for a change that is on its way, so that a click right after it is not lost.
    func changeEnds(within seconds: Double = 2) async {
        let end = Date() + seconds
        while presetsChanging, connected, Date() < end { try? await Task.sleep(for: .milliseconds(10)) }
    }
    /// What was clicked during a change is done after it, if every preset is still where it was.
    func afterTheChange(_ act: @escaping () -> Void) {
        if positions == .unknown { _ = told(positionsRefusal); return }
        let seen = listSeen
        Task { await changeEnds(); if !told(positionsRefusal(since: seen)) { act() } }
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
        if firstRead.number != nil, positions != .known || presetsChanging { afterTheChange { self.requestRename(index) }; return }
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
    /// The link went while the pedal's answer about `what` was awaited: told in a notice, because the sheets close with the link. nil when it
    /// is still there.
    func toldLinkLost(_ s: Session, _ what: String) -> String? {
        guard session !== s || !connected else { return nil }
        let text = "The connection to the pedal was lost, so the editor could not confirm " + what + "."
        toast(text)
        return text
    }
    /// For a change that was sent and not confirmed: what the user is told.
    func notConfirmed(_ s: Session, _ what: String, _ error: Error? = nil) -> String {
        if let error { append("Not confirmed, \(what): \(error)") }
        if let gone = toldLinkLost(s, what) { return gone }
        switch error as? TransportError {
        case .notSent?: return "The message did not go out, so nothing was changed."
        case .otherAnswer?: return Self.unclear + ", so the editor could not confirm \(what)."
        default: return "The pedal did not answer, so the editor could not confirm \(what)."
        }
    }
    static let unclear = "The pedal gave no clear answer"
    /// The link is gone: what these show, and the library's item numbers, are from the last connection. The next one may be to
    /// another pedal.
    func closePresetSheets() {
        library = nil; usage = nil; slotChooser = nil; offerSlot = nil; pendingSend = nil; libraryTarget = nil
        saveAsOpen = false; deleteTarget = nil; renameOpen = false; renameRequested = false
        pendingAssignment = nil; footswitchPicker = nil; pendingPreset = nil; renameAfterLoad = nil
        // Written back whole, or by number, so never to the next pedal.
        deviceInfo = nil; deviceSettings = nil; devicePending = nil; captureInfoAnchor = nil; captureInfo = nil
        expression = nil; expressionPreset = nil; expressionQueued = nil; cab.libraryIndex = nil
        tunerOn = false; tunerReading = nil; tunerMuted = false   // no tuner without a pedal: the card could not be closed
        tunerReference = TunerReference.standard                  // the next pedal reports its own
    }

    /// Reads the lists and the current preset for the first time on this connection, `read` being how.
    func readFirst(_ s: Session, _ read: () async throws -> (Metadata, StateDump)) async {
        loads.began(expecting: nil)
        firstRead = .reading; error = nil
        do {
            let (meta, st) = try await read()
            guard rawSession === s else { return }   // another connection meanwhile
            metadata = meta; library = nil; positions = .known
            await applyState(st, presetLoad: true)
            guard rawSession === s else { return }
            assignments = .known   // as just read, whatever was under way on the last connection
            firstReads += 1; firstRead = .done(firstReads)
            append("Synced: \(meta.presetNames.count - meta.emptyPresets.count) presets, firmware \(st.firmware ?? "?"), preset \(st.presetIndex + 1)")
            checkFirmware(st.firmware)
            metronome?.pedalTabChanged()   // a 2.3+ pedal adds the metronome window's Pedal tab
            await readMonitoring()   // the header's Mute needs the pedal's settings
            refreshBackupRecoveryBanner()
            refreshRestoreRecoveryBanner()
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
        case .notSent?, .presetChanged?: "The question did not reach it."
        case .cancelledAfterSubmission?: "The write was cancelled after submission, so its outcome is uncertain."
        case .disconnectedAfterSubmission?: "The connection dropped after sending, so its outcome is uncertain."
        case .refused(let what)?: "Its answer could not be used: \(what)."
        case .otherAnswer?: "Its answer was not clear."
        case nil: "\(e)"
        }
    }
}
