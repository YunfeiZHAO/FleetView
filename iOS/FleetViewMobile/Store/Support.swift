import FleetViewClient
import Foundation
import UIKit

/// The small things every screen needs and none should re-invent: what an error means in words,
/// a haptic at the moments the phone should feel different, and formatters that are built once.

/// An error as a sentence a person can act on. Every screen used to print `String(describing:)`
/// of whatever came back — `http(502, "<html>…")`, `Error Domain=NSURLErrorDomain Code=-1004 …` —
/// which tells the developer a lot and the person holding the phone nothing.
enum Friendly {
    static func text(_ error: Error) -> String {
        if let f = error as? APIClient.Failure {
            switch f {
            case .unauthorized:
                return "This iPhone isn't paired with the Mac any more. Pair it again in Settings."
            case .http(0, _):
                return "Not connected to the Mac right now."
            case .http(404, _):
                return "The Mac doesn't know that any more — it may have been removed there."
            case .http(409, let body):
                return clip(serverError(body) ?? "The Mac refused: it changed meanwhile.")
            case .http(let code, let body) where (500..<600).contains(code):
                return clip(serverError(body) ?? "The Mac hit an error (\(code)).")
            case .http(let code, let body):
                return clip(serverError(body) ?? "The Mac said no (\(code)).")
            case .decoding:
                return "The Mac answered in a way this app doesn't understand — update FleetView on one of them."
            case .pairing(let why, _):
                return "Pairing refused (\(why.rawValue))."
            case .saveConflict:
                return "The file changed on the Mac since you opened it."
            }
        }
        if let u = error as? URLError {
            switch u.code {
            case .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed:
                return "No network. It will go through when the phone is back online."
            case .timedOut:
                return "The Mac took too long to answer."
            case .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed:
                return "Can't reach the Mac from this network."
            case .cancelled:
                return "Cancelled."
            default:
                return u.localizedDescription
            }
        }
        return clip(error.localizedDescription)
    }

    /// `{"error":"busy"}` and friends — what the server itself said, when it said it in JSON.
    private static func serverError(_ body: String) -> String? {
        struct E: Decodable { let error: String }
        guard let e = try? JSONDecoder().decode(E.self, from: Data(body.utf8)), !e.error.isEmpty else { return nil }
        return e.error
    }

    private static func clip(_ s: String) -> String { s.count > 160 ? String(s.prefix(160)) + "…" : s }
}

/// Haptics at the moments that matter: a send left the phone, an answer was chosen, something
/// needs you. Generators are cheap but not free — one of each, prepared on first use.
@MainActor
enum Haptics {
    private static let impact = UIImpactFeedbackGenerator(style: .light)
    private static let notify = UINotificationFeedbackGenerator()
    private static let select = UISelectionFeedbackGenerator()

    static func tap() { impact.impactOccurred() }
    static func selection() { select.selectionChanged() }
    static func success() { notify.notificationOccurred(.success) }
    static func warning() { notify.notificationOccurred(.warning) }
    static func error() { notify.notificationOccurred(.error) }
}

/// Date formatters are expensive to make (ICU loads a pattern per instance); the chat asked for two
/// new ones per message per redraw.
enum Formats {
    nonisolated(unsafe) static let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    nonisolated(unsafe) static let isoPlain = ISO8601DateFormatter()

    static func date(_ iso: String) -> Date? {
        Self.iso.date(from: iso) ?? isoPlain.date(from: iso)
    }

    /// "14:05" today, "Tue 14:05" this week, "3 Dec 14:05" before that.
    static func stamp(_ d: Date, now: Date = Date()) -> String {
        let cal = Calendar.current
        if cal.isDate(d, inSameDayAs: now) { return d.formatted(date: .omitted, time: .shortened) }
        if let week = cal.date(byAdding: .day, value: -6, to: now), d > week {
            return d.formatted(.dateTime.weekday(.abbreviated).hour().minute())
        }
        return d.formatted(.dateTime.day().month(.abbreviated).hour().minute())
    }
}
