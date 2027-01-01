import FleetViewClient
import Foundation
import Observation
import UserNotifications

/// Local notifications and the attention list behind the Inbox tab.
///
/// Push needs a paid account (docs/design/2026-12-25-ios-client.md, "Without a paid developer
/// account"), so attention reaches this store two ways and is told once:
/// - the stream's `attn` doorbell, while the socket is up (foreground and the ~30 s after);
/// - a diff of each fresh `/state` against the statuses last seen (`BoardStore.noteStatuses`) —
///   which is what catches everything that happened while the app was away, on return or in a
///   background refresh, and whatever the socket missed while it was reconnecting.
/// The two overlap by design; `record` drops a repeat of the same card and reason within a couple of
/// minutes, so each transition is told once whichever way it came in.
///
/// A needs-you notification carries the agent's options as actions (long-press the banner, tap
/// "1. Yes") when they could be fetched in time; answering needs Face ID, because a locked phone on
/// a desk must not be able to approve a command. A tap opens the card, through
/// `fleetview://card?m=<machineId>&id=<cardId>`.
@MainActor @Observable
final class Notifier {
    struct Entry: Identifiable, Codable, Equatable {
        let id: String                  // machineId + cardId + attn + at
        let machineId: String
        let cardId: String
        let attn: StreamEvent.Attention
        let name: String
        let prompt: String
        let at: Date
        var seen: Bool
    }

    private(set) var entries: [Entry] = []
    /// The settings toggle; the system permission is asked once, on first use.
    var enabled: Bool {
        didSet { UserDefaults.standard.set(enabled, forKey: Self.enabledKey) }
    }
    /// The card on screen right now. What happens to it is in front of the person already — no
    /// banner, and its Inbox entry arrives read.
    var visibleCard: CardRef?

    var appActive = false
    private let center = UNUserNotificationCenter.current()
    /// Stands between UNUserNotificationCenter and this store (the center keeps its delegate).
    let delegate = NotificationDelegate()
    /// Set by the app: where a notification tap (or a fleetview://card link) should go.
    var onOpenCard: ((String, String) -> Void)?
    /// Set by the app: the agent's current options for a card, to put on its notification.
    var optionsProvider: (@MainActor @Sendable (String, String) async -> [ConvOption])?
    /// Set by the app: type option `n` into the card (a notification action).
    var onAnswer: ((String, String, String) async -> Bool)?
    /// Needs-you counts per Mac, summed into the app icon's badge.
    private var needs: [String: Int] = [:]
    private var categories: [String: UNNotificationCategory] = [:]

    private static let enabledKey = "fv.notificationsEnabled"
    private static let fileName = "attention.json"
    /// A repeat of the same card and reason inside this is the same event arriving the other way.
    private static let dedupeWindow: TimeInterval = 150

    init() {
        enabled = UserDefaults.standard.object(forKey: Self.enabledKey) as? Bool ?? true
        delegate.owner = self
        center.delegate = delegate
        load()
    }

    /// Ask once; the Settings toggle controls scheduling, this controls the system prompt.
    func requestAuthorization() {
        center.requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
    }

    // MARK: - Events

    /// How an entry should be told, beyond landing in the Inbox.
    enum Delivery {
        /// A banner now (the live doorbell, a background refresh).
        case banner
        /// Only the Inbox — the caller shows it some other way (the board's "while you were away").
        case quiet
    }

    /// An `attn` doorbell event.
    func attn(_ event: StreamEvent, machineId: String) {
        guard let id = event.id, let attn = event.attn else { return }
        record(machineId: machineId, cardId: id, attn: attn, name: event.name ?? id,
               prompt: event.prompt ?? "", delivery: .banner)
    }

    /// One transition, from the doorbell or a `/state` diff. Returns the entry when it is new.
    @discardableResult
    func record(machineId: String, cardId: String, attn: StreamEvent.Attention, name: String,
                prompt: String, delivery: Delivery) -> Entry? {
        let now = Date()
        if entries.contains(where: { $0.machineId == machineId && $0.cardId == cardId && $0.attn == attn
            && now.timeIntervalSince($0.at) < Self.dedupeWindow }) { return nil }
        let onScreen = appActive && visibleCard == CardRef(machineId: machineId, cardId: cardId)
        let entry = Entry(id: machineId + ":" + cardId + ":" + attn.rawValue + ":" + String(Int(now.timeIntervalSince1970 * 1000)),
                          machineId: machineId, cardId: cardId, attn: attn,
                          name: name, prompt: prompt, at: now, seen: onScreen)
        entries.append(entry)
        if entries.count > 300 { entries = Array(entries.suffix(300)) }
        save()
        if attn == .needsYou, appActive, !onScreen { Haptics.warning() }
        guard enabled, !onScreen, delivery == .banner else { return entry }
        post(entry)
        return entry
    }

    /// Several transitions found at once in the background: one banner each up to a few, then
    /// one that counts the rest — ten banners for ten finished cards is noise, not news.
    func postSummary(_ list: [Entry]) {
        guard enabled, !list.isEmpty else { return }
        for e in list.prefix(3) { post(e) }
        let rest = list.dropFirst(3)
        guard !rest.isEmpty else { return }
        let content = UNMutableNotificationContent()
        content.title = "\(rest.count) more card\(rest.count == 1 ? "" : "s") changed"
        content.body = Self.tally(Array(rest))
        content.sound = nil
        content.threadIdentifier = rest.first?.machineId ?? "fleetview"
        center.add(UNNotificationRequest(identifier: "fv.summary.\(UUID().uuidString)", content: content, trigger: nil))
    }

    /// "2 finished · 1 needs you".
    static func tally(_ list: [Entry]) -> String {
        let order: [StreamEvent.Attention] = [.needsYou, .finished, .exited]
        return order.compactMap { a in
            let n = list.filter { $0.attn == a }.count
            return n > 0 ? "\(n) \(label(a))" : nil
        }.joined(separator: " · ")
    }

    private func post(_ entry: Entry) {
        let content = UNMutableNotificationContent()
        content.title = entry.name
        content.body = Self.body(attn: entry.attn, prompt: entry.prompt)
        // Plain sound and level: critical and time-sensitive both need entitlements a free
        // provisioning profile does not carry.
        content.sound = .default
        content.threadIdentifier = entry.machineId + ":" + entry.cardId
        content.userInfo = ["m": entry.machineId, "card": entry.cardId]
        content.relevanceScore = entry.attn == .needsYou ? 1 : 0.4
        guard entry.attn == .needsYou, let provider = optionsProvider else {
            center.add(UNNotificationRequest(identifier: entry.id, content: content, trigger: nil))
            return
        }
        // Fetch the options first (a second or two at most), so the banner can be answered.
        Task {
            let options = await withTaskGroup(of: [ConvOption]?.self) { group in
                group.addTask { await provider(entry.machineId, entry.cardId) }
                group.addTask { try? await Task.sleep(for: .seconds(4)); return nil }
                let first = await group.next() ?? nil
                group.cancelAll()
                return first ?? []
            }
            if !options.isEmpty {
                content.categoryIdentifier = self.category(for: options)
            }
            try? await center.add(UNNotificationRequest(identifier: entry.id, content: content, trigger: nil))
        }
    }

    /// A category per distinct set of options (they are few: Yes / Yes, always / No, mostly).
    private func category(for options: [ConvOption]) -> String {
        let key = options.prefix(4).map { "\($0.n)=\($0.label)" }.joined(separator: "|")
        let id = "fv.ask." + String(UInt(bitPattern: key.hashValue), radix: 36)
        if categories[id] == nil {
            let actions = options.prefix(4).map { o in
                UNNotificationAction(identifier: "opt." + o.n, title: "\(o.n). \(o.label)",
                                     options: [.authenticationRequired])
            }
            categories[id] = UNNotificationCategory(identifier: id, actions: Array(actions), intentIdentifiers: [],
                                                    options: [])
            if categories.count > 40 { categories = categories.filter { $0.key == id } }
            center.setNotificationCategories(Set(categories.values))
        }
        return id
    }

    func becameActive() { appActive = true }

    func wentToBackground() { appActive = false }

    // MARK: - Badge

    /// The app icon's badge: cards that need you, over every paired Mac.
    func setNeeds(_ n: Int, machineId: String) {
        guard needs[machineId] != n else { return }
        needs[machineId] = n
        center.setBadgeCount(needs.values.reduce(0, +))
    }

    func forget(machineId: String) {
        needs[machineId] = nil
        entries.removeAll { $0.machineId == machineId }
        save()
        center.setBadgeCount(needs.values.reduce(0, +))
    }

    // MARK: - Inbox

    func entries(for machineId: String) -> [Entry] {
        entries.filter { $0.machineId == machineId }.reversed()
    }

    func unseenCount(for machineId: String) -> Int {
        entries.filter { $0.machineId == machineId && !$0.seen }.count
    }

    func markSeen(_ machineId: String) {
        var changed = false
        for i in entries.indices where entries[i].machineId == machineId && !entries[i].seen {
            entries[i].seen = true
            changed = true
        }
        if changed { save() }
    }

    /// Opening a card reads what the Inbox had about it, and clears its banners.
    func markSeen(machineId: String, cardId: String) {
        var changed = false
        var ids: [String] = []
        for i in entries.indices where entries[i].machineId == machineId && entries[i].cardId == cardId {
            ids.append(entries[i].id)
            if !entries[i].seen { entries[i].seen = true; changed = true }
        }
        if changed { save() }
        if !ids.isEmpty { center.removeDeliveredNotifications(withIdentifiers: ids) }
    }

    func remove(_ entry: Entry) {
        entries.removeAll { $0.id == entry.id }
        save()
    }

    func clear(_ machineId: String) {
        entries.removeAll { $0.machineId == machineId }
        save()
        center.removeAllDeliveredNotifications()
    }

    static func label(_ a: StreamEvent.Attention) -> String {
        switch a {
        case .needsYou: return "needs you"
        case .finished: return "finished"
        case .exited: return "exited"
        }
    }

    private static func body(attn: StreamEvent.Attention, prompt: String) -> String {
        let what = label(attn).prefix(1).uppercased() + label(attn).dropFirst()
        return prompt.isEmpty ? what : what + " — " + prompt
    }

    // MARK: - Actions

    fileprivate func handleAction(_ action: String, machineId: String, cardId: String) async {
        if action == UNNotificationDefaultActionIdentifier {
            onOpenCard?(machineId, cardId)
            return
        }
        guard action.hasPrefix("opt."), let onAnswer else { return }
        let n = String(action.dropFirst(4))
        let ok = await onAnswer(machineId, cardId, n)
        markSeen(machineId: machineId, cardId: cardId)
        if !ok {
            // Said out loud: a silent failure here reads as "approved" to someone who then walks away.
            let content = UNMutableNotificationContent()
            content.title = "Couldn't answer"
            content.body = "The Mac couldn't be reached. Open the card to answer."
            content.userInfo = ["m": machineId, "card": cardId]
            try? await center.add(UNNotificationRequest(identifier: "fv.fail.\(UUID().uuidString)", content: content, trigger: nil))
        }
    }

    // MARK: - Persistence

    private func file() -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(Self.fileName)
    }

    private func load() {
        guard let data = try? Data(contentsOf: file()),
              let list = try? JSONDecoder.fleet.decode([Entry].self, from: data) else { return }
        // Unread is unread: entries that arrived while the app was not running stay unseen.
        entries = list
    }

    private func save() {
        do {
            try FileManager.default.createDirectory(at: file().deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder.fleet.encode(entries).write(to: file(), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } catch {
            print("FleetView: saving attention.json failed: \(error)")
        }
    }
}

/// `UNUserNotificationCenter`'s delegate, kept separate because the center calls it off the main
/// actor. `willPresent` is what makes a notification show while the app is in front.
final class NotificationDelegate: NSObject, UNUserNotificationCenterDelegate, @unchecked Sendable {
    weak var owner: Notifier?

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list, .sound])
    }

    /// The async form, so an answer action can finish its request before iOS takes the process
    /// back (it waits for this to return).
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            didReceive response: UNNotificationResponse) async {
        // Pull the Sendable strings out before crossing to the main actor.
        let info = response.notification.request.content.userInfo
        let action = response.actionIdentifier
        guard let m = info["m"] as? String, let card = info["card"] as? String else { return }
        await owner?.handleAction(action, machineId: m, cardId: card)
    }
}
