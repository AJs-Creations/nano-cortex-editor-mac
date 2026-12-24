// Reordering presets by drag and drop, ported from the Electron edition (pro/ui.js "preset reordering", contributed
// in its #14; PROTOCOL-NOTES §14). Drag a preset row onto another: 143 {1:4 3:from 4:to} (0-based, absolute, an
// insertion), acked by 144 {1:6 3:from 4:to 5:1}; then the preset list and the current state are read back like at
// connect, so the order, the current preset and the footswitch slots shown are the pedal's, never assumed. If that
// state read fails the current preset is unknown, and Save, Save as, Discard and Rename stay off until a read works.
// From the 143 to that state the number of the current preset and the assignments are not known either (DECISIONS #59).

import SwiftUI
import Observation
import UniformTypeIdentifiers
import NanoCore

@MainActor @Observable
final class ReorderState {
    /// A move is running (from the click on the drop to the read-back): rows dim, drags are off.
    var moving = false
    /// Between the 143 and the read-back: the pedal's 115s are not edits then.
    @ObservationIgnored var awaitingMove = false
    /// The row a drag started on (only drags that start on the list count) and the row under it.
    var dragSource: Int?
    var dropTarget: Int?
    /// Draws that row as if the pointer were over it (grip shown): the dev remote's `/move?hover=` for screenshots.
    var hoverPreview: Int?
    /// The "Save changes to …?" prompt for a move with unsaved edits.
    var prompt: PendingMove?
    @ObservationIgnored var answer: CheckedContinuation<String, Never>?
    var knowledge = PresetKnowledge()
    @ObservationIgnored var dragWatch: Task<Void, Never>?
    /// The last move's outcome (dev remote).
    @ObservationIgnored var last: [String: Any] = [:]

    struct PendingMove: Identifiable, Equatable { let id = UUID(); var from: Int; var to: Int }

    func beginDrag(_ index: Int) {
        dragSource = index; dropTarget = nil
        // SwiftUI says nothing when a drag ends without a drop: watch the mouse button instead.
        dragWatch?.cancel()
        dragWatch = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            while !Task.isCancelled, NSEvent.pressedMouseButtons & 1 != 0 { try? await Task.sleep(for: .milliseconds(80)) }
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            self?.endDrag()
        }
    }
    func endDrag() { dragWatch?.cancel(); dragWatch = nil; dragSource = nil; dropTarget = nil }
    func resolve(_ choice: String) { prompt = nil; answer?.resume(returning: choice); answer = nil }
    func reset() { endDrag(); resolve("cancel"); moving = false; awaitingMove = false; knowledge.reset(); last = [:] }
}

extension PedalStore {
    /// Rows can be dragged: connected, no move running, no slot usage scan or pedal backup.
    var canReorder: Bool { connected && session != nil && !reorder.moving && scanning == nil && !backup.running && !restore.running }


    /// Moves preset `from` to position `to` (0-based, absolute). Only from an explicit user drag (or the dev remote).
    @discardableResult
    func movePreset(from: Int, to: Int) async -> Bool {
        guard from != to, !reorder.moving else { return false }
        guard connected else { toast(ReorderRefusal.notConnected.message); return false }
        if let why = presetListRefusal { toast(why); append("Preset reorder refused: \(why)"); return false }
        guard let session else { return false }
        let seen = listSeen
        let inFlight = await session.isBusy || uploading || backup.running || restore.running || pendingPreset != nil || pendingAssignment != nil || saveAsOpen || deleteTarget != nil
        if let refusal = ReorderRefusal.check(connected: true, scanning: scanning != nil, operationInFlight: inFlight) {
            toast(refusal.message); append("Preset reorder refused: \(refusal.message)")
            return false
        }
        reorder.moving = true
        reorder.last = ["from": from, "to": to]
        defer { reorder.moving = false; reorder.awaitingMove = false }
        settleTempoStep()   // a step or a tap that waits is an edit of this preset
        guard await prepareForPresetChange("the reorder"), await askBeforeReorder(from: from, to: to), connected, presetListRefusal(since: seen) == nil, let session = self.session else {
            reorder.last["result"] = "cancelled"
            return false
        }
        let before = presetNames
        reorder.awaitingMove = true
        _ = changeBegins(); usage = nil   // the scan's preset numbers are stale now
        let load = shiftBegins()
        var reply: PresetMove.Reply?, gone: String?, open = false   // open: the order in the list decides
        do { reply = try await session.movePreset(from: from, to: to); open = reply?.isOpen(from: from, to: to) == true }
        catch TransportError.otherAnswer { open = true }
        catch { append("Preset reorder: \(error)"); gone = toldLinkLost(session, "the move of preset \(from + 1) to position \(to + 1)") }
        var ackOk = reply?.confirms(from: from, to: to) == true
        func said(_ i: Int?) -> String { i.map(String.init) ?? "none" }
        append("Preset reorder \(ackOk ? "acknowledged" : "NOT confirmed"): type 144 " + (reply.map { "source=\(said($0.from)) destination=\(said($0.to)) status=\($0.status)" } ?? "no reply"))
        // Read back whatever happened, confirmed or not: the pedal's order and its current preset are the truth.
        let listed = await readTheList(), read = await shiftEnds(load)
        reorder.awaitingMove = false
        append("Preset reorder read-back: list=\(listed), state=\(read)")
        let expected = PresetOrder.apply(before, from: from, to: to)
        // An answer without a position decides nothing, nor one that may be for an earlier move: the order shows it, or it is not confirmed (DECISIONS #60).
        if listed, open, self.session === session { ackOk = presetNames == expected && expected != before }
        if listed, ackOk {
            append(presetNames == expected ? "Preset order read back as an insertion of \(from + 1) at \(to + 1)" : "Preset order read back differs from an insertion of \(from + 1) at \(to + 1)")
        }
        reorder.last.merge(["ack": ackOk, "listed": listed, "read": read]) { $1 }
        if let gone { reorder.last["toast"] = gone; return false }
        if !ackOk {
            finish("The pedal did not confirm the move. " + (listed ? "The list shows its order as it is now." : "Its order could not be read either. Press Try again in the preset list.") + (read ? "" : " " + PresetKnowledge.message))
            return false
        }
        if !listed || !read {
            finish("Preset moved, but " + (!listed ? "the preset list could not be read after it. Press Try again in the preset list" : "the current preset could not be read again") + "." + (read ? "" : " " + PresetKnowledge.message))
            return false
        }
        finish("Moved preset \(from + 1) to position \(to + 1).")
        return true
    }
    private func finish(_ message: String) { toast(message); reorder.last["toast"] = message }

    /// Edits are dropped when the pedal moves presets around (the phone app asks first, too).
    private func askBeforeReorder(from: Int, to: Int) async -> Bool {
        guard dirtyForPrompt else { return true }
        let current = presetIndex, sound = currentSound
        let choice = await withCheckedContinuation { c in
            reorder.answer = c
            reorder.prompt = .init(from: from, to: to)
        }
        append("Reorder prompt (unsaved edits): \(choice == "save" ? "Save and reorder" : choice == "discard" ? "Don’t save" : "Cancel")")
        switch choice {
        case "save":
            return await savedFirst(sound, Self.notMoved) != nil
        case "discard":
            guard stillOn(sound) else { toast("The pedal went to another preset, so \(Self.notMoved)."); return false }
            guard let session else { return false }
            abandonTempo()   // before the load: a step that is still waiting must not go out behind it
            let load = loads.began(expecting: current); defer { finishLoad(load) }
            do {
                let st = try await session.selectPreset(index: current)
                return await applyState(st, presetLoad: true)
            } catch { toast("The pedal did not confirm reloading the saved preset."); return false }
        default:
            return false
        }
    }

    private static let notMoved = "the preset was not moved"
    func resetReorder() { reorder.reset() }

    /// Save, Save as, Discard and Rename act on "the current preset": not while it is unknown.
    func refuseIfPresetUnknown() -> Bool {
        guard !reorder.knowledge.allowsCurrentPresetActions else { return false }
        toast(reorder.knowledge.changing ? Self.positionsChanging : PresetKnowledge.message)
        return true
    }
}

// MARK: - drag and drop

enum PresetDrag {
    /// Declared in project.yml (UTExportedTypeDeclarations); only rows of this list put it on the drag pasteboard.
    static let identifier = "com.community.nanocortex.preset-row"
    static let type = UTType(exportedAs: identifier, conformingTo: .data)
}

/// A preset row as a drag source and drop target: dims while dragged (`.preset-row.dragging`, .45), a focus outline on
/// the row under the pointer (`.drop-target`), .7 while a move runs (`.reorder-pending`).
struct PresetRowReorder: ViewModifier {
    @Environment(PedalStore.self) private var store
    let index: Int
    func body(content: Content) -> some View {
        let r = store.reorder
        let styled = content
            .opacity(r.dragSource == index ? 0.45 : r.moving ? 0.7 : 1)
            .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(r.dropTarget == index && r.dragSource != index ? Theme.focus : .clear))
            .onDrop(of: [PresetDrag.type], delegate: PresetDropDelegate(store: store, target: index))
        if store.canReorder {
            styled.onDrag {
                store.reorder.beginDrag(index)
                // The closed hand for the drag. AppKit's drag session sets its own cursor once it runs (the arrow for a
                // move), so this shows only until the session takes over; Electron keeps the closed hand throughout.
                NSCursor.closedHand.set()
                let p = NSItemProvider()
                p.registerDataRepresentation(forTypeIdentifier: PresetDrag.identifier, visibility: .ownProcess) { done in
                    done(Data("\(index)".utf8), nil); return nil
                }
                p.suggestedName = store.presetName(index)
                return p
            }
        } else {
            styled
        }
    }
}

/// The ⋮⋮ reorder grip (Electron `.preset-row .grip`): 2 × 3 dots of 2 points (6 × 10) at the row's right end, its
/// right edge 8 points in, faint (#616161; #ABABAB under the pointer), only on the row under the pointer while rows can be
/// dragged. Its target is 20 × 28: the row's last 12-point column plus its 8-point right padding. The open hand shows
/// only there. Dragging works from anywhere on the row; the grip is the affordance.
struct PresetGrip: View {
    let shown: Bool
    let enabled: Bool
    @State private var over = false
    @State private var pushed = false
    var body: some View {
        GripDots()
            .fill(over ? Theme.dim : Theme.faint)
            .frame(width: 6, height: 10)
            .padding(.leading, 6).padding(.trailing, 8)
            .frame(width: 20, height: 28)
            .opacity(shown ? 1 : 0)
            .contentShape(Rectangle())
            .onHover { inside in
                over = inside
                if inside, enabled, !pushed { NSCursor.openHand.push(); pushed = true }
                else if !inside, pushed { NSCursor.pop(); pushed = false }
            }
            .onChange(of: enabled) { _, on in if !on, pushed { NSCursor.pop(); pushed = false } }   // a move or the scan started
            .onDisappear { if pushed { NSCursor.pop(); pushed = false } }
            .help(shown ? "Drag to move this preset" : "")
            .accessibilityHidden(true)
    }
}

/// Six 2-point dots on a 4-point grid, two columns by three rows: the grip's ⋮⋮ (the Electron edition's GRIP_SVG).
struct GripDots: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        for x in [1.0, 5.0] { for y in [1.0, 5.0, 9.0] { p.addEllipse(in: CGRect(x: rect.minX + x - 1, y: rect.minY + y - 1, width: 2, height: 2)) } }
        return p
    }
}

private struct PresetDropDelegate: DropDelegate {
    let store: PedalStore
    let target: Int
    @MainActor private var accepts: Bool { store.reorder.dragSource != nil && store.canReorder }
    func validateDrop(info: DropInfo) -> Bool { MainActor.assumeIsolated { accepts } && info.hasItemsConforming(to: [PresetDrag.type]) }
    func dropEntered(info: DropInfo) { MainActor.assumeIsolated { if accepts { store.reorder.dropTarget = target } } }
    func dropExited(info: DropInfo) { MainActor.assumeIsolated { if store.reorder.dropTarget == target { store.reorder.dropTarget = nil } } }
    func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: validateDrop(info: info) ? .move : .forbidden) }
    func performDrop(info: DropInfo) -> Bool {
        MainActor.assumeIsolated {
            guard let source = store.reorder.dragSource, accepts, let provider = info.itemProviders(for: [PresetDrag.type]).first else { store.reorder.endDrag(); return false }
            store.reorder.endDrag()
            guard let move = PresetOrder.move(source: source, target: target, count: max(64, store.presetNames.count)) else { return false }
            // The payload must name the row this drag started on (text dropped from elsewhere never gets here: wrong type).
            _ = provider.loadDataRepresentation(forTypeIdentifier: PresetDrag.identifier) { data, _ in
                let named = data.flatMap { Int(String(decoding: $0, as: UTF8.self)) }
                Task { @MainActor in
                    guard named == source else { store.append("Preset drop ignored: the drag didn't start on preset \(source + 1)"); return }
                    await store.movePreset(from: move.from, to: move.to)
                }
            }
            return true
        }
    }
}

/// "Save changes to X?" before a move with unsaved edits (Electron's askBeforePresetReorder).
struct ReorderPrompt: View {
    @Environment(PedalStore.self) private var store
    let pending: ReorderState.PendingMove
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ModalTitle("Save changes to \(store.presetName(store.presetIndex))?").padding(.bottom, 8)
            ModalText("Reordering presets can discard edits that haven’t been saved to the pedal.").padding(.bottom, 18)
            HStack(spacing: 8) {
                Spacer()
                Button("Cancel") { store.reorder.resolve("cancel") }.buttonStyle(ThemedButton()).keyboardShortcut(.cancelAction)
                Button("Don’t save") { store.reorder.resolve("discard") }.buttonStyle(ThemedButton())
                Button("Save and reorder") { store.reorder.resolve("save") }.buttonStyle(ThemedButton(kind: .primary)).keyboardShortcut(.defaultAction)
            }
        }
        .modalPanel(width: 420)
        .accessibilityIdentifier("reorderPrompt")
    }
}

extension View {
    /// The move prompt, on the sidebar.
    func reorderPrompt(_ store: PedalStore) -> some View {
        sheet(item: Binding(get: { store.reorder.prompt }, set: { if $0 == nil, store.reorder.prompt != nil { store.reorder.resolve("cancel") } })) { ReorderPrompt(pending: $0) }
    }
}
