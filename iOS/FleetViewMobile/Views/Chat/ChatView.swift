import FleetViewClient
import SwiftUI

/// A card's chat: the transcript as a native list that grows at the bottom and pages older messages
/// in on scroll-up (`before=`), the sends in flight with their `wait=1` outcome, and the composer.
/// Doorbell `conv` events and the long poll both land in `ChatStore` — whichever arrives first.
///
/// Scrolling follows the Messages rule: at the bottom, new messages carry the view down with them;
/// scrolled up to read, nothing moves under your thumb and a button says how many arrived below.
/// That is `scrollPosition(id:anchor: .bottom)` over a `scrollTargetLayout` with ids that survive
/// paging — the list keeps whichever row is at the bottom edge where it is, and "the bottom
/// sentinel" is the row when you are at the end. (The first version keyed rows by offset, so a page
/// of older messages re-used every row's view for a different message, and the position never
/// tracked anything because the ids were Ints and the binding a String.)
struct ChatView: View {
    let board: BoardStore
    let termId: String
    @State private var chat: ChatStore
    @State private var scrollId: String?
    @State private var atBottom = true
    /// How many messages there were when the reader was last at the bottom — the badge counts
    /// from here.
    @State private var seenCount = 0

    private static let bottomId = "__bottom"

    init(board: BoardStore, termId: String) {
        self.board = board
        self.termId = termId
        _chat = State(initialValue: board.chat(for: termId))
    }

    var body: some View {
        VStack(spacing: 0) {
            infoHeader
            ZStack(alignment: .bottomTrailing) {
                transcript
                if !atBottom { jumpButton.padding(12).transition(.scale.combined(with: .opacity)) }
            }
            .animation(.snappy(duration: 0.2), value: atBottom)
            Composer(chat: chat, board: board, onSend: { scrollToBottom(animated: true) })
        }
        .task {
            chat.open()
            chat.loadPrompts()
            seenCount = chat.messages.count
        }
        .onDisappear { chat.close() }
    }

    // MARK: - Transcript

    private var transcript: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 10) {
                if chat.shell {
                    // A plain shell has no conversation: its scrollback (`/capture`), as the
                    // web page's shellview shows it.
                    if let sb = chat.scrollback, !sb.isEmpty {
                        Text(sb)
                            .font(.footnote.monospaced())
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .id("__scrollback")
                    } else {
                        Text("Nothing on screen yet.").font(.caption2).foregroundStyle(.secondary)
                    }
                } else {
                    topSentinel.id("__top")
                    if chat.messages.isEmpty { emptyState }
                    ForEach(chat.rows) { row in
                        MessageRow(chat: chat, msg: row.msg)
                    }
                    ForEach(chat.outgoing) { o in
                        OutgoingRow(chat: chat, o: o)
                    }
                }
                Color.clear.frame(height: 1).id(Self.bottomId)
            }
            .scrollTargetLayout()
            .padding(.horizontal)
            .padding(.vertical, 8)
        }
        .scrollPosition(id: $scrollId, anchor: .bottom)
        .defaultScrollAnchor(.bottom)
        .scrollDismissesKeyboard(.interactively)
        .onScrollGeometryChange(for: Bool.self) { g in
            g.contentSize.height - g.visibleRect.maxY < 80
        } action: { _, bottom in
            atBottom = bottom
            if bottom { seenCount = chat.messages.count }
        }
        .onChange(of: chat.messages.count) { _, n in
            if atBottom { seenCount = n }
        }
        .overlay(alignment: .top) {
            if chat.fromCache, !chat.messages.isEmpty { cachedBanner }
            else if let err = chat.loadError, !chat.messages.isEmpty { errorBanner(err) }
        }
    }

    @ViewBuilder
    private var emptyState: some View {
        if let err = chat.loadError {
            ContentUnavailableView {
                Label("Couldn't load the chat", systemImage: "exclamationmark.bubble")
            } description: { Text(err) } actions: {
                Button("Try again") { chat.refresh() }
            }
            .padding(.top, 40)
        } else if chat.info == nil {
            HStack { Spacer(); ProgressView(); Spacer() }.padding(.top, 60)
        } else {
            ContentUnavailableView("No messages yet", systemImage: "bubble.left.and.bubble.right",
                                   description: Text("Send the agent something below."))
                .padding(.top, 40)
        }
    }

    private var unseen: Int { max(0, chat.messages.count - seenCount) }

    private var jumpButton: some View {
        Button { scrollToBottom(animated: true) } label: {
            HStack(spacing: 4) {
                Image(systemName: "arrow.down")
                if unseen > 0 { Text("\(unseen) new").monospacedDigit() }
            }
            .font(.footnote.weight(.semibold))
            .padding(.horizontal, unseen > 0 ? 12 : 10).padding(.vertical, 8)
            .background(.regularMaterial, in: Capsule())
            .overlay(Capsule().strokeBorder(.separator))
            .shadow(color: .black.opacity(0.12), radius: 6, y: 2)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(unseen > 0 ? "\(unseen) new messages, scroll to latest" : "Scroll to latest")
    }

    private func scrollToBottom(animated: Bool) {
        // Going via nil makes it a change even when the binding still holds the bottom id (the
        // position is only written back on a user scroll).
        scrollId = nil
        DispatchQueue.main.async {
            if animated { withAnimation(.snappy) { scrollId = Self.bottomId } }
            else { scrollId = Self.bottomId }
        }
        seenCount = chat.messages.count
    }

    private var cachedBanner: some View {
        Label(board.route == nil ? "Offline — showing the last copy" : "Updating…",
              systemImage: board.route == nil ? "icloud.slash" : "arrow.triangle.2.circlepath")
            .font(.caption.weight(.medium))
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(.regularMaterial, in: Capsule())
            .padding(.top, 6)
    }

    private func errorBanner(_ err: String) -> some View {
        Button { chat.refresh() } label: {
            Label(err, systemImage: "exclamationmark.triangle.fill")
                .font(.caption.weight(.medium)).lineLimit(2)
                .foregroundStyle(.orange)
                .padding(.horizontal, 10).padding(.vertical, 5)
                .background(.regularMaterial, in: Capsule())
        }
        .buttonStyle(.plain)
        .padding(.top, 6).padding(.horizontal)
    }

    // MARK: - Header

    /// Model, permission mode, context fill, live status — the web's #sinfo strip.
    private var infoHeader: some View {
        HStack(spacing: 8) {
            if let status = chat.status, !status.isEmpty {
                HStack(spacing: 5) {
                    StatusDot(status: status)
                    Text(Self.statusWord(status)).foregroundStyle(StatusDot.color(status))
                }
                .font(.caption2.weight(.medium))
            }
            if let model = chat.info?.model {
                Text(model.replacingOccurrences(of: "claude-", with: ""))
                    .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            }
            if let pm = chat.info?.permissionMode, pm != "default" {
                Text(pm).font(.caption2.weight(.medium))
                    .padding(.horizontal, 5).padding(.vertical, 1)
                    .background(.orange.opacity(0.15), in: Capsule())
                    .foregroundStyle(.orange)
            }
            Spacer()
            if let info = chat.info, info.contextWindow > 0, info.contextTokens > 0 {
                let pct = min(100, info.contextTokens * 100 / info.contextWindow)
                Gauge(value: Double(pct), in: 0...100) { EmptyView() } currentValueLabel: {
                    Text("\(pct)%")
                }
                .gaugeStyle(.accessoryLinearCapacity)
                .tint(pct >= 90 ? .red : pct >= 75 ? .orange : .secondary)
                .frame(width: 56)
                .font(.caption2.monospacedDigit())
                .accessibilityLabel("Context \(pct) percent full")
            }
        }
        .padding(.horizontal).padding(.vertical, 5)
        .background(.bar)
    }

    static func statusWord(_ s: String) -> String {
        switch s {
        case "working": return "working"
        case "needsYou": return "needs you"
        case "idle": return "idle"
        case "shell": return "shell"
        case "exited": return "exited"
        case "closed": return "closed"
        default: return s
        }
    }

    private var topSentinel: some View {
        VStack {
            if chat.loadingOlder {
                ProgressView().controlSize(.small)
            } else if chat.more {
                Button("Load older") { chat.loadOlder() }
                    .font(.caption).foregroundStyle(.tint)
            } else if !chat.messages.isEmpty {
                Text("Start of the conversation").font(.caption2).foregroundStyle(.tertiary)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 4)
        .onAppear { if chat.more, !chat.loadingOlder { chat.loadOlder() } }
    }
}

/// A send on its way, with how far it has got: a clock while it waits for a connection (and can
/// still be taken back), a ring while sending (amber on retry), one check once the Mac has typed
/// it and seen it submitted, a warning with "press Enter" when it is stuck, a cross with retry when
/// it failed.
struct OutgoingRow: View {
    let chat: ChatStore
    let o: ChatStore.Outgoing

    var body: some View {
        VStack(alignment: .trailing, spacing: 3) {
            Text(o.text).font(.body).textSelection(.enabled)
                .padding(.horizontal, 12).padding(.vertical, 8)
                .background(Color.accentColor.opacity(o.state == .queued ? 0.08 : 0.18),
                            in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay {
                    if o.state == .queued {
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .strokeBorder(Color.accentColor.opacity(0.4), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
                    }
                }
            HStack(spacing: 4) {
                switch o.state {
                case .queued:
                    Image(systemName: "clock")
                    Text("waiting for the Mac")
                    if o.canCancel {
                        Button("Cancel") { chat.cancel(o) }.foregroundStyle(.tint)
                    }
                case .sending, .retry:
                    ProgressView().controlSize(.mini)
                    Text(o.state == .retry ? "retrying (\(o.tries))" : "sending")
                case .sent:
                    Image(systemName: "checkmark").foregroundStyle(.green)
                    Text("delivered")
                case .stuck:
                    Button { chat.pressEnter(o) } label: {
                        Label("typed but not submitted — press Enter", systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.orange)
                    }
                case .failed:
                    Button { chat.retry(o) } label: {
                        Label("not sent — tap to retry", systemImage: "exclamationmark.circle")
                            .foregroundStyle(.red)
                    }
                    Button("Discard") { chat.cancel(o) }.foregroundStyle(.secondary)
                }
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .padding(.leading, 40)
    }
}
