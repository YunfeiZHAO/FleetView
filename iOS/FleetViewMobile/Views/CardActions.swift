import FleetViewClient
import SwiftUI

/// What can be done to a card from the phone: the Mac's `/action` verbs (done, rename,
/// duplicate, hide/show, close, remove) plus Stop (`/key Escape`) and opening it on a given tab.
/// One list, drawn as the board row's long-press menu and as the card screen's ⋯ menu, so the two
/// never disagree about what a card offers.
enum CardAction: Identifiable, Equatable {
    case open(CardDetailView.Tab)
    case stop
    case mark
    case rename
    case duplicate
    case hide, show
    case close
    case archive

    var id: String {
        switch self {
        case .open(let t): return "open.\(t.rawValue)"
        case .stop: return "stop"
        case .mark: return "mark"
        case .rename: return "rename"
        case .duplicate: return "duplicate"
        case .hide: return "hide"
        case .show: return "show"
        case .close: return "close"
        case .archive: return "archive"
        }
    }
}

/// The menu's buttons. `includeOpen` is off inside the card itself, where Open is where you are.
struct CardMenuItems: View {
    let term: WebSnapshot.Term
    var includeOpen = true
    var act: (CardAction) -> Void

    var body: some View {
        if includeOpen {
            Button { act(.open(.chat)) } label: { Label("Open Chat", systemImage: "bubble.left.and.bubble.right") }
            if term.canOpen {
                Button { act(.open(.terminal)) } label: { Label("Open Terminal", systemImage: "apple.terminal") }
            }
            Divider()
        }
        if term.status == "working" {
            Button { act(.stop) } label: { Label("Stop (Esc)", systemImage: "stop.circle") }
        }
        Button { act(.mark) } label: {
            term.done ? Label("Unmark", systemImage: "checkmark.seal")
                      : Label("Mark Done", systemImage: "checkmark.seal.fill")
        }
        Button { act(.rename) } label: { Label("Rename…", systemImage: "pencil") }
        Button { act(.duplicate) } label: { Label("Duplicate", systemImage: "plus.square.on.square") }
        if term.window == "open" {
            Button { act(.hide) } label: { Label("Hide Window on Mac", systemImage: "eye.slash") }
        } else if term.window == "hidden" {
            Button { act(.show) } label: { Label("Show Window on Mac", systemImage: "macwindow") }
        }
        Divider()
        if term.status != "closed" {
            Button(role: .destructive) { act(.close) } label: { Label("Close Session…", systemImage: "xmark.circle") }
        }
        Button(role: .destructive) { act(.archive) } label: { Label("Archive…", systemImage: "archivebox") }
    }
}

/// Carries out a `CardAction` set into `pending`: the ones that need words or a second thought
/// (rename, close, archive) ask first; the rest go straight to the Mac. Failures say so.
struct CardActionHandler: ViewModifier {
    @Binding var pending: CardAction?
    let board: BoardStore
    let term: WebSnapshot.Term
    var onOpen: (CardDetailView.Tab) -> Void = { _ in }
    var onArchived: () -> Void = {}

    @State private var renaming = false
    @State private var newName = ""
    @State private var confirmClose = false
    @State private var confirmArchive = false
    @State private var error: String?

    func body(content: Content) -> some View {
        content
            .onChange(of: pending) { _, a in
                guard let a else { return }
                pending = nil
                handle(a)
            }
            .alert("Rename card", isPresented: $renaming) {
                TextField("Name", text: $newName)
                    .textInputAutocapitalization(.never)
                Button("Rename") { run("rename", name: newName) }
                    .disabled(newName.trimmingCharacters(in: .whitespaces).isEmpty)
                Button("Cancel", role: .cancel) {}
            }
            .confirmationDialog("Close \(term.name)?", isPresented: $confirmClose, titleVisibility: .visible) {
                Button("Close Session", role: .destructive) { run("close") }
            } message: {
                Text("This stops the agent and kills its terminal session on the Mac. Tapping the card later reopens it with --resume.")
            }
            .confirmationDialog("Archive \(term.name)?", isPresented: $confirmArchive, titleVisibility: .visible) {
                Button("Archive", role: .destructive) {
                    run("remove")
                    onArchived()
                }
            } message: {
                Text("The card leaves the board and lands in the project's history, restorable from there.")
            }
            .alert("Couldn't do that", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
                Button("OK", role: .cancel) {}
            } message: { Text(error ?? "") }
    }

    private func handle(_ a: CardAction) {
        switch a {
        case .open(let tab): onOpen(tab)
        case .stop:
            Haptics.tap()
            Task {
                do { try await board.sendKey("Escape", to: term.id) }
                catch { self.error = Friendly.text(error) }
            }
        case .mark:
            Haptics.success()
            run("done")
        case .rename:
            newName = term.name
            renaming = true
        case .duplicate: run("duplicate")
        case .hide: run("hide")
        case .show: run("show")
        case .close: confirmClose = true
        case .archive: confirmArchive = true
        }
    }

    private func run(_ act: String, name: String? = nil) {
        Task {
            do { try await board.perform(act, on: term.id, name: name) }
            catch {
                self.error = Friendly.text(error)
                Haptics.error()
            }
        }
    }
}
