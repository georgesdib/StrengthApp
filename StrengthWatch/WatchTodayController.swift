import Combine
import Foundation
import StrengthCore

/// Loads today's plan for the watch from the server, falling back to the phone-pushed plan cache
/// when the server is unreachable.
@MainActor
final class WatchTodayController: ObservableObject {
    @Published private(set) var state: WatchTodayState = .loading {
        didSet { onStateChanged?() }
    }
    @Published private(set) var serverDate: String?
    @Published private(set) var isRefreshing = false

    /// Backstop, not the primary timeout: the client cancels a request at 10 s and retries a
    /// transient failure, so two full attempts fit inside this budget. It fires only when
    /// watchOS never lets the request finish, which is what left the screen on "Loading plan…".
    static let refreshDeadline: Double = 22

    private let store: WatchCredentialStore
    private let service: WatchTodayService
    private let onCredentialsMissing: @MainActor () -> Void
    private var lastPlan: WatchPlanSummary?

    /// Called after a ready server read persists a fresh plan snapshot, so the execution
    /// controller can start from it in this same launch without waiting for a relaunch or a phone
    /// push. The cache file is the durable copy; this is the in-memory hand-off.
    var onPlanCache: ((WatchPlanCache) -> Void)?
    /// Called when a definitive server answer invalidates the stored plan snapshot, so the
    /// execution controller does not keep trying to start from the cleared plan.
    var onPlanCacheCleared: (() -> Void)?
    /// Called after every state assignment — a refresh answer, a plan-cache application or
    /// credential loss — so the complication snapshot follows Today without polling. A
    /// `loading` assignment is included; the complication coordinator ignores it while
    /// nothing is running or finished rather than overwriting the last honest snapshot.
    var onStateChanged: (() -> Void)?

    init(
        store: WatchCredentialStore = WatchCredentialStore(),
        onCredentialsMissing: @escaping @MainActor () -> Void
    ) {
        self.store = store
        self.service = WatchTodayService(client: IOSAPIClient())
        self.onCredentialsMissing = onCredentialsMissing
    }

    func start() {
        applyCachedPlanIfAvailable()
        Task { await refresh() }
    }

    /// The plan-only cache delivered by the phone is enough to show and start a workout while
    /// the server is unreachable.
    func applyPlanCache(_ cache: WatchPlanCache) {
        guard !cache.isExpired else { return }
        lastPlan = cache.summary
        state = .ready(cache.summary)
    }

    private func applyCachedPlanIfAvailable() {
        guard let cache = WatchSessionController.cachedPlan(),
              !cache.isExpired else { return }
        lastPlan = cache.summary
        state = .ready(cache.summary)
    }

    /// A still-valid server-issued plan can be shown and started without a live credential; the
    /// workout queues locally and syncs after pairing. Expired or absent work is not offered.
    private var validCachedPlan: WatchPlanCache? {
        guard let cache = WatchSessionController.cachedPlan(), !cache.isExpired else {
            return nil
        }
        return cache
    }

    private static let pairingNeededDetail =
        "Not paired with your iPhone. You can start from this saved plan; it will sync after pairing."

    /// Names the server the watch tried before the reason, because "cannot reach it" is a very
    /// different problem when the address itself is stale or refused by the system.
    private func offlineDetail(_ baseURL: String, _ error: APIError?) -> String {
        WatchOfflineDetail.make(baseURL: baseURL, reason: error?.errorDescription)
    }

    func credentialsUnavailable() {
        if let cache = validCachedPlan {
            lastPlan = cache.summary
            state = .offline(cache.summary, detail: Self.pairingNeededDetail)
        } else {
            lastPlan = nil
            state = .missingCredentials
        }
    }

    func refresh() async {
        guard !isRefreshing else { return }
        guard let stored = store.stored,
              let token = store.loadToken(),
              let baseURL = URL(string: stored.homeBaseURL) else {
            credentialsUnavailable()
            return
        }
        isRefreshing = true
        defer { isRefreshing = false }
        if lastPlan == nil {
            state = .loading
        }
        let session = IOSSession(
            baseURL: baseURL,
            token: token,
            deviceID: stored.deviceID
        )
        do {
            let snapshot = try await AsyncDeadline.run(seconds: Self.refreshDeadline) {
                try await self.service.fetch(session: session)
            }
            serverDate = snapshot.serverDate
            if case .ready(let plan) = snapshot.state {
                lastPlan = plan
                if let cache = snapshot.planCache {
                    WatchSessionController.storeCachedPlan(cache)
                    onPlanCache?(cache)
                } else {
                    // The server answered with a ready plan that lacks the execution identity a
                    // durable start needs; a previous plan's cache is stale for this one.
                    WatchSessionController.clearCachedPlan()
                    onPlanCacheCleared?()
                }
            } else {
                // The server answered definitively; a stale cached plan must not linger, on disk
                // or in the engine's start input.
                lastPlan = nil
                WatchSessionController.clearCachedPlan()
                onPlanCacheCleared?()
            }
            state = snapshot.state
        } catch is AsyncDeadline.Exceeded {
            // Transport failure: keep the last cached plan so an offline start still works.
            state = .offline(lastPlan, detail: WatchOfflineDetail.make(
                baseURL: stored.homeBaseURL,
                reason: "No response within \(Int(Self.refreshDeadline)) seconds."
            ))
        } catch let api as APIError where api.isAuthenticationFailure {
            store.markCredentialsMissing()
            onCredentialsMissing()
            // A valid saved plan survives credential death: the athlete may still start and
            // continue locally, and the queued work syncs after pairing. Only absent or expired
            // work drops to the unpaired empty state.
            if let cache = validCachedPlan {
                lastPlan = cache.summary
                state = .offline(cache.summary, detail: Self.pairingNeededDetail)
            } else {
                lastPlan = nil
                WatchSessionController.clearCachedPlan()
                onPlanCacheCleared?()
                state = .missingCredentials
            }
        } catch let api as APIError {
            if case .transport = api {
                // Keep the cache on transport failures.
                state = .offline(lastPlan, detail: offlineDetail(stored.homeBaseURL, api))
            } else {
                // A server error is not a definitive plan answer; keep the cached snapshot.
                state = .unavailable(api.errorDescription ?? "The plan could not be loaded.")
            }
        } catch {
            // Unknown failures are treated as transport-like and keep the cache.
            state = .offline(lastPlan, detail: offlineDetail(stored.homeBaseURL, nil))
        }
    }
}
