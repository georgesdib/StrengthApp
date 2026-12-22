import Foundation

/// A destination inside the iPhone app, reached from a `strengthapp://` URL (a widget or watch
/// complication tap) or from a notification tap.
///
/// The type lives in `StrengthCore` so the widget and watch targets can build the same URLs the
/// app parses, instead of each spelling the scheme and host by hand. It is a plain value: parsing
/// never touches the network, the model, or navigation state. The app's `DeepLinkRouter` owns
/// pending-route storage and decides, at apply time, whether a target still exists.
///
/// Canonical URLs:
///
/// - `strengthapp://today` — the Today tab.
/// - `strengthapp://workout` — the active workout, or Today when none is running.
/// - `strengthapp://history` — the History list.
/// - `strengthapp://history/<sessionId>` — one session's detail.
/// - `strengthapp://history/<sessionId>/report` — that session with its coaching report open.
///
/// `reminder` is notification-only: a daily-reminder tap opens the active workout when one is
/// running and Today otherwise, which is deliberately not what the widget's `today` URL does, so
/// it has no URL of its own.
public enum AppRoute: Equatable, Hashable, Sendable {
    /// The Today tab, even when a workout is active.
    case today
    /// The daily reminder's target: the active workout if one exists, otherwise Today.
    case reminder
    /// The active workout / rest surface, falling back to Today when no workout is running.
    case workout
    /// The History list.
    case historyList
    /// One history session, optionally with its coaching report presented.
    case history(sessionID: String, report: Bool)

    /// The URL scheme registered in the app's `Info.plist`.
    public static let scheme = "strengthapp"

    /// The `userInfo` key carrying the route name in a notification's content.
    public static let notificationRouteKey = "strengthapp.route"
    /// The `userInfo` key carrying the history session id, when the route names one.
    public static let notificationSessionIDKey = "strengthapp.sessionId"

    // MARK: - URL form

    /// Parses a `strengthapp://` URL, returning `nil` for anything malformed.
    ///
    /// Scheme and host are case-insensitive and a single trailing slash is tolerated, as is the
    /// path-only spelling (`strengthapp:///today`). Everything else is strict: an unknown host,
    /// extra path components, a query or fragment, userinfo or a port, and an empty or
    /// whitespace-bearing session id are all rejected so a malformed link is ignored rather than
    /// landing somewhere unintended.
    public init?(url: URL) {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == Self.scheme,
              components.user == nil, components.password == nil, components.port == nil,
              components.query == nil, components.fragment == nil
        else { return nil }
        // `path` is percent-decoded, so an encoded slash in a session id becomes a real
        // separator here and the extra component is rejected below. An empty component
        // (`history//report`) is malformed, not a session named "report".
        guard !components.path.contains("//") else { return nil }
        var parts = components.path.split(separator: "/").map(String.init)
        let host = components.host?.lowercased() ?? ""
        let head: String
        if host.isEmpty {
            guard let first = parts.first else { return nil }
            head = first.lowercased()
            parts.removeFirst()
        } else {
            head = host
        }
        switch head {
        case "today":
            guard parts.isEmpty else { return nil }
            self = .today
        case "workout":
            guard parts.isEmpty else { return nil }
            self = .workout
        case "history":
            switch parts.count {
            case 0:
                self = .historyList
            case 1:
                guard Self.isValidSessionID(parts[0]) else { return nil }
                self = .history(sessionID: parts[0], report: false)
            case 2:
                guard Self.isValidSessionID(parts[0]),
                      parts[1].lowercased() == "report"
                else { return nil }
                self = .history(sessionID: parts[0], report: true)
            default:
                return nil
            }
        default:
            return nil
        }
    }

    /// The canonical URL for this route, or `nil` for the notification-only `reminder` route.
    public var url: URL? {
        var components = URLComponents()
        components.scheme = Self.scheme
        switch self {
        case .today:
            components.host = "today"
        case .reminder:
            return nil
        case .workout:
            components.host = "workout"
        case .historyList:
            components.host = "history"
        case .history(let sessionID, let report):
            components.host = "history"
            let encoded = sessionID.addingPercentEncoding(
                withAllowedCharacters: Self.sessionIDURLCharacters
            ) ?? sessionID
            components.percentEncodedPath = "/" + encoded + (report ? "/report" : "")
        }
        return components.url
    }

    /// Characters left unescaped in a session id inside a route URL: the RFC 3986 unreserved set.
    private static var sessionIDURLCharacters: CharacterSet {
        CharacterSet(
            charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
        )
    }

    /// A session id the router will carry: non-empty, bounded, and free of whitespace, control
    /// characters and path separators. Existence is checked later, against the server's answer;
    /// this only keeps nonsense out of navigation state.
    public static func isValidSessionID(_ value: String) -> Bool {
        guard !value.isEmpty, value.count <= 256,
              value.trimmingCharacters(in: .whitespacesAndNewlines) == value
        else { return false }
        return value.unicodeScalars.allSatisfy {
            !CharacterSet.whitespacesAndNewlines.contains($0)
                && !CharacterSet.controlCharacters.contains($0)
                && $0 != "/"
        }
    }

    // MARK: - Notification form

    /// The route name stored under ``notificationRouteKey``.
    private var notificationRouteName: String {
        switch self {
        case .today: return "today"
        case .reminder: return "reminder"
        case .workout: return "workout"
        case .historyList: return "history_list"
        case .history(_, let report): return report ? "history_report" : "history"
        }
    }

    /// The target metadata a notification carries in its `content.userInfo`, so the tap handler
    /// routes through the same coordinator as a URL instead of re-deriving intent from the
    /// category alone. Producers merge this with their own `kind` entry.
    public var notificationUserInfo: [String: String] {
        var info = [Self.notificationRouteKey: notificationRouteName]
        if case .history(let sessionID, _) = self {
            info[Self.notificationSessionIDKey] = sessionID
        }
        return info
    }

    /// Reads target metadata back out of a notification's `userInfo`, returning `nil` when the
    /// notification carries none (one scheduled by an older build) or the metadata is malformed.
    /// Callers fall back to the notification category in that case.
    public init?(notificationUserInfo userInfo: [AnyHashable: Any]) {
        guard let name = userInfo[Self.notificationRouteKey] as? String else { return nil }
        switch name {
        case "today":
            self = .today
        case "reminder":
            self = .reminder
        case "workout":
            self = .workout
        case "history_list":
            self = .historyList
        case "history", "history_report":
            guard let sessionID = userInfo[Self.notificationSessionIDKey] as? String,
                  Self.isValidSessionID(sessionID)
            else { return nil }
            self = .history(sessionID: sessionID, report: name == "history_report")
        default:
            return nil
        }
    }

    // MARK: - Persisted form

    /// The single string a pending cold-launch route is persisted as. The session id, when
    /// present, is everything after the first colon, so an id containing a colon round-trips.
    public var storageValue: String {
        switch self {
        case .today: return "today"
        case .reminder: return "reminder"
        case .workout: return "workout"
        case .historyList: return "history_list"
        case .history(let sessionID, let report):
            return (report ? "history_report:" : "history:") + sessionID
        }
    }

    /// Restores a route persisted as ``storageValue``, returning `nil` for anything unrecognised.
    public init?(storageValue: String) {
        switch storageValue {
        case "today":
            self = .today
        case "reminder":
            self = .reminder
        case "workout":
            self = .workout
        case "history_list":
            self = .historyList
        default:
            if storageValue.hasPrefix("history_report:") {
                let sessionID = String(storageValue.dropFirst("history_report:".count))
                guard Self.isValidSessionID(sessionID) else { return nil }
                self = .history(sessionID: sessionID, report: true)
            } else if storageValue.hasPrefix("history:") {
                let sessionID = String(storageValue.dropFirst("history:".count))
                guard Self.isValidSessionID(sessionID) else { return nil }
                self = .history(sessionID: sessionID, report: false)
            } else {
                return nil
            }
        }
    }
}
