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
    /// Called when a credential application gives the watch a usable session (new token or a
    /// re-pair with a new watch identity), so work captured while sessionless drains promptly.
    var onCredentialsAvailable: (() -> Void)?
    /// Called when the phone finished or abandoned the workout this watch is running. Watch
    /// Connectivity is local, so this arrives even when both devices are offline.
    var onSessionEnd: ((WatchSessionEnd) -> Void)?
    /// Called when the phone's minimal Health fallback saved the session, so the watch stops
    /// offering a retry that would duplicate it.
    var onHealthFallbackSaved: ((String) -> Void)?
    /// Called when the phone acknowledges one handed-off execution operation.
    var onHandoffAck: ((WatchHandoffAck) -> Void)?
    /// Called when the phone advertises or withdraws durable handoff support.
    var onHandoffCapabilityChanged: ((Bool) -> Void)?
    /// Called when the phone sends a pause/resume request for a watch-owned session (#57).
    var onPauseControl: ((PauseControlRequest) -> Void)?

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
    /// The phone's durable-handoff advertisement. While nil or unsupported the watch keeps the
    /// live relay as its only phone path (mixed-pair/rollback).
    private(set) var handoffCapability: WatchHandoffCapability?
    /// Outgoing handoff transfers queued while WatchConnectivity is still activating, so a
    /// launch-time handoff is flushed on activation instead of being dropped.
    private var pendingHandoffTransfers: [PendingHandoffTransfer] = []
    /// One outbound handoff transfer waiting for an activated WatchConnectivity session.
    private enum PendingHandoffTransfer {
        case userInfo([String: Any])
        case file(data: Data, metadata: [String: Any])
    }
    /// Persisted durable-handoff capability. Cleared on revocation, a missing credential or a
    /// re-pair so the watch never keeps handing work to a phone that revoked it.
    private static let handoffCapabilityKey = "watch.handoff.capability.v1"

    init(store: WatchCredentialStore = WatchCredentialStore()) {
        self.store = store
        super.init()
        if let data = UserDefaults.standard.data(forKey: Self.handoffCapabilityKey),
           let capability = try? JSONDecoder().decode(WatchHandoffCapability.self, from: data),
           capability.version == WatchHandoffCapability.currentVersion {
            handoffCapability = capability
        }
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
        flushPendingHandoffTransfers()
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

    /// Writes a full plan snapshot to the cache file in the same JSON shape `cachedPlan()` reads.
    /// Used when the watch reads a ready plan from its own server session, so a later launch (or
    /// the execution engine in this launch) can start locally from that plan. Best effort: a
    /// failed write only means the next refresh or phone push has to store it again.
    nonisolated static func storeCachedPlan(_ cache: WatchPlanCache) {
        guard let data = try? JSONEncoder().encode(cache) else { return }
        let url = planCacheURL
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try data.write(to: url, options: .atomic)
        } catch {
            // Best effort: the next refresh or phone push can store the snapshot again.
        }
    }

    /// Removes the plan cache file when the server definitively says there is no usable plan.
    nonisolated static func clearCachedPlan() {
        try? FileManager.default.removeItem(at: planCacheURL)
    }

    var isPhoneReachable: Bool { session?.isReachable ?? false }

    /// The last status sent, so an unchanged one is not queued again. The exercise visits are
    /// part of the key: a start or end changes nothing else in the status.
    private struct StatusKey: Equatable {
        let workoutId: String?
        let sessionId: String?
        let pendingCount: Int
        let conflictCount: Int?
        let phase: String
        let finishAcknowledged: Bool
        let healthKitActive: Bool
        let visits: String
        let ratings: String
        let handoffVersion: Int?
        let pause: WorkoutPauseState?
    }

    private var lastSentStatus: StatusKey?

    func sendStatus(_ status: WatchWorkoutStatus) {
        let key = StatusKey(
            workoutId: status.workoutId,
            sessionId: status.sessionId,
            pendingCount: status.pendingCount,
            conflictCount: status.conflictCount,
            phase: status.phase,
            finishAcknowledged: status.finishAcknowledged,
            healthKitActive: status.healthKitActive ?? false,
            visits: Self.visitSignature(status.visits),
            ratings: Self.ratingSignature(status.ratings),
            handoffVersion: status.handoffVersion,
            pause: status.pause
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

    /// Sends a best-effort pause/resume request to the phone for a phone-owned session (#57).
    /// The phone validates it and applies the authoritative transition; the resulting pause
    /// state mirrors back through the normal status/heartbeat path.
    func sendPauseControlRequest(_ request: PauseControlRequest) {
        guard let session, session.activationState == .activated else { return }
        session.transferUserInfo(request.message)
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
        // WatchConnectivity invokes these completions on a background queue. A closure created
        // in this @MainActor context would otherwise inherit actor isolation and trap on entry;
        // @Sendable keeps the callback nonisolated, and only Sendable values cross into the Task.
        session.sendMessage(
            ["kind": "spike", "request_id": requestID],
            replyHandler: { @Sendable [weak self] reply in
                let echoed = reply["request_id"] as? String
                Task { @MainActor in
                    let elapsed = Int(Date().timeIntervalSince(started) * 1000)
                    self?.spikeStatus = echoed == requestID
                        ? "iPhone replied in \(elapsed) ms."
                        : "iPhone replied with the wrong request id."
                }
            },
            errorHandler: { @Sendable [weak self] error in
                let message = error.localizedDescription
                Task { @MainActor in self?.spikeStatus = message }
            }
        )
    }

    /// Called after a 401 or a coded `device_revoked` 403 — credential death, never an ordinary
    /// permission refusal. The token is wiped immediately; the next acknowledgement asks the
    /// phone for a new credential.
    func markCredentialsMissing() {
        store.markCredentialsMissing()
        clearHandoffCapability()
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
        // A revocation is never deferred: it must wipe the token immediately, even when the
        // incoming context also names a different Home server.
        if let stored = store.stored,
           stored.homeBaseURL != credential.homeBaseURL,
           credential.status != .revoked,
           !canApplyConfig() {
            deferredContext = context
            return
        }
        deferredContext = nil
        let previous = store.stored
        let couldSendBefore = store.canSend
        do {
            let decision = try store.apply(credential)
            let canSendAfter = store.canSend
            let identityChanged = previous?.deviceID != store.stored?.deviceID
            if Self.shouldClearHandoffCapability(
                decision: decision,
                previous: previous,
                current: store.stored
            ) {
                clearHandoffCapability()
            }
            lastError = nil
            refreshState()
            if canSendAfter, !couldSendBefore || identityChanged {
                onCredentialsAvailable?()
            }
        } catch {
            lastError = error.localizedDescription
        }
    }

    private func refreshState() {
        guard let stored = store.stored else {
            clearHandoffCapability()
            state = .waiting
            return
        }
        if stored.revoked {
            clearHandoffCapability()
            // Never deliver work queued before revocation once the credential is gone.
            pendingHandoffTransfers.removeAll()
            state = .revoked
        } else if store.hasToken {
            state = .ready(host: URL(string: stored.homeBaseURL)?.host ?? stored.homeBaseURL)
        } else {
            state = .waiting
        }
    }

    /// Persists the phone's durable-handoff advertisement and notifies the execution controller
    /// when support changes. A revoked or missing pairing is never told to advertise support.
    private func applyHandoffCapability(_ capability: WatchHandoffCapability) {
        guard let stored = store.stored, !stored.revoked else { return }
        let previous = handoffCapability
        // Either the support flag or the advertised operation set gaining or losing a kind must
        // notify the execution controller: a phone update from the baseline set to the full set
        // keeps `supported` true but newly enables corrections, removals and handoff abandons.
        let changed = previous?.supported != capability.supported
            || WatchHandoffOperationSupport.operations(in: previous)
                != WatchHandoffOperationSupport.operations(in: capability)
        handoffCapability = capability
        if let data = try? JSONEncoder().encode(capability) {
            UserDefaults.standard.set(data, forKey: Self.handoffCapabilityKey)
        }
        if changed {
            onHandoffCapabilityChanged?(capability.supported)
        }
    }

    /// Drops the persisted durable-handoff capability until the phone advertises support again.
    /// A live credential can still use the relay fallback; a revoked one cannot send at all.
    private func clearHandoffCapability() {
        UserDefaults.standard.removeObject(forKey: Self.handoffCapabilityKey)
        guard handoffCapability != nil else { return }
        handoffCapability = nil
        onHandoffCapabilityChanged?(false)
    }

    /// Whether a credential decision invalidates the phone's previous capability advertisement.
    private static func shouldClearHandoffCapability(
        decision: WatchCredentialDecision,
        previous: WatchStoredCredential?,
        current: WatchStoredCredential?
    ) -> Bool {
        if current?.revoked == true { return true }
        switch decision {
        case .revoke, .adoptMissingProbe:
            return true
        case .applyToken, .applyConfiguration:
            return previous?.deviceID != current?.deviceID
        case .ignoreAndReack:
            return false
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

    /// Where outgoing handoff file batches are staged for WatchConnectivity.
    nonisolated static var handoffDirectoryURL: URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("StrengthWatchHandoff", isDirectory: true)
    }

    /// Writes one handoff file batch to a temporary URL WatchConnectivity can read. Returns nil
    /// when the write fails; the ledger keeps the operation and a later trigger retries it.
    nonisolated static func writeHandoffFile(_ data: Data) -> URL? {
        let directory = handoffDirectoryURL
        do {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true
            )
            let url = directory.appendingPathComponent(
                "handoff-\(UUID().uuidString.lowercased()).json"
            )
            try data.write(to: url, options: .atomic)
            return url
        } catch {
            return nil
        }
    }

    /// Sends handoff transfers that were queued before WatchConnectivity finished activating, in
    /// the order the engine produced them.
    private func flushPendingHandoffTransfers() {
        guard !store.isRevoked else {
            pendingHandoffTransfers.removeAll()
            return
        }
        guard let session, session.activationState == .activated,
              !pendingHandoffTransfers.isEmpty else { return }
        let transfers = pendingHandoffTransfers
        pendingHandoffTransfers = []
        for transfer in transfers {
            switch transfer {
            case .userInfo(let userInfo):
                session.transferUserInfo(userInfo)
            case .file(let data, let metadata):
                guard let url = Self.writeHandoffFile(data) else { continue }
                session.transferFile(url, metadata: metadata)
            }
        }
    }
}

extension WatchSessionController: WatchRelayTransport {
    func send(_ request: WatchRelayRequest) async throws -> WatchRelayResponse {
        // Revocation is terminal for every channel. The live relay would otherwise let the wrist
        // keep asking the phone to commit operations with the phone's own credential.
        guard !store.isRevoked else {
            throw APIError.server(
                status: 403,
                code: "watch_revoked",
                message: "This Apple Watch was revoked. Pair it again from the iPhone.",
                fields: [:],
                details: [:]
            )
        }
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

extension WatchSessionController: WatchHandoffTransport {
    /// True once the phone advertised durable handoff support and this watch still holds a live
    /// token. A revoked credential stops sending on every channel instead of falling back to the
    /// live relay; a missing token keeps the legacy relay fallback available.
    var supportsDurableHandoff: Bool {
        guard store.canSend else { return false }
        return handoffCapability?.supported == true
    }

    /// The handoff operations this watch may send for the persisted phone capability. A phone
    /// build from before WP4 advertises no operation list and gets the baseline set, so a mixed
    /// pair keeps the v1 durable handoff and never sends a body the older receiver would reject.
    var supportedHandoffOperations: Set<WatchRelayOperation> {
        WatchHandoffOperationSupport.operations(in: handoffCapability)
    }

    /// Queues one operation as a user-info transfer, or holds it until activation completes.
    func sendHandoffUserInfo(_ userInfo: [String: Any]) {
        guard store.canSend else { return }
        guard let session, session.activationState == .activated else {
            pendingHandoffTransfers.append(.userInfo(userInfo))
            return
        }
        session.transferUserInfo(userInfo)
    }

    /// Queues one ordered file batch, or holds its bytes until activation completes.
    func sendHandoffFile(_ data: Data, metadata: [String: Any]) {
        guard store.canSend else { return }
        guard let session, session.activationState == .activated else {
            pendingHandoffTransfers.append(.file(data: data, metadata: metadata))
            return
        }
        guard let url = Self.writeHandoffFile(data) else { return }
        session.transferFile(url, metadata: metadata)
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
                // See testConnectivity: WCSession completion handlers must be nonisolated and
                // must extract Sendable values before hopping to the main actor.
                session.sendMessage(
                    message,
                    replyHandler: { @Sendable [weak self] reply in
                        let kind = reply["kind"] as? String
                        let value = reply["response"] as? String
                        Task { @MainActor in
                            guard let self else { return }
                            guard kind == "relay_reply",
                                  let value,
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
                    errorHandler: { @Sendable [weak self] error in
                        let message = error.localizedDescription
                        Task { @MainActor in
                            self?.finish(.failure(APIError.transport(message)))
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
        let context = activationState == .activated ? session.receivedApplicationContext : [:]
        let payload = WatchPayloadCoding.encode(context)
        Task { @MainActor in
            if activationState == .activated {
                if let payload, let context = WatchPayloadCoding.decode(payload) {
                    self.process(context)
                }
                self.sendAcknowledgement()
                self.flushPendingRest()
                self.flushPendingStatus()
                self.flushPendingHealthUnsaved()
                self.flushPendingHandoffTransfers()
            }
            self.refreshState()
        }
    }

    nonisolated func session(
        _ session: WCSession,
        didReceiveApplicationContext applicationContext: [String: Any]
    ) {
        guard let payload = WatchPayloadCoding.encode(applicationContext) else { return }
        Task { @MainActor in
            guard let applicationContext = WatchPayloadCoding.decode(payload) else { return }
            self.process(applicationContext)
            self.sendAcknowledgement()
        }
    }

    nonisolated func session(
        _ session: WCSession,
        didReceiveUserInfo userInfo: [String: Any] = [:]
    ) {
        guard let payload = WatchPayloadCoding.encode(userInfo) else { return }
        Task { @MainActor [weak self] in
            guard let userInfo = WatchPayloadCoding.decode(payload) else { return }
            if let ack = WatchHandoffAck.decode(userInfo) {
                self?.onHandoffAck?(ack)
                return
            }
            if let capability = WatchHandoffCapability.decode(userInfo) {
                self?.applyHandoffCapability(capability)
                return
            }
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
            if let request = PauseControlRequest.decode(userInfo) {
                self?.onPauseControl?(request)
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

    /// Removes a temporary handoff file once WatchConnectivity has finished with it. The
    /// operation itself stays in the ledger until the phone acknowledges it.
    nonisolated func session(
        _ session: WCSession,
        didFinish fileTransfer: WCSessionFileTransfer,
        error: Error?
    ) {
        let url = fileTransfer.file.fileURL
        guard url.path.hasPrefix(Self.handoffDirectoryURL.path) else { return }
        try? FileManager.default.removeItem(at: url)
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
