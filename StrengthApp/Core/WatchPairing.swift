import Combine
import Foundation
import StrengthCore
import WatchConnectivity

/// Carries the one-shot WatchConnectivity reply handler across the actor hop. `WCSession` hands
/// the delegate a plain closure it may invoke after the callback returns; the SDK does not yet
/// annotate that closure as `Sendable`.
private nonisolated struct WatchReplyHandler: @unchecked Sendable {
    let call: ([String: Any]) -> Void
}

/// Receives watch-session activation, context, message and queued-delivery callbacks on the main
/// actor so the handoff logic can touch `AppModel` without hopping.
@MainActor
protocol WatchConnectivitySessionDelegate: AnyObject {
    func watchConnectivityDidChange()
    func watchConnectivityDidReceive(_ context: [String: Any])
    func watchConnectivityDidReceiveMessage(
        _ message: [String: Any],
        replyHandler: @escaping ([String: Any]) -> Void
    )
    /// A queued user-info delivery from the watch: the rest mirror and the plan payloads.
    func watchConnectivityDidReceiveUserInfo(_ userInfo: [String: Any])
    /// A queued file delivery from the watch: the ordered durable-handoff batch fallback.
    func watchConnectivityDidReceiveFile(_ fileURL: URL, metadata: [String: Any])
    /// True when the delegate can take durable handoff ownership itself. The session boundary
    /// routes handoff deliveries to `WatchHandoffInbox` when this is false, as it is on a cold
    /// background wake before the app model exists.
    var isReadyForHandoff: Bool { get }
}

extension WatchConnectivitySessionDelegate {
    func watchConnectivityDidReceiveUserInfo(_ userInfo: [String: Any]) {}
    func watchConnectivityDidReceiveFile(_ fileURL: URL, metadata: [String: Any]) {}
    var isReadyForHandoff: Bool { false }
}

/// The subset of `WCSession` the pairing and workout handoff use, so the logic can run in tests
/// without a paired watch.
@MainActor
protocol WatchConnectivitySession: AnyObject {
    var delegate: WatchConnectivitySessionDelegate? { get set }
    var isSupported: Bool { get }
    var isPaired: Bool { get }
    var isWatchAppInstalled: Bool { get }
    var activationState: WCSessionActivationState { get }
    var receivedApplicationContext: [String: Any] { get }
    var isReachable: Bool { get }
    func activate()
    func sendMessage(
        _ message: [String: Any],
        replyHandler: (([String: Any]) -> Void)?,
        errorHandler: ((Error) -> Void)?
    )
    func updateApplicationContext(_ context: [String: Any]) throws
    /// Queued delivery for content that must not be dropped when the watch is unreachable.
    /// Used for execution payloads; the credential handshake keeps the single-slot
    /// application context (contract §10.2).
    func transferUserInfo(_ userInfo: [String: Any])
    /// Queued file delivery for content that can exceed the WatchConnectivity message and
    /// application-context limits (the plan and its load catalogue).
    func transferFile(_ fileURL: URL, metadata: [String: Any])
}

/// Thin adapter over WCSession. Keeping it behind a protocol lets the handoff logic run in
/// tests without a paired watch or a live WatchConnectivity session.
@MainActor
final class LiveWatchConnectivitySession: NSObject, WatchConnectivitySession, WCSessionDelegate {
    /// One adapter for the process. The app delegate activates it at launch, before the SwiftUI
    /// scene exists, so a background wake can receive a queued user-info transfer.
    static let shared = LiveWatchConnectivitySession()

    weak var delegate: WatchConnectivitySessionDelegate?
    private let session: WCSession?

    override init() {
        session = WCSession.isSupported() ? WCSession.default : nil
        super.init()
    }

    var isSupported: Bool { session != nil }
    var isPaired: Bool { session?.isPaired ?? false }
    var isWatchAppInstalled: Bool { session?.isWatchAppInstalled ?? false }
    var activationState: WCSessionActivationState { session?.activationState ?? .notActivated }
    var receivedApplicationContext: [String: Any] { session?.receivedApplicationContext ?? [:] }
    var isReachable: Bool { session?.isReachable ?? false }

    func sendMessage(
        _ message: [String: Any],
        replyHandler: (([String: Any]) -> Void)?,
        errorHandler: ((Error) -> Void)?
    ) {
        guard let session, session.activationState == .activated else {
            errorHandler?(WatchConnectivityError.unavailable)
            return
        }
        session.sendMessage(message, replyHandler: replyHandler, errorHandler: errorHandler)
    }

    func activate() {
        guard let session else { return }
        session.delegate = self
        session.activate()
    }

    func updateApplicationContext(_ context: [String: Any]) throws {
        guard let session else {
            throw WatchConnectivityError.unavailable
        }
        try session.updateApplicationContext(context)
    }

    /// Queues one user-info transfer on the wrapping session. The session is optional because an
    /// unsupported device has none; such a transfer is dropped here rather than failing, and
    /// WatchConnectivity owns retrying a queued delivery.
    func transferUserInfo(_ userInfo: [String: Any]) {
        session?.transferUserInfo(userInfo)
    }

    func transferFile(_ fileURL: URL, metadata: [String: Any]) {
        session?.transferFile(fileURL, metadata: metadata)
    }

    nonisolated func session(
        _ session: WCSession,
        activationDidCompleteWith activationState: WCSessionActivationState,
        error: Error?
    ) {
        Task { @MainActor in self.delegate?.watchConnectivityDidChange() }
    }

    nonisolated func sessionDidBecomeInactive(_ session: WCSession) {}

    nonisolated func sessionDidDeactivate(_ session: WCSession) {
        Task { @MainActor in
            self.delegate?.watchConnectivityDidChange()
            self.session?.activate()
        }
    }

    nonisolated func sessionWatchStateDidChange(_ session: WCSession) {
        Task { @MainActor in self.delegate?.watchConnectivityDidChange() }
    }

    nonisolated func session(_ session: WCSession, watchReachabilityChanged: Bool) {
        Task { @MainActor in self.delegate?.watchConnectivityDidChange() }
    }

    nonisolated func session(
        _ session: WCSession,
        didReceiveApplicationContext applicationContext: [String: Any]
    ) {
        guard let payload = WatchPayloadCoding.encode(applicationContext) else { return }
        Task { @MainActor in
            guard let applicationContext = WatchPayloadCoding.decode(payload) else { return }
            self.delegate?.watchConnectivityDidReceive(applicationContext)
        }
    }

    nonisolated func session(
        _ session: WCSession,
        didReceiveMessage message: [String: Any],
        replyHandler: @escaping ([String: Any]) -> Void
    ) {
        guard let payload = WatchPayloadCoding.encode(message) else {
            replyHandler(["kind": "unsupported"])
            return
        }
        let reply = WatchReplyHandler(call: replyHandler)
        Task { @MainActor in
            guard let message = WatchPayloadCoding.decode(payload) else {
                reply.call(["kind": "unsupported"])
                return
            }
            self.delegate?.watchConnectivityDidReceiveMessage(
                message, replyHandler: { reply.call($0) }
            )
        }
    }

    nonisolated func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any]) {
        guard let payload = WatchPayloadCoding.encode(userInfo) else { return }
        Task { @MainActor in
            guard let userInfo = WatchPayloadCoding.decode(payload) else { return }
            // The workout Live Activity is handled independently of the pairing coordinator: a
            // background launch may not have created the app model yet.
            WatchRestReceiver.shared.handleUserInfo(userInfo)
            if Self.isHandoffKind(userInfo["kind"] as? String) {
                // A ready coordinator owns the optimistic view and commit path; otherwise the
                // boundary-safe inbox takes durable ownership so the watch can hand off with no
                // app model alive. Routing exactly once is what prevents double processing.
                if let delegate = self.delegate, delegate.isReadyForHandoff {
                    delegate.watchConnectivityDidReceiveUserInfo(userInfo)
                } else {
                    WatchHandoffInbox.shared.handleUserInfo(userInfo)
                }
                return
            }
            self.delegate?.watchConnectivityDidReceiveUserInfo(userInfo)
        }
    }

    /// A queued file delivery is the ordered batch fallback for oversize handoff operations. The
    /// system may delete the delivered file once this callback returns, so it is copied to a
    /// private temporary URL before hopping to the main actor.
    nonisolated func session(_ session: WCSession, didReceive file: WCSessionFile) {
        let metadata = file.metadata ?? [:]
        guard (metadata["kind"] as? String) == WatchHandoffProtocol.Kind.file else { return }
        guard let copiedURL = Self.copyHandoffFile(file.fileURL) else { return }
        guard let metadataPayload = WatchPayloadCoding.encode(metadata) else { return }
        Task { @MainActor in
            defer { try? FileManager.default.removeItem(at: copiedURL) }
            guard let metadata = WatchPayloadCoding.decode(metadataPayload) else { return }
            if let delegate = self.delegate, delegate.isReadyForHandoff {
                delegate.watchConnectivityDidReceiveFile(copiedURL, metadata: metadata)
            } else {
                WatchHandoffInbox.shared.handleFile(copiedURL, metadata: metadata)
            }
        }
    }

    /// True for the user-info kinds that belong to the durable handoff channel rather than the
    /// status, health and rest channels the receiver and coordinator already own.
    private nonisolated static func isHandoffKind(_ kind: String?) -> Bool {
        kind == WatchHandoffProtocol.Kind.operation || kind == WatchHandoffProtocol.Kind.file
    }

    /// Copies a delivered handoff file to a private temporary URL so the main-actor reader does
    /// not race the system deleting the delivered file.
    private nonisolated static func copyHandoffFile(_ source: URL) -> URL? {
        let destination = FileManager.default.temporaryDirectory
            .appendingPathComponent("watch-handoff-\(UUID().uuidString).json")
        do {
            try FileManager.default.copyItem(at: source, to: destination)
            return destination
        } catch {
            return nil
        }
    }
}

/// A WatchConnectivity operation could not run because no activated watch session exists.
enum WatchConnectivityError: LocalizedError {
    case unavailable

    var errorDescription: String? {
        "Apple Watch connectivity is unavailable."
    }
}

/// A failed live-relay add-set that carries the exact request body the phone sent.
///
/// The body may have been renumbered before the send. A holdable failure must preserve that body
/// under the same idempotency key, not the watch's original pre-renumber request.
private struct RelayedAddSetFailure: Error {
    let underlying: Error
    let body: AddSetRequest
}

/// The phone-assigned set index for one handled handoff add-set, remembered by operation id.
///
/// A re-send after a lost acknowledgement must send the same request body the server stored its
/// idempotent receipt for. The phone's index merge depends on the workout's current sets, which
/// include the set the first attempt just committed, so recomputing it would change the body and
/// collide with the receipt. Remembering the assigned index keeps the retry stable, including
/// across a phone relaunch and a background-wake inbox.
struct RememberedHandoffAddSet: Codable {
    let operationId: String
    let workoutId: String
    let setIndex: Int
}

/// Durable, cross-launch memory of handoff add-set indices shared by the live coordinator and the
/// background-wake inbox.
///
/// A bounded recent-operation cache. The watch outbox is itself bounded (256 operations); this
/// keeps a generous retry tail without allowing UserDefaults and every subsequent rewrite to grow
/// without limit. The server's receipt window remains the ultimate bound on safe idempotent replay.
enum HandoffAddSetIndexMemory {
    static let defaultsKey = "watch.handoff.addSetIndexes.v1"
    static let maxEntries = 512

    static func entries(in defaults: UserDefaults) -> [RememberedHandoffAddSet] {
        guard let data = defaults.data(forKey: defaultsKey),
              let entries = try? JSONDecoder().decode(
                  [RememberedHandoffAddSet].self, from: data
              ) else { return [] }
        return entries
    }

    static func remembered(
        operationId: String,
        workoutId: String,
        in defaults: UserDefaults
    ) -> Int? {
        entries(in: defaults).last {
            $0.operationId == operationId && $0.workoutId == workoutId
        }?.setIndex
    }

    static func remember(
        _ setIndex: Int,
        operationId: String,
        workoutId: String,
        in defaults: UserDefaults
    ) {
        var entries = entries(in: defaults)
        entries.removeAll {
            $0.operationId == operationId && $0.workoutId == workoutId
        }
        entries.append(RememberedHandoffAddSet(
            operationId: operationId,
            workoutId: workoutId,
            setIndex: setIndex
        ))
        if entries.count > maxEntries {
            entries.removeFirst(entries.count - maxEntries)
        }
        if let data = try? JSONEncoder().encode(entries) {
            defaults.set(data, forKey: defaultsKey)
        }
    }
}

/// Coordinates the phone side of the Apple Watch pairing: minting credentials, pushing the issued
/// plan, and merging the sets and ratings the watch relays back.
@MainActor
final class WatchPairingCoordinator: ObservableObject {
    /// The pairing lifecycle shown in Settings.
    enum Phase: Equatable {
        case unavailable(String)
        case notPaired
        case waiting
        case configuring
        case paired
        case revoked
    }

    @Published private(set) var phase: Phase = .unavailable("Apple Watch support is unavailable.")
    @Published private(set) var link: PairedWatch?
    @Published private(set) var watchStatus: WatchWorkoutStatus?
    /// The last build the watch reported. Persisted because the status heartbeat is
    /// per-launch: the phone restarted five minutes ago has no idea which build is on the wrist
    /// until the watch app next writes, which is exactly when the athlete is trying to check.
    @Published private(set) var watchBuild: String?
    private(set) var localSetMap = LocalSetMap()
    private var lastPushedPlanKey: String?
    /// The phone's committed workout, so an incoming watch set can be merged against it.
    var currentWorkout: (() -> WorkoutDetail?)?
    /// Called when the watch session becomes active, so the phone can push the plan cache and
    /// the current execution before the athlete opens the watch.
    var onActivated: (() -> Void)?
    /// Applied after a relayed watch write so the phone's merged view stays current and a
    /// consumed phone-side plan preview cannot outlive the start that used it.
    var onRelayedWorkout: ((WorkoutDetail) -> Void)?
    /// Surfaces when the server accepted a watch set but dropped its plan-slot attribution.
    var onAttributionDropped: (() -> Void)?
    /// Called when the phone's own credential is refused while committing a relayed watch write.
    /// Relayed execution writes are authorised as the phone, so that 401 is the phone's credential
    /// failure, never the watch's. The relay reply to the watch is retryable and keeps its work.
    var onAuthenticationFailure: ((String?) -> Void)?
    /// Called when the watch reports its pending work, so a synced watch can settle an open
    /// reconciliation window instead of leaving it open for the full seven days.
    var onWatchStatus: ((WatchWorkoutStatus) -> Void)?
    /// A pause/resume request from the watch for a phone-owned session (#57). The host validates
    /// the workout and owner, applies the transition and records the event.
    var onPauseControl: ((PauseControlRequest) -> Void)?
    /// A watch-owned Health save that became terminal. The phone writes a minimal fallback so
    /// the session is still recorded in Health.
    var onHealthUnsaved: ((WatchHealthUnsaved) -> Void)?
    /// A form rating the watch relayed, so the phone keeps it as the exercise's one value.
    var onRelayedFormRating: ((String, Int) -> Void)?
    /// The watch's durable handoff protocol version from its latest status or capability message.
    /// Nil for a watch built before the handoff existed.
    private(set) var watchHandoffVersion: Int?
    /// Takes durable ownership of one verified handoff operation, keeping its original key,
    /// timestamps and provenance. The second argument is the authenticated watch device id from
    /// the envelope, used when the operation itself omits its device id.
    /// The third argument carries a definitive start refusal (issue #6) when the phone
    /// must hold the start as a conflict instead of pending; nil for an ordinary hold.
    var holdHandoffOperation: ((WatchHandoffOperation, String, ManualRecoveryRefusal?) async -> HeldReply)?
    /// Called after a relay attempt failed holdably and the phone took ownership of the operation
    /// through either the handoff or a live-relay hold callback. The outbox entry is marked
    /// attempted so its replay keeps the exact request body the server may have stored a receipt
    /// for rather than renumbering an add-set.
    var onHandoffOperationAttempted: ((String) -> Bool)?
    /// True when the phone's outbox already holds this operation id, so a re-delivery is
    /// acknowledged as accepted without appending or committing a second copy.
    var outboxHoldsOperation: ((String) -> Bool)?
    /// True when the phone's outbox has pending work a new watch operation must follow instead of
    /// committing ahead of it.
    var outboxHasPendingWork: (() -> Bool)?
    /// Called after the phone durably appended a handoff operation, so the phone drains the outbox
    /// without delaying the acknowledgement on a server round trip.
    var onHandoffOperationAccepted: (() -> Void)?
    /// Called when the watch link becomes revoked, locally or by the watch's own acknowledgement,
    /// so the phone can quarantine work the revoked watch already handed over. The argument is
    /// the device id of the watch that lost authorisation.
    var onWatchRevoked: ((String) -> Void)?
    @Published private(set) var isMinting = false
    @Published private(set) var isRevoking = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var isWatchPaired = false
    @Published private(set) var isWatchAppInstalled = false
    @Published private(set) var connectivitySpikeStatus: String?
    /// When the plan cache last reached the watch, and why it did not when the push was refused.
    @Published private(set) var lastPlanPushAt: Date?
    @Published private(set) var planPushProblem: String?

    private let client: IOSAPIClient
    private let store: PairedStore
    private let connectivity: WatchConnectivitySession?
    /// The phone capture, when wired, so watch set ids can be persisted beside queued telemetry.
    private let offline: OfflineCaptureCoordinator?
    private var session: IOSSession?
    private var homeBaseURL: String?
    private var pendingToken: String?
    /// Whether the WatchConnectivity application-context slot currently holds a token sent to the
    /// watch. The slot is a single retained value, so an acknowledgement must overwrite it with a
    /// tokenless context; this flag avoids sending that overwrite on every duplicate ack.
    private var applicationContextContainsToken = false
    private var retryTask: Task<Void, Never>?
    private var mintTask: Task<Void, Never>?
    private var retryAttempts = 0
    private var autoMintAttempts = 0
    private var configRebaselineAttempts = 0
    private var isActive = false
    /// The scene mapping last handed to WatchConnectivity in this launch.
    private var sentSceneMapping: (start: String?, end: String?)?
    /// Handoff envelopes waiting for the serial drain, in arrival order. Keeping the queue on the
    /// main actor (rather than spawning a Task per delivery) is what preserves FIFO across
    /// user-info and file deliveries.
    private var handoffQueue: [WatchHandoffEnvelope] = []
    private var isDrainingHandoff = false

    private static let watchBuildKey = "watch.build.last.v1"
    private static let revocationUnconfirmedMessage =
        "The Apple Watch is disabled on this iPhone, but the Home Server did not confirm "
        + "revocation. Check the server or pair the watch again."
    private let defaults: UserDefaults
    /// The paired server's identity, used by callers that must read server-scoped state fresh.
    var serverId: String? { store.serverId }

    init(
        client: IOSAPIClient,
        store: PairedStore,
        connectivity: WatchConnectivitySession? = nil,
        defaults: UserDefaults = .standard,
        offline: OfflineCaptureCoordinator? = nil
    ) {
        self.client = client
        self.store = store
        self.connectivity = connectivity
        self.offline = offline
        self.defaults = defaults
        self.link = store.watchLink
        self.watchBuild = defaults.string(forKey: Self.watchBuildKey)
        connectivity?.delegate = self
        refreshAvailability()
        updatePhase()
    }

    /// Records the server set id for a watch operation's local set identity in memory and in the
    /// capture, so queued telemetry for the same set is enriched before its first send.
    func recordSetID(deviceId: String?, localSetId: String, setId: Int) {
        localSetMap.record(deviceId: deviceId ?? "watch", localSetId: localSetId, setId: setId)
        offline?.recordWatchSetMapping(localSetId: localSetId, serverSetId: setId)
    }

    /// The server set id resolved for a watch local set identity, preferring the persisted capture
    /// mapping so it survives a phone relaunch.
    func serverSetID(deviceId: String, localSetId: String) -> Int? {
        offline?.capture?.localSetMappings?[localSetId]
            ?? localSetMap.serverSetId(deviceId: deviceId, localSetId: localSetId)
    }

    var canPair: Bool {
        guard isWatchPaired, !isMinting, !isRevoking else { return false }
        return validHomeBaseURL() != nil
    }

    var canRevoke: Bool {
        guard let link, !link.revoked, !isRevoking else { return false }
        return true
    }

    /// Runs the WP8 WatchConnectivity spike: a reachable-watch round trip carrying an id.
    func testConnectivity() {
        connectivitySpikeStatus = nil
        guard isActive, let link, !link.revoked, let connectivity else {
            connectivitySpikeStatus = "Pair the watch and open both apps first."
            return
        }
        guard connectivity.activationState == .activated else {
            connectivitySpikeStatus = "WatchConnectivity is not active yet."
            return
        }
        guard connectivity.isReachable else {
            connectivitySpikeStatus = "Watch is not reachable. Open the watch app."
            return
        }
        let requestID = UUID().uuidString.lowercased()
        let started = Date()
        // WCSession calls reply/error handlers on a background queue; @Sendable keeps these
        // closures nonisolated under the default MainActor isolation and only Sendable values
        // cross into the main-actor Task.
        connectivity.sendMessage(
            ["kind": "spike", "request_id": requestID],
            replyHandler: { @Sendable [weak self] reply in
                let echoed = reply["request_id"] as? String
                Task { @MainActor in
                    let elapsed = Int(Date().timeIntervalSince(started) * 1000)
                    self?.connectivitySpikeStatus = echoed == requestID
                        ? "Watch replied in \(elapsed) ms."
                        : "Watch replied with the wrong request id."
                }
            },
            errorHandler: { @Sendable [weak self] error in
                let message = error.localizedDescription
                Task { @MainActor in
                    self?.connectivitySpikeStatus = message
                }
            }
        )
    }

    var statusText: String {
        switch phase {
        case .unavailable(let message): return message
        case .notPaired: return "Not paired"
        case .waiting: return "Waiting for Apple Watch"
        case .configuring: return "Updating Apple Watch…"
        case .paired: return "Paired"
        case .revoked: return "Revoked"
        }
    }

    /// One actionable sentence when the link needs attention; nil when there is nothing to fix.
    ///
    /// "Installed" is the system's companion registry, which a direct install bypasses, so it is
    /// named separately from the credential state: the app can be on the wrist and still be
    /// unregistered. A personal team cannot register it through the Watch app at all — the watch
    /// refuses free-profile bundles — so the fix is a push from the Mac.
    var healthGuidance: String? {
        guard let connectivity, connectivity.isSupported else {
            return "This iPhone does not support Apple Watch connectivity."
        }
        guard connectivity.isPaired else {
            return "Pair an Apple Watch with this iPhone in the Watch app first."
        }
        guard let link else {
            return "Open Strength on the watch and pair it from this screen."
        }
        if link.revoked {
            return "This watch credential was revoked. Pair Apple Watch again to replace it."
        }
        if !isWatchAppInstalled {
            return "The watch app is on the wrist but iOS has not registered it. A personal-team "
                + "build cannot be installed from the Watch app; push it from the Mac with "
                + "scripts/install-watch.sh."
        }
        if link.ackEpoch < link.epoch {
            return "Waiting for the watch to acknowledge the new credential. Open the watch app "
                + "and keep it awake near the phone."
        }
        return nil
    }

    /// "3 min ago" for the last plan push, or the reason the last attempt did not deliver.
    var planDeliveryText: String {
        if let problem = planPushProblem { return problem }
        guard let lastPlanPushAt else { return "No plan pushed yet" }
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .short
        return "Pushed " + formatter.localizedString(for: lastPlanPushAt, relativeTo: Date())
    }

    var lastAckText: String? {
        guard let value = link?.lastAckAt, !value.isEmpty else { return nil }
        return value
    }

    var watchDeviceID: String? { link?.deviceID }

    var isWatchReachable: Bool { connectivity?.isReachable ?? false }

    /// True when the active app model can take durable handoff ownership itself. The session
    /// boundary routes handoff deliveries to `WatchHandoffInbox` when this is false, as it is on a
    /// cold background wake before `AppModel.onLaunch` installs the outbox callbacks.
    var isReadyForHandoff: Bool { isActive && holdHandoffOperation != nil }

    /// Whether this phone could still be missing the watch's events for a workout.
    func watchMayHavePendingWork(for workoutId: String) -> Bool {
        guard link?.revoked != true, watchDeviceID != nil else { return false }
        if let status = watchStatus {
            return status.hasPendingWork(for: workoutId)
        }
        // No heartbeat yet and no live connection: the phone cannot know what the watch has,
        // so it names it as pending. A synced watch settles the window explicitly.
        return !isWatchReachable
    }

    /// Delivers the plan and catalogue by file. Application context stays reserved for the
    /// credential handshake (contract §10.2), and plan + catalogue can exceed its 65 KB ceiling.
    @discardableResult
    func pushPlanCache(_ issued: IssuedPlanResponse) -> Bool {
        guard isActive, link?.revoked != true else { return false }
        guard let connectivity else {
            planPushProblem = "Apple Watch connectivity is unavailable."
            return false
        }
        guard connectivity.activationState == .activated else {
            planPushProblem = "WatchConnectivity is not active yet."
            return false
        }
        guard connectivity.isWatchAppInstalled else {
            planPushProblem = "The watch app is not registered. Install it from the Watch app."
            return false
        }
        guard let executionID = issued.executionID, !executionID.isEmpty else {
            planPushProblem = "The plan has no execution id yet."
            return false
        }
        let key = issued.issuedPlanId + ":" + executionID
        guard lastPushedPlanKey != key else { return true }
        let cache = WatchPlanCache(
            issuedPlanId: issued.issuedPlanId,
            executionId: executionID,
            forDate: issued.forDate,
            sessionType: issued.sessionType,
            expiresAt: issued.expiresAt,
            plan: issued.plan,
            loadCatalogue: issued.loadCatalogue,
            warnings: issued.warnings
        )
        do {
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("plan-cache-\(executionID).json")
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            try encoder.encode(cache).write(to: url, options: [.atomic])
            connectivity.transferFile(url, metadata: ["kind": "plan_cache", "execution_id": executionID])
            lastPushedPlanKey = key
            lastPlanPushAt = Date()
            planPushProblem = nil
            return true
        } catch {
            planPushProblem = "The plan file could not be prepared."
            return false
        }
    }

    func start(session: IOSSession, homeBaseURL: String?) {
        self.session = session
        self.homeBaseURL = homeBaseURL
        self.isActive = true
        retryAttempts = 0
        configRebaselineAttempts = 0
        connectivity?.delegate = self
        refreshAvailability()
        updatePhase()
        processReceivedContext()
        if connectivity?.activationState == .activated {
            sendHandoffCapability()
        }
        if let connectivity, connectivity.activationState != .activated {
            connectivity.activate()
        } else if link?.revoked == true {
            Task { await sendRevokedContext() }
        } else if link == nil {
            Task { await sendIfNeeded() }
        } else {
            // A tokenless duplicate lets a reinstalled watch ask for credentials again.
            Task { await sendCredential() }
        }
    }

    func updateSession(_ session: IOSSession, homeBaseURL: String?) {
        self.session = session
        self.homeBaseURL = homeBaseURL
        updatePhase()
        if let connectivity, connectivity.activationState != .activated {
            connectivity.activate()
        }
    }

    /// The connectivity a queued user-info push needs: an active link that is not revoked, and an
    /// activated session with the watch app installed. Returning nil means the caller declines the
    /// push instead of handing the payload to a session that would drop it.
    private func userInfoConnectivity() -> WatchConnectivitySession? {
        guard isActive,
              link?.revoked != true,
              let connectivity,
              connectivity.activationState == .activated,
              connectivity.isWatchAppInstalled else {
            return nil
        }
        return connectivity
    }

    /// The connectivity a handoff acknowledgement or capability advertisement needs: an active,
    /// non-revoked link and an activated session. A personal-team direct install reports
    /// `isWatchAppInstalled == false`, so these deliveries deliberately use a looser path than
    /// `userInfoConnectivity()`, which still gates the ordinary pushes.
    private func handoffConnectivity() -> WatchConnectivitySession? {
        guard isActive, let link, !link.revoked, let connectivity,
              connectivity.activationState == .activated else {
            return nil
        }
        return connectivity
    }

    /// Advertises durable handoff support so an updated watch switches from the live relay while a
    /// mixed pair keeps the live relay as its fallback. Sent synchronously from activation, start,
    /// foreground and link adoption so a following execution push cannot be overtaken by a late
    /// capability transfer.
    private func sendHandoffCapability() {
        guard let connectivity = handoffConnectivity(),
              let message = WatchHandoffCapability(
                  supported: true,
                  deviceId: link?.deviceID,
                  operations: WatchHandoffOperationSupport.names(
                      WatchHandoffOperationSupport.full
                  )
              ).message else { return }
        connectivity.transferUserInfo(message)
    }

    /// Queues one acknowledgement for the watch after its operation was durably owned, committed,
    /// or explicitly answered with retry/rejection.
    private func sendHandoffAck(_ ack: WatchHandoffAck) {
        guard let connectivity = handoffConnectivity(),
              let message = WatchHandoffAckFactory.message(for: ack) else { return }
        connectivity.transferUserInfo(message)
    }

    /// The queued user-info body for an execution handoff. The watch decodes the `"execution"`
    /// channel separately from status and rest, so the key and its single value are the contract.
    /// Returns nil when the payload cannot be built or encoded, letting the caller report the push
    /// as not delivered instead of sending an empty nudge.
    private func executionUserInfo(
        workout: WorkoutDetail,
        revision: Int,
        execution: ExecutionView? = nil,
        visits: [ExerciseVisit]? = nil,
        ratings: [ExerciseFormRating]? = nil,
        removedSetIds: [Int]? = nil,
        pause: WorkoutPauseState? = nil
    ) -> [String: Any]? {
        guard let payload = RemoteExecutionPayload(
            workout: workout,
            revision: revision,
            execution: execution,
            visits: visits,
            ratings: ratings,
            removedSetIds: removedSetIds,
            pause: pause
        ),
        let json = payload.encodedString() else { return nil }
        return ["execution": json]
    }

    /// The queued user-info body that tells the watch the phone's Health fallback was saved. Both
    /// keys are the watch's decode contract rather than presentation text.
    private func healthFallbackSavedUserInfo(_ workoutID: String) -> [String: Any] {
        [
            "kind": "health_fallback_saved",
            "workout_id": workoutID,
        ]
    }

    /// Sends the frozen plan snapshot, the phone-authored execution view and the phone's recorded
    /// sets to the watch. Queued rather than latest-wins so a nudge is not dropped while the watch
    /// is unreachable; the watch merges the execution view by watermark, unions the sets by server
    /// identity and ignores a plan that is not newer (contract §10.2, §10.5; DEC-RESOLVER-23).
    /// Best effort: the watch also refreshes on foreground, so a lost nudge is recoverable.
    @discardableResult
    func pushExecution(
        _ workout: WorkoutDetail,
        execution: ExecutionView? = nil,
        visits: [ExerciseVisit]? = nil,
        ratings: [ExerciseFormRating]? = nil,
        removedSetIds: [Int]? = nil,
        pause: WorkoutPauseState? = nil
    ) -> Bool {
        // A mutation response may omit the plan revision. The recorded sets must still reach the
        // watch, and a zero revision can never move its plan backwards because only a newer
        // revision is applied there.
        let revision = workout.planRevision ?? 0
        guard let connectivity = userInfoConnectivity(),
              let userInfo = executionUserInfo(
                workout: workout,
                revision: revision,
                execution: execution,
                visits: visits,
                ratings: ratings,
                removedSetIds: removedSetIds,
                pause: pause
              ) else {
            return false
        }
        connectivity.transferUserInfo(userInfo)
        return true
    }

    /// Tells the watch that this phone started a workout, so the wrist continues the same server
    /// session instead of offering a second start (which the server refuses with
    /// `workout_active`). A plan revision is not required here: the watch adopts the running
    /// session and reconciles its sets from the server. Queued like a plan nudge, so an
    /// unreachable watch still learns about the workout on its next launch.
    @discardableResult
    func pushStartedWorkout(_ workout: WorkoutDetail) -> Bool {
        guard let connectivity = userInfoConnectivity(),
              let userInfo = executionUserInfo(
                workout: workout,
                revision: workout.planRevision ?? 0
              ) else {
            return false
        }
        connectivity.transferUserInfo(userInfo)
        return true
    }

    /// Sends a pause/resume request to a watch-owned session (#57). Best effort over the queued
    /// user-info channel; the watch validates it against its own active session before applying
    /// the transition and mirroring the authoritative state back.
    @discardableResult
    func pushPauseControl(_ request: PauseControlRequest) -> Bool {
        guard let connectivity = handoffConnectivity() else { return false }
        connectivity.transferUserInfo(request.message)
        return true
    }

    /// Tells the watch the session is over so it stops a session it adopted, even when the phone
    /// itself is offline. Watch Connectivity is local: the message does not need the home server.
    /// When `saveHealth` is true the watch also finalises the Health workout it owns (heart rate
    /// and energy are on the wrist), and the phone does not write its own sample-less record.
    @discardableResult
    func pushEndedWorkout(_ end: WatchSessionEnd) -> Bool {
        guard let connectivity = userInfoConnectivity() else { return false }
        connectivity.transferUserInfo(end.message)
        return true
    }

    /// Tells the watch that the phone's minimal fallback reached Health, so the watch stops
    /// offering a retry that would duplicate the record.
    func pushHealthFallbackSaved(_ workoutID: String) {
        guard let connectivity = userInfoConnectivity() else { return }
        connectivity.transferUserInfo(healthFallbackSavedUserInfo(workoutID))
    }

    /// True when the watch's latest heartbeat says it holds a live HealthKit builder for this
    /// workout. The phone then leaves the Health save to the watch instead of writing a record
    /// without heart rate or energy.
    func watchIsRecordingHealth(for workoutID: String) -> Bool {
        guard let status = watchStatus,
              status.workoutId == workoutID,
              status.sessionId != nil,
              status.healthKitActive == true,
              let updated = ServerClock.parse(status.updatedAt),
              abs(updated.timeIntervalSinceNow) < 600 else {
            return false
        }
        // A stale heartbeat is not proof of a live builder. Falling back to the phone's own save
        // can duplicate a record, but never leaves the session with no Health workout at all.
        return true
    }

    func stop() {
        isActive = false
        cancelRetry()
        mintTask?.cancel()
        mintTask = nil
        pendingToken = nil
        session = nil
        // Unconsumed handoff deliveries stay with the watch; a stopped coordinator must not keep
        // working through a queue it can no longer acknowledge.
        handoffQueue.removeAll()
        connectivity?.delegate = nil
    }

    func reset() {
        stop()
        link = nil
        retryAttempts = 0
        autoMintAttempts = 0
        configRebaselineAttempts = 0
        store.watchMintIdempotencyKey = nil
        errorMessage = nil
        updatePhase()
    }

    /// The Idempotency-Key for the current watch-mint attempt.
    ///
    /// Reusing the key across a lost 201 lets the server replay the original watch credential
    /// instead of revoking it and minting a replacement. The key persists until the credential
    /// is adopted or the pairing is forgotten.
    private func mintIdempotencyKey() -> String {
        let retentionSeconds = max(
            60, cachedBootstrap?()?.capabilities.watchMintReceiptRetentionSeconds ?? 3_600
        )
        if let existing = store.watchMintIdempotencyKey, !existing.isEmpty {
            if let createdAt = store.watchMintIdempotencyKeyCreatedAt {
                if Date().timeIntervalSince(createdAt) <= TimeInterval(retentionSeconds) {
                    return existing
                }
            } else {
                // A key written by an older build has no age metadata. Give it one full receipt
                // window from upgrade before rotating it, preserving a potentially lost 201.
                store.watchMintIdempotencyKeyCreatedAt = Date()
                return existing
            }
        }
        let key = UUID().uuidString.lowercased()
        store.watchMintIdempotencyKey = key
        store.watchMintIdempotencyKeyCreatedAt = Date()
        return key
    }

    func pair() async {
        guard !isMinting, !isRevoking else { return }
        guard isWatchPaired else {
            errorMessage = "Pair an Apple Watch with this iPhone first."
            updatePhase()
            return
        }
        guard validHomeBaseURL() != nil else {
            errorMessage = "Set a valid Home Server before pairing the watch."
            updatePhase()
            return
        }
        guard let session = homeSession else {
            errorMessage = "Pair this iPhone with the server and set a valid Home Server first."
            updatePhase()
            return
        }
        isMinting = true
        autoMintAttempts = 0
        configRebaselineAttempts = 0
        errorMessage = nil
        defer {
            isMinting = false
            updatePhase()
        }
        do {
            let minted = try await client.mintWatch(
                session: session, idempotencyKey: mintIdempotencyKey()
            )
            await adopt(minted: minted, manual: true)
        } catch {
            report(error)
        }
    }

    func revoke() async {
        guard !isMinting, !isRevoking, let current = link, !current.revoked else { return }
        guard let session = homeSession else {
            errorMessage = "Set a valid Home Server before revoking the watch."
            updatePhase()
            return
        }
        isRevoking = true
        errorMessage = nil
        defer {
            isRevoking = false
            updatePhase()
        }
        // Fail closed locally before the server round trip: the link must stop authorising the
        // live relay immediately, and the watch is told to drop its token even if the server
        // answer is lost or the request never reaches it.
        await markRevoked(current)
        do {
            _ = try await client.revokeDevice(deviceId: current.deviceID, session: session)
            errorMessage = nil
        } catch let error as APIError where Self.isNotFound(error) {
            errorMessage = nil
        } catch {
            // The server may have revoked the watch before its response was lost, or may still
            // have it active. Either way this iPhone stays closed and retries on foreground.
            errorMessage = Self.revocationUnconfirmedMessage
            notifyAuthenticationFailure(error)
        }
    }

    func configurationChanged(homeBaseURL: String?) async {
        self.homeBaseURL = homeBaseURL
        retryAttempts = 0
        configRebaselineAttempts = 0
        updatePhase()
        guard isActive, let link, !link.revoked else { return }
        if let connectivity, connectivity.activationState == .activated {
            await sendCredential()
        }
    }

    func foreground(session: IOSSession, homeBaseURL: String?) async {
        self.session = session
        self.homeBaseURL = homeBaseURL
        isActive = true
        retryAttempts = 0
        autoMintAttempts = 0
        configRebaselineAttempts = 0
        refreshAvailability()
        if let connectivity, connectivity.activationState != .activated {
            connectivity.activate()
        }
        processReceivedContext()
        if connectivity?.activationState == .activated {
            sendHandoffCapability()
        }
        if link?.revoked == true {
            await sendRevokedContext()
            await confirmServerRevocation()
            updatePhase()
            return
        }
        await reconcileWithServer()
        updatePhase()
        if link == nil {
            await sendIfNeeded()
        } else {
            await sendCredential()
        }
    }

    private func adopt(minted: WatchMintResponse, manual: Bool) async {
        let next = PairedWatch(
            deviceID: minted.device.deviceId,
            label: minted.device.label,
            epoch: minted.device.credentialEpoch ?? 1,
            ackEpoch: 0,
            configVersion: 0,
            revoked: false,
            lastAckAt: nil
        )
        link = next
        store.watchLink = next
        store.watchMintIdempotencyKey = nil
        pendingToken = minted.token
        if manual {
            retryAttempts = 0
        }
        updatePhase()
        sendHandoffCapability()
        await sendCredential()
    }

    private func markRevoked(_ current: PairedWatch) async {
        var next = current
        next.revoked = true
        next.ackEpoch = 0
        link = next
        store.watchLink = next
        pendingToken = nil
        cancelRetry()
        onWatchRevoked?(next.deviceID)
        updatePhase()
        await sendRevokedContext()
    }

    /// Retries the idempotent server revocation for a link this iPhone already treats as revoked.
    /// This closes the window where the revoke request failed or its response was lost, and
    /// covers a revocation learned from the watch, without ever re-enabling the watch locally.
    private func confirmServerRevocation() async {
        guard let current = link, current.revoked, let session = homeSession else { return }
        do {
            _ = try await client.revokeDevice(deviceId: current.deviceID, session: session)
            if errorMessage == Self.revocationUnconfirmedMessage {
                errorMessage = nil
            }
        } catch let error as APIError where Self.isNotFound(error) {
            if errorMessage == Self.revocationUnconfirmedMessage {
                errorMessage = nil
            }
        } catch {
            _ = notifyAuthenticationFailure(error)
        }
    }

    private func reconcileWithServer() async {
        guard let session = homeSession, let current = link, !current.revoked else { return }
        do {
            let response = try await client.devices(session: session)
            let active = response.devices.first {
                $0.kind == "watch"
                    && $0.revokedAt == nil
                    && $0.parentDeviceId == session.deviceID
            }
            guard let active else {
                if isWatchPaired, autoMintAttempts < 2 {
                    requestFreshMint()
                } else {
                    errorMessage = "The watch is not active on the server. Tap Pair Apple Watch to rotate it."
                }
                return
            }
            let epoch = active.credentialEpoch ?? 0
            var next = current
            if next.deviceID != active.deviceId || next.epoch != epoch {
                next.deviceID = active.deviceId
                next.label = active.label
                next.epoch = epoch
                next.ackEpoch = 0
                next.configVersion = 0
                next.homeBaseURL = nil
                next.revoked = false
                link = next
                store.watchLink = next
                pendingToken = nil
                sendHandoffCapability()
            }
            updatePhase()
        } catch {
            // A foreground check must not create a watch token when the server is unreachable.
            report(error)
        }
    }

    private func mintForExistingLink(allowPendingToken: Bool = false) async {
        guard !isMinting else { return }
        guard allowPendingToken || pendingToken == nil else { return }
        guard let session = homeSession else {
            errorMessage = "Set a valid Home Server before pairing the watch."
            return
        }
        isMinting = true
        autoMintAttempts += 1
        errorMessage = nil
        defer {
            isMinting = false
            updatePhase()
        }
        do {
            let minted = try await client.mintWatch(
                session: session, idempotencyKey: mintIdempotencyKey()
            )
            guard isActive else { return }
            await adopt(minted: minted, manual: false)
        } catch {
            report(error)
        }
    }

    private func sendIfNeeded() async {
        guard isActive, let link, !link.revoked else { return }
        let needsToken = pendingToken != nil && link.ackEpoch < link.epoch
        let needsConfig = link.configVersion < store.watchConfigVersion
        let needsProbe = pendingToken == nil && link.ackEpoch < link.epoch
        guard needsToken || needsConfig || needsProbe else { return }
        await sendCredential()
    }

    private func sendCredential() async {
        guard isActive, let link, !link.revoked else { return }
        guard let homeBaseURL = validHomeBaseURL() else {
            errorMessage = "Set a valid Home Server before pairing the watch."
            return
        }
        guard let connectivity else {
            errorMessage = "Apple Watch support is unavailable."
            return
        }
        guard connectivity.activationState == .activated else {
            connectivity.activate()
            return
        }
        let token = pendingToken
        let context = WatchCredentialContext(
            epoch: link.epoch,
            configVersion: store.watchConfigVersion,
            homeBaseURL: homeBaseURL.absoluteString,
            deviceID: link.deviceID,
            serverId: store.serverId,
            pairingDeviceId: store.device?.deviceID,
            token: token,
            issuedAt: Self.timestamp(),
            status: .ready,
            startScene: WorkoutAutomation.shared.startScene?.jsonString,
            endScene: WorkoutAutomation.shared.endScene?.jsonString
        )
        do {
            try connectivity.updateApplicationContext(context.dictionary)
            applicationContextContainsToken = token != nil
            scheduleRetry()
        } catch {
            errorMessage = message(for: error)
            scheduleRetry()
        }
    }

    /// Re-sends the credential context and pushes the scene mapping on its own channel, so a
    /// changed choice reaches the watch even though the credential slot itself may be unchanged.
    func syncSceneMapping() async {
        sendSceneMapping(force: true)
        await sendCredential()
    }

    /// The scene mapping as a queued user-info transfer. It survives an unreachable watch and is
    /// re-delivered when the watch app next runs, which is what a preference needs.
    func sendSceneMapping(force: Bool = false) {
        guard let connectivity else { return }
        guard connectivity.activationState == .activated else {
            // The activation callback re-sends the mapping, so nothing is queued here.
            connectivity.activate()
            return
        }
        let start = WorkoutAutomation.shared.startScene?.jsonString
        let end = WorkoutAutomation.shared.endScene?.jsonString
        // A reachability change must not queue the same preference again and again.
        if !force, let sent = sentSceneMapping, sent.start == start, sent.end == end { return }
        sentSceneMapping = (start, end)
        connectivity.transferUserInfo(WatchSceneMapping.message(
            start: start,
            end: end,
            confirm: WorkoutAutomation.shared.confirmScenes
        ))
    }

    private func sendRevokedContext() async {
        writeRevokedContext()
    }

    /// Writes the tokenless revoked context to the application-context slot. Synchronous so an
    /// acknowledgement can clear a token-bearing slot without spawning a task that another ack
    /// could race.
    private func writeRevokedContext() {
        guard let link, let homeBaseURL = validHomeBaseURL(), let connectivity else { return }
        guard connectivity.activationState == .activated else { return }
        let context = WatchCredentialContext(
            epoch: link.epoch,
            configVersion: store.watchConfigVersion,
            homeBaseURL: homeBaseURL.absoluteString,
            deviceID: link.deviceID,
            serverId: store.serverId,
            pairingDeviceId: store.device?.deviceID,
            token: nil,
            issuedAt: Self.timestamp(),
            status: .revoked
        )
        do {
            try connectivity.updateApplicationContext(context.dictionary)
            applicationContextContainsToken = false
        } catch {
            // The next activation, foreground or retry overwrites the slot again.
        }
    }

    /// Overwrites a token-bearing application-context slot with the same tokenless ready context
    /// after the watch acknowledges the credential. The watch already holds the token in its own
    /// Keychain, so this only removes the extra copy from the shared slot. A newer pending token
    /// is never clobbered; its own acknowledgement will clear it.
    private func sendTokenlessContextIfNeeded(for current: PairedWatch) {
        guard applicationContextContainsToken, pendingToken == nil else { return }
        guard let link, !link.revoked,
              link.deviceID == current.deviceID,
              let homeBaseURL = validHomeBaseURL(),
              let connectivity else { return }
        guard connectivity.activationState == .activated else { return }
        let context = WatchCredentialContext(
            epoch: link.epoch,
            configVersion: store.watchConfigVersion,
            homeBaseURL: homeBaseURL.absoluteString,
            deviceID: link.deviceID,
            token: nil,
            issuedAt: Self.timestamp(),
            status: .ready,
            startScene: WorkoutAutomation.shared.startScene?.jsonString,
            endScene: WorkoutAutomation.shared.endScene?.jsonString
        )
        do {
            try connectivity.updateApplicationContext(context.dictionary)
            applicationContextContainsToken = false
        } catch {
            errorMessage = message(for: error)
            scheduleRetry()
        }
    }

    private func processReceivedContext() {
        guard let context = connectivity?.receivedApplicationContext, !context.isEmpty else { return }
        handle(context)
    }

    private func handle(_ dictionary: [String: Any]) {
        guard let ack = try? WatchAcknowledgement(dictionary: dictionary),
              let current = link else {
            return
        }
        if ack.deviceID != current.deviceID {
            handleDifferentDevice(ack, current: current)
        } else {
            handleSameDevice(ack, current: current)
        }
    }

    private func handleSameDevice(
        _ ack: WatchAcknowledgement,
        current: PairedWatch
    ) {
        switch ack.status {
        case .ready:
            // A revoked link is terminal until this phone mints and adopts a new credential. A
            // delayed ready acknowledgement from the old credential must not resurrect it.
            guard !current.revoked else { return }
            if ack.ackEpoch < current.epoch {
                // Same lineage, but the watch's acknowledgement is older than the current
                // credential. If we are already paired, this is a delayed/duplicate ack and
                // must not trigger another mint. Only an unacknowledged current credential
                // needs the deliberate replacement.
                guard current.ackEpoch < current.epoch, pendingToken == nil else { return }
                requestFreshMint()
                return
            }
            var next = current
            if ack.ackEpoch > current.epoch {
                // Same watch identity, newer server lineage state. Accept the watch's
                // persisted epoch; the token remains on the watch.
                next.epoch = ack.ackEpoch
            }
            next.ackEpoch = ack.ackEpoch
            next.configVersion = ack.configVersion
            next.homeBaseURL = ack.homeBaseURL
            next.lastAckAt = Self.timestamp()
            next.revoked = false
            link = next
            store.watchLink = next
            pendingToken = nil
            retryAttempts = 0
            cancelRetry()
            errorMessage = nil
            reconcileConfiguration(ack)
            sendTokenlessContextIfNeeded(for: next)
        case .missing:
            guard !current.revoked else { return }
            if ack.ackEpoch < current.epoch {
                guard current.ackEpoch < current.epoch, pendingToken == nil else { return }
                requestFreshMint()
                return
            }
            requestFreshMint(allowPendingToken: true)
        case .revoked:
            guard ack.ackEpoch >= current.epoch else { return }
            var next = current
            next.epoch = max(current.epoch, ack.ackEpoch)
            next.revoked = true
            next.ackEpoch = 0
            link = next
            store.watchLink = next
            pendingToken = nil
            cancelRetry()
            onWatchRevoked?(next.deviceID)
            if applicationContextContainsToken {
                writeRevokedContext()
            }
            updatePhase()
        }
    }

    private func handleDifferentDevice(
        _ ack: WatchAcknowledgement,
        current: PairedWatch
    ) {
        switch ack.status {
        case .ready, .missing:
            // Epochs from a different device lineage are not comparable. A tokenless probe
            // cannot replace a valid credential; mint one fresh epoch for this phone and
            // send a token-bearing context. Repeated stale acknowledgements are ignored while
            // that handoff is in flight or after the bounded automatic attempts are spent.
            guard !current.revoked,
                  pendingToken == nil,
                  !isMinting else {
                return
            }
            requestFreshMint()
        case .revoked:
            // A revocation for an unrelated watch must never change this phone's link.
            return
        }
    }

    private func requestFreshMint(allowPendingToken: Bool = false) {
        guard mintTask == nil, autoMintAttempts < 2 else {
            if mintTask == nil {
                errorMessage = "Could not recover the Apple Watch credential. Tap Pair Apple Watch again."
                updatePhase()
            }
            return
        }
        mintTask = Task { [weak self] in
            await self?.mintForExistingLink(allowPendingToken: allowPendingToken)
            self?.mintTask = nil
        }
    }

    private func reconcileConfiguration(_ ack: WatchAcknowledgement) {
        let desiredVersion = store.watchConfigVersion
        let desiredURL = validHomeBaseURL()?.absoluteString
        let urlMatches: Bool
        if let acknowledgedURL = ack.homeBaseURL, let desiredURL {
            urlMatches = acknowledgedURL == desiredURL
        } else {
            // Older watch builds did not include the URL; configVersion equality remains the
            // compatibility fallback. The next acknowledgement after this build includes it.
            urlMatches = true
        }

        if ack.configVersion > desiredVersion {
            // The watch is ahead (for example after a phone reinstall). Raise the phone's
            // desired version above it so future Home changes are not ignored as stale.
            guard configRebaselineAttempts < 2 else {
                errorMessage = "Could not reconcile the Apple Watch configuration. Tap Pair Apple Watch again."
                updatePhase()
                return
            }
            configRebaselineAttempts += 1
            store.watchConfigVersion = ack.configVersion + 1
            updatePhase()
            Task { await sendCredential() }
            return
        }
        if ack.configVersion < desiredVersion {
            guard configRebaselineAttempts < 2 else {
                errorMessage = "Could not reconcile the Apple Watch configuration. Tap Pair Apple Watch again."
                updatePhase()
                return
            }
            configRebaselineAttempts += 1
            updatePhase()
            Task { await sendCredential() }
            return
        }
        guard urlMatches else {
            guard configRebaselineAttempts < 2 else {
                errorMessage = "Could not reconcile the Apple Watch configuration. Tap Pair Apple Watch again."
                updatePhase()
                return
            }
            configRebaselineAttempts += 1
            store.bumpWatchConfigVersion()
            updatePhase()
            Task { await sendCredential() }
            return
        }
        configRebaselineAttempts = 0
        updatePhase()
    }

    private func scheduleRetry() {
        guard retryAttempts < 3 else { return }
        cancelRetry()
        let delay = [2, 10, 30][retryAttempts]
        retryAttempts += 1
        retryTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay) * 1_000_000_000)
            guard !Task.isCancelled else { return }
            await self?.sendCredential()
        }
    }

    private func cancelRetry() {
        retryTask?.cancel()
        retryTask = nil
    }

    private func refreshAvailability() {
        isWatchPaired = connectivity?.isPaired ?? false
        isWatchAppInstalled = connectivity?.isWatchAppInstalled ?? false
    }

    private func updatePhase() {
        guard let connectivity, connectivity.isSupported else {
            phase = .unavailable("Apple Watch support is unavailable.")
            return
        }
        guard connectivity.isPaired else {
            phase = .unavailable("Pair an Apple Watch with this iPhone first.")
            return
        }
        guard let link else {
            phase = .notPaired
            return
        }
        if link.revoked {
            phase = .revoked
            return
        }
        guard link.ackEpoch == link.epoch else {
            phase = .waiting
            return
        }
        guard let desiredURL = validHomeBaseURL()?.absoluteString else {
            phase = .unavailable("Set a valid Home Server before pairing the watch.")
            return
        }
        let homeMatches = link.homeBaseURL == nil || link.homeBaseURL == desiredURL
        if link.configVersion != store.watchConfigVersion || !homeMatches {
            phase = .configuring
        } else {
            phase = .paired
        }
    }

    private var homeSession: IOSSession? {
        guard let session, let home = validHomeBaseURL() else { return nil }
        return IOSSession(
            baseURL: home,
            token: session.token,
            deviceID: session.deviceID
        )
    }

    /// Set by `AppModel` before any relay can arrive.
    ///
    /// Taking ownership means writing the operation into the phone's durable ledger, so it
    /// survives a suspended watch, and answering with the phone's optimistic workout. Returning
    /// nil declines: the phone could not take the work, and the watch keeps it.
    /// What the phone did with a relayed write: keep the watch's operation, or take it and answer
    /// with whatever state it can honestly produce (nothing, for a session already finished).
    enum HeldReply {
        case declined
        case held(WorkoutDetail?)
    }

    var holdAddSet: ((AddSetRequest, String, String?, String) async -> HeldReply)?
    var holdRateForm: ((FormRatingRequest, String, String?, String) async -> HeldReply)?
    var holdExecutionEvents: (([ExecutionEvent], String, String) async -> Bool)?
    /// Takes ownership of a finish the phone cannot commit. The phone cannot hand back a
    /// completed workout — its totals are the server's — so this answers "held".
    var holdFinish: ((CompleteWorkoutRequest, String, String) async -> Bool)?
    /// The phone's last-known bootstrap, used to answer a watch that needs the clock while the
    /// server is unreachable.
    var cachedBootstrap: (() -> BootstrapResponse?)?

    // MARK: Durable handoff

    /// Queues a verified handoff envelope and starts the serial drain when it is not already
    /// running.
    ///
    /// Every delivery — user info or file — enters this one queue, so operations are handled
    /// strictly in arrival order and a later operation can never leapfrog an earlier one.
    private func enqueueHandoff(_ envelope: WatchHandoffEnvelope) {
        handoffQueue.append(envelope)
        guard !isDrainingHandoff else { return }
        isDrainingHandoff = true
        Task { @MainActor [weak self] in
            await self?.drainHandoffQueue()
        }
    }

    /// Drains queued envelopes one at a time, awaiting each operation's commit or durable append
    /// before starting the next.
    private func drainHandoffQueue() async {
        while !handoffQueue.isEmpty {
            let envelope = handoffQueue.removeFirst()
            await processHandoffEnvelope(envelope)
        }
        isDrainingHandoff = false
    }

    /// Validates the sender against the live pairing and processes each operation in order.
    ///
    /// A stale, revoked or unknown sender — including an envelope without a watch device id — is
    /// dropped without appending, committing or acknowledging; the watch keeps its own copy.
    private func processHandoffEnvelope(_ envelope: WatchHandoffEnvelope) async {
        guard let currentLink = link, !currentLink.revoked,
              let senderId = envelope.watchDeviceId,
              senderId == currentLink.deviceID else {
            return
        }
        var processed = Set<String>()
        for operation in envelope.operations {
            guard processed.insert(operation.operationId).inserted else { continue }
            // Re-check before each operation: a revocation or re-pair during a slow commit must
            // stop the rest of the batch without acknowledging work this link no longer owns.
            guard let liveLink = link, !liveLink.revoked,
                  liveLink.deviceID == senderId else { return }
            let ack = await processHandoffOperation(operation, senderId: senderId)
            // The operation may have suspended on a server call or a hold. If the link was
            // revoked or replaced meanwhile, do not acknowledge the work to a sender that no
            // longer owns it; quarantine anything the hold appended in that window.
            guard let liveLink = link, !liveLink.revoked,
                  liveLink.deviceID == senderId else {
                onWatchRevoked?(senderId)
                return
            }
            sendHandoffAck(ack)
        }
    }

    /// Processes one verified handoff operation and returns its acknowledgement.
    ///
    /// Dedup and ordering are decided before any server call: an operation the phone already holds
    /// is acknowledged as accepted without appending or committing it again, and an operation that
    /// must follow pending phone or watch work is appended to the same outbox with its original
    /// identity instead of leaping ahead. Only when the outbox is empty does the existing relay
    /// commit path run.
    private func processHandoffOperation(
        _ operation: WatchHandoffOperation,
        senderId: String
    ) async -> WatchHandoffAck {
        if outboxHoldsOperation?(operation.operationId) == true {
            return WatchHandoffAckFactory.acceptedHeld(operation.operationId)
        }
        let deviceID = operation.deviceId ?? senderId
        guard operation.decodedBody(stampingOriginDeviceId: deviceID) != nil else {
            let unsupported = operation.operation == .bootstrap || operation.operation == .today
            return WatchHandoffAckFactory.rejected(
                operation.operationId,
                code: unsupported
                    ? WatchHandoffRejectionCode.unsupportedOperation
                    : WatchHandoffRejectionCode.invalidOperation,
                message: unsupported
                    ? "This watch operation is not part of the durable handoff."
                    : "The watch operation could not be decoded."
            )
        }
        let prepared = preparedHandoffOperation(operation, senderId: senderId)
        let mustHold = outboxHasPendingWork?() == true
        let canRelay = validHomeBaseURL() != nil && session != nil
        if mustHold || !canRelay {
            let message = mustHold
                ? "The iPhone is still syncing queued work."
                : "The iPhone is not ready to commit watch operations yet."
            return await holdIncomingHandoff(
                prepared,
                senderId: senderId,
                unavailableMessage: message
            )
        }
        let baseURL = validHomeBaseURL()?.absoluteString
            ?? session?.baseURL.absoluteString
            ?? ""
        let request = handoffRelayRequest(
            for: prepared, deviceID: deviceID, baseURL: baseURL
        )
        let response = await relay(
            request, handoff: prepared, handoffSenderId: senderId
        )
        return WatchHandoffAckFactory.ack(for: response, operation: prepared)
    }

    /// Takes durable ownership through the app model's outbox callback, returning the ack the
    /// watch should act on. The drain is triggered without waiting for a server round trip.
    private func holdIncomingHandoff(
        _ operation: WatchHandoffOperation,
        senderId: String,
        unavailableMessage: String
    ) async -> WatchHandoffAck {
        guard let hold = holdHandoffOperation else {
            return WatchHandoffAckFactory.retry(
                operation.operationId, message: unavailableMessage
            )
        }
        switch await hold(operation, senderId, nil) {
        case .held(_):
            onHandoffOperationAccepted?()
            return WatchHandoffAckFactory.acceptedHeld(operation.operationId)
        case .declined:
            return WatchHandoffAckFactory.retry(
                operation.operationId,
                message: unavailableMessage
            )
        }
    }

    /// The live-relay request equivalent to one handoff operation, with the authenticated watch
    /// device id filled in when the operation omitted its own.
    private func handoffRelayRequest(
        for operation: WatchHandoffOperation,
        deviceID: String,
        baseURL: String
    ) -> WatchRelayRequest {
        let request = operation.relayRequest(baseURL: baseURL, token: "")
        guard request.deviceID == nil else { return request }
        return WatchRelayRequest(
            requestId: request.requestId,
            operation: request.operation,
            baseURL: request.baseURL,
            token: request.token,
            deviceID: deviceID,
            workoutId: request.workoutId,
            issuedPlanId: request.issuedPlanId,
            idempotencyKey: request.idempotencyKey,
            payload: request.payload
        )
    }

    /// Normalizes one verified handoff operation for both the commit and hold paths.
    ///
    /// An add-set gets the phone's origin stamp and index merge exactly as the live relay does,
    /// and the assigned index is remembered by operation id. A re-send after a lost
    /// acknowledgement then sends byte-for-byte the request the stored server receipt belongs to,
    /// even after a relaunch, instead of re-merging against the set the first attempt just
    /// committed and tripping the server's idempotency-conflict check.
    private func preparedHandoffOperation(
        _ operation: WatchHandoffOperation,
        senderId: String
    ) -> WatchHandoffOperation {
        guard operation.operation == .addSet else { return operation }
        let deviceID = operation.deviceId ?? senderId
        guard let payload = operation.payload,
              var body = WatchHandoffCoding.decodeSnakeCase(
                  AddSetRequest.self, from: payload
              ) else {
            return operation
        }
        body = body.withOriginDeviceId(body.originDeviceId ?? deviceID)
        if let originalIndex = body.setIndex {
            if let remembered = rememberedHandoffAddSetIndex(
                operationId: operation.operationId,
                workoutId: operation.workoutId
            ) {
                body = body.withSetIndex(remembered)
            } else {
                let existing = (currentWorkout?()?.sets ?? []).compactMap {
                    set -> (String, Int)? in
                    guard let value = set.setIndex else { return nil }
                    return (set.exerciseId, value)
                }
                let provisional = ProvisionalSet(
                    deviceId: deviceID,
                    localSetId: operation.operationId,
                    exerciseId: body.exerciseId,
                    setIndex: originalIndex,
                    planItemIndex: body.planItemIndex,
                    performedAt: body.performedAt
                )
                let merged = SetMerge.renumber(
                    [provisional],
                    existing: existing.map { (exerciseId: $0.0, setIndex: $0.1) }
                )
                if let assigned = merged.first?.setIndex {
                    body = body.withSetIndex(assigned)
                    rememberHandoffAddSetIndex(
                        assigned,
                        operationId: operation.operationId,
                        workoutId: operation.workoutId
                    )
                }
            }
        }
        guard let encoded = WatchHandoffCoding.encodeSnakeCase(body) else {
            return operation
        }
        return operation.withPayload(encoded)
    }

    /// The phone-assigned set index remembered for this handoff operation, if any.
    private func rememberedHandoffAddSetIndex(
        operationId: String,
        workoutId: String
    ) -> Int? {
        HandoffAddSetIndexMemory.remembered(
            operationId: operationId, workoutId: workoutId, in: defaults
        )
    }

    /// Remembers the assigned set index for this handoff add-set.
    ///
    /// The outbox replay also calls this when it renumbers a never-attempted watch set, so a
    /// duplicate handoff resend after the commit reproduces the identical request body and the
    /// server's idempotent receipt can absorb it.
    func rememberHandoffAddSetIndex(
        _ setIndex: Int,
        operationId: String,
        workoutId: String
    ) {
        HandoffAddSetIndexMemory.remember(
            setIndex,
            operationId: operationId,
            workoutId: workoutId,
            in: defaults
        )
    }

    /// Whether a committed relay response should replace the phone's current workout.
    ///
    /// A handoff operation can be re-sent after a lost acknowledgement; the server answers with
    /// the stored receipt, which can be older than the phone's own later state. Adopting that
    /// receipt for a start, set or correction would drop newer sets or form ratings, so an older
    /// in-progress receipt leaves the view alone. A removal is expected to shrink the set list, so
    /// it is compared with the removed row taken out: a receipt that also lacks newer rows is
    /// still rejected rather than replacing the view.
    private func shouldAdoptRelayedWorkout(
        _ receipt: WorkoutDetail,
        operation: WatchRelayOperation,
        removedSetId: Int? = nil
    ) -> Bool {
        switch operation {
        case .start, .addSet, .updateSet:
            break
        case .removeSet:
            guard removedSetId != nil else { return true }
        default:
            return true
        }
        guard let current = currentWorkout?(),
              current.workoutId == receipt.workoutId,
              current.status == "in_progress",
              receipt.status == "in_progress" else {
            return true
        }
        if let receiptRevision = receipt.planRevision,
           let currentRevision = current.planRevision,
           receiptRevision < currentRevision {
            return false
        }
        let receiptSetIds = Set((receipt.sets ?? []).compactMap(\.setId))
        var expectedCurrentSetIds = Set((current.sets ?? []).compactMap(\.setId))
        if let removedSetId { expectedCurrentSetIds.remove(removedSetId) }
        let receiptFormIds = Set((receipt.forms ?? []).compactMap(\.formId))
        let currentFormIds = Set((current.forms ?? []).compactMap(\.formId))
        let setsRegressed = !expectedCurrentSetIds.isSubset(of: receiptSetIds)
        let formsRegressed = (current.forms?.count ?? 0) > (receipt.forms?.count ?? 0)
            && receiptFormIds.isSubset(of: currentFormIds)
        return !(setsRegressed || formsRegressed)
    }

    /// Commits one watch operation with the phone's credential at the phone's paired Home origin.
    /// Neither the watch token nor the watch-supplied base URL that travelled with the request is
    /// used; the watch keeps its token for its direct path.
    ///
    /// Dispatch order is the enum order; each operation is handed to a dedicated helper so the
    /// authorisation choice, idempotency key and success side effects stay next to the call they
    /// protect. Any thrown error becomes a non-ok response; the shared catch is the only place
    /// that maps errors to the watch. The optional `handoff` context lets a holdable failure take
    /// durable ownership through the handoff outbox callback instead of the live-relay callbacks,
    /// so the operation keeps its original key, timestamps and provenance.
    private func relay(
        _ request: WatchRelayRequest,
        handoff: WatchHandoffOperation? = nil,
        handoffSenderId: String? = nil
    ) async -> WatchRelayResponse {
        do {
            // The phone is the only writer and always commits against its own paired Home
            // origin with its own credential. A watch-supplied origin or token is never used,
            // including for bootstrap: a relay request cannot make the phone call a watch-chosen
            // URL or forward a watch-chosen credential. The bootstrap read still returns the
            // server clock the watch needs before a start.
            guard let commitSession = homeSession else {
                throw APIError.transport("The iPhone session is unavailable.")
            }
            let coders = RelayCoders()
            switch request.operation {
            case .bootstrap:
                return try await relayBootstrap(
                    request, session: commitSession, coders: coders
                )
            case .today:
                return try await relayToday(request, session: commitSession, coders: coders)
            case .start:
                return try await relayStart(
                    request, session: commitSession, coders: coders, handoff: handoff
                )
            case .addSet:
                return try await relayAddSet(
                    request, session: commitSession, coders: coders, handoff: handoff
                )
            case .updateSet:
                return try await relayUpdateSet(
                    request, session: commitSession, coders: coders, handoff: handoff
                )
            case .removeSet:
                return try await relayRemoveSet(
                    request, session: commitSession, coders: coders, handoff: handoff
                )
            case .executionEvents:
                return try await relayExecutionEvents(
                    request, session: commitSession, coders: coders
                )
            case .finish:
                return try await relayFinish(request, session: commitSession, coders: coders)
            case .abandon:
                return try await relayAbandon(request, session: commitSession, coders: coders)
            case .rateForm:
                return try await relayRateForm(request, session: commitSession, coders: coders)
            }
        } catch {
            let addSetFailure = error as? RelayedAddSetFailure
            let relayError = addSetFailure?.underlying ?? error
            if let held = await heldResponse(
                for: request,
                error: relayError,
                coders: RelayCoders(),
                handoff: handoff,
                handoffSenderId: handoffSenderId,
                addSetBody: addSetFailure?.body
            ) {
                return held
            }
            let api = relayError as? APIError
            // A handoff envelope's start that the server definitively refused because its
            // plan can no longer bind is held on the phone as a conflict and acknowledged
            // held (issue #6), so the watch's later operations join the group here and the
            // manual-save offer appears on iOS. A live-relay start with no envelope keeps
            // today's behaviour: the refusal reaches the watch and stays watch-side.
            if let handoff, request.operation == .start, let api {
                let startBody = handoff.payload.flatMap {
                    WatchHandoffCoding.decodeSnakeCase(StartWorkoutRequest.self, from: $0)
                }
                let executionId = startBody?.executionId ?? handoff.workoutId
                let disposition = ManualRecoveryPolicy.disposition(
                    for: api, executionId: executionId
                )
                if disposition == .consumedByThisExecution {
                    // The workout exists on the server; acknowledging held removes the
                    // watch's start and its dependents relay normally. Nothing is held:
                    // there is no refused group to save.
                    return relayHeld(request, payload: nil)
                }
                let refusal: ManualRecoveryRefusal?
                switch disposition {
                case .offer, .consumedUnverified:
                    refusal = api.code.map {
                        ManualRecoveryRefusal(
                            code: $0,
                            status: api.statusCode ?? 409,
                            message: message(for: relayError),
                            verified: false
                        )
                    }
                case .consumedByOtherWorkout:
                    refusal = api.code.map {
                        ManualRecoveryRefusal(
                            code: $0,
                            status: api.statusCode ?? 410,
                            message: message(for: relayError),
                            verified: true
                        )
                    }
                case .keepPending:
                    // A 408/429 refusal keeps the start pending on the phone instead of
                    // conflicting it on the watch.
                    refusal = nil
                case .authentication, .consumedByThisExecution, .conflictNoOffer,
                     .notDefinitive:
                    refusal = nil
                }
                if disposition == .offer || disposition == .consumedByOtherWorkout
                    || disposition == .consumedUnverified || disposition == .keepPending,
                   let hold = holdHandoffOperation {
                    let senderId = handoffSenderId ?? handoff.deviceId ?? link?.deviceID ?? ""
                    if case .held = await hold(handoff, senderId, refusal) {
                        if let key = request.idempotencyKey {
                            client.discardPendingOperation(key)
                        }
                        // A refused start is already held attempted as a conflict; the
                        // attempted marker would flip it back to pending and clear the
                        // refusal. Only an ordinary pending hold needs it.
                        if refusal == nil, !(onHandoffOperationAttempted?(handoff.operationId) ?? true) {
                            return relayAttemptMarkerRetry(request)
                        }
                        onHandoffOperationAccepted?()
                        return relayHeld(request, payload: nil)
                    }
                }
            }
            // Every relayed operation now uses the phone's credential, so a 401 here says the
            // phone needs to pair again, not that the watch token is dead. Keep the watch
            // operation retryable and let the phone's own invalidation path handle its credential.
            if let api, api.isAuthenticationFailure {
                let failure = api.errorDescription
                Task { @MainActor [weak self] in
                    self?.onAuthenticationFailure?(failure)
                }
                return WatchRelayResponse(
                    requestId: request.requestId,
                    ok: false,
                    errorMessage: message(for: relayError),
                    retryable: true,
                    errorCode: "phone_authentication_required"
                )
            }
            let fields = api?.fields ?? [:]
            let details = api?.details ?? [:]
            return WatchRelayResponse(
                requestId: request.requestId,
                ok: false,
                errorMessage: message(for: relayError),
                retryable: Self.isRetryable(relayError),
                errorCode: api?.code,
                errorStatus: api?.statusCode,
                errorFields: fields.isEmpty ? nil : fields,
                errorDetails: details.isEmpty ? nil : details
            )
        }
    }

    /// Answer a relayed operation the server could not accept by taking durable ownership of it.
    ///
    /// Only failures that say nothing about validity are held: a transport failure or a 5xx. A
    /// 4xx is the server's answer and must reach the watch as a rejection (O7). The reply carries
    /// the phone's optimistic state, so the watch applies the same view a commit would have given
    /// it, and the entry survives a watch that is suspended a second later.
    ///
    /// A durable-handoff operation takes ownership through `holdHandoffOperation` for every kind,
    /// including a start and an abandon that the live relay has no per-kind hold callback for. The
    /// handoff callback preserves the original key and provenance rather than minting new ones.
    private func heldResponse(
        for request: WatchRelayRequest,
        error: Error,
        coders: RelayCoders,
        handoff: WatchHandoffOperation? = nil,
        handoffSenderId: String? = nil,
        addSetBody: AddSetRequest? = nil
    ) async -> WatchRelayResponse? {
        guard Self.isHoldable(error) else { return nil }
        if let handoff {
            guard let hold = holdHandoffOperation else { return nil }
            let senderId = handoffSenderId ?? handoff.deviceId ?? link?.deviceID ?? ""
            switch await hold(handoff, senderId, nil) {
            case .held(let detail):
                // The phone's outbox now owns the retry; a journal entry from the failed relay
                // attempt would be a second owner and could replay with a differently encoded
                // body, so drop it before acknowledging the watch.
                if let key = request.idempotencyKey {
                    client.discardPendingOperation(key)
                }
                guard onHandoffOperationAttempted?(handoff.operationId) ?? true else {
                    return relayAttemptMarkerRetry(request)
                }
                onHandoffOperationAccepted?()
                return relayHeld(request, payload: detail.flatMap { coders.encode($0) })
            case .declined:
                return nil
            }
        }
        switch request.operation {
        case .addSet:
            guard let key = request.idempotencyKey,
                  let workoutId = request.workoutId,
                  let body = addSetBody
                    ?? (try? coders.payload(AddSetRequest.self, from: request)),
                  case .held(let held)? = await holdAddSet?(
                      body, key, request.deviceID, workoutId
                  ) else { return nil }
            guard onHandoffOperationAttempted?(key) ?? true else {
                return relayAttemptMarkerRetry(request)
            }
            return relayHeld(request, payload: held.flatMap { coders.encode($0) })
        case .rateForm:
            guard let key = request.idempotencyKey,
                  let workoutId = request.workoutId,
                  let body = try? coders.payload(FormRatingRequest.self, from: request),
                  case .held(let held)? = await holdRateForm?(
                      body, key, request.deviceID, workoutId
                  ) else { return nil }
            return relayHeld(request, payload: held.flatMap { coders.encode($0) })
        case .executionEvents:
            guard let key = request.idempotencyKey,
                  let workoutId = request.workoutId,
                  let events = try? coders.payload(
                      ExecutionEventsRequest.self, from: request
                  ).events,
                  await holdExecutionEvents?(events, key, workoutId) == true else { return nil }
            let object: [String: Any] = [
                "workout_id": workoutId,
                "accepted": events.map(\.eventId),
                "duplicates": [String](),
                "received_at": ExecutionEvent.nowISO(),
            ]
            guard let data = try? JSONSerialization.data(withJSONObject: object) else {
                return nil
            }
            return relaySuccess(request, payload: data)
        case .bootstrap:
            guard let bootstrap = cachedBootstrap?() else { return nil }
            return relaySuccess(request, payload: coders.encode(bootstrap))
        case .finish:
            guard let key = request.idempotencyKey,
                  let workoutId = request.workoutId,
                  let body = try? coders.payload(CompleteWorkoutRequest.self, from: request),
                  await holdFinish?(body, key, workoutId) == true else { return nil }
            // The phone cannot build the completed workout — its totals are the server's — so the
            // acknowledgement says "owned" and the watch keeps its local finished state.
            return relayHeld(request, payload: nil)
        case .start, .abandon, .updateSet, .removeSet, .today:
            // A start binds at first sync through the watch's own queue (D13), an abandon is the
            // safety valve that only means something once the server hears it, and a correction
            // or removal relayed live has no per-kind hold callback: the watch keeps its ledger
            // entry and the durable handoff retries it with its original identity.
            return nil
        }
    }

    /// Acknowledge a held write: the phone owns it, and the body (if any) is the state it can
    /// honestly produce. A session the phone already finished has no body to give.
    private func relayHeld(_ request: WatchRelayRequest, payload: Data?) -> WatchRelayResponse {
        WatchRelayResponse(
            requestId: request.requestId, ok: true, payload: payload, held: true
        )
    }

    private func relayAttemptMarkerRetry(_ request: WatchRelayRequest) -> WatchRelayResponse {
        WatchRelayResponse(
            requestId: request.requestId,
            ok: false,
            errorMessage: "The iPhone could not record the send attempt. Keep this operation on the watch and retry.",
            retryable: true,
            errorCode: "handoff_attempt_marker_failed"
        )
    }

    /// Whether a relay failure leaves the operation valid but undelivered.
    private static func isHoldable(_ error: Error) -> Bool {
        guard let api = error as? APIError else { return false }
        switch api {
        case .transport, .decoding:
            return true
        case .server(let status, _, _, _, _), .http(let status, _, _):
            return status >= 500
        default:
            return false
        }
    }

    /// Reads the bootstrap clock for the watch. It uses the phone's pinned Home session like every
    /// other relayed operation; the watch token and watch-supplied origin are ignored.
    private func relayBootstrap(
        _ request: WatchRelayRequest,
        session: IOSSession,
        coders: RelayCoders
    ) async throws -> WatchRelayResponse {
        let value = try await client.bootstrap(session: session)
        return relaySuccess(request, payload: coders.encode(value))
    }

    /// Relays the authoritative Today snapshot using the phone's credential. This is a read-only
    /// fallback for the watch's set-index collision repair when it has no direct token/path.
    private func relayToday(
        _ request: WatchRelayRequest,
        session: IOSSession,
        coders: RelayCoders
    ) async throws -> WatchRelayResponse {
        let value = try await client.today(session: session)
        return relaySuccess(request, payload: coders.encode(value))
    }

    /// Relays a start. The plan id and idempotency key must have travelled with the request:
    /// a missing one is a malformed relay, not a transport failure, so it maps to a 400.
    private func relayStart(
        _ request: WatchRelayRequest,
        session: IOSSession,
        coders: RelayCoders,
        handoff: WatchHandoffOperation? = nil
    ) async throws -> WatchRelayResponse {
        let startBody = try? coders.payload(StartWorkoutRequest.self, from: request)
        guard let issuedPlanId = request.issuedPlanId ?? startBody?.issuedPlanId,
              let key = request.idempotencyKey else {
            throw APIError.http(status: 400, message: "start relay is incomplete", fields: [:])
        }
        client.discardPendingOperation(key)
        let value: WorkoutDetail
        do {
            value = try await client.startWorkout(
                issuedPlanId: issuedPlanId,
                executionId: startBody?.executionId,
                startedAt: startBody?.startedAt,
                session: session,
                idempotencyKey: key,
                journaling: false
            )
        } catch {
            client.discardPendingOperation(key)
            throw error
        }
        if handoff == nil || shouldAdoptRelayedWorkout(value, operation: .start) {
            onRelayedWorkout?(value)
        }
        return relaySuccess(request, payload: coders.encode(value))
    }

    /// Relays a set the watch captured. The phone commits it, fills in the origin device only
    /// when the body does not already carry one, and
    /// merges the requested index against the phone's known sets before sending; the relayed
    /// response then seeds the local-to-server set id map for the execution events that follow.
    private func relayAddSet(
        _ request: WatchRelayRequest,
        session: IOSSession,
        coders: RelayCoders,
        handoff: WatchHandoffOperation? = nil
    ) async throws -> WatchRelayResponse {
        guard let workoutId = request.workoutId, let key = request.idempotencyKey else {
            throw APIError.http(status: 400, message: "set relay is incomplete", fields: [:])
        }
        var body = try coders.payload(AddSetRequest.self, from: request)
        // The watch captured it; the phone remains the authenticated committer. A body that
        // already names its origin keeps it: request.deviceID is the current session's device,
        // so re-stamping a set captured before a re-pair would resend the same idempotency key
        // with a different body and earn an idempotency_conflict instead of the stored receipt
        // (#42 item 5). Only fill the origin in when the body omitted it.
        let originDeviceId = body.originDeviceId ?? request.deviceID
        body = body.withOriginDeviceId(originDeviceId)
        if let remembered = rememberedHandoffAddSetIndex(
               operationId: key, workoutId: workoutId
           ),
           body.setIndex != nil {
            // A re-send after a lost acknowledgement repeats the body the first attempt sent; the
            // server's stored receipt then replays instead of answering idempotency-conflict.
            body = body.withSetIndex(remembered)
        } else if let index = body.setIndex {
            let existing = (currentWorkout?()?.sets ?? []).compactMap { set -> (String, Int)? in
                guard let value = set.setIndex else { return nil }
                return (set.exerciseId, value)
            }
            let provisional = ProvisionalSet(
                deviceId: originDeviceId ?? "watch",
                localSetId: key,
                exerciseId: body.exerciseId,
                setIndex: index,
                planItemIndex: body.planItemIndex,
                performedAt: body.performedAt
            )
            let merged = SetMerge.renumber(
                [provisional],
                existing: existing.map { (exerciseId: $0.0, setIndex: $0.1) }
            )
            if let assigned = merged.first?.setIndex {
                if assigned != index {
                    body = body.withSetIndex(assigned)
                }
                rememberHandoffAddSetIndex(
                    assigned,
                    operationId: key,
                    workoutId: workoutId
                )
            }
        }
        let knownServerSetIDs = Set(
            (currentWorkout?()?.sets ?? []).compactMap(\.setId).filter { $0 > 0 }
        )
        let value: WorkoutDetail
        do {
            value = try await client.addSet(
                workoutId: workoutId,
                body: body,
                session: session,
                idempotencyKey: key,
                journaling: false
            )
        } catch {
            // A holdable failure must queue the body actually sent, not the watch's pre-renumber
            // request. The outer relay catch owns the hold/error response and needs this body.
            throw RelayedAddSetFailure(underlying: error, body: body)
        }
        if let setId = AddSetTargetResolver.serverSetID(
            for: body,
            originDeviceId: originDeviceId,
            in: value,
            knownServerSetIDs: knownServerSetIDs,
            mappedSetIDs: localSetMap.serverSetIDs
        ) {
            recordSetID(deviceId: originDeviceId, localSetId: key, setId: setId)
        }
        if value.attributionDropped != nil {
            onAttributionDropped?()
        }
        if handoff == nil || shouldAdoptRelayedWorkout(value, operation: .addSet) {
            onRelayedWorkout?(value)
        }
        return relaySuccess(request, payload: coders.encode(value))
    }

    /// Relays a correction to a server-confirmed set. The watch keeps the set's server identity
    /// and the phone commits with its own credential and the watch's original idempotency key.
    private func relayUpdateSet(
        _ request: WatchRelayRequest,
        session: IOSSession,
        coders: RelayCoders,
        handoff: WatchHandoffOperation? = nil
    ) async throws -> WatchRelayResponse {
        guard let workoutId = request.workoutId, let key = request.idempotencyKey else {
            throw APIError.http(
                status: 400, message: "update-set relay is incomplete", fields: [:]
            )
        }
        let body = try coders.payload(UpdateSetRequest.self, from: request)
        // The watch operation's retry is owned by the handoff or the outbox, never the phone's
        // mutation journal; dropping any journal entry for this key keeps one owner and avoids a
        // journal conflict if the outbox later re-encodes the same body.
        client.discardPendingOperation(key)
        let value: WorkoutDetail
        do {
            value = try await client.updateSet(
                workoutId: workoutId,
                body: body,
                session: session,
                idempotencyKey: key,
                journaling: false
            )
        } catch {
            client.discardPendingOperation(key)
            throw error
        }
        if handoff == nil || shouldAdoptRelayedWorkout(value, operation: .updateSet) {
            onRelayedWorkout?(value)
        }
        return relaySuccess(request, payload: coders.encode(value))
    }

    /// Relays a removal of a server-confirmed set. The watch keeps the operation identity and the
    /// phone commits with its own credential; a removal the phone adopts is already absent from
    /// the server snapshot it returns.
    private func relayRemoveSet(
        _ request: WatchRelayRequest,
        session: IOSSession,
        coders: RelayCoders,
        handoff: WatchHandoffOperation? = nil
    ) async throws -> WatchRelayResponse {
        guard let workoutId = request.workoutId, let key = request.idempotencyKey else {
            throw APIError.http(
                status: 400, message: "remove-set relay is incomplete", fields: [:]
            )
        }
        let body = try coders.payload(RemoveSetRequest.self, from: request)
        client.discardPendingOperation(key)
        let value: WorkoutDetail
        do {
            value = try await client.removeSet(
                workoutId: workoutId,
                body: body,
                session: session,
                idempotencyKey: key,
                journaling: false
            )
        } catch {
            client.discardPendingOperation(key)
            throw error
        }
        if handoff == nil
            || shouldAdoptRelayedWorkout(
                value, operation: .removeSet, removedSetId: body.setId
            ) {
            onRelayedWorkout?(value)
        }
        return relaySuccess(request, payload: coders.encode(value))
    }

    /// Relays execution events. This does not update the phone's merged workout: events carry no
    /// authoritative set list, and `onRelayedWorkout` is reserved for calls that return one.
    private func relayExecutionEvents(
        _ request: WatchRelayRequest,
        session: IOSSession,
        coders: RelayCoders
    ) async throws -> WatchRelayResponse {
        guard let workoutId = request.workoutId, let key = request.idempotencyKey else {
            throw APIError.http(status: 400, message: "event relay is incomplete", fields: [:])
        }
        let deviceID = request.deviceID ?? "watch"
        let events = try coders.payload(ExecutionEventsRequest.self, from: request).events.map {
            event -> ExecutionEvent in
            guard let localSetId = event.localSetId else { return event }
            return event.attaching(
                setId: serverSetID(deviceId: deviceID, localSetId: localSetId)
            )
        }
        let value = try await client.submitExecutionEvents(
            workoutId: workoutId,
            events: events,
            session: session,
            idempotencyKey: key
        )
        return relaySuccess(request, payload: coders.encode(value))
    }

    /// Relays the finish. Journaling is off because the watch already holds the local record.
    private func relayFinish(
        _ request: WatchRelayRequest,
        session: IOSSession,
        coders: RelayCoders
    ) async throws -> WatchRelayResponse {
        guard let workoutId = request.workoutId, let key = request.idempotencyKey else {
            throw APIError.http(status: 400, message: "finish relay is incomplete", fields: [:])
        }
        var body = try coders.payload(CompleteWorkoutRequest.self, from: request)
        // A watch finish relayed while this phone still has queued work for the session names
        // the phone as pending, so the server opens a window for work the wrist never saw ack.
        if let phoneDeviceID = session.deviceID {
            let outboxPending = offline?.currentOutboxOperations().contains {
                $0.workoutId == workoutId && $0.state == .pending
            } ?? false
            let journalPending = client.pendingMutations(
                for: session, preservedServerId: store.serverId
            ).contains { $0.targetId == workoutId }
            if outboxPending || journalPending {
                var devices = body.pendingDevices ?? []
                if !devices.contains(phoneDeviceID) { devices.append(phoneDeviceID) }
                body = CompleteWorkoutRequest(
                    sessionRpe: body.sessionRpe,
                    notRecorded: body.notRecorded,
                    durationMin: body.durationMin,
                    notes: body.notes,
                    endedAt: body.endedAt,
                    productivity: body.productivity,
                    pendingDevices: devices
                )
            }
        }
        let value = try await client.completeWorkout(
            workoutId: workoutId,
            body: body,
            session: session,
            idempotencyKey: key,
            journaling: false
        )
        onRelayedWorkout?(value)
        return relaySuccess(request, payload: coders.encode(value))
    }

    /// Relays an abandonment. The local record is the watch's to clear, so nothing is returned
    /// to the caller beyond the server's acknowledgement.
    private func relayAbandon(
        _ request: WatchRelayRequest,
        session: IOSSession,
        coders: RelayCoders
    ) async throws -> WatchRelayResponse {
        guard let workoutId = request.workoutId, let key = request.idempotencyKey else {
            throw APIError.http(status: 400, message: "abandon relay is incomplete", fields: [:])
        }
        client.discardPendingOperation(key)
        let value: WorkoutDetail
        do {
            value = try await client.abandonWorkout(
                workoutId: workoutId,
                session: session,
                idempotencyKey: key,
                journaling: false
            )
        } catch {
            client.discardPendingOperation(key)
            throw error
        }
        onRelayedWorkout?(value)
        return relaySuccess(request, payload: coders.encode(value))
    }

    /// Relays the session's one form rating and hands it to the phone so both devices keep the
    /// same value.
    private func relayRateForm(
        _ request: WatchRelayRequest,
        session: IOSSession,
        coders: RelayCoders
    ) async throws -> WatchRelayResponse {
        guard let workoutId = request.workoutId, let key = request.idempotencyKey else {
            throw APIError.http(status: 400, message: "form relay is incomplete", fields: [:])
        }
        let body = try coders.payload(FormRatingRequest.self, from: request)
        let value = try await client.rateForm(
            workoutId: workoutId,
            body: body,
            session: session,
            idempotencyKey: key,
            journaling: false
        )
        onRelayedFormRating?(body.exerciseId, body.rating)
        return relaySuccess(request, payload: coders.encode(value))
    }

    /// The shape every successful relay returns: the request id, an ok flag and an encoded body.
    private func relaySuccess(_ request: WatchRelayRequest, payload: Data?) -> WatchRelayResponse {
        WatchRelayResponse(requestId: request.requestId, ok: true, payload: payload)
    }

    /// JSON coders configured for the relay wire format, plus the two conversions every
    /// operation branch needs. Created per request so the strategies are never shared across
    /// concurrent relays.
    private struct RelayCoders {
        private let decoder: JSONDecoder
        private let encoder: JSONEncoder

        init() {
            let decoder = JSONDecoder()
            decoder.keyDecodingStrategy = .convertFromSnakeCase
            let encoder = JSONEncoder()
            encoder.keyEncodingStrategy = .convertToSnakeCase
            self.decoder = decoder
            self.encoder = encoder
        }

        /// Decodes the relay payload, treating a missing body as a decoding failure.
        func payload<T: Decodable>(_ type: T.Type, from request: WatchRelayRequest) throws -> T {
            guard let data = request.payload else {
                throw APIError.decoding
            }
            return try decoder.decode(T.self, from: data)
        }

        /// Encodes a response body; an unencodable value yields no payload rather than failing
        /// a write the server already accepted.
        func encode<T: Encodable>(_ value: T) -> Data? {
            try? encoder.encode(value)
        }
    }

    /// A failure the watch should keep queued. The phone's own server connection can fail even
    /// while WatchConnectivity is healthy, so those errors must not become watch-side conflicts.
    private static func isRetryable(_ error: Error) -> Bool {
        guard let api = error as? APIError else { return true }
        switch api {
        case .transport, .decoding:
            return true
        case .server(let status, _, _, _, _), .http(let status, _, _):
            return status >= 500 || status == 408 || status == 429
        default:
            return false
        }
    }

    private func validHomeBaseURL() -> URL? {
        guard let homeBaseURL, !homeBaseURL.isEmpty else { return nil }
        return try? IOSAPIClient.validatedBaseURL(homeBaseURL)
    }

    private func message(for error: Error) -> String {
        if let api = error as? APIError {
            switch api {
            case .transport:
                return "Could not reach the Home Server. Apple Watch operations use Home only; Away is never used."
            case .unauthorized, .forbidden:
                return "The Home Server rejected this iPhone's credential. Pair the iPhone again."
            case .server(403, "device_revoked", _, _, _):
                return "The Home Server revoked this iPhone's credential. Pair the iPhone again."
            default:
                break
            }
            if api.code == "watch_disabled" {
                return "Watch pairing is disabled on the server."
            }
            return api.errorDescription ?? "The watch request failed."
        }
        return error.localizedDescription
    }

    /// Report a credential-death error to the app's forget-and-re-pair path; other failures stay
    /// visible in this coordinator's own error message.
    private func report(_ error: Error) {
        errorMessage = message(for: error)
        notifyAuthenticationFailure(error)
    }

    @discardableResult
    private func notifyAuthenticationFailure(_ error: Error) -> Bool {
        guard let api = error as? APIError, api.isAuthenticationFailure else { return false }
        let failure = api.errorDescription
        Task { @MainActor [weak self] in
            self?.onAuthenticationFailure?(failure)
        }
        return true
    }

    private static func isNotFound(_ error: APIError) -> Bool {
        switch error {
        case .http(let status, _, _): return status == 404
        case .server(let status, let code, _, _, _): return status == 404 || code == "not_found"
        default: return false
        }
    }

    private static func timestamp() -> String {
        ISO8601DateFormatter().string(from: Date())
    }
}

extension WatchPairingCoordinator: WatchConnectivitySessionDelegate {
    /// Whether a live-relay request belongs to the current pairing. The watch-supplied device id
    /// must match the live, non-revoked link. Every watch build that can use the live relay has
    /// sent its device id since the relay was introduced, so a missing id is rejected rather
    /// than treated as trusted; a stale watch from an older pairing is rejected the same way.
    private func canExecuteLiveRelay(_ request: WatchRelayRequest) -> Bool {
        guard let current = link, !current.revoked else { return false }
        return request.deviceID == current.deviceID
    }

    /// The non-retryable reply for a live relay whose sender is not the current live watch. A 403
    /// is a permission refusal on the wrist, so its queued work is kept, not discarded, and the
    /// watch does not keep retrying it on its own.
    private func rejectedLiveRelayResponse(
        for request: WatchRelayRequest
    ) -> WatchRelayResponse {
        WatchRelayResponse(
            requestId: request.requestId,
            ok: false,
            errorMessage: "This Apple Watch is not authorized for this iPhone. Pair it again.",
            retryable: false,
            errorCode: "watch_not_authorized",
            errorStatus: 403
        )
    }

    func watchConnectivityDidReceiveMessage(
        _ message: [String: Any],
        replyHandler: @escaping ([String: Any]) -> Void
    ) {
        let kind = message["kind"] as? String
        if kind == "relay",
           let encoded = message["request"] as? String,
           let request = WatchRelayCoding.decodeRequest(encoded) {
            guard canExecuteLiveRelay(request) else {
                let response = rejectedLiveRelayResponse(for: request)
                replyHandler([
                    "kind": "relay_reply",
                    "response": WatchRelayCoding.encodeResponse(response) ?? "",
                ])
                return
            }
            Task { @MainActor in
                let response = await self.relay(request)
                replyHandler([
                    "kind": "relay_reply",
                    "response": WatchRelayCoding.encodeResponse(response) ?? "",
                ])
            }
            return
        }
        guard kind == "spike" else {
            replyHandler(["kind": "unsupported"])
            return
        }
        replyHandler([
            "kind": "spike_reply",
            "request_id": message["request_id"] as? String ?? "",
        ])
    }

    func watchConnectivityDidChange() {
        refreshAvailability()
        updatePhase()
        if connectivity?.activationState == .activated {
            // Advertise the durable handoff before any queued execution push, so the watch is not
            // left on the live relay by a capability message that arrives after it.
            sendHandoffCapability()
            sendSceneMapping()
            onActivated?()
            if let context = connectivity?.receivedApplicationContext, !context.isEmpty {
                handle(context)
            }
            if link?.revoked == true {
                Task { await sendRevokedContext() }
            } else if link != nil {
                Task { await sendCredential() }
            } else {
                Task { await sendIfNeeded() }
            }
        }
    }

    func watchConnectivityDidReceive(_ context: [String: Any]) {
        handle(context)
    }

    /// Store the reported build, treating "unknown" as no stamp rather than a build name.
    ///
    /// A status without a build is authoritative too: it means the watch is running a bundle
    /// without a stamp, so a previously reported build must not linger on the phone.
    private func recordWatchBuild(_ reported: String?) {
        let trimmed = reported?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let build = trimmed.isEmpty || trimmed == "unknown" ? nil : trimmed
        guard build != watchBuild else { return }
        watchBuild = build
        if let build {
            defaults.set(build, forKey: Self.watchBuildKey)
        } else {
            defaults.removeObject(forKey: Self.watchBuildKey)
        }
    }

    func watchConnectivityDidReceiveUserInfo(_ userInfo: [String: Any]) {
        let kind = userInfo["kind"] as? String
        if kind == WatchHandoffProtocol.Kind.operation
            || kind == WatchHandoffProtocol.Kind.file {
            // Handoff messages never fall through to the status, health or rest channels.
            if let envelope = WatchHandoffEnvelope.decodeMessage(userInfo) {
                enqueueHandoff(envelope)
            }
            return
        }
        if let capability = WatchHandoffCapability.decode(userInfo) {
            watchHandoffVersion = capability.supported ? capability.version : nil
            return
        }
        if kind == WatchHandoffProtocol.Kind.acknowledgement {
            // The phone sends acknowledgements; a stray one from the watch carries nothing.
            return
        }
        if let request = PauseControlRequest.decode(userInfo) {
            onPauseControl?(request)
            return
        }
        if let status = WatchWorkoutStatus.decode(userInfo) {
            // A delayed or replayed heartbeat must not overwrite a newer report: the phone settles
            // reconciliation from this status, so an older snapshot could falsely look synced.
            if let current = watchStatus,
               let currentDate = ServerClock.parse(current.updatedAt),
               let incomingDate = ServerClock.parse(status.updatedAt) {
                if incomingDate < currentDate { return }
                // Equal timestamps with different content are ambiguous (two reports inside one
                // clock tick, or a clock that went backwards). Never let the later-arriving one
                // overwrite the held state; identical retransmissions are harmless.
                if incomingDate == currentDate, status != current { return }
            }
            watchStatus = status
            watchHandoffVersion = status.handoffVersion
            recordWatchBuild(status.build)
            if status.handoffVersion != WatchHandoffProtocol.version {
                // A watch that predates the handoff, or missed the capability advertisement, gets
                // it again so it can switch from the live relay; an older watch ignores the kind.
                sendHandoffCapability()
            }
            onWatchStatus?(status)
            return
        }
        if let report = WatchHealthUnsaved.decode(userInfo) {
            onHealthUnsaved?(report)
            return
        }
        // Rests are handled by WatchRestReceiver at the session boundary, before the coordinator,
        // so they are still delivered when the app launches in the background.
    }

    /// Handles a file batch delivery. The file is the ordered fallback for an oversize operation;
    /// the metadata kind and device id are cross-checked before the envelope is decoded.
    func watchConnectivityDidReceiveFile(_ fileURL: URL, metadata: [String: Any]) {
        if let kind = metadata["kind"] as? String,
           kind != WatchHandoffProtocol.Kind.file {
            return
        }
        guard let data = try? Data(contentsOf: fileURL),
              let envelope = WatchHandoffEnvelope.decodeFile(data) else {
            return
        }
        if let metadataDevice = metadata["watch_device_id"] as? String,
           let envelopeDevice = envelope.watchDeviceId,
           metadataDevice != envelopeDevice {
            return
        }
        enqueueHandoff(envelope)
    }
}

private extension WatchHandoffOperation {
    /// A copy with a different encoded request body, keeping identity, timing and provenance.
    func withPayload(_ payload: Data) -> WatchHandoffOperation {
        WatchHandoffOperation(
            operationId: operationId,
            workoutId: workoutId,
            operation: operation,
            issuedPlanId: issuedPlanId,
            payload: payload,
            createdAt: createdAt,
            createdAtLocal: createdAtLocal,
            deviceId: deviceId,
            deviceSeq: deviceSeq,
            clockOffsetSeconds: clockOffsetSeconds,
            planWatermark: planWatermark,
            localSetId: localSetId,
            localFormId: localFormId
        )
    }
}
