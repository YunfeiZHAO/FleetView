import FleetViewClient
import SwiftUI

/// One card: segmented **Chat | Terminal | More**.
///
/// - Chat is the native transcript with the composer (phase 3).
/// - Terminal is the card's `/term` PTY stream in SwiftTerm, with Take over (phase 4).
/// - More is a placeholder for phase 5 (triggers, commits, files, side questions); for now it holds
///   the card's facts, so the tab compiles and is navigable.
struct CardDetailView: View {
    let board: BoardStore
    let termId: String
    @Environment(\.dismiss) private var dismiss
    @State private var tab: Tab = .chat

    private enum Tab: String, CaseIterable {
        case chat = "Chat", terminal = "Terminal", more = "More"
    }

    private var term: WebSnapshot.Term? {
        // Looked up on every update, so the sheet follows the card while it is open.
        board.snapshot?.terminals.first { $0.id == termId }
    }

    var body: some View {
        VStack(spacing: 0) {
            Picker("", selection: $tab) {
                ForEach(Tab.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal).padding(.vertical, 6)
            switch tab {
            case .chat:
                ChatView(board: board, termId: termId)
            case .terminal:
                if let term, term.canOpen {
                    CardTerminalView(board: board, termId: termId)
                } else {
                    ContentUnavailableView("No live session", systemImage: "terminal",
                                           description: Text("This card has no terminal to attach to right now."))
                }
            case .more:
                MoreView(board: board, termId: termId)
            }
        }
        .navigationTitle(term?.name ?? "Card")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
    }
}

/// Phase 5 fills this (triggers, commits and uncommitted files, the card's files, side questions,
/// the session tree). Until then: the card's facts, which the board already carries.
private struct MoreView: View {
    let board: BoardStore
    let termId: String

    private var term: WebSnapshot.Term? {
        board.snapshot?.terminals.first { $0.id == termId }
    }

    var body: some View {
        List {
            if let term {
                Section {
                    HStack(spacing: 10) {
                        StatusDot(status: term.status)
                        Text(term.statusLabel.capitalized).font(.headline)
                        Spacer()
                        TimelineView(.periodic(from: .now, by: 1)) { ctx in
                            if let r = board.clock(term.running, now: ctx.date) {
                                Text("running " + CardRow.duration(r)).monospacedDigit().foregroundStyle(.secondary)
                            } else if let f = board.clock(term.finished, now: ctx.date) {
                                Text("finished " + CardRow.duration(f) + " ago").monospacedDigit().foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                if !term.prompt.isEmpty {
                    Section("Last prompt") { Text(term.prompt).textSelection(.enabled) }
                }
                Section {
                    LabeledContent("Agent", value: term.agent.isEmpty ? "shell" : term.agent)
                    LabeledContent("Tokens", value: CardRow.tokens(term.tokens))
                    if term.lastRun >= 0 {
                        LabeledContent("Last run", value: CardRow.duration(term.lastRun))
                    }
                    LabeledContent("Window", value: term.window)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Folder").font(.caption).foregroundStyle(.secondary)
                        Text(term.cwd).font(.footnote.monospaced()).textSelection(.enabled)
                    }
                    if let trig = term.trig {
                        LabeledContent("Triggers", value: "\(trig)" + (term.trigTimed.map { " (\($0) timed)" } ?? ""))
                    }
                }
            } else {
                ContentUnavailableView("This card is gone", systemImage: "rectangle.slash",
                                       description: Text("It was removed on the Mac."))
            }
            Section {
                Text("Triggers, commits, the card's files and side questions arrive with phase 5.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .listStyle(.insetGrouped)
    }
}
