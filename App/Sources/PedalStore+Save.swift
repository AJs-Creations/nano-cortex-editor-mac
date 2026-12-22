// Save, Save as, and what asks to save first (DECISIONS #54; Electron: doSave, doSaveAs, savedFirst in pro/ui.js). What is
// on screen is what gets saved: every edit has to be on the pedal first (EditRecords), on the preset the user meant.

import Foundation
import NanoCore

extension PedalStore {
    /// What a save (or a switch, an assignment, a move that asks about unsaved edits) is for: the preset as it was loaded when
    /// the user asked. Taken before any question or preview stop and checked after each one, because the pedal can go to
    /// another preset meanwhile, or away and back, which drops the edits too.
    struct Sound: Equatable { var preset: Int, load: Int, failures: Int }
    var currentSound: Sound { Sound(preset: presetIndex, load: loads.load, failures: live.edits.failures) }
    func stillOn(_ s: Sound) -> Bool { loads.load == s.load && !loads.loading && presetIndex == s.preset }

    /// `ok` only when the pedal has confirmed this very save; `text` says why not.
    struct SaveResult: Equatable {
        var ok: Bool, text: String
        /// The edits it holds: up to this number (EditRecords.sequence).
        var sequence = 0
        var sound: Sound
    }
    static let saveRunning = "A save is already running. Try again when it is done."
    /// How long Save waits for edits that are still on their way.
    static let editsWait: TimeInterval = 10

    /// Saves what plays into the current preset. `asked`: the sound the user meant, when a question or a dialog came first.
    @discardableResult
    func save(_ asked: Sound? = nil) async -> SaveResult {
        let sound = asked ?? currentSound
        func no(_ text: String) -> SaveResult { append("Not saved: " + text); toast(text); return SaveResult(ok: false, text: text, sound: sound) }
        guard connected else { return no("Connect your Nano Cortex to save.") }
        if let why = firstReadRefusal { return no(why) }
        guard state != nil else { return no("Connect your Nano Cortex to save.") }
        guard reorder.knowledge.allowsCurrentPresetActions else { return no(reorder.knowledge.changing ? Self.positionsChanging : PresetKnowledge.message) }
        if saving { return no(Self.saveRunning) }
        if backup.running { return no("A pedal backup is in progress. Try again when it is done.") }
        if restore.running { return no("A pedal restore is in progress. Try again when it is done.") }
        saving = true; defer { saving = false }
        let seen = listSeen
        await changeEnds()
        if let refusal = await auditionRefusal("Save") { return no(refusal) }
        if !loads.loading, let why = presetListRefusal(since: seen) { return no(why) }   // its name comes from the list too
        let i = sound.preset, name = presetIsEmpty(i) ? "Preset \(i + 1)" : presetName(i)
        let saved = await sendSave(sound, to: i, name: name, seen: seen)
        guard saved.ok else { toast(saved.text); return saved }
        append("Saved preset \(i + 1)")
        if stillOn(sound), live.edits.sequence == saved.sequence { dirty = false }
        return saved
    }

    /// The one place a save leaves from: for the sound it was asked for, with no edit left open.
    /// `seen`: the list it was begun with. From here until the pedal confirms it, which preset is where is unknown.
    func sendSave(_ sound: Sound, to index: Int, name: String, seen: ListSeen) async -> SaveResult {
        func no(_ text: String) -> SaveResult { append("Not saved: " + text); return SaveResult(ok: false, text: text, sound: sound) }
        if let why = await editsDone(sound) { return no(why) }   // and nothing else runs between its last look and the save
        guard let session else { return no(Self.linkLostUnsaved) }
        if let why = presetListRefusal(since: seen) { return no(why) }
        let was = storedName(index), change = changeBegins(); usage = nil   // the preset may play from other slots now
        let sequence = live.edits.sequence, n = sound.preset + 1   // an edit made after this is not in it
        func unconfirmed(_ what: String = "The pedal did not answer") -> SaveResult {
            let why = self.session == nil || !connected ? "The connection to the pedal was lost, so " : stillOn(sound) ? what + ", so " : "The pedal went to another preset, so "
            return no(why + "the editor could not confirm the save of preset \(index + 1).")
        }
        do {
            guard try await session.save(index: index, name: name) else { changeUnsure(change); return no("The pedal refused the save.") }
            changeConfirmed(change, preset: index, name: name)
            return SaveResult(ok: true, text: "", sequence: sequence, sound: sound)
        } catch TransportError.presetChanged {
            changeUnsure(change)
            return no("The pedal went to another preset, so preset \(n) was not saved.")
        } catch TransportError.notSent {
            changeUnsure(change)
            return no(self.session == nil || !connected ? Self.linkLostUnsaved : stillOn(sound) ? "The save did not go out, so nothing was saved." : "The pedal went to another preset, so preset \(n) was not saved.")
        } catch TransportError.otherAnswer {
            append("Save: no clear answer about preset \(index + 1). Reading what the pedal has.")
            // Another preset has the name now, and had not before. The one that plays keeps its name: it must have no unsaved edit left.
            guard await listShows(session, { storedName(index) == name && (index == sound.preset || was != name) }) else { return unconfirmed(Self.unclear) }
            if index == sound.preset, await !isSaved(sound, sequence, session) { return unconfirmed(Self.unclear) }
            return SaveResult(ok: true, text: "", sequence: sequence, sound: sound)
        } catch {
            append("Save: \(error)"); changeUnsure(change, preset: index)
            return unconfirmed()
        }
    }
    /// The pedal says, asked on that connection from now on, that this sound has no unsaved edit. Its mark may go a moment after the save.
    private func isSaved(_ sound: Sound, _ sequence: Int, _ s: Session) async -> Bool {
        for wait in [0, 150, 300] {
            try? await Task.sleep(for: .milliseconds(wait))
            guard let now = try? await s.stateFromNow(), session === s, stillOn(sound), live.edits.sequence == sequence, now.presetIndex == sound.preset else { return false }
            if !now.dirty { return true }
        }
        return false
    }
    private static let linkLostUnsaved = "The connection to the pedal was lost, so nothing was saved."

    /// Waits until every edit is on the pedal, also one made while this waits. nil when they are, else why nothing can be saved.
    private func editsDone(_ sound: Sound) async -> String? {
        let end = Date().addingTimeInterval(Self.editsWait)
        while true {
            if session == nil || !connected { return Self.linkLostUnsaved }
            if !stillOn(sound) { return "The pedal went to another preset, so preset \(sound.preset + 1) was not saved." }
            if live.edits.failures != sound.failures || !live.edits.failed.isEmpty {
                recoverEdits()
                return "An edit did not reach the pedal, so nothing was saved. The editor reads the pedal again: check the sound, then save."
            }
            settleTempo()
            if !live.edits.waiting, !tempoBusy { return nil }
            if Date() > end { return "An edit is still on its way to the pedal, so nothing was saved. Try again in a moment." }
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    /// "Save and …": the save, when what follows may drop the live sound. Otherwise nil: the user is told that `undone`, and the
    /// sound stays.
    func savedFirst(_ sound: Sound, _ undone: String) async -> SaveResult? {
        let saved = await save(sound)
        if !saved.ok {
            toast(saved.text + " " + undone.prefix(1).uppercased() + undone.dropFirst() + (stillOn(sound) ? "; your edits are still there." : "."))
            return nil
        }
        return covers(saved, undone) ? saved : nil
    }
    /// Nothing was changed since that save went out, here or on the pedal, and its preset still plays.
    func covers(_ saved: SaveResult, _ undone: String) -> Bool {
        if !stillOn(saved.sound) { toast("The pedal went to another preset, so \(undone)."); return false }
        if live.edits.sequence == saved.sequence { return true }
        toast("Preset \(saved.sound.preset + 1) is saved, but without what you changed after that. " + undone.prefix(1).uppercased() + undone.dropFirst() + "; your edits are still there.")
        return false
    }
}
