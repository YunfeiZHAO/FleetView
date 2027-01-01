import FleetViewClient
import SwiftUI

/// The attention list: every card that needs you — with the agent's question and its options as
/// buttons right here, so a permission prompt is answered without opening anything — then what
/// finished or exited, newest first, from the doorbell and the board diffs the Notifier recorded.
/// A notification tap opens the card through the board's deep link.
struct InboxView: View {
    @Environment(Fleet.self) private var fleet
    let board: BoardStore
    @State private var path: [CardRoute] = []
    @State private var confirmClear = false

    var body: some View {
        NavigationStack(path: $path) {
            List {
                let snap = board.snapshot
                let needs = snap?.terminals.filter { $0.status == "needsYou" } ?? []
                if !needs.isEmpty {
                    Section {
                        ForEach(needs) { t in
                            NeedsYouRow(board: board, term: t) { path = [CardRoute(id: t.id)] }
                        }
                    } header: {
                        Label("Needs you", systemImage: "hand.raised.fill").foregroundStyle(.orange)
                    }
                }
                let entries = fleet.notifier.entries(for: board.machineId)
                ForEach(Self.days(entries), id: \.0) { day, list in
                    Section(day) {
                        ForEach(list) { e in
                            Button { openEntry(e) } label: { EntryRow(entry: e) }
                                .buttonStyle(.plain)
                                .swipeActions {
                                    Button(role: .destructive) { fleet.notifier.remove(e) } label: {
                                        Label("Delete", systemImage: "trash")
                                    }
                                }
                        }
                    }
                }
                if needs.isEmpty && entries.isEmpty {
                    ContentUnavailableView("Nothing needs you", systemImage: "checkmark.circle",
                                           description: Text("Cards that ask something, finish, or exit land here — and in a notification when the app is away."))
                        .listRowBackground(Color.clear)
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Inbox")
            .navigationDestination(for: CardRoute.self) { r in
                CardDetailView(board: board, termId: r.id, initialTab: r.tab)
            }
            .toolbar {
                if !fleet.notifier.entries(for: board.machineId).isEmpty {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Clear") { confirmClear = true }
                    }
                }
            }
            .confirmationDialog("Clear the Inbox?", isPresented: $confirmClear, titleVisibility: .visible) {
                Button("Clear All", role: .destructive) { fleet.notifier.clear(board.machineId) }
            } message: {
                Text("Cards that need you stay; only the history of what finished and exited goes.")
            }
            .refreshable { board.refetchState() }
            .onAppear { fleet.notifier.markSeen(board.machineId) }
        }
    }

    private func openEntry(_ e: Notifier.Entry) {
        // Open here when the card is still on the board; otherwise hand it to the board's deep link.
        if board.snapshot?.terminals.contains(where: { $0.id == e.cardId }) == true { path = [CardRoute(id: e.cardId)] }
        else { fleet.openCardLink(machineId: board.machineId, cardId: e.cardId) }
    }

    /// Entries grouped under "Today", "Yesterday", or the date, newest day first.
    static func days(_ entries: [Notifier.Entry]) -> [(String, [Notifier.Entry])] {
        let cal = Calendar.current
        var order: [String] = []
        var groups: [String: [Notifier.Entry]] = [:]
        for e in entries {
            let key: String
            if cal.isDateInToday(e.at) { key = "Today" }
            else if cal.isDateInYesterday(e.at) { key = "Yesterday" }
            else { key = e.at.formatted(date: .abbreviated, time: .omitted) }
            if groups[key] == nil { order.append(key) }
            groups[key, default: []].append(e)
        }
        return order.map { ($0, groups[$0]!) }
    }

    static func icon(_ a: StreamEvent.Attention) -> String {
        switch a {
        case .needsYou: return "hand.raised.fill"
        case .finished: return "checkmark.circle.fill"
        case .exited: return "xmark.octagon.fill"
        }
    }

    static func color(_ a: StreamEvent.Attention) -> Color {
        switch a {
        case .needsYou: return .orange
        case .finished: return .green
        case .exited: return .red
        }
    }
}

private struct EntryRow: View {
    let entry: Notifier.Entry

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: InboxView.icon(entry.attn))
                .foregroundStyle(InboxView.color(entry.attn))
                .frame(width: 20)
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(entry.name).font(.body.weight(entry.seen ? .regular : .semibold)).lineLimit(1)
                    Spacer()
                    Text(entry.at.formatted(date: .omitted, time: .shortened))
                        .font(.caption).foregroundStyle(.secondary)
                    if !entry.seen { Circle().fill(.blue).frame(width: 8, height: 8) }
                }
                Text(entry.prompt.isEmpty ? Notifier.label(entry.attn) : Notifier.label(entry.attn) + " — " + entry.prompt)
                    .font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

/// A card that needs you, with what it is asking and the answers as buttons. The question is
/// fetched when the row appears and again whenever the card's prompt changes — the smallest
/// `/conversation` (one message) carries it.
private struct NeedsYouRow: View {
    let board: BoardStore
    let term: WebSnapshot.Term
    var open: () -> Void
    @State private var info: ConvInfo?
    @State private var sending: String?
    @State private var failed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button(action: open) {
                HStack(spacing: 8) {
                    StatusDot(status: term.status)
                    Text(term.name).font(.body.weight(.semibold)).lineLimit(1)
                    Spacer()
                    Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if let q = info?.question, !q.isEmpty {
                Text(q).font(.subheadline).lineLimit(4)
            } else if !term.prompt.isEmpty {
                Text(term.prompt).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
            }
            if let tool = info?.pendingTool {
                Text(tool + (info?.pendingText.flatMap { $0.isEmpty || $0 == tool ? nil : " · \($0)" } ?? ""))
                    .font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(3).truncationMode(.middle)
            }
            if let options = info?.options, !options.isEmpty {
                // Answers flow in rows; most prompts have two or three short ones.
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 6) { buttons(options) }
                    VStack(alignment: .leading, spacing: 6) { buttons(options) }
                }
            }
            if failed {
                Text("Couldn't send the answer — open the card to try there.").font(.caption).foregroundStyle(.red)
            }
        }
        .padding(.vertical, 4)
        .task(id: term.prompt) { await load() }
    }

    @ViewBuilder
    private func buttons(_ options: [ConvOption]) -> some View {
        ForEach(Array(options.enumerated()), id: \.element.n) { i, o in
            Button {
                Task { await answer(o) }
            } label: {
                HStack(spacing: 4) {
                    if sending == o.n { ProgressView().controlSize(.mini) }
                    Text("\(o.n). \(o.label)").font(.footnote.weight(.medium)).lineLimit(2)
                        .multilineTextAlignment(.leading)
                }
            }
            .buttonStyle(.bordered)
            .tint(i == 0 ? .orange : .primary)
            .disabled(sending != nil)
        }
    }

    private func load() async {
        info = await board.pending(for: term.id)
    }

    private func answer(_ o: ConvOption) async {
        sending = o.n
        failed = false
        Haptics.success()
        let ok = await board.answer(cardId: term.id, option: o.n)
        sending = nil
        if !ok { failed = true; Haptics.error() }
        else { try? await Task.sleep(for: .seconds(1)); await load() }
    }
}
