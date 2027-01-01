import FleetViewClient
import SwiftUI

/// The board: what changed while you were away, the recent strip, the running card pinned on top
/// (Settings' option), the cards that need you, the PM, then every project's cards — each
/// project's header has a drag grip to reorder it (like the Mac's) and a chevron to fold it.
///
/// A card opens pushed, full height, on this tab's navigation stack; a long press gives the card's
/// actions (`CardActions`), a swipe marks or archives it, and the search field narrows every
/// section to the cards whose name, prompt or project match.
struct BoardView: View {
    @Environment(Fleet.self) private var fleet
    let board: BoardStore
    @State private var path: [CardRoute] = []
    @State private var pairing = false
    @State private var search = ""
    /// The ⚡ list (fleet triggers) — the web's main-dashboard header button.
    @State private var fleetTriggers = false
    /// A project's archive drawer (removed cards, restorable).
    @State private var archiveProject: WebSnapshot.Proj?
    /// The project a new terminal is being started in (`/new`), for the header's spinner.
    @State private var creatingProject: String?
    @State private var createError: String?

    var body: some View {
        NavigationStack(path: $path) {
            Group {
                if let snap = board.snapshot {
                    list(snap)
                } else {
                    waiting
                }
            }
            .navigationTitle(board.mac.machine.name)
            .navigationBarTitleDisplayMode(.inline)
            .navigationDestination(for: CardRoute.self) { r in
                CardDetailView(board: board, termId: r.id, initialTab: r.tab)
            }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { macMenu }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { fleetTriggers = true } label: {
                        let running = board.snapshot?.fleetTriggersRunning ?? 0
                        Image(systemName: running > 0 ? "bolt.fill" : "bolt")
                            .badge(running > 0 ? "\(running)" : nil)
                    }
                    .accessibilityLabel("Fleet triggers")
                }
            }
            .safeAreaInset(edge: .top, spacing: 0) { statusStrip }
            .refreshable {
                board.reconnect()
                board.refetchState()
                try? await Task.sleep(for: .milliseconds(600))
            }
            // A notification tap (fleetview://card) lands here: open that card.
            .onChange(of: fleet.openCard, initial: true) { _, req in
                guard let req, req.machineId == board.machineId else { return }
                _ = fleet.consumeOpenCard()
                open(req.cardId)
            }
            .sheet(isPresented: $pairing) { NavigationStack { PairView(onDone: { pairing = false }) } }
            .sheet(isPresented: $fleetTriggers) {
                FleetTriggersView(board: board)
            }
            .sheet(item: $archiveProject) { project in
                ArchiveView(board: board, project: project)
            }
            .alert("Couldn't start a card", isPresented: Binding(get: { createError != nil }, set: { if !$0 { createError = nil } })) {
                Button("OK", role: .cancel) {}
            } message: { Text(createError ?? "") }
        }
    }

    private func open(_ id: String, tab: CardDetailView.Tab = .chat) {
        let r = CardRoute(id: id, tab: tab)
        if path.last?.id == id { path[path.count - 1] = r } else { path = [r] }
    }

    /// The connection pill, and the board at a glance next to it.
    private var statusStrip: some View {
        HStack(spacing: 8) {
            ConnectionPill(board: board)
            Spacer(minLength: 0)
            if let snap = board.snapshot {
                let working = snap.terminals.filter { $0.status == "working" }.count
                let needs = snap.terminals.filter { $0.status == "needsYou" }.count
                if needs > 0 {
                    Label("\(needs)", systemImage: "hand.raised.fill").foregroundStyle(.orange)
                        .accessibilityLabel("\(needs) need you")
                }
                if working > 0 {
                    Label("\(working)", systemImage: "circle.dotted.circle").foregroundStyle(.blue)
                        .accessibilityLabel("\(working) working")
                }
            }
        }
        .font(.caption.weight(.semibold).monospacedDigit())
        .labelStyle(CompactLabel())
        .padding(.horizontal).padding(.vertical, 6)
        .background(.bar)
    }

    private var waiting: some View {
        ContentUnavailableView {
            Label("Connecting to \(board.mac.machine.name)", systemImage: "antenna.radiowaves.left.and.right")
        } description: {
            Text(board.lastError == nil ? "Looking for it on the Wi-Fi and on Tailscale." : "Still trying. Pull down to try again now.")
        } actions: {
            Button("Try again") { board.reconnect() }
        }
    }

    private var macMenu: some View {
        Menu {
            ForEach(fleet.macs.macs) { mac in
                Button {
                    fleet.macs.selectedId = mac.id
                } label: {
                    if mac.id == board.machineId { Label(mac.machine.name, systemImage: "checkmark") }
                    else { Text(mac.machine.name) }
                }
            }
            Divider()
            Button { pairing = true } label: { Label("Pair another Mac", systemImage: "plus") }
        } label: {
            Image(systemName: "desktopcomputer")
        }
        .accessibilityLabel("Switch Mac")
    }

    private func matches(_ t: WebSnapshot.Term, _ snap: WebSnapshot) -> Bool {
        let q = search.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return true }
        let project = snap.projects.first { $0.id == t.projectId }?.name ?? ""
        return [t.name, t.prompt, project, t.agent, t.statusLabel].contains { $0.localizedCaseInsensitiveContains(q) }
    }

    @ViewBuilder
    private func list(_ snap: WebSnapshot) -> some View {
        let pmId = snap.pm?.id
        let searching = !search.trimmingCharacters(in: .whitespaces).isEmpty
        let cards = snap.terminals.filter { $0.id != pmId && matches($0, snap) }
        let needs = cards.filter { $0.status == "needsYou" }
        let byProject = Dictionary(grouping: cards, by: \.projectId)
        // Every project but the PM's, even one with no cards yet — its header's + starts one. While
        // searching, only the projects with a match.
        let projects = snap.projects.filter { $0.id != snap.pm?.projectId && (!searching || byProject[$0.id] != nil) }
        let recent = searching ? [] : Self.recentCards(snap.terminals)
        let projectName = { (t: WebSnapshot.Term) in snap.projects.first { $0.id == t.projectId }?.name }
        List {
            if !board.awayReport.isEmpty, !searching { awaySection(snap) }
            // The Mac's recent strip: every card that has been active, most recent first.
            if !recent.isEmpty {
                Section("Recent") {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(recent.prefix(12)) { t in
                                Button { open(t.id) } label: {
                                    RecentChip(term: t, project: projectName(t))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                    .listRowInsets(EdgeInsets(top: 6, leading: 12, bottom: 6, trailing: 12))
                }
            }
            // The Settings option: the most recently started running card, on top of all of them.
            if fleet.pinRunningCard, !searching, let running = Self.latestRunning(snap.terminals) {
                Section("Running now") {
                    row(running, project: projectName(running))
                }
            }
            if !needs.isEmpty {
                Section {
                    ForEach(needs) { t in row(t, project: projectName(t)) }
                } header: {
                    Label("Needs you", systemImage: "hand.raised.fill").foregroundStyle(.orange)
                }
            }
            if let pm = snap.terminals.first(where: { $0.id == pmId }), matches(pm, snap) {
                Section { row(pm, project: "Project manager") }
            }
            ForEach(projects) { project in
                let folded = board.foldedProjects.contains(project.id) && !searching
                let pcards = byProject[project.id] ?? []
                Section {
                    if !folded {
                        ForEach(Self.ordered(pcards)) { row($0, project: nil) }
                        if pcards.isEmpty {
                            Text("No cards yet — + starts one on the Mac.")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                } header: {
                    projectHeader(project, cards: pcards, folded: folded)
                }
                // The whole section is the drop target, not just its header — on the Mac the same:
                // a section is as tall as the cards it holds, and its header the smallest part of it.
                .onDrop(of: [.text], delegate: ProjectReorderDrop(board: board, target: project.id))
            }
            if searching, cards.isEmpty {
                ContentUnavailableView.search(text: search)
            } else if cards.isEmpty, projects.isEmpty {
                ContentUnavailableView("No cards", systemImage: "rectangle.stack",
                                       description: Text("Cards started on the Mac show up here."))
            }
        }
        .listStyle(.insetGrouped)
        .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .automatic), prompt: "Cards, prompts, projects")
        .animation(.snappy(duration: 0.25), value: snap.terminals.map { $0.id + $0.status })
    }

    private func projectHeader(_ project: WebSnapshot.Proj, cards: [WebSnapshot.Term], folded: Bool) -> some View {
        HStack(spacing: 6) {
            // The drag grip, like the Mac's: drag it onto another project to reorder.
            Image(systemName: "line.3.horizontal")
                .font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                .frame(width: 18, height: 24)
                .contentShape(Rectangle())
                .onDrag {
                    board.draggingProjectId = project.id
                    return NSItemProvider(object: project.id as NSString)
                }
                .accessibilityLabel("Reorder \(project.name)")
            // Fold the project to its header, unfold it again — the web's chevron. The whole name
            // is the target, not just the chevron: a 18 pt button was a miss half the time.
            Button { withAnimation(.snappy) { board.toggleFold(project.id) } } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.down")
                        .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                        .rotationEffect(.degrees(folded ? -90 : 0))
                    Text(project.name).lineLimit(1)
                    if folded, !cards.isEmpty {
                        Text("\(cards.count)").foregroundStyle(.secondary)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(folded ? "Expand \(project.name)" : "Fold \(project.name)")
            Spacer()
            let running = cards.filter { $0.status == "working" }.count
            if running > 0 { Text("\(running) running").foregroundStyle(.blue) }
            // The project's history (removed cards): shown when there is any.
            if let h = project.history, h > 0 {
                Button { archiveProject = project } label: {
                    Label("\(h)", systemImage: "archivebox").font(.caption)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(h) archived cards")
            }
            // Start a card in this project from the phone — the web page's plus button.
            Button { createTerminal(in: project) } label: {
                Group {
                    if creatingProject == project.id { ProgressView().controlSize(.mini) }
                    else { Image(systemName: "plus.circle.fill").font(.body).symbolRenderingMode(.hierarchical) }
                }
                .frame(width: 30, height: 28)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(.tint)
            .disabled(creatingProject != nil)
            .accessibilityLabel("New terminal in \(project.name)")
        }
        .onDrop(of: [.text], delegate: ProjectReorderDrop(board: board, target: project.id))
    }

    /// What changed while the app was away — the first fresh board after a return, diffed against
    /// the statuses last seen. Each row opens its card; the section goes when dismissed.
    private func awaySection(_ snap: WebSnapshot) -> some View {
        Section {
            ForEach(board.awayReport) { e in
                Button { open(e.cardId) } label: {
                    HStack(spacing: 10) {
                        Image(systemName: InboxView.icon(e.attn)).foregroundStyle(InboxView.color(e.attn))
                            .frame(width: 20)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(e.name).font(.subheadline.weight(.medium)).lineLimit(1)
                            Text(e.prompt.isEmpty ? Notifier.label(e.attn) : Notifier.label(e.attn) + " — " + e.prompt)
                                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Spacer()
                        Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        } header: {
            HStack {
                Text("While you were away · \(Notifier.tally(board.awayReport))")
                Spacer()
                Button("Dismiss") { withAnimation { board.dismissAwayReport() } }
                    .font(.caption.weight(.semibold))
            }
        }
    }

    /// `GET /new?projectId=` on the Mac: start a card in this project, then open it.
    private func createTerminal(in project: WebSnapshot.Proj) {
        guard let pid = UUID(uuidString: project.id), creatingProject == nil else { return }
        creatingProject = project.id
        Haptics.tap()
        Task {
            defer { creatingProject = nil }
            if let id = await board.newTerminal(projectId: pid) { open(id) }
            else { createError = board.route == nil ? "Not connected to the Mac." : "The Mac didn't start one." }
        }
    }

    private func row(_ t: WebSnapshot.Term, project: String?) -> some View {
        BoardCardRow(board: board, term: t, project: project, open: { open(t.id, tab: $0) })
    }

    /// The most recently started card that is running — the one pinned on top when the Settings
    /// option is on. `running` is seconds into the current run at snapshot time, so the smallest
    /// is the newest.
    static func latestRunning(_ terms: [WebSnapshot.Term]) -> WebSnapshot.Term? {
        terms.filter { $0.status == "working" && $0.running >= 0 }.min { $0.running < $1.running }
    }

    /// Every card that has been active, most recent first — the Mac's recent strip. A card working
    /// or needing you is active right now (0); otherwise the smallest of its idle/finished clocks.
    static func recentCards(_ terms: [WebSnapshot.Term]) -> [WebSnapshot.Term] {
        terms.filter { Self.lastActive($0) != nil }
            .sorted { a, b in
                let (x, y) = (Self.lastActive(a)!, Self.lastActive(b)!)
                return x == y ? a.id < b.id : x < y
            }
    }

    static func lastActive(_ t: WebSnapshot.Term) -> Int? {
        if t.status == "working" || t.status == "needsYou" { return 0 }
        return [t.idle, t.finished].filter { $0 >= 0 }.min()
    }

    /// Live cards before dead ones; otherwise the Mac's order, which is the board's.
    static func ordered(_ cards: [WebSnapshot.Term]) -> [WebSnapshot.Term] {
        func rank(_ s: String) -> Int {
            switch s {
            case "needsYou": return 0
            case "working": return 1
            case "idle", "shell": return 2
            default: return 3
            }
        }
        return cards.enumerated().sorted { a, b in
            let ra = rank(a.element.status), rb = rank(b.element.status)
            return ra != rb ? ra < rb : a.offset < b.offset
        }.map(\.element)
    }
}

/// A board row with its gestures: tap opens, long press is the card's menu, swipe right marks,
/// swipe left stops (while it works) or archives.
private struct BoardCardRow: View {
    let board: BoardStore
    let term: WebSnapshot.Term
    let project: String?
    var open: (CardDetailView.Tab) -> Void
    @State private var pending: CardAction?

    var body: some View {
        Button { open(.chat) } label: { CardRow(board: board, term: term, project: project) }
            .buttonStyle(.plain)
            .contextMenu { CardMenuItems(term: term) { pending = $0 } }
            .swipeActions(edge: .leading, allowsFullSwipe: true) {
                Button { pending = .mark } label: {
                    Label(term.done ? "Unmark" : "Mark", systemImage: term.done ? "checkmark.seal" : "checkmark.seal.fill")
                }
                .tint(.green)
            }
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                Button { pending = .archive } label: { Label("Archive", systemImage: "archivebox") }
                    .tint(.red)
                if term.status == "working" {
                    Button { pending = .stop } label: { Label("Stop", systemImage: "stop.fill") }
                        .tint(.orange)
                }
            }
            .modifier(CardActionHandler(pending: $pending, board: board, term: term, onOpen: open))
    }
}

/// Icon and number tight together, for the status strip's counts.
private struct CompactLabel: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 3) { configuration.icon; configuration.title }
    }
}

/// Drag a project's header onto another's to reorder the board (`/project/move` on the Mac, so
/// every client follows). Only our own drags count — the dragged id is set when the drag starts —
/// and the move happens once, on release: reordering live on every hover would oscillate as the
/// two sections swap under the pointer.
struct ProjectReorderDrop: DropDelegate {
    let board: BoardStore
    let target: String

    func validateDrop(info: DropInfo) -> Bool {
        MainActor.assumeIsolated { board.draggingProjectId != nil }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: .move) }

    func performDrop(info: DropInfo) -> Bool {
        MainActor.assumeIsolated {
            defer { board.draggingProjectId = nil }
            guard let dragged = board.draggingProjectId, dragged != target else { return false }
            Task { await board.moveProject(id: dragged, onto: target) }
            return true
        }
    }
}

/// One card in the Recent strip: name, status dot, prompt, project — a compact chip that opens
/// the card, scrolling horizontally like the Mac's strip.
struct RecentChip: View {
    let term: WebSnapshot.Term
    let project: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                StatusDot(status: term.status)
                Text(term.name).font(.subheadline.weight(.medium)).lineLimit(1)
            }
            if !term.prompt.isEmpty {
                Text(term.prompt).font(.caption2).foregroundStyle(.secondary).lineLimit(2)
            }
            if let project { Text(project).font(.caption2).foregroundStyle(.secondary).lineLimit(1) }
        }
        .padding(8)
        .frame(width: 150, alignment: .leading)
        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
        .contentShape(Rectangle())
    }
}

struct CardRow: View {
    let board: BoardStore
    let term: WebSnapshot.Term
    let project: String?

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            StatusDot(status: term.status)
                .padding(.top, 6)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(term.name).font(.body.weight(.medium)).lineLimit(1)
                    if term.done { Image(systemName: "checkmark.seal.fill").foregroundStyle(.green).font(.caption) }
                    if term.pmw == true { Image(systemName: "person.badge.shield.checkmark").foregroundStyle(.secondary).font(.caption) }
                    if let trig = term.trig, trig > 0 {
                        Image(systemName: "clock.badge").foregroundStyle(.purple).font(.caption)
                            .accessibilityLabel("\(trig) triggers")
                    }
                    Spacer(minLength: 4)
                    // A running clock ticks every second; "5m ago" only needs to move twice a
                    // minute — a 1 s tick on every row redrew the whole list every second.
                    TimelineView(.periodic(from: .now, by: term.running >= 0 ? 1 : 30)) { ctx in
                        Text(clockText(ctx.date)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                }
                if !term.prompt.isEmpty {
                    Text(term.prompt).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                }
                HStack(spacing: 8) {
                    Text(term.statusLabel).foregroundStyle(StatusDot.color(term.status))
                    if !term.agent.isEmpty { Text(term.agent) }
                    if term.tokens > 0 { Text(Self.tokens(term.tokens)) }
                    if let project { Text(project).lineLimit(1) }
                }
                .font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityHint("Opens the card. Long press for actions.")
    }

    private func clockText(_ now: Date) -> String {
        if let r = board.clock(term.running, now: now) { return Self.duration(r) }
        if let f = board.clock(term.finished, now: now) { return Self.duration(f) + " ago" }
        if let i = board.clock(term.idle, now: now), term.status != "closed" { return Self.duration(i) + " ago" }
        return ""
    }

    static func duration(_ s: Int) -> String {
        if s < 60 { return "\(s)s" }
        if s < 3600 { return "\(s / 60)m" + (s < 600 ? " \(s % 60)s" : "") }
        if s < 86400 { return "\(s / 3600)h \(s % 3600 / 60)m" }
        return "\(s / 86400)d"
    }

    static func tokens(_ n: Int) -> String {
        n >= 1_000_000 ? String(format: "%.1fM", Double(n) / 1_000_000)
            : n >= 1000 ? String(format: "%.1fk", Double(n) / 1000) : "\(n)"
    }
}

struct StatusDot: View {
    let status: String
    var size: CGFloat = 10
    @State private var pulse = false

    var body: some View {
        Circle().fill(Self.color(status)).frame(width: size, height: size)
            .overlay {
                if status == "working" || status == "needsYou" {
                    // Working breathes, needs-you does too but in its own colour: the two states
                    // worth a glance read as "alive" from across the room.
                    Circle().stroke(Self.color(status).opacity(pulse ? 0 : 0.5), lineWidth: 2)
                        .frame(width: size, height: size)
                        .scaleEffect(pulse ? 2.1 : 1)
                        .onAppear {
                            withAnimation(.easeOut(duration: 1.4).repeatForever(autoreverses: false)) { pulse = true }
                        }
                }
            }
            .accessibilityHidden(true)
    }

    static func color(_ status: String) -> Color {
        switch status {
        case "working": return .blue
        case "needsYou": return .orange
        case "idle": return .green
        case "shell": return .teal
        default: return .gray        // closed, exited
        }
    }
}

/// How the phone reaches the Mac right now — and, when it does not, how old the board is. Tap for
/// the details (which address, the live socket, the last error) and a Reconnect.
struct ConnectionPill: View {
    let board: BoardStore
    @State private var details = false

    var body: some View {
        Button { details = true } label: {
            TimelineView(.periodic(from: .now, by: 10)) { ctx in
                HStack(spacing: 5) {
                    Image(systemName: symbol).font(.caption2.weight(.bold))
                        .symbolEffect(.pulse, isActive: board.link == .connecting)
                    Text(text(ctx.date)).font(.caption.weight(.medium)).lineLimit(1)
                }
                .foregroundStyle(color)
                .padding(.horizontal, 10).padding(.vertical, 4)
                .background(color.opacity(0.12), in: Capsule())
                .animation(.default, value: board.link)
            }
        }
        .buttonStyle(.plain)
        .popover(isPresented: $details) {
            ConnectionDetails(board: board)
                .presentationCompactAdaptation(.popover)
        }
    }

    private var symbol: String {
        switch board.link {
        case .connected(.lan, _): return "wifi"
        case .connected: return "network"
        case .connecting: return "arrow.triangle.2.circlepath"
        case .offline: return "wifi.slash"
        case .unpaired: return "lock.slash"
        case .stopped: return "pause"
        }
    }

    private var color: Color {
        switch board.link {
        case .connected(_, true):
            if case .reconnecting = board.stream.state { return .yellow }
            return .green
        case .connected(_, false): return .yellow
        case .connecting, .stopped: return .secondary
        case .offline, .unpaired: return .red
        }
    }

    private func text(_ now: Date) -> String {
        switch board.link {
        case .connected(let kind, let verified):
            let via = kind == .lan ? "Wi-Fi" : kind == .tailscale ? "Tailscale" : "Relay"
            if !verified { return "\(via) · update FleetView on the Mac" }
            // The long poll keeps the board coming even while the doorbell socket reconnects.
            if case .reconnecting = board.stream.state { return "\(via) · live updates reconnecting" }
            return via
        case .connecting:
            return board.fromCache ? "Connecting · board from \(age(now))" : "Connecting…"
        case .offline:
            return board.snapshot == nil ? "Can't reach the Mac" : "Offline · board from \(age(now))"
        case .unpaired:
            return "Unpaired on the Mac — pair again"
        case .stopped:
            return "Paused"
        }
    }

    private func age(_ now: Date) -> String {
        guard let at = board.receivedAt else { return "earlier" }
        let s = Int(now.timeIntervalSince(at))
        return s < 60 ? "just now" : CardRow.duration(s) + " ago"
    }
}

/// The pill's popover: what the connection is doing, in full.
private struct ConnectionDetails: View {
    let board: BoardStore

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(board.mac.machine.name).font(.headline)
            LabeledContent("Route", value: board.route?.description ?? "none")
            LabeledContent("Live updates", value: streamText)
            if let at = board.receivedAt {
                LabeledContent("Board as of", value: at.formatted(date: .omitted, time: .standard))
            }
            if let err = board.lastError, board.route == nil {
                Text(err).font(.caption).foregroundStyle(.secondary).lineLimit(4)
            }
            Button {
                board.reconnect()
                board.refetchState()
                Haptics.tap()
            } label: {
                Label("Reconnect now", systemImage: "arrow.clockwise")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
        }
        .font(.callout)
        .padding()
        .frame(minWidth: 280)
    }

    private var streamText: String {
        switch board.stream.state {
        case .connected: return "on"
        case .connecting: return "connecting"
        case .reconnecting(let n): return "reconnecting (\(n))"
        case .idle: return "off"
        }
    }
}
