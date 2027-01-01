import FleetViewClient
import Foundation

/// The last messages of the cards opened recently, on disk, so a chat opens on what it showed last
/// time — instantly, and with no network at all — and the poll then brings only what is new (the
/// cached window is "what is on screen", so the first fetch is the incremental `after=` one, not a
/// fresh page). The design doc's "last ~200 messages of the last ~20 opened cards".
///
/// In Caches: the system may clear it, and nothing is lost when it does but the instant open.
enum ChatCache {
    struct Entry: Codable, Sendable {
        let at: Date
        let session: String
        let more: Bool
        let info: ConvInfo?
        let messages: [ConvMsg]
    }

    static let keepMessages = 200
    static let keepCards = 24

    private static func dir(_ machineId: String) -> URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("chats", isDirectory: true)
            .appendingPathComponent(machineId, isDirectory: true)
    }

    private static func file(_ machineId: String, _ cardId: String) -> URL {
        dir(machineId).appendingPathComponent("\(cardId).json")
    }

    static func load(machineId: String, cardId: String) -> Entry? {
        guard let data = try? Data(contentsOf: file(machineId, cardId)) else { return nil }
        return try? JSONDecoder.fleet.decode(Entry.self, from: data)
    }

    /// Written off the main actor: a 200-message transcript encodes to a few hundred KB, which is
    /// a dropped frame or two if done where the chat is scrolling.
    static func save(_ entry: Entry, machineId: String, cardId: String) {
        let url = file(machineId, cardId)
        let folder = dir(machineId)
        Task.detached(priority: .utility) {
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            guard let data = try? JSONEncoder.fleet.encode(entry) else { return }
            try? data.write(to: url, options: .atomic)
            prune(folder)
        }
    }

    static func removeAll(machineId: String) {
        try? FileManager.default.removeItem(at: dir(machineId))
    }

    /// Keep the most recently written `keepCards` files.
    private static func prune(_ folder: URL) {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey]),
              files.count > keepCards else { return }
        let dated = files.map { url -> (URL, Date) in
            let d = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return (url, d)
        }.sorted { $0.1 > $1.1 }
        for (url, _) in dated.dropFirst(keepCards) { try? fm.removeItem(at: url) }
    }
}

/// What was being typed into each card's composer, kept across launches: a long prompt half-written
/// on the train should not die because iOS reclaimed the app while the phone was in a pocket.
enum Drafts {
    private static func key(_ machineId: String, _ cardId: String) -> String { "fv.draft.\(machineId).\(cardId)" }

    static func load(machineId: String, cardId: String) -> String {
        UserDefaults.standard.string(forKey: key(machineId, cardId)) ?? ""
    }

    static func save(_ text: String, machineId: String, cardId: String) {
        let k = key(machineId, cardId)
        if text.isEmpty { UserDefaults.standard.removeObject(forKey: k) }
        else { UserDefaults.standard.set(text, forKey: k) }
    }
}
