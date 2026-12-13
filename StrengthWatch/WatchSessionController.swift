import Combine
import Foundation
import StrengthCore
import WatchConnectivity

/// Owns the watch side of WatchConnectivity: it receives credentials and plan payloads from the
/// phone and queues execution work until the phone is reachable.
@MainActor
final class WatchSessionController: NSObject, ObservableObject {
    /// The watch's pairing state with the phone.
    enum State: Equatable {
        case waiting
        case ready(host: String)
        case revoked
        case unavailable(String)
    }

    @Published private(set) var state: State = .waiting
    @Published private(set) var lastError: String?
    @Published private(set) var spikeStatus: String?

    /// The app decides when a configuration change may be applied (contract §7.8: not while a
    /// session is active or work is queued).
    var canApplyConfig: () -> Bool = { true }
    /// A plan revision pushed by the phone over WatchConnectivity.
    var onExecutionPayload: (([String: Any]) -> Void)?
    /// The plan-only cache delivered by file, used for a start with no connection.
    var onPlanCache: ((WatchPlanCache) -> Void)?
    /// Called when the phone becomes reachable again, so queued execution work can flush
    /// immediately instead of waiting for the retry ladder.
    var onPhoneReachable: (() -> Void)?
    /// Called when the phone finished or abandoned the workout this watch is running. Watch
    /// Connectivity is local, so this arrives even when both devices are offline.
    var onSessionEnd: ((WatchSessionEnd) -> Void)?
    /// Called when the phone's minimal Health fallback saved the session, so the watch stops
    /// offering a retry that would duplicate it.
    var onHealthFallbackSaved: ((String) -> Void)?

    private let store: WatchCredentialStore
    private var session: WCSession?
    private var deferredContext: [String: Any]?
    private var retryTask: Task<Void, Never>?
    private var retryAttempts = 0
    /// The latest rest the phone has not been told about yet, kept while WatchConnectivity is
    /// still activating.
    private var pendingRest: WatchRestSnapshot?
    /// A terminal Health failure that must reach the phone so it can write a fallback, kept while
    /// WatchConnectivity is still activating.
    private var pendingHealthUnsaved: WatchHealthUnsaved?
    /// The first status of a launch is published before activation completes; dropping it left
    /// the phone without the watch's build until a workout happened to publish another.
    private var pendingStatus: WatchWorkoutStatus?

    init(store: WatchCredentialStore = WatchCredentialStore()) {
        self.store = store
        super.init()
    }

    func start() {
        guard WCSession.isSupported() else {
            state = .unavailable("WatchConnectivity is unavailable.")
            return
        }
        guard session == nil else {
            refreshState()
            return
        }
        let session = WCSession.default
        self.session = session
        session.delegate = self
        session.activate()
        refreshState()
    }

    func sceneBecameActive() {
        if let session, session.activationState == .activated {
            process(session.receivedApplicationContext)
            sendAcknowledgement()
        }
        retryDeferredConfig()
        flushPendingRest()
        flushPendingStatus()
        flushPendingHealthUnsaved()
    }

    /// Sends the open rest to the phone, which mirrors it as a Live Activity. A queued user-info
    /// transfer survives an unreachable or sleeping phone; the latest state is kept and re-sent
    /// once the session is active.
    nonisolated static var planCacheURL: URL {
        let base = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first ?? FileManager.default.temporaryDirectory
        return base
            .appendingPathComponent("StrengthWatch", isDirectory: true)
            .appendingPathComponent("plan-cache.json")
    }

    nonisolated static func cachedPlan() -> WatchPlanCache? {
        guard let data = try? Data(contentsOf: planCacheURL) else { return nil }
        return try? JSONDecoder().decode(WatchPlanCache.self, from: data)
    }

    var isPhoneReachable: Bool { session?.isReachable ?? false }

    /// The last status sent, so an unchanged one is not queued again. The exercise visits are
    /// part of the key: a start or end changes nothing else in the status.
    private struct StatusKey: Equatable {
        let workoutId: String?
        let sessionId: String?
        let pendingCount: Int
        let phase: String
        let finishAcknowledged: Bool
        let healthKitActive: Bool
        let visits: String
        let ratings: String
    }

    private var lastSentStatus: StatusKey?

    func sendStatus(_ status: WatchWorkoutStatus) {
        let key = StatusKey(
            workoutId: status.workoutId,
            sessionId: status.sessionId,
            pendingCount: status.pendingCount,
            phase: status.phase,
            finishAcknowledged: status.finishAcknowledged,
            healthKitActive: status.healthKitActive ?? false,
            visits: Self.visitSignature(status.visits),
            ratings: Self.ratingSignature(status.ratings)
        )
        guard lastSentStatus == nil
                || lastSentStatus! != key else {
            return
        }
        guard let session, session.activationState == .activated,
              let message = status.message else {
            pendingStatus = status
            return
        }
        lastSentStatus = key
        pendingStatus = nil
        session.transferUserInfo(message)
    }

    /// A compact signature for the visit list, so a start or end resends the status.
    private static func visitSignature(_ visits: [ExerciseVisit]?) -> String {
        guard let visits, !visits.isEmpty else { return "" }
        return visits.map { visit in
            let start = visit.startedAt.timeIntervalSinceReferenceDate
            let end = visit.endedAt?.timeIntervalSinceReferenceDate
            return visit.key + "@" + String(format: "%.3f", start)
                + (end.map { ">".appending(String(format: "%.3f", $0)) } ?? "")
        }.joined(separator: "|")
    }

    /// A compact signature for the form ratings, so a rating resends the status.
    private static func ratingSignature(_ ratings: [ExerciseFormRating]?) -> String {
        guard let ratings, !ratings.isEmpty else { return "" }
        return ratings
            .sorted { $0.exerciseId < $1.exerciseId }
            .map { $0.exerciseId + "=" + String($0.rating) + "/" + $0.source.rawValue }
            .joined(separator: "|")
    }

    /// Sends the status held while the session was still activating.
    private func flushPendingStatus() {
        guard let status = pendingStatus else { return }
        pendingStatus = nil
        sendStatus(status)
    }

    /// Reports a terminal Health failure once. Queued rather than messaged: the phone may be
    /// asleep, and the fallback is still valid when it next opens.
    func sendHealthUnsaved(_ report: WatchHealthUnsaved) {
        guard let session, session.activationState == .activated,
              let message = report.message else {
            pendingHealthUnsaved = report
            return
        }
        pendingHealthUnsaved = nil
        session.transferUserInfo(message)
    }

    private func flushPendingHealthUnsaved() {
        guard let report = pendingHealthUnsaved, let session,
              session.activationState == .activated,
              let message = report.message else { return }
        pendingHealthUnsaved = nil
        session.transferUserInfo(message)
    }

    func sendRest(_ snapshot: WatchRestSnapshot) {
        guard let session, session.activationState == .activated else {
            pendingRest = snapshot
            return
        }
        pendingRest = nil
        if let message = snapshot.message {
            session.transferUserInfo(message)
        }
    }

    private func flushPendingRest() {
        guard let snapshot = pendingRest,
              let session, session.activationState == .activated else { return }
        pendingRest = nil
        if let message = snapshot.message {
            session.transferUserInfo(message)
        }
    }

    /// Applies a configuration change that was deferred while the session was busy.
    func retryDeferredConfig() {
        guard let context = deferredContext, canApplyConfig() else { return }
        process(context)
        sendAcknowledgement()
    }

    /// WP8 spike: a reachable-phone round trip carrying a request id.
    func testConnectivity() {
        spikeStatus = nil
        guard let session, session.activationState == .activated else {
            spikeStatus = "WatchConnectivity is not active."
            return
        }
        guard session.isReachable else {
            spikeStatus = "Open the iPhone app to make it reachable."
            return
        }
        let requestID = UUID().uuidString.lowercased()
        let started = Date()
        session.sendMessage(
            ["kind": "spike", "request_id": requestID],
            replyHandler: { [weak self] reply in
                Task { @MainActor in
                    let elapsed = Int(Date().timeIntervalSince(started) * 1000)
                    let echoed = reply["request_id"] as? String
                    self?.spikeStatus = echoed == requestID
                        ? "iPhone replied in \(elapsed) ms."
                        : "iPhone replied with the wrong request id."
                }
            },
            errorHandler: { [weak self] error in
                Task { @MainActor in self?.spikeStatus = error.localizedDescription }
            }
        )
    }

    /// Called by the 6.3 API layer after a 401/403. The token is wiped immediately; the next
    /// acknowledgement asks the phone for a new credential.
    func markCredentialsMissing() {
        store.markCredentialsMissing()
        refreshState()
        sendAcknowledgement()
    }

    private func process(_ context: [String: Any]) {
        guard !context.isEmpty,
              let credential = try? WatchCredentialContext(dictionary: context),
              (try? credential.validated()) != nil else {
            return
        }
        // The scene mapping is independent of the credential policy: it must land even while a
        // home-server change is deferred until the running session is finished and synced.
        WatchSceneAutomation.shared.store(
            start: credential.startScene,
            end: credential.endScene,
            confirm: nil
        )
        // Defer a home-server change while this watch has a session to finish and sync.
        if let stored = store.stored,
           stored.homeBaseURL != credential.homeBaseURL,
           !canApplyConfig() {
            deferredContext = context
            return
        }
        deferredContext = nil
        do {
            _ = try store.apply(credential)
            lastError = nil
            refreshState()
        } catch {
            lastError = error.localizedDescription
        }
    }

    private func refreshState() {
        guard let stored = store.stored else {
            state = .waiting
            return
        }
        if stored.revoked {
            state = .revoked
        } else if store.hasToken {
            state = .ready(host: URL(string: stored.homeBaseURL)?.host ?? stored.homeBaseURL)
        } else {
            state = .waiting
        }
    }

    private func sendAcknowledgement() {
        guard let session, session.activationState == .activated,
              let acknowledgement = store.acknowledgement() else {
            return
        }
        do {
            try session.updateApplicationContext(acknowledgement.dictionary)
            retryAttempts = 0
            cancelRetry()
            store.markAcknowledged()
            lastError = nil
        } catch {
            lastError = "Could not acknowledge the iPhone. Keep both apps open and try again."
            scheduleRetry()
        }
    }

    private func scheduleRetry() {
        guard retryAttempts < 3 else { return }
        cancelRetry()
        let delay = [2, 10, 30][retryAttempts]
        retryAttempts += 1
        retryTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay) * 1_000_000_000)
            guard !Task.isCancelled else { return }
            self?.sendAcknowledgement()
        }
    }

    private func cancelRetry() {
        retryTask?.cancel()
        retryTask = nil
    }
}

extension WatchSessionController: WatchRelayTransport {
    func send(_ request: WatchRelayRequest) async throws -> WatchRelayResponse {
        guard let session, session.activationState == .activated else {
            throw APIError.transport("WatchConnectivity is not active.")
        }
        guard session.isReachable else {
            throw APIError.transport(
                "Open the iPhone app to relay this set. It will retry when the phone is reachable."
            )
        }
        guard let encoded = WatchRelayCoding.encodeRequest(request) else {
            throw APIError.transport("The relay request could not be encoded.")
        }
        return try await RelayCall().run(
            session: session,
            request: request,
            message: ["kind": "relay", "request": encoded]
        )
    }
}

/// One in-flight relay message.
///
/// The continuation must be resumed by whichever happens first: the phone's reply, its error
/// handler, cancellation from the caller (the 3 s set deadline), or this watchdog. Without the
/// watchdog a reachable-but-unresponsive iPhone left the continuation suspended, which also kept
/// the surrounding task group — and therefore End set — blocked until WatchConnectivity gave up.
/// A late reply after any of those paths is ignored, so the request id cannot resume twice.
@MainActor
private final class RelayCall {
    private var continuation: CheckedContinuation<WatchRelayResponse, Error>?
    private var finished = false
    private var timeoutTask: Task<Void, Never>?
    private static let timeoutSeconds: UInt64 = 5

    func run(
        session: WCSession,
        request: WatchRelayRequest,
        message: [String: Any]
    ) async throws -> WatchRelayResponse {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard !self.finished else {
                    continuation.resume(
                        throwing: APIError.transport("The relay was cancelled.")
                    )
                    return
                }
                self.continuation = continuation
                timeoutTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(
                        nanoseconds: Self.timeoutSeconds * 1_000_000_000
                    )
                    guard !Task.isCancelled else { return }
                    self?.finish(.failure(
                        APIError.transport("The iPhone did not answer the relay in time.")
                    ))
                }
                session.sendMessage(
                    message,
                    replyHandler: { [weak self] reply in
                        Task { @MainActor in
                            guard let self else { return }
                            guard (reply["kind"] as? String) == "relay_reply",
                                  let value = reply["response"] as? String,
                                  let response = WatchRelayCoding.decodeResponse(value),
                                  response.requestId == request.requestId else {
                                self.finish(.failure(
                                    APIError.transport(
                                        "The iPhone returned an invalid relay response."
                                    )
                                ))
                                return
                            }
                            self.finish(.success(response))
                        }
                    },
                    errorHandler: { [weak self] error in
                        Task { @MainActor in
                            self?.finish(.failure(Self.transportError(error)))
                        }
                    }
                )
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.finish(.failure(APIError.transport("The relay was cancelled.")))
            }
        }
    }

    private func finish(_ result: Result<WatchRelayResponse, Error>) {
        guard !finished else { return }
        finished = true
        timeoutTask?.cancel()
        timeoutTask = nil
        let pending = continuation
        continuation = nil
        pending?.resume(with: result)
    }

    private static func transportError(_ error: Error) -> Error {
        if let api = error as? APIError { return api }
        return APIError.transport(error.localizedDescription)
    }
}

extension WatchSessionController: WCSessionDelegate {
    nonisolated func session(
        _ session: WCSession,
        activationDidCompleteWith activationState: WCSessionActivationState,
        error: Error?
    ) {
        Task { @MainActor in
            if activationState == .activated {
                self.process(session.receivedApplicationContext)
                self.sendAcknowledgement()
                self.flushPendingRest()
                self.flushPendingStatus()
                self.flushPendingHealthUnsaved()
            }
            self.refreshState()
        }
    }

    nonisolated func session(
        _ session: WCSession,
        didReceiveApplicationContext applicationContext: [String: Any]
    ) {
        Task { @MainActor in
            self.process(applicationContext)
            self.sendAcknowledgement()
        }
    }

    nonisolated func session(
        _ session: WCSession,
        didReceiveUserInfo userInfo: [String: Any] = [:]
    ) {
        Task { @MainActor [weak self] in
            if let mapping = WatchSceneMapping.decode(userInfo) {
                // The phone's scene choice has its own channel, so it lands even when the
                // credential context has not changed.
                WatchSceneAutomation.shared.store(
                    start: mapping.start,
                    end: mapping.end,
                    confirm: mapping.confirm
                )
                return
            }
            if (userInfo["kind"] as? String) == "health_fallback_saved",
               let workoutID = userInfo["workout_id"] as? String {
                self?.onHealthFallbackSaved?(workoutID)
                return
            }
            if let end = WatchSessionEnd.decode(userInfo) {
                self?.onSessionEnd?(end)
                return
            }
            self?.onExecutionPayload?(userInfo)
        }
    }

    nonisolated func session(
        _ session: WCSession,
        didReceive file: WCSessionFile
    ) {
        let source = file.fileURL
        let destination = Self.planCacheURL
        do {
            try FileManager.default.createDirectory(
                at: destination.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            if FileManager.default.fileExists(atPath: destination.path) {
                try FileManager.default.removeItem(at: destination)
            }
            try FileManager.default.copyItem(at: source, to: destination)
            let data = try Data(contentsOf: destination)
            let cache = try JSONDecoder().decode(WatchPlanCache.self, from: data)
            Task { @MainActor in self.onPlanCache?(cache) }
        } catch {
            return
        }
    }

    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        let reachable = session.isReachable
        Task { @MainActor in
            if reachable {
                self.onPhoneReachable?()
            }
            self.sendAcknowledgement()
        }
    }

    nonisolated func session(
        _ session: WCSession,
        didReceiveMessage message: [String: Any],
        replyHandler: @escaping ([String: Any]) -> Void
    ) {
        let kind = message["kind"] as? String
        if kind == "spike" {
            replyHandler([
                "kind": "spike_reply",
                "request_id": message["request_id"] as? String ?? "",
            ])
        } else {
            replyHandler(["kind": "unsupported"])
        }
    }
}
