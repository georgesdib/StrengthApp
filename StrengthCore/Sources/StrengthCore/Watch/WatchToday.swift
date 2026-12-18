import Foundation

/// A read-only plan summary for the watch. It contains no execution controls.
public struct WatchPlanItemSummary: Identifiable, Equatable, Sendable {
    public let id: String
    public let exerciseLabel: String
    public let setsLabel: String
    public let repsLabel: String
    public let loadLabel: String
    public let effortLabel: String
    public let restLabel: String
    public let warmupLabel: String?

    public init(
        id: String,
        exerciseLabel: String,
        setsLabel: String,
        repsLabel: String,
        loadLabel: String,
        effortLabel: String,
        restLabel: String,
        warmupLabel: String? = nil
    ) {
        self.id = id
        self.exerciseLabel = exerciseLabel
        self.setsLabel = setsLabel
        self.repsLabel = repsLabel
        self.loadLabel = loadLabel
        self.effortLabel = effortLabel
        self.restLabel = restLabel
        self.warmupLabel = warmupLabel
    }
}

public struct WatchPlanSummary: Equatable, Sendable {
    public let issuedPlanID: String
    public let forDate: String
    public let sessionType: String
    public let items: [WatchPlanItemSummary]
    public let warnings: [String]
    public let expiresAt: String?
    /// The plan's execution identity; an offline watch start names it. Nil for an older server.
    public let executionID: String?

    public init(
        issuedPlanID: String,
        forDate: String,
        sessionType: String,
        items: [WatchPlanItemSummary],
        warnings: [String],
        expiresAt: String?,
        executionID: String? = nil
    ) {
        self.issuedPlanID = issuedPlanID
        self.forDate = forDate
        self.sessionType = sessionType
        self.items = items
        self.warnings = warnings
        self.expiresAt = expiresAt
        self.executionID = executionID
    }
}

/// The three questions an empty Today has to answer: how am I, why is there nothing, what now.
public struct WatchTodayEmptyCopy: Equatable, Sendable {
    public let title: String
    public let detail: String?
    public let action: String?
    public let identifier: String

    public init(title: String, detail: String?, action: String?, identifier: String) {
        self.title = title
        self.detail = detail
        self.action = action
        self.identifier = identifier
    }
}

public enum WatchTodayCopy {
    /// nil when the screen is not empty: a plan is there, or the screen is still working.
    public static func empty(for state: WatchTodayState) -> WatchTodayEmptyCopy? {
        switch state {
        case .ready, .loading, .generating:
            return nil
        case .missingCredentials:
            return WatchTodayEmptyCopy(
                title: "Not paired",
                detail: "This watch has no credential for your Home Server.",
                action: "Open Strength on your iPhone to pair it.",
                identifier: "unpaired"
            )
        case .noPlan:
            return WatchTodayEmptyCopy(
                title: "No workout today",
                detail: "No workout has been requested for this date.",
                action: "Request one on your iPhone.",
                identifier: "no-plan"
            )
        case .offline(_, let detail):
            return WatchTodayEmptyCopy(
                title: "Can't reach your Home Server",
                detail: detail,
                action: nil,
                identifier: "offline"
            )
        case .unavailable(let text):
            return WatchTodayEmptyCopy(
                title: "Plan unavailable",
                detail: text,
                action: nil,
                identifier: "unavailable"
            )
        }
    }
}

public enum WatchTodayState: Equatable, Sendable {
    case loading
    case missingCredentials
    case noPlan
    case generating(elapsedSeconds: Int?)
    case ready(WatchPlanSummary)
    /// The request failed. The detail is the reason and the host that was tried, so a stale
    /// home-server address, a refused scheme and a genuinely offline watch do not all read as
    /// "connect to Wi-Fi".
    case offline(WatchPlanSummary?, detail: String?)
    case unavailable(String)
}

/// Names the server the watch tried before the reason, so "cannot reach it" is not confused
/// with a stale address or a scheme the system refuses.
public enum WatchOfflineDetail {
    public static func make(baseURL: String, reason: String?) -> String {
        let host = URL(string: baseURL)?.host ?? baseURL
        guard let reason, !reason.isEmpty else { return host }
        return "\(host) — \(reason)"
    }
}

public enum WatchTodayMapper {
    public static func map(_ state: PlansStateResponse) -> WatchTodayState {
        switch state.status {
        case "none":
            return .noPlan
        case "queued", "building":
            return .generating(elapsedSeconds: state.elapsedSeconds)
        case "ready":
            guard let plan = state.plan else {
                return .unavailable("The server marked a plan ready without a plan body.")
            }
            let items = plan.items.map { item in
                WatchPlanItemSummary(
                    id: item.id,
                    exerciseLabel: humanized(item.exerciseId),
                    setsLabel: item.sets.map(String.init) ?? "—",
                    repsLabel: item.repsLabel,
                    loadLabel: item.loadLabel,
                    effortLabel: item.effortLabel,
                    restLabel: item.restS.map { String($0) + "s rest" } ?? "—",
                    warmupLabel: {
                        guard let warmup = item.warmup, !warmup.isEmpty else { return nil }
                        return warmup
                            .map { "\($0.loadLabel)×\($0.reps)" }
                            .joined(separator: " · ")
                    }()
                )
            }
            return .ready(WatchPlanSummary(
                issuedPlanID: state.issuedPlanId ?? "",
                forDate: state.forDate ?? plan.forDate ?? "",
                sessionType: state.sessionType ?? plan.sessionType ?? "Workout",
                items: items,
                warnings: state.warnings ?? plan.warnings ?? [],
                expiresAt: state.planExpiresAt,
                executionID: state.executionId
            ))
        default:
            return .unavailable("The server returned an unknown plan state.")
        }
    }

    private static func humanized(_ exerciseId: String?) -> String {
        guard let exerciseId, !exerciseId.isEmpty else { return "Exercise" }
        return exerciseId
            .split(separator: "_")
            .map { $0.prefix(1).uppercased() + $0.dropFirst() }
            .joined(separator: " ")
    }

    /// Builds the full offline start snapshot from a ready plan read, when the server supplied the
    /// plan body and both identities the watch's durable start needs. Nothing is invented: a plan
    /// without its issued id, execution id or expiry, or a non-ready answer, yields nil and the
    /// watch keeps its narrow network-first fallback instead of starting under a guessed identity.
    ///
    /// - Parameter state: The authoritative plan-state read.
    /// - Returns: A cache covering the plan, catalogue, warnings and execution identity, or nil.
    public static func planCache(from state: PlansStateResponse) -> WatchPlanCache? {
        guard state.status == "ready",
              let plan = state.plan,
              let issuedPlanId = state.issuedPlanId, !issuedPlanId.isEmpty,
              let executionId = state.executionId, !executionId.isEmpty,
              let expiresAt = state.planExpiresAt, !expiresAt.isEmpty else {
            return nil
        }
        return WatchPlanCache(
            issuedPlanId: issuedPlanId,
            executionId: executionId,
            forDate: state.forDate ?? plan.forDate ?? "",
            sessionType: state.sessionType ?? plan.sessionType ?? "Workout",
            expiresAt: expiresAt,
            plan: plan,
            loadCatalogue: state.loadCatalogue,
            warnings: state.warnings ?? plan.warnings ?? []
        )
    }
}

public struct WatchTodaySnapshot: Equatable, Sendable {
    public let state: WatchTodayState
    public let serverDate: String?
    /// The offline start snapshot built from this read when the server answered with a ready plan
    /// carrying its issued and execution ids. Nil for every other answer, including a plan without
    /// an execution identity.
    public let planCache: WatchPlanCache?

    public init(
        state: WatchTodayState,
        serverDate: String?,
        planCache: WatchPlanCache? = nil
    ) {
        self.state = state
        self.serverDate = serverDate
        self.planCache = planCache
    }

    /// `WatchPlanCache` is a transport value without `Equatable`; snapshots compare the visible
    /// state and the cache's start identity rather than the full plan body.
    public static func == (lhs: WatchTodaySnapshot, rhs: WatchTodaySnapshot) -> Bool {
        lhs.state == rhs.state
            && lhs.serverDate == rhs.serverDate
            && lhs.planCache?.issuedPlanId == rhs.planCache?.issuedPlanId
            && lhs.planCache?.executionId == rhs.planCache?.executionId
            && lhs.planCache?.expiresAt == rhs.planCache?.expiresAt
    }
}

/// Fetches the watch's read-only Today data from its Home server session. It uses the same
/// IOSAPIClient/IOSSession as the phone but never requests or writes a workout.
@MainActor
public final class WatchTodayService {
    private let client: IOSAPIClient

    public init(client: IOSAPIClient) {
        self.client = client
    }

    public func fetch(session: IOSSession) async throws -> WatchTodaySnapshot {
        async let bootstrap = client.bootstrap(session: session)
        async let plan = client.planState(session: session)
        let (server, planState) = try await (bootstrap, plan)
        return WatchTodaySnapshot(
            state: WatchTodayMapper.map(planState),
            serverDate: server.serverDate,
            planCache: WatchTodayMapper.planCache(from: planState)
        )
    }
}
