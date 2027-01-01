import FleetViewClient
import Foundation
import Observation

/// One paired Mac's board as the phone sees it: the connection, the last `/state`, and the long
/// poll that keeps it current.
///
/// The connection (`MacConnection`) decides *where*; this decides *what*: it long-polls `/state`
/// over whatever route is current, restarts the poll the moment the route changes, and on a
/// network failure asks the connection to race again. Everything it shows can come from the cache,
/// so the app opens on the last board instantly and says how old it is.
@MainActor @Observable
final class BoardStore {
    enum Link: Equatable {
        case connecting
        case connected(Route.Kind, verified: Bool)
        case offline(since: Date)
        /// 401: the Mac does not know this phone's token any more (revoked there) — pair again.
        case unpaired
        case stopped
    }

    private(set) var snapshot: WebSnapshot?
    /// When `snapshot` was true. Its clocks (`idle`, `running`, `finished`) are elapsed seconds at
    /// that moment, so what is shown is the value plus the time since — the web page does the same
    /// after a 304.
    private(set) var receivedAt: Date?
    /// True while `snapshot` is the cached one, not yet confirmed by this run.
    private(set) var fromCache = false
    private(set) var link: Link = .stopped
    private(set) var lastError: String?

    let machineId: String
    private(set) var mac: PairedMac
    private let token: String?
    private let connection: MacConnection
    private let session: URLSession
    /// ETags shared by every call made over the current route (state, conversation, …), so a route
    /// change keeps them — the tag is over the body, and the same Mac answers the same tag there.
    private let etags = ETagStore()
    let stream: StreamStore
    /// Set by Fleet: where `attn` doorbell events go (notifications + the Inbox).
    var notifier: Notifier?
    private var etag: String?
    private(set) var route: Route?
    private(set) var apiLevel: Int?
    private var pollTask: Task<Void, Never>?
    private var statusTask: Task<Void, Never>?
    private var pollRoute: Route?
    private var stateInflight = false
    /// Open chats, keyed by card id; the stream subscribes exactly these.
    private var chats: [String: ChatStore] = [:]
    private var openChatIds: Set<String> = []
    /// Last `files` / `pm` doorbell — phase 5's Files and PM tabs read these.
    private(set) var lastFilesRing: Date?
    private(set) var lastPMRing: Date?
    /// The threads of the last `/manager` answer, cached here so the PM tab's badge (which lives
    /// in the tab bar, above the tab's own PMStore) can count them.
    var pmThreads: [PMThread] = []
    /// Tells the Mac list when the connection learned something worth keeping.
    var onMacChanged: ((PairedMac) -> Void)?
    /// Projects folded to their header on this phone — the web page keeps the same set in the
    /// browser's localStorage (`fv_folded`); per device, like there.
    var foldedProjects: Set<String> {
        didSet { UserDefaults.standard.set(Array(foldedProjects), forKey: Self.foldedKey(machineId)) }
    }
    /// Set while one of this board's project headers is being dragged; the drop delegate reads it
    /// so a drop of anything but our own headers cannot reorder the board.
    var draggingProjectId: String?
    /// What changed while the app was away — found by diffing the first fresh board after a
    /// return against the statuses last seen. The board shows it at the top until dismissed.
    private(set) var awayReport: [Notifier.Entry] = []
    /// Each card's status as last seen, the baseline attention is diffed against. Persisted, so a
    /// cold launch or a background refresh knows what it is comparing with. nil before any board.
    private var known: [String: String]?
    /// Set by `stop()` (and true at launch): the next fresh board is the first after a return, and
    /// what it shows changed is reported as "while you were away" rather than as banners.
    private var returning = true
    private let probe: @Sendable (Route) async throws -> PingReply

    init(mac: PairedMac) {
        self.mac = mac
        self.machineId = mac.id
        self.token = Keychain.token(for: mac.id)
        let config = URLSessionConfiguration.default
        // A long poll is held up to 25 s by the server; the request timeout (set per request) is
        // for silence beyond that. Waiting for connectivity would hide a dead route from the race.
        config.waitsForConnectivity = false
        config.httpMaximumConnectionsPerHost = 6
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        self.session = URLSession(configuration: config)
        let probeSession = session
        let probeToken = token
        let probe: @Sendable (Route) async throws -> PingReply = { route in
            // Short: a route that takes longer than this to say hello is not one to use.
            let timeout: TimeInterval = route.kind == .lan ? 2 : 5
            return try await APIClient(base: route.baseURL, token: probeToken, session: probeSession)
                .ping(timeout: timeout)
        }
        self.probe = probe
        self.connection = MacConnection(mac: mac, probe: probe)
        self.stream = StreamStore(connection: connection, token: token, session: session)
        if let cached = BoardCache.load(machineId) {
            snapshot = cached.snapshot
            receivedAt = cached.at
            fromCache = true
        }
        foldedProjects = Set(UserDefaults.standard.stringArray(forKey: Self.foldedKey(machineId)) ?? [])
        known = Self.loadKnown(mac.id) ?? Self.cachedStatuses(snapshot)
        statusTask = Task { [weak self, connection] in
            for await status in connection.statusUpdates {
                self?.apply(status)       // the task inherits the main actor
            }
        }
        stream.onEvent = { [weak self] event in self?.handleStream(event) }
        stream.onConnected = { [weak self] route in self?.streamConnected(route) }
    }

    // MARK: - Accessors for chats and the terminal

    /// A client for the route that won the race, sharing this Mac's ETags. nil while offline.
    func api() -> APIClient? {
        guard let route else { return nil }
        return APIClient(base: route.baseURL, token: token, session: session, etags: etags)
    }

    /// The chat store for a card, created on first use; `open()`/`close()` drive its polling and
    /// the stream subscription.
    func chat(for termId: String) -> ChatStore {
        if let c = chats[termId] { return c }
        let c = ChatStore(board: self, termId: termId)
        chats[termId] = c
        return c
    }

    func chatOpened(_ termId: String) {
        openChatIds.insert(termId)
        subscribeChats()
        chats[termId]?.refresh()
        notifier?.markSeen(machineId: machineId, cardId: termId)
        awayReport.removeAll { $0.cardId == termId }
    }

    func chatClosed(_ termId: String) {
        openChatIds.remove(termId)
        subscribeChats()
    }

    private func subscribeChats() {
        Task { stream.subscribe(Array(openChatIds)) }
    }

    /// 401: the Mac revoked this phone's token — pair again.
    func noteUnauthorized() {
        link = .unpaired
        pollTask?.cancel(); pollTask = nil; pollRoute = nil
        stream.close()
        Task { await connection.stop() }
    }

    /// A `state` doorbell: fetch the board now instead of waiting for the poll's timeout. Coalesced
    /// with an in-flight request — the long poll keeps running regardless, which is the fallback
    /// that makes losing the socket only late, never wrong.
    func refetchState() {
        guard route != nil, !stateInflight else { return }
        // Claimed before the task runs: two rings in a row both passed the guard when this was
        // set inside it, and fetched the board twice.
        stateInflight = true
        Task {
            defer { stateInflight = false }
            guard let api = api() else { return }
            do {
                let result = try await api.state(etag: etag)
                if Task.isCancelled { return }
                take(result)
            } catch {}
        }
    }

    /// Launch, foreground, a network change, pull-to-refresh: race the routes again.
    func reconnect() {
        guard link != .unpaired else { return }
        Task { await connection.reconnect() }
    }

    /// `GET /new?projectId=` — start a card in that project (the web page's plus button). The board
    /// is refetched before the id is returned, so the new card is on it when the UI opens it.
    /// nil when the Mac could not be reached or started nothing.
    func newTerminal(projectId: UUID) async -> String? {
        guard let api = api() else { return nil }
        guard let reply = try? await api.newTerminal(projectId: projectId), !reply.id.isEmpty else { return nil }
        if let result = try? await api.state(etag: etag) { take(result) }
        return reply.id
    }

    private static func foldedKey(_ machineId: String) -> String { "fv_folded_\(machineId)" }

    /// Fold a project to its header, or unfold it (the header's chevron).
    func toggleFold(_ projectId: String) {
        if foldedProjects.contains(projectId) { foldedProjects.remove(projectId) }
        else { foldedProjects.insert(projectId) }
    }

    /// `GET /project/move` — a project's header was dropped onto another: reorder the board. The
    /// order is the Mac's (saved there), so every client follows; the board is refetched before
    /// this returns so the sections are already in their new order.
    func moveProject(id: String, onto: String) async {
        guard let api = api(), let a = UUID(uuidString: id), let b = UUID(uuidString: onto), a != b else { return }
        _ = try? await api.moveProject(id: a, onto: b)
        if let result = try? await api.state(etag: etag) { take(result) }
    }

    /// Background: let go of the Mac. iOS would freeze the poll anyway, and a socket the phone no
    /// longer reads is one the Mac holds for nothing — the stream socket goes after the ~30 s iOS
    /// allows (StreamStore.closeAfterBackground), the poll at once.
    func stop() {
        returning = true
        pollTask?.cancel()
        pollTask = nil
        pollRoute = nil
        stream.closeAfterBackground()
        Task { await connection.stop() }
    }

    /// Seconds for a clock field as of now, or nil if the field says "not running" (-1).
    func clock(_ value: Int, now: Date) -> Int? {
        guard value >= 0 else { return nil }
        guard let receivedAt else { return value }
        return value + max(0, Int(now.timeIntervalSince(receivedAt)))
    }

    // MARK: -

    private func apply(_ status: MacConnection.Status) {
        switch status {
        case .connecting:
            if case .offline = link {} else { link = .connecting }
        case .connected(let route, let verified):
            link = .connected(route.kind, verified: verified)
            self.route = route
            if route != pollRoute { startPolling(route) }
            // The doorbell on the route that won; the long poll above keeps running as the
            // fallback, so a lost socket costs latency, not correctness.
            stream.connect(route)
            openChatIds.forEach { chats[$0]?.refresh() }
            Task {
                let mac = await connection.mac
                self.mac = mac
                onMacChanged?(mac)
            }
        case .offline(let since, let error):
            link = .offline(since: since)
            lastError = error
            self.route = nil
            pollTask?.cancel(); pollTask = nil; pollRoute = nil
        case .stopped:
            if link != .unpaired { link = .stopped }
        }
    }

    // MARK: - The doorbell

    private func streamConnected(_ route: Route) {
        self.route = route
        subscribeChats()
    }

    private func handleStream(_ event: StreamEvent) {
        switch event.t {
        case .hello:
            if let api = event.api { apiLevel = api }
        case .state:
            refetchState()
        case .conv:
            if let id = event.id, openChatIds.contains(id) { chats[id]?.refresh() }
        case .attn:
            if let n = notifier { n.attn(event, machineId: machineId) }
            // Told now, so the next board's diff does not tell it again.
            if let id = event.id, let a = event.attn {
                known?[id] = a == .needsYou ? "needsYou" : a == .finished ? "idle" : "exited"
            }
        case .files:
            lastFilesRing = Date()
        case .pm:
            lastPMRing = Date()
        }
    }

    /// Routes the app found itself (a Bonjour resolution) — extra candidates for the next race.
    func setExtraRoutes(_ routes: [Route]) {
        Task { await connection.setExtraRoutes(routes) }
    }

    private func startPolling(_ route: Route) {
        pollTask?.cancel()
        pollRoute = route
        let api = APIClient(base: route.baseURL, token: token, session: session, etags: etags)
        pollTask = Task { [weak self] in
            var failures = 0
            while !Task.isCancelled {
                guard let self else { return }
                do {
                    // The first request after (re)connecting is a plain GET so the board is fresh at
                    // once; after that, long polls that the server answers when something changes.
                    let wait: Int? = self.etag == nil || self.fromCache ? nil : 25
                    let result = try await api.state(etag: wait == nil ? nil : self.etag, wait: wait)
                    if Task.isCancelled { return }
                    failures = 0
                    self.take(result)
                } catch APIClient.Failure.unauthorized {
                    self.noteUnauthorized()
                    return
                } catch is CancellationError {
                    return
                } catch let error as URLError where error.code == .cancelled {
                    return
                } catch {
                    if Task.isCancelled { return }
                    failures += 1
                    self.lastError = Friendly.text(error)
                    // A network failure: maybe the route is gone (left the Wi-Fi). Let the race decide;
                    // if the same route wins, the status does not change and this loop simply goes on.
                    await self.connection.reconnect()
                    try? await Task.sleep(for: .seconds(min(5, 0.5 * Double(failures))))
                }
            }
        }
    }

    private func take(_ result: APIClient.StateResult, background: Bool = false) {
        switch result {
        case .fresh(let snap, let tag):
            snapshot = snap
            receivedAt = Date()
            etag = tag
            fromCache = false
            if let api = snap.api { apiLevel = api }
            if let machine = snap.machine {
                Task { await connection.refresh(machine: machine) }
            }
            BoardCache.save(snap, at: receivedAt!, machineId: machineId)
            noteStatuses(snap, mode: background ? .background : returning ? .away : .live)
            returning = false
        case .notModified:
            // Same board; its clocks go on counting from receivedAt. Nothing changed while away
            // either, so the next change is news, not part of a "while you were away".
            fromCache = false
            returning = false
        }
    }
}

// MARK: - Attention

extension BoardStore {
    enum DiffMode { case live, away, background }

    /// Diff the board against the statuses last seen, with the server's own rule for which
    /// changes ring `attn` (`StreamEvent.attention`), so the phone and the doorbell agree on what
    /// is news. Live, a change the doorbell already told is deduped by the Notifier; on a return
    /// it becomes the board's "while you were away"; in a background refresh, banners.
    private func noteStatuses(_ snap: WebSnapshot, mode: DiffMode) {
        defer {
            known = Dictionary(snap.terminals.map { ($0.id, $0.status) }, uniquingKeysWith: { a, _ in a })
            Self.saveKnown(known ?? [:], machineId)
            notifier?.setNeeds(snap.terminals.filter { $0.status == "needsYou" }.count, machineId: machineId)
        }
        guard let known, let notifier else { return }
        var found: [Notifier.Entry] = []
        for t in snap.terminals {
            guard let a = StreamEvent.attention(from: known[t.id], to: t.status) else { continue }
            let delivery: Notifier.Delivery = mode == .live ? .banner : .quiet
            if let e = notifier.record(machineId: machineId, cardId: t.id, attn: a, name: t.name,
                                       prompt: t.prompt, delivery: delivery) { found.append(e) }
        }
        switch mode {
        case .live: break
        case .away:
            if !found.isEmpty {
                awayReport = found.sorted { $0.attn == .needsYou && $1.attn != .needsYou }
            }
        case .background:
            notifier.postSummary(found)
        }
    }

    func dismissAwayReport() { awayReport = [] }

    private static func cachedStatuses(_ snap: WebSnapshot?) -> [String: String]? {
        snap.map { Dictionary($0.terminals.map { ($0.id, $0.status) }, uniquingKeysWith: { a, _ in a }) }
    }

    private static func knownKey(_ machineId: String) -> String { "fv.known.\(machineId)" }

    private static func loadKnown(_ machineId: String) -> [String: String]? {
        UserDefaults.standard.dictionary(forKey: knownKey(machineId)) as? [String: String]
    }

    private static func saveKnown(_ k: [String: String], _ machineId: String) {
        UserDefaults.standard.set(k, forKey: knownKey(machineId))
    }

    // MARK: Background and cold-start reach

    /// A client for the current route, or — when there is none yet, as in a background refresh or
    /// a notification action that launched the app — one raced for right now.
    func resolvedAPI() async -> APIClient? {
        if let api = api() { return api }
        let outcome = await RouteRace.run(mac.candidates(), machineId: machineId, deadline: .seconds(8), probe: probe)
        guard case .won(let w) = outcome else { return nil }
        return APIClient(base: w.route.baseURL, token: token, session: session, etags: etags)
    }

    /// A background app refresh: one look at the board, diffed like any other, banners for what
    /// changed. Nothing is left running — iOS gives this ~30 s and then freezes the process.
    func backgroundCheck() async {
        guard link != .unpaired, let api = await resolvedAPI() else { return }
        do {
            let result = try await api.state()
            take(result, background: true)
        } catch APIClient.Failure.unauthorized {
            noteUnauthorized()
        } catch {}
    }

    /// The agent's options for a card right now (`/conversation?limit=1` carries `info.options`).
    func options(for cardId: String) async -> [ConvOption] {
        await pending(for: cardId)?.options ?? []
    }

    /// What the card's agent is blocked on right now — question, tool, options — from the smallest
    /// `/conversation` there is. nil when it could not be asked.
    func pending(for cardId: String) async -> ConvInfo? {
        guard let id = UUID(uuidString: cardId), let api = await resolvedAPI() else { return nil }
        // `etag: ""` overrides the tag remembered for this URL: a 304 would say "as before" and
        // this has no before to fall back on. An empty tag never matches, so the answer is a 200.
        if case .result(let r, _) = try? await api.conversation(id: id, limit: 1, slim: true, etag: "") { return r.info }
        return nil
    }

    /// Type option `n` and Enter into a card — a notification action or an Inbox button.
    func answer(cardId: String, option n: String) async -> Bool {
        guard let id = UUID(uuidString: cardId), let api = await resolvedAPI() else { return false }
        do {
            _ = try await api.type(id: id, text: n, enter: true)
            refetchState()
            return true
        } catch { return false }
    }

    // MARK: Card actions (the Mac's `/action` verbs and `/key`)

    /// `do` is one of the Mac's card verbs (done, rename, duplicate, close, remove, hide, show).
    /// Throws so the caller can say what went wrong; the board is refetched either way.
    func perform(_ act: String, on cardId: String, name: String? = nil) async throws {
        guard let id = UUID(uuidString: cardId) else { return }
        guard let api = api() else { throw APIClient.Failure.http(0, "offline") }
        defer { refetchState() }
        _ = try await api.action(id: id, do: act, name: name)
    }

    func sendKey(_ key: String, to cardId: String) async throws {
        guard let id = UUID(uuidString: cardId) else { return }
        guard let api = api() else { throw APIClient.Failure.http(0, "offline") }
        _ = try await api.key(id: id, key)
    }
}

/// The last board per Mac, in Caches (the system may clear it; it is only for opening instantly).
enum BoardCache {
    struct Entry: Codable {
        let at: Date
        let snapshot: WebSnapshot
    }

    private static func file(_ machineId: String) -> URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("boards", isDirectory: true)
            .appendingPathComponent("\(machineId).json")
    }

    static func load(_ machineId: String) -> (snapshot: WebSnapshot, at: Date)? {
        guard let data = try? Data(contentsOf: file(machineId)),
              let entry = try? JSONDecoder.fleet.decode(Entry.self, from: data) else { return nil }
        return (entry.snapshot, entry.at)
    }

    static func save(_ snapshot: WebSnapshot, at: Date, machineId: String) {
        let url = file(machineId)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? JSONEncoder.fleet.encode(Entry(at: at, snapshot: snapshot)) {
            try? data.write(to: url, options: .atomic)
        }
    }

    static func remove(_ machineId: String) {
        try? FileManager.default.removeItem(at: file(machineId))
    }
}
