import FleetViewClient
import Foundation
import Observation
import UIKit

/// One card's conversation as the phone sees it: the messages with their transcript positions, the
/// session facts around them (`info`), and the composer's actions (send with the `wait=1` outcome,
/// stop, options, rewind, attachments).
///
/// The wire protocol is the web page's (WebDashboardPage.swift is the reference): the first fetch
/// is a short page (`limit=40`), then the poll sends `after=<anchor>` + the ETag and waits (`wait=`)
/// for what changed; `before=` pages older messages in on scroll-up; tool calls come `slim=1` and a
/// tap fetches that one message whole (`limit=1&before=at+0.0005`); `state`/`conv` doorbell events
/// from `StreamStore` make the poll answer at once instead of at its 25 s timeout.
///
/// Positions (`at`, the byte offset of the transcript line) only grow, so a message that slides out
/// of the polled window is kept as it was (except `pending`, which nothing old still is), and the
/// ones before the oldest come back with `before=` — no overlap, no gap.
///
/// The last window is kept on disk (`ChatCache`): a chat opens on it at once, offline included, and
/// the first fetch is then the incremental one. The composer's draft is kept too (`Drafts`).
@MainActor @Observable
final class ChatStore {
    /// One send on its way: shown under the transcript with how far it has got, retried with the
    /// same `nonce` so a lost answer cannot make the Mac type it twice.
    struct Outgoing: Identifiable, Equatable {
        enum State: Equatable {
            /// No route to the Mac: held until there is one. Nothing has left the phone, so it can
            /// wait as long as it takes and be cancelled without a trace.
            case queued
            case sending, retry, sent, stuck, failed
        }
        let id = UUID().uuidString
        let text: String
        let nonce: String
        /// The position of the newest message when this was sent — a real message of the same words
        /// after it means this one landed.
        let after: Double?
        var state: State = .sending
        var tries = 0
        /// When a request for it first left the phone. The Mac dedupes a nonce for 10 minutes, so a
        /// retry is safe only inside that window: after it, a send whose first answer was lost may
        /// already have been typed, and typing it again is the one thing this must never do.
        var firstAttempt: Date?

        /// Only what certainly never reached the Mac can be taken back: queued before any request
        /// left, or refused outright. A send queued after a lost answer may already be typed.
        var canCancel: Bool { state == .failed || (state == .queued && firstAttempt == nil) }
    }

    /// One transcript row with an identity that survives older pages being prepended and the
    /// window sliding — what the list keys on. Offsets changed on every `before=` page, which
    /// re-used each row's view (and its expanded state) for a different message.
    struct Row: Identifiable {
        let id: String
        let msg: ConvMsg
    }

    let board: BoardStore
    let termId: String
    private let uuid: UUID?

    private(set) var messages: [ConvMsg] = []
    private(set) var info: ConvInfo?
    /// `before=` is worth asking again — there is more above the oldest message on screen.
    private(set) var more = false
    private(set) var loadingOlder = false
    private(set) var loadError: String?
    private(set) var prompts: [ConvPrompt]?
    /// True until the first answer of this run lands — what is on screen may be the cached window.
    private(set) var fromCache = false
    /// Tool calls expanded by a tap; their full bodies are kept by position.
    private(set) var expanded: Set<Double> = []
    private var bodies: [Double: ConvMsg] = [:]
    private var expanding: Set<Double> = []
    private var imageCache: [String: UIImage] = [:]
    private(set) var outgoing: [Outgoing] = []
    private var deliveries: [String: Task<Void, Never>] = [:]
    /// The composer's text, kept here so a failed send or a rewind can put words back — and on disk,
    /// so it outlives the app being reclaimed.
    var draft = "" {
        didSet { if draft != oldValue { Drafts.save(draft, machineId: board.machineId, cardId: termId) } }
    }
    /// A prompt an Escape cut off, offered back once (the Mac took it out of the agent's composer
    /// and `/state` carries it as the card's `cut`).
    private(set) var dismissedCut: String?
    /// A plain shell has no conversation (`info.shell`): the chat shows its scrollback from
    /// `/capture` instead, the web page's `shellview` does the same.
    private(set) var scrollback: String?
    private var loadingScrollback = false
    /// The option just tapped, so the buttons stand down until the screen moves on — a second tap
    /// while the first is on its way would type a digit into whatever comes next.
    private(set) var chosenOption: String?

    /// True while a view is showing this card; the poll runs and the stream subscribes only then.
    private(set) var active = false
    private var pollTask: Task<Void, Never>?
    private var fetching = false
    private var etag: String?
    private var anchor: Double?
    private var session = ""
    private var saveTask: Task<Void, Never>?
    /// Markdown parsed once per message text. Not observed: filling it from a row's body must not
    /// count as a change to the store (that would redraw the list from inside its own redraw).
    @ObservationIgnored private var markdown: [String: AttributedString] = [:]

    init(board: BoardStore, termId: String) {
        self.board = board
        self.termId = termId
        self.uuid = UUID(uuidString: termId)
        draft = Drafts.load(machineId: board.machineId, cardId: termId)
        if let cached = ChatCache.load(machineId: board.machineId, cardId: termId) {
            messages = cached.messages
            info = cached.info
            session = cached.session
            more = cached.more
            fromCache = true
            // What the cache says was running may have finished long ago; the first answer says.
            if var i = info { i.options = []; i.pendingTool = nil; i.status = nil; info = i }
        }
    }

    // MARK: - Lifecycle

    func open() {
        guard !active else { return }
        active = true
        board.chatOpened(termId)
        board.notifier?.visibleCard = CardRef(machineId: board.machineId, cardId: termId)
        pollTask = Task { await pollLoop() }
    }

    func close() {
        active = false
        pollTask?.cancel()
        pollTask = nil
        board.chatClosed(termId)
        if board.notifier?.visibleCard == CardRef(machineId: board.machineId, cardId: termId) {
            board.notifier?.visibleCard = nil
        }
        saveNow()
    }

    /// A doorbell said this card's transcript moved (or the route was re-won): fetch now, without
    /// waiting for the poll's timeout. Coalesced with an in-flight fetch.
    func refresh() {
        Task { await fetchOnce(wait: nil) }
    }

    // MARK: - Rows for the list

    var rows: [Row] {
        var seen = Set<String>()
        var out: [Row] = []
        out.reserveCapacity(messages.count)
        for m in messages {
            var key = m.at.map { "@\($0)" } ?? "\(m.kind)|\(m.tool ?? "")|\(m.ts ?? "")|\(m.text.prefix(40))"
            // Without positions (an older FleetView) two messages can look alike; keep both.
            var n = 1
            while seen.contains(key) { n += 1; key += "#\(n)" }
            seen.insert(key)
            out.append(Row(id: key, msg: m))
        }
        return out
    }

    /// The message text as Markdown, parsed once per text.
    func rendered(_ m: ConvMsg) -> AttributedString {
        if let r = markdown[m.text] { return r }
        let r = MessageRow.markdown(m.text)
        if markdown.count > 600 { markdown.removeAll(keepingCapacity: true) }
        markdown[m.text] = r
        return r
    }

    // MARK: - Fetching

    private func pollLoop() async {
        while active, !Task.isCancelled {
            // A tag is what makes the server hold the answer (wait= only applies with
            // If-None-Match), so the first fetch is a plain GET and every later one long-polls.
            let ok = await fetchOnce(wait: etag == nil ? nil : 25)
            if !active || Task.isCancelled { return }
            if !ok {
                // No route (the board is racing) or a failed answer: try again soon, but not in a
                // tight loop — the board's own reconnect is what brings the route back.
                try? await Task.sleep(for: .seconds(board.route == nil ? 1 : 2))
            }
        }
    }

    @discardableResult
    private func fetchOnce(wait: Int?) async -> Bool {
        guard active, !fetching, let api = board.api(), let uuid else { return false }
        fetching = true
        defer { fetching = false }
        do {
            let result = try await api.conversation(id: uuid, limit: messages.isEmpty ? 40 : 150,
                                                    after: fetchAnchor, session: session.isEmpty ? nil : session,
                                                    slim: true, etag: etag, wait: wait)
            if Task.isCancelled { return true }
            switch result {
            case .result(let r, let tag):
                etag = tag
                merge(r)
                loadError = nil
                fromCache = false
                if info?.shell == true { await loadScrollback() }
                return true
            case .prompts:
                return true
            case .notModified:
                fromCache = false
                // A shell's scrollback changes without the conversation's ETag moving.
                if info?.shell == true { await loadScrollback() }
                return true
            }
        } catch APIClient.Failure.unauthorized {
            board.noteUnauthorized()
        } catch {
            if active { loadError = Friendly.text(error) }
        }
        return false
    }

    /// Where the next answer should start: the server's anchor when it is still on screen, else the
    /// page's own guess (the first still-pending tool call, or the last message).
    private var fetchAnchor: Double? {
        if messages.isEmpty { return nil }
        if let a = info?.anchor, messages.contains(where: { $0.at == a }) { return a }
        return Self.computedAnchor(messages)
    }

    static func computedAnchor(_ msgs: [ConvMsg]) -> Double? {
        guard msgs.allSatisfy({ $0.at != nil }) else { return nil }
        var last: Double?
        var firstPending: Double?
        for m in msgs {
            if m.pending && firstPending == nil { firstPending = m.at }
            if !m.queued { last = m.at }
        }
        guard let last else { return nil }
        return firstPending.map { min($0, last) } ?? last
    }

    private func merge(_ r: ConvResult) {
        let msgs = r.messages
        if r.info.options != info?.options { chosenOption = nil }
        info = r.info
        anchor = r.info.anchor
        if r.info.shell != true { scrollback = nil }
        if r.info.reset == true { messages = [] }
        let src = r.info.session ?? ""
        if src != session {
            messages = []
            session = src
        }
        defer { scheduleSave() }
        // No positions (an older FleetView): the window is all there is — replace, like the page.
        guard !msgs.isEmpty, msgs.allSatisfy({ $0.at != nil }) else {
            messages = msgs
            more = r.info.more ?? false
            return
        }
        let from = msgs[0].at!
        let prevLast = messages.last?.at
        // What slid out of the window stays — except running: nothing that old still is.
        let kept = messages.filter { ($0.at ?? .infinity) < from }.map { m in
            var m = m
            if m.pending { m.pending = false }
            return m
        }
        if kept.isEmpty { more = r.info.more ?? false }
        let next = kept + msgs
        // Assign only on a real change: a long poll that answers with the same window would
        // otherwise redraw every visible row for nothing.
        if next != messages { messages = next }
        if messages.count > 2000 {
            messages = Array(messages.suffix(2000))
            more = true
        }
        // The window jumped clean past what was on screen (a phone asleep, a line down): fetch
        // what lies between, or the list would read on across a silent gap.
        if let prevLast, !kept.isEmpty, prevLast < from { fillGap(after: prevLast, before: from) }
        hideRewound()
        reconcileOutgoing()
    }

    private func fillGap(after: Double, before: Double) {
        Task {
            var from = before
            for _ in 0..<20 {
                guard active, let api = board.api(), let uuid else { return }
                guard case .result(let r, _) = try? await api.conversation(id: uuid, limit: 150, before: from, slim: true)
                else { return }
                let page = r.messages.filter { ($0.at ?? 0) > after && ($0.at ?? 0) < from }
                guard let i = messages.firstIndex(where: { ($0.at ?? 0) >= from }), !page.isEmpty else { return }
                messages.insert(contentsOf: page, at: i)
                from = page[0].at ?? from
                if r.messages.count > page.count || r.info.more != true { break }
            }
        }
    }

    /// Scrolled up to the oldest message: the page before it.
    func loadOlder() {
        guard active, !loadingOlder, more, let first = messages.first?.at, let api = board.api(), let uuid else { return }
        loadingOlder = true
        Task {
            defer { loadingOlder = false }
            do {
                let result = try await api.conversation(id: uuid, limit: 100, before: first, slim: true)
                if case .result(let r, _) = result {
                    let page = r.messages.filter { ($0.at ?? .infinity) < first }
                    messages = page + messages
                    more = !page.isEmpty && (r.info.more ?? false)
                }
            } catch {
                if active { loadError = Friendly.text(error) }
            }
        }
    }

    /// The card's screen and scrollback as text (`GET /capture`) — what the chat shows for a
    /// plain shell, which has no transcript. Refreshed on every poll answer, since a shell's
    /// output does not move the conversation's ETag.
    private func loadScrollback() async {
        guard active, !loadingScrollback, let api = board.api(), let uuid else { return }
        loadingScrollback = true
        defer { loadingScrollback = false }
        do {
            let text = try await api.capture(id: uuid, lines: 1500)
            if text != scrollback { scrollback = text }
        } catch {
            if active { loadError = Friendly.text(error) }
        }
    }

    // MARK: - The cache

    /// Debounced: a run streams a message every second or so, and the file only has to be right
    /// when the chat is next opened.
    private func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task {
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            saveNow()
        }
    }

    private func saveNow() {
        saveTask?.cancel()
        saveTask = nil
        guard !messages.isEmpty else { return }
        let tail = Array(messages.suffix(ChatCache.keepMessages))
        ChatCache.save(ChatCache.Entry(at: Date(), session: session,
                                       more: more || tail.count < messages.count,
                                       info: info, messages: tail),
                       machineId: board.machineId, cardId: termId)
    }

    // MARK: - Tool calls, images

    /// A tool row's body, once fetched whole (`slim=1` left it out): the page of one just before
    /// its position, where the full message is found by its `at`.
    func body(for m: ConvMsg) -> ConvMsg {
        guard let at = m.at, let b = bodies[at] else { return m }
        var full = m
        full.detail = b.detail ?? full.detail
        full.output = b.output ?? full.output
        full.edits = b.edits ?? full.edits
        full.patch = b.patch ?? full.patch
        full.images = b.images ?? full.images
        full.lazy = false
        return full
    }

    func expand(_ m: ConvMsg) {
        guard let at = m.at else { return }
        expanded.insert(at)
        guard bodies[at] == nil, !expanding.contains(at), let api = board.api(), let uuid else { return }
        expanding.insert(at)
        Task {
            defer { expanding.remove(at) }
            do {
                let result = try await api.conversation(id: uuid, limit: 1, before: at + 0.0005)
                if case .result(let r, _) = result, let full = r.messages.first(where: { $0.at == at }) {
                    bodies[at] = full
                }
            } catch {}
        }
    }

    func collapse(_ m: ConvMsg) {
        if let at = m.at { expanded.remove(at) }
    }

    func isExpanded(_ m: ConvMsg) -> Bool { m.at.map { expanded.contains($0) } ?? false }

    func isExpanding(_ m: ConvMsg) -> Bool { m.at.map { expanding.contains($0) } ?? false }

    func image(for im: ConvImage) -> UIImage? { imageCache[Self.imageKey(im)] }

    func loadImage(_ im: ConvImage) {
        let key = Self.imageKey(im)
        guard imageCache[key] == nil, let api = board.api(), let uuid else { return }
        Task {
            do {
                let img = try await api.conversationImage(id: uuid, at: Int(im.at), n: im.n)
                // Decoded off the main thread and drawn once at screen size: a 12 MP screenshot
                // decoded lazily on first draw stalls the scroll it appears in.
                let ui = await Task.detached(priority: .userInitiated) {
                    UIImage(data: img.data)?.preparingForDisplay()
                }.value
                if let ui { imageCache[key] = ui }
            } catch {}
        }
    }

    private static func imageKey(_ im: ConvImage) -> String { "\(im.at):\(im.n)" }

    // MARK: - Prompts / rewind

    func loadPrompts() {
        guard let api = board.api(), let uuid else { return }
        Task {
            if case .prompts(let p, _) = try? await api.conversation(id: uuid, prompts: true) {
                prompts = p.prompts
                if session.isEmpty { session = p.session }
            }
        }
    }

    /// Rewind the conversation to before the prompt at `at`, through the agent's own Esc Esc.
    /// Only an idle agent can be rewound; the reply says when it cannot (`busy`, `notIdle`, …).
    func rewind(text: String, at: Double) async -> RewindReply? {
        guard let api = board.api(), let uuid else { return nil }
        // Which of the prompts with this text, counted back from the latest — the way Rewind counts.
        var nth = 0
        for m in messages.reversed() {
            if m.role == "user", m.kind == "text", !m.queued, !m.sub, Self.squeeze(m.text) == Self.squeeze(text) { nth += 1 }
            if m.at == at { break }
        }
        do {
            let reply = try await api.rewind(id: uuid, text: text, nth: max(1, nth))
            if reply.ok {
                draft = text
                Self.noteRewound(session: session, from: at, to: messages.last?.at ?? at)
                hideRewound()
                refresh()
            }
            return reply
        } catch {
            return RewindReply(ok: false, error: Friendly.text(error))
        }
    }

    /// What a rewind took back stays in the transcript file (Claude keeps the old branch), so the
    /// next polls bring it again — hidden by position, per session, kept on the device.
    private func hideRewound() {
        guard let ranges = Self.rewoundRanges()[session], !ranges.isEmpty else { return }
        let kept = messages.filter { m in
            guard let at = m.at else { return true }
            return !ranges.contains { at >= $0.0 && at <= $0.1 }
        }
        if kept.count != messages.count { messages = kept }
    }

    private static func rewoundStoreKey() -> String { "fv_rewound" }

    private static func rewoundRanges() -> [String: [(Double, Double)]] {
        guard let data = UserDefaults.standard.data(forKey: rewoundStoreKey()),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: [[Double]]] else { return [:] }
        var out: [String: [(Double, Double)]] = [:]
        for (k, v) in obj { out[k] = v.compactMap { $0.count == 2 ? ($0[0], $0[1]) : nil } }
        return out
    }

    private static func noteRewound(session: String, from: Double, to: Double) {
        guard !session.isEmpty else { return }
        var all = rewoundRanges()
        let list = (all[session] ?? []) + [(from, max(from, to))]
        all[session] = Array(list.suffix(20))
        if let data = try? JSONSerialization.data(withJSONObject: all.mapValues { $0.map { [$0.0, $0.1] } }) {
            UserDefaults.standard.set(data, forKey: rewoundStoreKey())
        }
    }

    private static func squeeze(_ s: String) -> String {
        String(s.filter { $0 != " " && $0 != "│" })
    }

    // MARK: - Sending

    private static let retryDelays: [Double] = [1.5, 3, 6, 10]
    /// Inside the Mac's 10-minute nonce window, with room for a slow last answer.
    private static let retryWindow: TimeInterval = 8 * 60

    /// Send a prompt: `wait=1` so the answer says how far it got (typed / submitted / stuck), and a
    /// `nonce` so a retry across a reconnect answers with the first try's outcome instead of typing
    /// twice. An empty composer while the agent works means Stop instead (the web's rule: a typed
    /// message always sends, never interrupts).
    func send(_ text: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { stop(); return }
        // The same words again replace the copy that failed rather than standing beside it.
        if let i = outgoing.firstIndex(where: { $0.state == .failed && Self.squeeze($0.text) == Self.squeeze(t) }) {
            outgoing.remove(at: i)
        }
        let o = Outgoing(text: t, nonce: UUID().uuidString, after: messages.last?.at,
                         state: board.route == nil ? .queued : .sending)
        outgoing.append(o)
        draft = ""
        Haptics.tap()
        startDelivery(o.id)
        // The hook is a beat behind; ask for the transcript soon so the send shows up.
        Task {
            try? await Task.sleep(for: .milliseconds(400))
            await fetchOnce(wait: nil)
        }
    }

    private func startDelivery(_ id: String) {
        deliveries[id]?.cancel()
        // Not removed when it ends: a retry replaces the entry, and an ending task clearing it
        // would clear the retry's. A handful of finished tasks per chat cost nothing.
        deliveries[id] = Task { [weak self] in await self?.deliver(id) }
    }

    private func deliver(_ id: String) async {
        guard let o = outgoing.first(where: { $0.id == id }), let uuid else { return }
        var tries = 0
        while !Task.isCancelled {
            guard let api = board.api() else {
                // Offline: hold it. Nothing has been sent yet (or what was sent is still inside
                // the nonce window), so waiting is safe; the board brings the route back.
                update(id) { $0.state = .queued }
                try? await Task.sleep(for: .seconds(1))
                continue
            }
            if let first = current(id)?.firstAttempt, Date().timeIntervalSince(first) > Self.retryWindow {
                // Past the window a retry could type it twice; hand the words back instead.
                update(id) { $0.state = .failed }
                if draft.isEmpty { draft = o.text }
                Haptics.error()
                return
            }
            tries += 1
            update(id) {
                $0.tries = tries
                $0.state = tries > 1 ? .retry : .sending
                if $0.firstAttempt == nil { $0.firstAttempt = Date() }
            }
            do {
                let reply = try await api.type(id: uuid, text: o.text, enter: true, wait: true, nonce: o.nonce)
                if Task.isCancelled { return }
                if !reply.ok { update(id) { $0.state = .failed }; Haptics.error(); return }
                // A missing `submit` from an older FleetView means "handed over", as far as it can say.
                update(id) { $0.state = reply.submit == .stuck ? .stuck : .sent }
                if reply.submit == .stuck { Haptics.warning() }
                return
            } catch APIClient.Failure.unauthorized {
                board.noteUnauthorized()
                update(id) { $0.state = .failed }
                return
            } catch {
                if Task.isCancelled { return }
                if tries > Self.retryDelays.count {
                    // Still unanswered after every retry: if the route is gone it is the network,
                    // and the send waits for it (above); otherwise the Mac itself keeps refusing.
                    if board.route == nil { tries = 0; continue }
                    update(id) { $0.state = .failed }
                    if draft.isEmpty { draft = o.text }   // a failed send puts its words back in the box
                    Haptics.error()
                    return
                }
                try? await Task.sleep(for: .seconds(Self.retryDelays[tries - 1]))
            }
        }
    }

    /// "stuck" — typed but never submitted: press Enter for it.
    func pressEnter(_ o: Outgoing) {
        guard let uuid else { return }
        update(o.id) { $0.state = .sent }
        Task {
            _ = try? await board.api()?.key(id: uuid, "Enter")
            await fetchOnce(wait: nil)
        }
    }

    func retry(_ o: Outgoing) {
        update(o.id) { $0.state = .sending; $0.tries = 0; $0.firstAttempt = nil }
        startDelivery(o.id)
    }

    /// Take back a send that has not gone yet (queued) or that failed. One already on its way
    /// cannot be recalled — the Mac may be typing it.
    func cancel(_ o: Outgoing) {
        guard let now = current(o.id), now.canCancel else { return }
        deliveries[o.id]?.cancel()
        deliveries[o.id] = nil
        outgoing.removeAll { $0.id == o.id }
        if draft.isEmpty { draft = o.text }
    }

    private func current(_ id: String) -> Outgoing? { outgoing.first { $0.id == id } }

    private func update(_ id: String, _ change: (inout Outgoing) -> Void) {
        guard let i = outgoing.firstIndex(where: { $0.id == id }) else { return }
        var o = outgoing[i]
        change(&o)
        if o != outgoing[i] { outgoing[i] = o }
    }

    /// A send that reached the transcript gives way to the real message, matched only against
    /// messages newer than the conversation was when it was sent.
    private func reconcileOutgoing() {
        let before = outgoing.count
        let remaining = outgoing.filter { o in
            guard o.state == .sent || o.state == .stuck, let after = o.after else { return true }
            return !messages.contains { m in
                m.role == "user" && m.kind == "text" && !m.queued && !m.sub
                    && (m.at ?? 0) > after && Self.squeeze(m.text) == Self.squeeze(o.text)
            }
        }
        if remaining.count != before { outgoing = remaining }
    }

    /// Stop the current run: one Escape, as the web's Stop button sends.
    func stop() {
        guard let uuid else { return }
        Haptics.tap()
        Task { _ = try? await board.api()?.key(id: uuid, "Escape") }
    }

    /// One of the agent's on-screen options ("1. Yes"): typed and submitted, no wait — the next
    /// poll brings the answer.
    func choose(_ option: ConvOption) {
        guard let uuid, chosenOption == nil else { return }
        chosenOption = option.n
        Haptics.success()
        Task {
            do {
                _ = try await board.api()?.type(id: uuid, text: option.n, enter: true)
            } catch {
                chosenOption = nil
                loadError = Friendly.text(error)
                Haptics.error()
                return
            }
            try? await Task.sleep(for: .milliseconds(700))
            await fetchOnce(wait: nil)
            // The screen may take a moment to move on; give the buttons back if it never does.
            try? await Task.sleep(for: .seconds(6))
            if chosenOption == option.n { chosenOption = nil }
        }
    }

    // MARK: - Attachments

    /// Upload bytes to the Mac (`POST /upload`) and hand back the absolute path, for the composer
    /// to insert where the cursor is.
    func upload(name: String?, _ data: Data) async throws -> UploadReply {
        guard let api = board.api() else { throw URLError(.notConnectedToInternet) }
        return try await api.upload(name: name, data)
    }

    // MARK: - The cut-off prompt

    /// The prompt an Escape cut off, as `/state` carries it on the card — offered back once.
    var cut: String? {
        guard dismissedCut == nil else { return nil }
        return board.snapshot?.terminals.first { $0.id == termId }?.cut
    }

    func putBackCut() {
        guard let cut, draft.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        draft = cut
        dismissedCut = cut
    }

    func dismissCut() {
        if let c = board.snapshot?.terminals.first(where: { $0.id == termId })?.cut { dismissedCut = c }
    }

    // MARK: - Convenience for the views

    /// The board's status is the fresher of the two (it moves with the doorbell); the chat's
    /// `info.status` is as old as the last conversation answer.
    var status: String? { board.snapshot?.terminals.first { $0.id == termId }?.status ?? info?.status }
    var working: Bool { status == "working" }
    var options: [ConvOption] { info?.options ?? [] }
    var pendingTool: String? { info?.pendingTool }
    var pendingText: String? { info?.pendingText }
    var question: String? { info?.question }
    var shell: Bool { info?.shell == true }
}
