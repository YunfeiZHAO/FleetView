import FleetViewClient
import SwiftUI

/// Where a card is opened to — pushed onto the Board's or the Inbox's navigation stack.
struct CardRoute: Hashable {
    let id: String
    var tab: CardDetailView.Tab = .chat
}

/// One card: segmented **Chat | Terminal | More**, pushed full height (it was a half-height sheet,
/// which left a composer and the keyboard fighting over a third of the screen).
///
/// - Chat is the native transcript with the composer (phase 3).
/// - Terminal is the card's `/term` PTY stream in SwiftTerm, with Take over (phase 4).
/// - More is the card's extras: triggers, commits, its files, side questions (phase 5), on top of
///   the facts the board already carries.
struct CardDetailView: View {
    let board: BoardStore
    let termId: String
    @Environment(\.dismiss) private var dismiss
    @State private var tab: Tab
    @State private var pending: CardAction?

    enum Tab: String, CaseIterable, Hashable {
        case chat = "Chat", terminal = "Terminal", more = "More"
    }

    init(board: BoardStore, termId: String, initialTab: Tab = .chat) {
        self.board = board
        self.termId = termId
        _tab = State(initialValue: initialTab)
    }

    private var term: WebSnapshot.Term? {
        // Looked up on every update, so the screen follows the card while it is open.
        board.snapshot?.terminals.first { $0.id == termId }
    }

    var body: some View {
        VStack(spacing: 0) {
            Picker("View", selection: $tab) {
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
                    ContentUnavailableView("No live session", systemImage: "apple.terminal",
                                           description: Text("This card has no terminal to attach to right now. Reopen it on the Mac, or send a message to resume it."))
                }
            case .more:
                CardMoreView(board: board, termId: termId)
            }
        }
        .navigationTitle(term?.name ?? "Card")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
        .toolbar {
            ToolbarItem(placement: .principal) {
                VStack(spacing: 1) {
                    Text(term?.name ?? "Card").font(.headline).lineLimit(1)
                    if let term {
                        HStack(spacing: 4) {
                            StatusDot(status: term.status, size: 7)
                            Text(term.statusLabel)
                            if !term.agent.isEmpty { Text("· \(term.agent)") }
                        }
                        .font(.caption2).foregroundStyle(.secondary)
                    }
                }
                .accessibilityElement(children: .combine)
            }
            if let term {
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        CardMenuItems(term: term, includeOpen: false) { pending = $0 }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .accessibilityLabel("Card actions")
                }
            }
        }
        .modifier(OptionalCardActions(pending: $pending, board: board, term: term, onArchived: { dismiss() }))
    }
}

/// `CardActionHandler` while the card exists; nothing once it has gone from the board.
private struct OptionalCardActions: ViewModifier {
    @Binding var pending: CardAction?
    let board: BoardStore
    let term: WebSnapshot.Term?
    var onArchived: () -> Void

    func body(content: Content) -> some View {
        if let term {
            content.modifier(CardActionHandler(pending: $pending, board: board, term: term, onArchived: onArchived))
        } else {
            content
        }
    }
}
