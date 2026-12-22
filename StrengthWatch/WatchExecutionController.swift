import Combine
import Foundation
import Network
import StrengthCore

/// The real result of a start request. The Action button reports this instead of assuming the
/// workout began.
enum WatchStartOutcome: Equatable, Sendable {
    /// The session is locally durable and active. This is not a claim that the server committed
    /// the start: the `.start` operation is still handed off or relayed and can be refused later.
    case started
    case alreadyRunning
    /// A start call is still running. It is neither a failure nor proof that the workout began.
    case startInProgress
    case failed(String)
}

/// Wires the tested execution engine to the watch UI, HealthKit liveness and the credential
/// store. All rule-bearing logic stays in StrengthCore; this class only sequences calls, maps
/// failures to UI state and schedules retries.
@MainActor
final class WatchExecutionController: ObservableObject {
    @Published private(set) var phase: WatchExecutionPhase = .ready
    @Published private(set) var workout: WorkoutDetail?
    @Published private(set) var rest: RestInterval?
    /// Pause state for the active session (#57): the watch controls it for a watch-owned
    /// session and mirrors the phone's for a phone-owned one.
    @Published private(set) var pauseState: WorkoutPauseState?
    @Published private(set) var pendingCount = 0
    /// True when this watch holds a usable session and can push queued work. False while the
    /// token is missing or the link is revoked; queued work stays visible and syncs after pairing.
    @Published private(set) var canSync = false
    /// Unresolved ledger refusals the athlete can review, retry or discard. Kept separate from
    /// `pendingCount` so a conflict can still be shown after its session was cleared.
    @Published private(set) var conflicts: [OfflineOperation] = []
    @Published private(set) var completedSetCount = 0
    @Published private(set) var selectedItem: PrescriptionItem?
    /// An addition selected from the list; it has no plan slot but still needs a logging screen.
    @Published private(set) var selectedAdditionID: String?
    /// Delivery state of this session's finish, or nil when no finish is recorded. Only
    /// `.serverCommitted` may be reported as saved; a `.phoneHeld` finish is on the iPhone and
    /// waiting to sync.
    @Published private(set) var finishDeliveryState: FinishDeliveryState?
    /// A controller-owned message (refusal, conflict or capture error) that must survive the
    /// next `sync()` copying the engine's own error state. Cleared by a successful action.
    private var localErrorMessage: String?
    /// A shortcut or the Action button asked for the finish screen. The execution view observes it.
    @Published private(set) var openFinishRequest = 0

    func requestOpenFinish() {
        openFinishRequest += 1
    }
    /// The rest end the pending notification was scheduled for, so sync() only re-schedules
    /// when the interval actually changes.
    private var scheduledRestEnd: Date?

    /// Called whenever the open rest changes, so the phone can mirror it as a Live Activity.
    var onRestChanged: ((WatchRestSnapshot) -> Void)?
    /// Called from `sync()` after every phase change — workout start/finish/abandon and a
    /// restored session — once the rest of the published state has caught up, so the
    /// complication snapshot names the workout that actually changed phase.
    var onPhaseChanged: (() -> Void)?
    /// Called from `sync()` when the pause state changes, so the complication snapshot can
    /// reflect a paused workout without waiting for a phase change.
    var onPauseChanged: (() -> Void)?
    /// Sends a pause/resume request to the phone for a phone-owned session. The phone remains
    /// the authoritative record and mirrors the resulting pause state back.
    var onPauseControlRequest: ((PauseControlRequest) -> Void)?
    /// The last phase `onPhaseChanged` reported, so `sync()` only fires it on a change.
    private var lastNotifiedPhase: WatchExecutionPhase = .ready
    /// The last pause state `onPauseChanged` reported.
    private var lastNotifiedPause: WorkoutPauseState?
    /// A small status heartbeat so the phone can name this watch in `pending_devices`.
    var onStatusChanged: ((WatchWorkoutStatus) -> Void)?
    /// Fired once when a watch-owned Health save becomes unsaved, so the phone can write a
    /// minimal fallback instead of leaving the session out of Health altogether.
    var onHealthUnsaved: ((WatchHealthUnsaved) -> Void)?
    /// Whether WatchConnectivity currently has a reachable phone.
    var phoneReachable: (() -> Bool)? {
        didSet { engine.phoneReachable = phoneReachable }
    }
    /// The last rest state sent, so a sync that changed nothing does not re-send it.
    private var sentRest: (sessionId: String, endsAt: Date?, isPaused: Bool)?
    private var restSequence = 0
    /// Identifies this launch: a relaunched watch restarts its sequence numbering, and the phone
    /// must not treat the new numbers as stale.
    private static let restLaunchId = UUID().uuidString.lowercased()
    @Published private(set) var lastError: String?
    /// A Home scene that did not run at a session transition. Shown once, where the transition
    /// happened, instead of failing silently.
    @Published private(set) var sceneNotice: String?
    @Published private(set) var isOffline = false
    @Published private(set) var isWorking = false
    /// True only while End set is writing the local record. Network sync never disables the set
    /// controls; it runs in the background and reports through the pending banner.
    @Published private(set) var isSavingSet = false
    @Published private(set) var isSyncing = false
    private var syncInFlight = 0
    @Published private(set) var authorization: LivenessAuthorization = .notDetermined
    /// Workout and effort write separately, for Settings and diagnostics.
    @Published private(set) var healthKitAuthorization: WatchHealthKitAuthorizationStatus = .unavailable
    @Published private(set) var canUndo = false
    @Published private(set) var activeSet: ActiveSet?
    @Published private(set) var exerciseItemIndex: Int?
    @Published private(set) var liveness = WatchLivenessPolicy()
    @Published private(set) var planUpdated = false
    @Published private(set) var offPlanNoted = false
    @Published private(set) var canLeaveExercise = true
    @Published private(set) var heartRate: Int?
    @Published private(set) var healthKitState: HealthKitSaveState?
    /// True when the session is in Health only through the phone's minimal fallback.
    @Published private(set) var healthKitSavedByPhone = false
    /// True while the watch waits for the phone to acknowledge a fallback save. The manual retry
    /// is held during this window so it cannot race the phone's record.
    @Published private(set) var healthFallbackPending = false
    private var healthFallbackGuardTask: Task<Void, Never>?
    /// How long the watch holds Try again after reporting an unsaved save. The ack usually
    /// arrives in a second; the bound keeps a lost message from blocking the athlete forever.
    private static let healthFallbackGrace: TimeInterval = 30
    @Published private(set) var healthKitNoticeDismissed = false
    @Published private(set) var healthKitFailure: String?
    @Published private(set) var effortState: EffortDeliveryState?
    @Published private(set) var tonnageKg = 0.0
    @Published private(set) var isStale = false
    /// When the watch last confirmed that every queued operation reached the server.
    @Published private(set) var lastSyncedAt: Date?
    /// Heart-rate range observed in this session, for the finish summary.
    @Published private(set) var heartRateMin: Int?
    @Published private(set) var heartRateMax: Int?

    private let credentialStore: WatchCredentialStore
    private let engine: WatchExecutionEngine
    private let anchor: WatchLivenessAnchor
    private let healthRecorder: WatchHealthKitRecorder?
    private let onCredentialsMissing: @MainActor () -> Void
    private var retryTask: Task<Void, Never>?
    /// Bounded resend of unacknowledged handoff work while the phone is reachable.
    private var handoffRetryTask: Task<Void, Never>?
    private var handoffResendAttempt = 0
    private static let handoffRetryDelays: [TimeInterval] = [2, 5, 10, 30]
    private var reconcileTask: Task<Void, Never>?
    private var finalizeTask: Task<Void, Never>?
    private var heartRateClearTask: Task<Void, Never>?
    private let pathMonitor = NWPathMonitor()
    private var pathMonitorStarted = false
    private var draftTask: Task<Void, Never>?
    private var draftLoad: Double?
    private var draftReps: Int?
    /// True between the first start call and its completion. `start` suspends at authorisation,
    /// the server clock and HealthKit; without this a second press could start a parallel attempt
    /// or end the liveness anchor the first attempt just claimed.
    private var startInFlight = false
    /// True when the saved ledger could not be read, so the controller must not publish a zero
    /// pending/conflict status that would let the phone settle its reconciliation window.
    private var ledgerUnreadable = false
    /// The last published status instant, persisted so a backwards or unchanged watch clock can
    /// never hand the phone an older-looking heartbeat and freeze its status view.
    private var lastPublishedStatusAt: Date?
    /// True once the finish's server commit has already triggered this controller's Health save.
    private var observedFinishCommit = false

    init(
        store: WatchCredentialStore = WatchCredentialStore(),
        anchor: WatchLivenessAnchor? = nil,
        recorder: WatchHealthKitRecorder? = nil,
        relay: (any WatchRelayTransport)? = nil,
        handoff: (any WatchHandoffTransport)? = nil,
        onCredentialsMissing: @escaping @MainActor () -> Void
    ) {
        self.credentialStore = store
        self.onCredentialsMissing = onCredentialsMissing
        if let anchor {
            self.anchor = anchor
            self.healthRecorder = recorder
        } else if let recorder {
            self.anchor = recorder
            self.healthRecorder = recorder
        } else {
            let health = WatchHealthKitRecorder()
            self.anchor = health
            self.healthRecorder = health
        }
        self.engine = WatchExecutionEngine(
            client: IOSAPIClient(),
            store: OfflineCaptureStore(fileURL: Self.recordFileURL),
            relay: relay,
            requiresPhoneRelay: true,
            credentialStore: store
        )
        self.engine.handoffTransport = handoff
        healthRecorder?.onHeartRate = { [weak self] bpm in
            self?.heartRateUpdated(bpm)
        }
        healthRecorder?.onSessionEnded = { [weak self] reason in
            self?.healthSessionEnded(reason)
        }
        self.lastSyncedAt = UserDefaults.standard.object(forKey: Self.lastSyncKey) as? Date
        self.lastPublishedStatusAt = UserDefaults.standard.object(
            forKey: Self.lastStatusKey
        ) as? Date
    }

    /// A reading older than the freshness window is no longer "live", so it is cleared rather than
    /// left on screen indefinitely.
    private func heartRateUpdated(_ bpm: Int?) {
        heartRateClearTask?.cancel()
        heartRate = bpm
        guard let bpm else { return }
        heartRateMin = min(heartRateMin ?? bpm, bpm)
        heartRateMax = max(heartRateMax ?? bpm, bpm)
        heartRateClearTask = Task { [weak self] in
            try? await Task.sleep(
                nanoseconds: UInt64(HeartRateReading.freshness * 1_000_000_000)
            )
            guard !Task.isCancelled else { return }
            self?.heartRate = nil
        }
    }

    /// HealthKit ended a running session without this controller asking. Reflect it in the
    /// liveness policy so the UI shows the foreground-only banner instead of claiming it is live.
    private func healthSessionEnded(_ reason: String?) {
        liveness.failed(reason)
        sync()
    }

    /// Persisted so a relaunched watch still knows when its work last reached the server.
    private static let lastSyncKey = "watch.lastSync.v1"
    /// Persisted strictly increasing instant for heartbeat ordering on the phone.
    private static let lastStatusKey = "watch.status.updatedAt.v1"

    static var recordFileURL: URL {
        let base = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first ?? FileManager.default.temporaryDirectory
        return base
            .appendingPathComponent("StrengthWatch", isDirectory: true)
            .appendingPathComponent("execution.json")
    }

    // MARK: - Lifecycle

    func load() {
        do {
            try engine.restore()
            ledgerUnreadable = false
            setLocalError(nil)
        } catch {
            ledgerUnreadable = true
            setLocalError("The saved session could not be read.")
        }
        if let cache = WatchSessionController.cachedPlan(), !cache.isExpired {
            engine.cachedPlan = cache
        }
        sync()
        forceHandoffNow()
        startPathMonitor()
        Task {
            // Drain any ledger work a relaunch restored without a live session: a pending abandon
            // or a correction preserved for an older phone must go out even with phase .ready.
            await drainPendingWorkIfNeeded()
            if WatchSmokeMode.isEnabled {
                authorization = .authorized
            } else {
                // Ask on every launch, exactly as the workout-start path does. Read permission
                // cannot be queried per type, and a replaced watch bundle can leave the workout
                // *write* status reading authorized while the read types are undetermined. The
                // old gate on authorizationStatus therefore skipped the request at app open and
                // the first prompt appeared only when a workout was started.
                authorization = await anchor.requestAuthorization()
                healthKitAuthorization = anchor.authorizationDetail
            }
            // A finished session must not start a new builder: that builder belongs to this
            // launch, not to the workout being recovered (contract §12.3).
            if engine.phase == .active {
                await beginLivenessIfNeeded()
                await reconcileNow()
            } else if engine.phase == .finishing || engine.isFinishAwaitingServerCommit {
                await reconcileNow()
            }
            if needsHealthKitFinalisation {
                await finalizeHealthKit()
            }
            await flushRemotelyEndedWorkIfNeeded()
            if case .ended = engine.phase {
                // A relaunch of an empty, remotely ended session returns to Today once its
                // Health save is settled.
                clearAdoptedSessionIfEmpty()
            }
        }
    }

    func sceneBecameActive() async {
        if ledgerUnreadable {
            do {
                try engine.restore()
                ledgerUnreadable = false
                setLocalError(nil)
                sync()
            } catch {
                setLocalError("The saved session could not be read.")
            }
        }
        forceHandoffNow()
        await drainPendingWorkIfNeeded()
        if engine.phase == .active || engine.phase == .finishing
            || engine.isFinishAwaitingServerCommit {
            if engine.phase == .active {
                await beginLivenessIfNeeded()
            }
            await reconcileNow()
        }
        if needsHealthKitFinalisation {
            await finalizeHealthKit()
        }
        await flushRemotelyEndedWorkIfNeeded()
    }

    private var needsHealthKitFinalisation: Bool {
        guard let input = engine.healthKitInput() else { return false }
        return input.state == .pending || input.effortState == .pending
    }

    /// Flushes pending work first, then compares ownership, status and revision with the server.
    /// Single-flight: refresh, reconnect and the post-set refresh share one request.
    func reconcileNow() async {
        if currentSession() == nil, engine.durableHandoffEnabled {
            // Handoff does not consume the watch credential; a credential-less reconcile still
            // drains queued work to the phone.
            forceHandoffNow()
            return
        }
        if let inFlight = reconcileTask {
            await inFlight.value
            return
        }
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.performReconcile()
            self.reconcileTask = nil
        }
        reconcileTask = task
        await task.value
    }

    private func performReconcile() async {
        guard let session = currentSession() else {
            credentialsMissing()
            return
        }
        isWorking = true
        defer { isWorking = false }
        let wasLive = engine.phase == .active || engine.phase == .finishing
        let wasHeldFinish = engine.isFinishAwaitingServerCommit
        let stop = await engine.reconcile(session: session)
        await handle(stop)
        // A start the server refused during the flush cleared the optimistic session; end the
        // HealthKit liveness with it before continuing, and never mark the wrist synced.
        if engine.phase == .ready, engine.workout == nil, engine.sessionRecord == nil {
            await settleRefusedStartIfNeeded()
            sync()
            return
        }
        // The server ended the session elsewhere: do not leave a HealthKit workout session
        // running for a workout that can no longer be written.
        if case .ended = engine.phase {
            await endLiveness()
        }
        sync()
        let finishCommitted = wasHeldFinish
            && engine.sessionRecord?.finish?.isServerCommitted == true
        if stop == .allSent || stop == .nothingToSend {
            let noPendingWork = engine.pending.isEmpty && pendingCount == 0
            if wasHeldFinish {
                // A phone-held finish is confirmed only by the server's authoritative completion;
                // an in-progress read leaves it on the iPhone, waiting to sync.
                if finishCommitted, noPendingWork { markSyncedNow() }
            } else if engine.durableHandoffEnabled {
                // A durable handoff acknowledgement confirms ownership, not a server commit: only
                // a live reconcile with no unacknowledged work is an authoritative confirmation.
                if wasLive, noPendingWork {
                    markSyncedNow()
                }
            } else {
                markSyncedNow()
            }
        }
    }

    /// Clears the local record without abandoning the server session (used when the phone owns it
    /// or the workout ended elsewhere).
    func clearLocal() {
        clearHealthFallbackGuard()
        engine.clearLocal()
        sync()
    }

    func sceneWillResign() {
        retryTask?.cancel()
        retryTask = nil
        cancelHandoffResend()
        persistDraft()
    }

    /// Server-adjusted elapsed time for the session screen.
    func elapsed(at date: Date) -> TimeInterval {
        engine.sessionRecord?.elapsedSeconds(at: date) ?? 0
    }

    /// Records a run that confirmed every queued operation reached the server.
    private func markSyncedNow() {
        let now = Date()
        lastSyncedAt = now
        UserDefaults.standard.set(now, forKey: Self.lastSyncKey)
    }

    /// Forgets the last confirmation so the UI cannot keep saying "Synced" for work that is only
    /// queued or phone-owned.
    private func clearSyncedNow() {
        guard lastSyncedAt != nil else { return }
        lastSyncedAt = nil
        UserDefaults.standard.removeObject(forKey: Self.lastSyncKey)
    }

    /// Honest sync state for the session and finish screens. Queued work is never reported as
    /// delivered, and "Synced" only follows a run that confirmed everything.
    var syncStatusText: String {
        if isSyncing { return "Syncing…" }
        if pendingCount > 0 {
            if !canSync {
                return "Saved on watch · \(pendingCount) queued — pair iPhone to sync"
            }
            if engine.durableHandoffEnabled {
                // Phone ownership is not server confirmation: wait for the acknowledgement or an
                // authoritative snapshot instead of claiming the work synced.
                return isOffline
                    ? "Offline · \(pendingCount) queued"
                    : "Waiting for iPhone · \(pendingCount) queued"
            }
            return isOffline
                ? "Offline · \(pendingCount) queued"
                : "Saved on watch · \(pendingCount) queued"
        }
        if finishDeliveryState == .phoneHeld {
            // The phone owns the finish and the server has not confirmed it yet: never "Synced".
            return "On iPhone — waiting to sync"
        }
        if let lastSyncedAt {
            let formatter = RelativeDateTimeFormatter()
            formatter.unitsStyle = .short
            return "Synced " + formatter.localizedString(for: lastSyncedAt, relativeTo: Date())
        }
        return "Saved on watch"
    }

    /// Honest finish state for the progress and summary screens. Only an authoritative server
    /// commit may say "Saved to the home server"; a phone-held finish is on the iPhone and
    /// waiting to sync, and a pending finish is not confirmed.
    var finishStatusText: String {
        guard let state = finishDeliveryState else {
            return pendingCount > 0
                ? "Syncing to the home server…"
                : "The server has not confirmed this finish"
        }
        switch state {
        case .serverCommitted:
            return "Saved to the home server"
        case .phoneHeld:
            return "On iPhone — waiting to sync"
        case .pending:
            if !canSync {
                return "Saved on watch — pair iPhone to sync"
            }
            return pendingCount > 0
                ? "Syncing to the home server…"
                : "The server has not confirmed this finish"
        }
    }

    var plannedSetCount: Int { engine.plannedSetCount }
    var averageRir: Double? { engine.averageRir }

    /// Session duration in the same clock domain as the session screen.
    var elapsedText: String {
        let seconds = max(0, Int(elapsed(at: Date())))
        let hours = seconds / 3600
        let minutes = (seconds % 3600) / 60
        let remainder = seconds % 60
        return hours > 0
            ? String(format: "%d:%02d:%02d", hours, minutes, remainder)
            : String(format: "%d:%02d", minutes, remainder)
    }

    var heartRateRangeText: String? {
        guard let low = heartRateMin, let high = heartRateMax else { return nil }
        return low == high ? "\(low) bpm" : "\(low)–\(high) bpm"
    }

    /// Set duration and rest countdown use the same clock domain as their timestamps.
    func setDuration(at date: Date) -> TimeInterval {
        engine.setDuration(at: date)
    }

    func restRemaining(at date: Date) -> TimeInterval? {
        engine.restRemaining(at: date)
    }

    func restIsComplete(at date: Date) -> Bool {
        engine.restIsComplete(at: date)
    }

    // MARK: - Start

    /// Applies the plan-only cache delivered by the phone (transferFile). It is the start input
    /// when the server is unreachable. A ready plan read from the server is applied the same way
    /// through `WatchTodayController.onPlanCache`.
    func applyPlanCache(_ cache: WatchPlanCache) {
        guard !cache.isExpired else { return }
        engine.cachedPlan = cache
    }

    /// Drops the engine's start snapshot when the server definitively says there is no usable
    /// plan; a later Start must use the network-first fallback rather than this stale plan.
    func clearPlanSnapshot() {
        engine.cachedPlan = nil
    }

    /// Best-effort server clock obtained while starting HealthKit, passed into the engine's
    /// local-first start so the session and start request share one clock domain when it is known.
    private var startClock: ServerClock?

    /// Starts the issued plan and reports what actually happened, so the Action button never
    /// announces a start the watch refused.
    @discardableResult
    func start(issuedPlanID: String) async -> WatchStartOutcome {
        // A session that is already running is not a failure. The intent pre-checks phase, but a
        // press can race another start, so report it rather than claiming a second workout began.
        if engine.phase == .active || engine.phase == .finishing {
            return .alreadyRunning
        }
        clearHealthFallbackGuard()
        // Set the guard before the first suspension point below. The UI also disables the button
        // while isWorking, but Siri and a second press can race the same async call.
        guard !startInFlight else { return .startInProgress }
        startInFlight = true
        defer { startInFlight = false }
        let session = currentSession()
        if session == nil, !engine.canStartLocally(issuedPlanID: issuedPlanID) {
            let reason = "Open Strength on your iPhone and pair this watch first."
            credentialsMissing()
            setLocalError(reason)
            return .failed(reason)
        }
        setLocalError(nil)
        isWorking = true
        defer { isWorking = false }

        Task { await WatchRestNotifications.shared.requestAuthorizationIfNeeded() }
        startClock = nil
        if let failure = await prepareHealthSession(
            session: session, issuedPlanID: issuedPlanID
        ) { return failure }

        let started = await engine.start(
            issuedPlanID: issuedPlanID,
            session: session,
            deviceID: session?.deviceID ?? credentialStore.stored?.deviceID,
            clock: startClock
        )
        if started {
            await recordStartedSession()
            return .started
        }
        startClock = nil
        return await resolveStartRefusal()
    }

    /// Asks for Health access and starts the WatchKit workout session. Returns the outcome to
    /// report when the start must not proceed, or nil when the engine may be asked to start.
    private func prepareHealthSession(
        session: IOSSession?,
        issuedPlanID: String
    ) async -> WatchStartOutcome? {
        if WatchSmokeMode.isEnabled {
            // Simulator smoke: no HealthKit workout session exists there.
            authorization = .authorized
            return nil
        }
        // Read authorisation cannot be queried per type, so always ask. Gating on the
        // workout-write status would hide a newly added read scope (active energy) from
        // someone who already granted workout access. HealthKit only prompts for types
        // that are still undetermined.
        let status = await anchor.requestAuthorization()
        authorization = status
        healthKitAuthorization = anchor.authorizationDetail
        guard status == .authorized else {
            return failStart("Enable Health access on the watch to log here, or log this workout on the iPhone.")
        }
        return await beginHealthSession(session: session, issuedPlanID: issuedPlanID)
    }

    /// Starts HealthKit in the session's clock domain: one bootstrap call before the start gate.
    ///
    /// The clock read is best-effort. When a persisted plan snapshot lets the watch start locally,
    /// the read is bounded to a short budget and any failure or timeout falls back to the local
    /// clock, so an unreachable or slow server cannot hold up the optimistic start. The engine
    /// still writes the local session before any network attempt and a later reconcile or receipt
    /// can correct the view. Without a matching snapshot the network-first start still needs the
    /// server clock.
    private func beginHealthSession(
        session: IOSSession?,
        issuedPlanID: String
    ) async -> WatchStartOutcome? {
        let localFirst = engine.canStartLocally(issuedPlanID: issuedPlanID)
        let collectionStart: Date
        if localFirst {
            if let session {
                do {
                    let clock = try await AsyncDeadline.run(
                        seconds: Self.localStartClockBudget
                    ) {
                        try await self.engine.serverClock(session: session)
                    }
                    startClock = clock
                    collectionStart = clock.serverNow(from: Date())
                } catch {
                    startClock = nil
                    collectionStart = Date()
                }
            } else {
                // No credential: the local start uses the watch clock and a later reconcile
                // corrects the offset once the watch is paired again.
                startClock = nil
                collectionStart = Date()
            }
        } else {
            guard let session else {
                return failStart("Open Strength on your iPhone and pair this watch first.")
            }
            do {
                let clock = try await engine.serverClock(session: session)
                startClock = clock
                collectionStart = clock.serverNow(from: Date())
            } catch {
                return failStart("Could not confirm the server clock, so the session was not started.")
            }
        }
        do {
            try await anchor.begin(at: collectionStart)
            liveness.started()
        } catch {
            let reason = (error as? LocalizedError)?.errorDescription
                ?? LivenessError.unavailable.errorDescription
                ?? "The watch could not keep this workout running."
            liveness.failed((error as? LocalizedError)?.errorDescription)
            return failStart(reason)
        }
        return nil
    }

    /// How long a local-first start waits for the best-effort server clock before using the local
    /// clock. The session is durable locally either way; the offset is an optimisation.
    private static let localStartClockBudget: Double = 2

    /// The side effects of a start the engine accepted: clear heart-rate bounds, run the Home
    /// start automation and refresh the screen from the engine.
    private func recordStartedSession() async {
        heartRateMin = nil
        heartRateMax = nil
        if let sessionID = engine.sessionRecord?.sessionUUID {
            if let outcome = await WatchSceneAutomation.shared.run(
                event: "started", sessionID: sessionID
            ), !outcome.succeeded {
                sceneNotice = outcome.detail
            }
            // The Action button's next press should bring the session forward for sRPE.
            _ = try? await ActionButtonOpenFinishIntent().donate()
        }
        sync()
    }

    /// Resolves a start the engine refused. The engine normally resets to .ready on a refusal,
    /// but a start that won a race with this one leaves the session running; that is not a
    /// failure to report.
    private func resolveStartRefusal() async -> WatchStartOutcome {
        await endLiveness()
        sync()
        if engine.phase == .active || engine.phase == .finishing {
            return .alreadyRunning
        }
        return .failed(lastError ?? "The workout could not be started on the watch.")
    }

    /// Records the reason where the screen already shows it and hands the same text to the caller.
    private func failStart(_ message: String) -> WatchStartOutcome {
        setLocalError(message)
        return .failed(message)
    }

    // MARK: - Sets and rest

    func logSet(
        loadKg: Double?,
        reps: Int,
        rir: Int?,
        velocityMps: Double? = nil,
        repVelocities: [RepVelocity]? = nil,
        completedAt: Date? = nil
    ) async {
        // The same capture-time bounds correctLastSet applies (#42 item 7): an out-of-range or
        // non-finite value is refused here with the reason shown, never stored to strand at sync.
        if let violation = SetEntryValidation.validate(
            reps: reps,
            rir: rir,
            loadKg: loadKg,
            velocityMps: velocityMps
        ) {
            setLocalError(violation.message)
            return
        }
        // Capture is local-first: the ledger accepts a set with no credential and syncs it after
        // re-pairing. Authentication gates flushing, never the local capture decision.
        guard WatchSetCapturePolicy.decision(
            hasSelectedExercise: selectedRow != nil,
            hasCredential: currentSession() != nil
        ) == .captureLocally, let row = selectedRow else { return }
        let itemIndex = row.planItemIndex
        let entry = WatchExecutionEngine.SetEntry(
            exerciseId: row.exerciseId,
            planItemIndex: itemIndex,
            substitutesPlanItemIndex: row.substitutesPlanItemIndex,
            setIndex: engine.nextSetIndex(exerciseId: row.exerciseId, rir: rir),
            loadKg: loadKg,
            reps: reps,
            rir: rir,
            velocityMps: velocityMps,
            repVelocities: repVelocities,
            completedAt: completedAt
        )
        // Local first: the set and its rest exist before any network attempt. The phone relay
        // runs after this returns, so End set is never held open by a slow or unreachable phone.
        isSavingSet = true
        let result = engine.recordSet(entry)
        isSavingSet = false
        guard result.persisted else {
            await handle(result.stop)
            sync()
            return
        }
        setLocalError(nil)
        // Rest belongs to a set that actually happened: a local storage failure must not start
        // one, while a network failure still does. Warm-ups rest like any other set; RIR 6 stays
        // the warm-up marker for volume only.
        if engine.phase == .active,
           let seconds = selectedItemForRow?.restS, seconds > 0 {
            try? engine.startRest(
                seconds: seconds,
                planItemIndex: itemIndex,
                startedAt: completedAt
            )
        }
        sync()
        startBackgroundFlush()
    }

    /// Flushes one queued set in the background. Contract §10.2: refresh after a clean flush, so
    /// a plan edit whose nudge was dropped while the watch was unreachable is picked up at this
    /// idle point rather than at the next foreground. Offline work stays local and retries.
    private func startBackgroundFlush() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.flushAfterSet()
        }
    }

    private func flushAfterSet() async {
        guard let session = currentSession() else {
            // Durable handoff needs no server credential: a phone-owned retry can still go out
            // while the watch is unpaired, and the server syncs later under the phone's token.
            if engine.durableHandoffEnabled { forceHandoffNow() }
            return
        }
        beginSync()
        defer { endSync() }
        let stop = await engine.flush(session: session)
        engine.applyDeferredPlanIfIdle()
        await handle(stop)
        sync()
        // A start the phone or server refused while draining this set clears the optimistic
        // session; end liveness and return to Today instead of reconciling or claiming sync.
        if engine.phase == .ready, engine.workout == nil, engine.sessionRecord == nil {
            await settleRefusedStartIfNeeded()
            return
        }
        if stop == .allSent || stop == .nothingToSend {
            if !engine.durableHandoffEnabled {
                markSyncedNow()
            }
            await reconcileNow()
        }
        if engine.phase == .active {
            // A retried start can become the live session after a background drain.
            await beginLivenessIfNeeded()
        }
    }

    private func beginSync() {
        syncInFlight += 1
        isSyncing = true
    }

    private func endSync() {
        syncInFlight = max(0, syncInFlight - 1)
        isSyncing = syncInFlight > 0
    }

    func undoLastSet() {
        guard engine.undoLastPendingSet() else { return }
        sync()
    }

    func completedSetCount(for item: PrescriptionItem) -> Int {
        engine.setsDone(planItemIndex: item.orderIndex ?? 0)
    }

    var planItems: [PrescriptionItem] {
        engine.planItems
    }

    /// Plan rows with the phone-authored execution view applied (DEC-RESOLVER-23).
    var executionRows: [ExecutionRow] {
        engine.executionRows
    }

    func executionRow(for item: PrescriptionItem) -> ExecutionRow? {
        let identity = item.orderIndex ?? 0
        return executionRows.first { $0.kind != .added && $0.planItemIndex == identity }
    }

    var selectedExecutionRow: ExecutionRow? {
        guard let item = engine.selectedItem else { return nil }
        return executionRow(for: item)
    }

    /// The active row, including an addition. This is the authority for targets and logging.
    var selectedRow: ExecutionRow? {
        if let selectedAdditionID {
            return executionRows.first { $0.id == selectedAdditionID }
        }
        return selectedExecutionRow
    }

    var selectedItemForRow: PrescriptionItem? {
        guard let index = selectedRow?.planItemIndex else { return nil }
        return engine.planItems.first { ($0.orderIndex ?? -1) == index }
    }

    /// The next planned group for the selected planned exercise, by completed sets.
    var selectedGroup: SetGroup? {
        guard let row = selectedRow, row.kind == .planned,
              let index = row.planItemIndex else { return nil }
        return row.group(forLoggedCount: engine.setsDone(planItemIndex: index))
    }

    var selectedCompletedSets: Int {
        guard let row = selectedRow else { return 0 }
        if let index = row.planItemIndex {
            return engine.setsDone(planItemIndex: index)
        }
        return engine.additionSetsDone(exerciseId: row.exerciseId)
    }

    var selectedSetNumber: Int { selectedCompletedSets + 1 }

    var lastConfirmedSet: WorkoutSet? { engine.lastConfirmedSet }

    func correctLastSet(
        loadKg: Double?,
        reps: Int?,
        rir: Int?,
        velocityMps: Double?
    ) async {
        if let violation = SetEntryValidation.validate(
            reps: reps ?? SetEntryValidation.minimumReps,
            rir: rir,
            loadKg: loadKg,
            velocityMps: velocityMps
        ) {
            setLocalError(violation.message)
            return
        }
        isWorking = true
        defer { isWorking = false }
        let stop = await engine.correctLastSet(
            loadKg: loadKg,
            reps: reps,
            rir: rir,
            velocityMps: velocityMps,
            session: currentSession()
        )
        await handle(stop)
        sync()
    }

    func removeLastSet() async {
        isWorking = true
        defer { isWorking = false }
        let stop = await engine.removeLastSet(session: currentSession())
        await handle(stop)
        sync()
    }

    var selectedExerciseName: String {
        let id = selectedRow?.exerciseId ?? engine.selectedItem?.exerciseId ?? ""
        return Self.displayName(forExercise: id)
    }

    var selectedSubstitutionNote: String? {
        guard let row = selectedExecutionRow, row.kind == .substituted else { return nil }
        guard let planned = row.plannedExerciseId, !planned.isEmpty else {
            return "Changed on phone"
        }
        return "Changed on phone from " + Self.displayName(forExercise: planned)
    }

    var selectedLoadLabel: String {
        if let group = selectedGroup { return group.loadLabel }
        if let row = selectedRow, row.kind != .planned { return row.loadLabel }
        return selectedRow?.loadLabel ?? engine.selectedItem?.loadLabel ?? "—"
    }

    var selectedRepsLabel: String {
        if let group = selectedGroup { return group.repsLabel }
        if let row = selectedRow, row.kind != .planned { return row.repsLabel }
        return selectedRow?.repsLabel ?? engine.selectedItem?.repsLabel ?? "—"
    }

    var selectedEffortLabel: String {
        if let group = selectedGroup, let rir = group.rirTarget { return "RIR " + String(rir) }
        if let row = selectedRow, row.kind != .planned { return row.effortLabel }
        return selectedRow?.effortLabel ?? engine.selectedItem?.effortLabel ?? "—"
    }

    var selectedPlannedSets: Int {
        selectedRow?.sets ?? engine.selectedItem?.sets ?? 0
    }

    /// Read-only rows for the active-session Plan screen.
    var planRows: [WatchPlanRow] {
        engine.planRows
    }

    /// Next unfinished exercise from the authoritative plan, displayed on the Session screen.
    var nextExerciseName: String? {
        engine.nextPlanItem.map(Self.displayName)
    }

    var pendingSetCount: Int {
        engine.pendingSetCount
    }

    /// True while the ledger holds any unsent operation, including telemetry and a pending
    /// abandon restored after a relaunch with no active session. Used by Today's retry hint.
    var hasPendingOperations: Bool {
        pendingCount > 0 || !engine.pending.isEmpty || !conflicts.isEmpty
    }

    /// Opens an exercise from the list. Telemetry starts with the first set, not the tap.
    func select(_ item: PrescriptionItem) {
        selectedAdditionID = nil
        setLocalError(nil)
        do {
            try engine.selectItem(item.orderIndex ?? 0)
        } catch {
            setLocalError("The exercise could not be opened.")
        }
        sync()
    }

    /// Opens an addition. It has no plan slot, so it is selected by its execution-row id.
    func selectAddition(_ row: ExecutionRow) {
        guard row.kind == .added else { return }
        guard engine.canLeaveExercise else {
            setLocalError("End the current exercise before opening extra work.")
            return
        }
        setLocalError(nil)
        do {
            try engine.clearSelection()
        } catch {
            setLocalError("The exercise could not be opened.")
            return
        }
        selectedAdditionID = row.id
        sync()
    }

    func backToList() {
        selectedAdditionID = nil
        setLocalError(nil)
        do {
            try engine.clearSelection()
        } catch {
            setLocalError("The exercise could not be closed.")
        }
        sync()
    }

    /// Explicitly marks that the lifter began a set, so its start time is observed rather than
    /// inferred. Logging without it is still allowed and simply records no start event.
    func beginSet(loadKg: Double?, reps: Int?) {
        guard let row = selectedRow else { return }
        setLocalError(nil)
        do {
            try engine.beginSet(
                exerciseId: row.exerciseId,
                planItemIndex: row.planItemIndex,
                loadKg: loadKg,
                reps: reps
            )
            draftLoad = loadKg
            draftReps = reps
        } catch {
            setLocalError("The set could not be started on the watch.")
        }
        sync()
    }

    /// The lifter says this exercise is done. Wasted time before the next exercise is then
    /// visible as the gap between this completion and the next exercise's start.
    func doneWithExercise() {
        setLocalError(nil)
        do {
            try engine.doneWithExercise()
        } catch {
            setLocalError("The exercise could not be marked done.")
        }
        if selectedAdditionID != nil {
            selectedAdditionID = nil
        }
        sync()
    }

    /// Persists the in-progress adjustments, throttled so the Digital Crown does not write on
    /// every detent. A resign forces the last value immediately.
    func draftChanged(loadKg: Double?, reps: Int?) {
        draftLoad = loadKg
        draftReps = reps
        draftTask?.cancel()
        draftTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard !Task.isCancelled else { return }
            self?.persistDraft()
        }
    }

    private func persistDraft() {
        draftTask?.cancel()
        draftTask = nil
        guard engine.activeSet != nil else { return }
        try? engine.updateActiveSetDraft(loadKg: draftLoad, reps: draftReps)
    }

    /// Stamps End set in the server clock domain before the RIR sheet opens.
    func currentStamp() -> Date {
        engine.currentStamp()
    }

    /// −15s on the watch: shortens what is left. Once that is all of it, the rest is over — the
    /// deliberate early end is recorded as a skip, matching the phone's Skip button.
    func shortenRest(by seconds: Int) {
        guard !isPaused else { return }
        let remaining = engine.sessionRecord?.rest.map { $0.endsAt.timeIntervalSinceNow } ?? 0
        if remaining <= Double(seconds) {
            try? engine.skipRest()
        } else {
            try? engine.shortenRest(by: seconds)
        }
    }

    func extendRest(by seconds: Int) {
        try? engine.extendRest(by: seconds)
        sync()
    }

    func endRest() {
        try? engine.endRest()
        sync()
    }

    var isPaused: Bool { pauseState?.isPaused ?? false }
    /// Both devices can initiate pause/resume while connected; the engine itself still applies a
    /// transition only when this watch owns the pause.
    var canControlPause: Bool { phase == .active }

    /// Copy naming who can resume, for the disabled controls while paused (#57).
    var pausedCopy: String {
        "Workout paused — resume to continue. Set logging, corrections and Finish are disabled while paused."
    }

    /// Pauses the active session (#57): a watch-owned session applies the transition here (the
    /// engine freezes the clocks and records the event through the durable queue, and the
    /// HealthKit workout session pauses with it); a phone-owned session sends a request to the
    /// phone, whose authoritative pause mirrors back. Duplicate taps are no-ops.
    func pauseWorkout() {
        guard phase == .active, let state = pauseState, !state.isPaused else { return }
        guard state.owner == .watch else {
            onPauseControlRequest?(
                PauseControlRequest(workoutId: state.workoutId, action: .pause)
            )
            return
        }
        do {
            guard try engine.pauseWorkout() else { return }
        } catch {
            sync()
            return
        }
        anchor.pauseSession()
        sync()
        startBackgroundFlush()
    }

    /// Resumes a paused session, continuing the rest with its remaining time. A phone-owned
    /// session sends the request to the phone instead of mutating locally.
    func resumeWorkout() {
        guard phase == .active, let state = pauseState, state.isPaused else { return }
        guard state.owner == .watch else {
            onPauseControlRequest?(
                PauseControlRequest(workoutId: state.workoutId, action: .resume)
            )
            return
        }
        do {
            guard try engine.resumeWorkout() else { return }
        } catch {
            sync()
            return
        }
        anchor.resumeSession()
        sync()
        startBackgroundFlush()
    }

    /// Applies a pause/resume request from the phone to a watch-owned session. A stale request,
    /// a different workout or a phone-owned session is ignored; the owner applies its normal
    /// transition and records the event.
    func handlePauseControl(_ request: PauseControlRequest) {
        guard let workout = engine.workout, workout.workoutId == request.workoutId,
              let state = engine.pauseState, state.owner == .watch else { return }
        switch request.action {
        case .pause:
            pauseWorkout()
        case .resume:
            resumeWorkout()
        }
    }

    // MARK: - Finish and discard

    func finish(sessionRpe: Double?, productivity: Int? = nil) async {
        isWorking = true
        defer { isWorking = false }
        let stop = await engine.finish(
            sessionRpe: sessionRpe,
            productivity: productivity,
            session: currentSession()
        )
        #if DEBUG
        if WatchSmokeMode.isEnabled {
            NSLog("SMOKE-FINISH stop=\(stop) error=\(engine.lastError ?? "-") pending=\(engine.pendingCount)")
        }
        #endif
        await handle(stop)
        guard engine.sessionRecord?.finish != nil else {
            // The local conflict gate refused the finish (or it failed before a finish intent was
            // stored): keep the session live so the athlete can resolve the issue and try again.
            sync()
            if case .conflict(let code, let message) = stop {
                setLocalError("\(message) (\(code))")
            }
            return
        }
        if engine.sessionRecord?.finish != nil, let sessionID = engine.sessionRecord?.sessionUUID {
            if let outcome = await WatchSceneAutomation.shared.run(
                event: "ended", sessionID: sessionID
            ), !outcome.succeeded {
                sceneNotice = outcome.detail
            }
        }
        // A watch-owned Health save is finalised only after the server committed the finish.
        // While a queued or phone-held finish is unresolved the HealthKit session stays live so
        // one authoritative save can still happen when the commit arrives.
        let finishCommitted = engine.sessionRecord?.finish?.isServerCommitted ?? false
        observedFinishCommit = finishCommitted
        if finishCommitted, !WatchSmokeMode.isEnabled {
            await finalizeHealthKit()
        }
        if healthRecorder == nil {
            await endLiveness()
        }
        sync()
        // sync() copies the engine's error, which is nil; a rejected finish must stay visible.
        if case .conflict(_, let message) = stop {
            setLocalError(message)
        }
    }

    func discard() async {
        let session = currentSession()
        let sessionID = engine.sessionRecord?.sessionUUID
        // The abandon is queued durably with the earlier pending work before the local session is
        // cleared; the engine drains it through handoff or the live relay. A failure keeps the
        // operation pending and the controller's retry ladder resends it.
        let stop = await engine.discard(session: session)
        if let sessionID {
            if let outcome = await WatchSceneAutomation.shared.run(
                event: "ended", sessionID: sessionID
            ), !outcome.succeeded {
                sceneNotice = outcome.detail
            }
        }
        await endLiveness()
        clearHealthFallbackGuard()
        await handle(stop)
        sync()
        // sync() copies the engine's error; a rejected abandon must stay visible with its code.
        if case .conflict(let code, let message) = stop {
            setLocalError("\(message) (\(code))")
        }
    }

    func dismissSceneNotice() {
        sceneNotice = nil
    }

    func dismissSummary() {
        engine.clearFinished()
        sync()
    }

    /// Runs the exactly-once save through the finaliser. Automatic attempts continue while
    /// pending; a manual attempt is the explicit Try again.
    /// Single-flight: concurrent callers await the attempt already running, because the
    /// existence query is not a uniqueness constraint in HealthKit.
    func finalizeHealthKit(manual: Bool = false) async {
        if let inFlight = finalizeTask {
            await inFlight.value
            return
        }
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.performFinalize(manual: manual)
            self.finalizeTask = nil
        }
        finalizeTask = task
        await task.value
    }

    /// A watch's own finish may be saved to Health only after the server committed it. A
    /// phone-finished session has no watch finish record, so its remote Health save is allowed.
    private var healthFinalisationAllowed: Bool {
        guard let finish = engine.sessionRecord?.finish else { return true }
        return finish.deliveryState == .serverCommitted
    }

    private func performFinalize(manual: Bool) async {
        guard healthFinalisationAllowed else { return }
        guard let input = engine.healthKitInput(), let recorder = healthRecorder else { return }
        let previousState = input.state
        let outcome = await HealthKitFinalizer.finalize(
            externalUUID: input.sessionUUID,
            startedAt: input.startedAt,
            endedAt: input.endedAt,
            effort: input.effort,
            state: input.state,
            attempts: input.attempts,
            effortState: input.effortState,
            effortAttempts: input.effortAttempts,
            manual: manual,
            recorder: recorder,
            pauseIntervals: input.pauseIntervals
        )
        engine.applyHealthKitOutcome(outcome)
        if outcome.state != .pending {
            await recorder.endWithoutSaving()
            liveness.reset()
        }
        // Report the terminal failure once, so the phone can write a sample-less fallback. A
        // manual retry after this can still succeed; the phone's fallback is the accepted
        // over-save when the watch has given up.
        if outcome.state == .unsaved, previousState != .unsaved,
           let workoutID = engine.workout?.workoutId {
            beginHealthFallbackGuard()
            onHealthUnsaved?(WatchHealthUnsaved(
                workoutID: workoutID,
                sessionID: input.sessionUUID,
                startedAt: ServerClock.encodedISO(input.startedAt),
                endedAt: ServerClock.encodedISO(input.endedAt),
                failure: outcome.failure,
                pauseIntervals: input.pauseIntervals.isEmpty ? nil : input.pauseIntervals
            ))
        }
        sync()
    }

    /// Try again on the unsaved notice: one immediate attempt, reusing the same external UUID.
    /// The retry is held briefly after reporting unsaved so the phone's fallback can land first.
    func retryHealthKit() async {
        guard !healthFallbackPending else { return }
        await finalizeHealthKit(manual: true)
    }

    private func beginHealthFallbackGuard() {
        healthFallbackPending = true
        healthFallbackGuardTask?.cancel()
        healthFallbackGuardTask = Task { @MainActor [weak self] in
            try? await Task.sleep(
                nanoseconds: UInt64(Self.healthFallbackGrace * 1_000_000_000)
            )
            guard !Task.isCancelled else { return }
            self?.healthFallbackGuardTask = nil
            self?.healthFallbackPending = false
        }
    }

    private func clearHealthFallbackGuard() {
        healthFallbackGuardTask?.cancel()
        healthFallbackGuardTask = nil
        healthFallbackPending = false
    }

    func dismissHealthKitNotice() {
        engine.dismissHealthKitNotice()
        sync()
    }

    /// Applies a plan revision pushed by the phone; older payloads and an active set are handled by
    /// the engine, so this only decodes and reports. A payload for a workout this watch is not
    /// running is a phone-started session: the watch adopts it, starts liveness and fetches the
    /// sets recorded before the wrist joined.
    func applyRemotePayload(_ userInfo: [String: Any]) {
        guard let json = userInfo["execution"] as? String,
              let payload = RemoteExecutionPayload.decode(json),
              let session = currentSession() else { return }
        let hadWorkout = engine.workout != nil
        let pendingLocalBefore = engine.pendingLocalSetCount
        let applied = engine.applyRemote(payload, deviceID: session.deviceID)
        sync()
        if applied, engine.durableHandoffEnabled, pendingLocalBefore > 0,
           engine.pendingLocalSetCount == 0, engine.pending.isEmpty, pendingCount == 0 {
            // The phone's server-confirmed snapshot replaced the held placeholder rows.
            markSyncedNow()
        }
        guard applied, !hadWorkout, engine.phase == .active else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            // Reconcile before claiming a HealthKit session: a queued start push can arrive long
            // after the phone finished the workout. Only a still-running server session may
            // start liveness, or the watch would save a second, empty Health workout.
            await self.reconcileNow()
            if self.engine.phase == .active {
                await self.beginLivenessIfNeeded()
                // Publish the live builder so the phone knows the watch owns the Health save.
                self.sync()
            } else if case .ended = self.engine.phase {
                self.clearAdoptedSessionIfEmpty()
            }
        }
    }

    /// The phone finished or abandoned this workout. When the watch recorded it, the watch saves
    /// the Health workout (heart rate and energy are on the wrist) and the phone does not. The
    /// record then ends; queued sets keep trying to flush into the server's late window.
    func applyRemoteSessionEnd(_ end: WatchSessionEnd) async {
        guard engine.workout?.workoutId == end.workoutID else { return }
        if engine.phase != .active {
            // The watch may already be showing its own ended state or have relaunched.
            // Persist the phone's end anyway, so a relaunch says "Ended on your iPhone"
            // instead of resuming a workout that is already over.
            _ = engine.endRemotely(workoutID: end.workoutID, status: end.status)
            return
        }
        if end.saveHealth, let endedAt = end.endedAt {
            _ = engine.prepareRemoteHealthFinalization(
                endedAt: endedAt,
                sessionRpe: end.sessionRpe
            )
            await finalizeHealthKit()
        }
        // A pending Health save keeps the live builder alive for its retry; otherwise the
        // session can end now.
        if !engine.hasPendingHealthKitFinalisation {
            await endLiveness()
        }
        if end.status == "completed", !engine.pending.isEmpty {
            // The phone is reachable enough to have sent this; give the queued sets one attempt
            // before the session becomes terminal. An abandon accepts no late sets. Durable
            // handoff does not need the watch's own server credential.
            if let session = currentSession() {
                let stop = await engine.flush(session: session)
                await handle(stop)
            } else if engine.durableHandoffEnabled {
                forceHandoffNow()
            }
        }
        guard engine.endRemotely(workoutID: end.workoutID, status: end.status) else { return }
        sync()
        clearAdoptedSessionIfEmpty()
    }

    /// The phone wrote the minimal Health fallback. Stop the pending retry; the watch's own HR
    /// record was not saved, but the session is no longer missing from Health.
    func applyRemoteHealthFallbackSaved(workoutID: String) async {
        guard engine.applyRemoteHealthFallbackSaved(workoutID: workoutID) else { return }
        clearHealthFallbackGuard()
        await endLiveness()
        sync()
    }

    /// A remotely ended session can still owe sets. Retry its queue on each activation; the
    /// server accepts them inside the reconciliation window or refuses them and keeps the local
    /// copies.
    private func flushRemotelyEndedWorkIfNeeded() async {
        guard engine.isRemotelyEnded, !engine.pending.isEmpty else { return }
        guard let session = currentSession() else {
            if engine.durableHandoffEnabled { forceHandoffNow() }
            return
        }
        let stop = await engine.flush(session: session)
        await handle(stop)
        sync()
        await settleRefusedStartIfNeeded()
    }

    /// A delayed start for a session the phone already finished becomes an ended record. When
    /// the watch recorded nothing for it, drop the record so the wrist returns to Today instead
    /// of showing a "completed elsewhere" screen for a workout it never ran.
    private func clearAdoptedSessionIfEmpty() {
        guard engine.completedSetCount == 0,
              engine.pending.isEmpty,
              !engine.hasPendingHealthKitFinalisation else {
            return
        }
        engine.clearLocal()
        sync()
    }

    /// The shared rating for this exercise, if either device recorded one.
    func formRating(exerciseId: String) -> ExerciseFormRating? {
        engine.formRating(exerciseId: exerciseId)
    }

    /// Optional form rating for the exercise just finished, queued and replayed like a set.
    func rateForm(exerciseId: String, rating: Int) async {
        isWorking = true
        defer { isWorking = false }
        let stop = await engine.rateForm(
            exerciseId: exerciseId, rating: rating, session: currentSession()
        )
        await handle(stop)
        sync()
    }

    // MARK: - Flush and retry

    func flushNow() async {
        guard let session = currentSession() else {
            if engine.durableHandoffEnabled {
                forceHandoffNow()
            } else if !engine.pending.isEmpty {
                setLocalError("Saved on watch. Pair with Strength on your iPhone to sync.")
            }
            return
        }
        if engine.durableHandoffEnabled {
            // A manual Retry must resend work whose acknowledgement was lost, so the durable
            // flush is forced; automatic per-append sends stay non-forced.
            engine.retryTriggered()
            let stop = await engine.flush(session: session)
            await handle(stop)
            sync()
            if engine.phase == .ready, engine.workout == nil, engine.sessionRecord == nil {
                await settleRefusedStartIfNeeded()
                return
            }
            if engine.phase == .active {
                await beginLivenessIfNeeded()
            }
            if engine.isRemotelyEnded {
                await flushRemotelyEndedWorkIfNeeded()
            } else if engine.phase == .active || engine.phase == .finishing
                        || engine.isFinishAwaitingServerCommit {
                await reconcileNow()
            }
            return
        }
        // A relaunched or discarded ledger can hold work with no active session, so a manual
        // retry must drain it too rather than requiring an active or finishing phase. A
        // phone-held finish has no ledger row left, so it only reconciles.
        guard engine.phase == .active || engine.phase == .finishing
                || engine.isFinishAwaitingServerCommit
                || !engine.pending.isEmpty else { return }
        engine.retryTriggered()
        let stop = await engine.flush(session: session)
        await handle(stop)
        sync()
        if engine.phase == .ready, engine.workout == nil, engine.sessionRecord == nil {
            await settleRefusedStartIfNeeded()
            return
        }
        if engine.phase == .active {
            await beginLivenessIfNeeded()
        }
        if engine.isFinishAwaitingServerCommit {
            // The phone owns the finish; only the server's authoritative completion confirms it.
            await reconcileNow()
            return
        }
        if stop == .allSent || stop == .nothingToSend {
            markSyncedNow()
        }
    }

    /// Re-queues one conflict after the athlete chooses Retry, then drains the queue.
    func retryConflict(_ conflict: OfflineOperation) async {
        guard engine.retryConflict(conflict.operationId) else {
            sync()
            return
        }
        sync()
        await flushNow()
        if engine.phase == .active {
            // A retried start whose success receipt recreated the session needs its Health
            // liveness again; the earlier refusal ended it without saving.
            await beginLivenessIfNeeded()
        }
    }

    /// Removes one conflict after confirmation. An authoritative reconcile then restores the
    /// server's row for a refused correction or removal and refreshes the view.
    func discardConflict(_ conflict: OfflineOperation) async {
        guard engine.discardConflict(conflict.operationId) else {
            sync()
            return
        }
        sync()
        if currentSession() != nil, engine.workout != nil,
           engine.phase == .active || engine.phase == .finishing {
            await reconcileNow()
        }
    }

    /// The phone just became reachable: flush queued sets immediately instead of waiting for the
    /// retry ladder. reconcileNow flushes first and only fetches the authoritative snapshot after
    /// a clean pass.
    func phoneBecameReachable() async {
        forceHandoffNow()
        if engine.isRemotelyEnded {
            await flushRemotelyEndedWorkIfNeeded()
            return
        }
        if engine.phase == .ready || engine.phase == .abandoned {
            await drainPendingWorkIfNeeded()
            await settleRefusedStartIfNeeded()
            return
        }
        guard engine.phase == .active || engine.phase == .finishing
                || engine.isFinishAwaitingServerCommit else { return }
        await reconcileNow()
    }

    /// A usable credential arrived, including a re-pair that minted a new watch identity.
    ///
    /// Drain work captured while the watch was sessionless, adopting the current identity for
    /// never-attempted entries, and reconcile a live session. The credential callback fires
    /// without waiting for the next app activation or retry tick.
    func credentialsAvailable() async {
        if let stop = engine.refreshCredentialOwnership() {
            await handle(stop)
        }
        sync()
        await phoneBecameReachable()
    }

    // MARK: - Durable handoff

    /// Applies one acknowledgement from the phone's durable handoff receiver.
    ///
    /// An accepted acknowledgement confirms phone ownership, not a server commit, so only a
    /// committed acknowledgement (or a later authoritative snapshot) may mark the watch synced.
    /// A retry acknowledgement leaves the operation pending and sync() schedules the bounded
    /// resend.
    func applyHandoffAck(_ ack: WatchHandoffAck) async {
        let sessionID = engine.sessionRecord?.sessionUUID
        let wasActiveSession = engine.phase == .active || engine.phase == .finishing
        let stop = await engine.applyHandoffAck(ack, session: currentSession())
        switch stop {
        case .retry:
            // The engine cleared the operation's sent mark; sync() schedules the bounded resend.
            sync()
            if handoffRetryTask == nil, engine.durableHandoffEnabled, !engine.pending.isEmpty {
                // A retry acknowledgement is an explicit request to send again, even when the
                // phone is not currently reachable.
                scheduleHandoffResend()
            }
        default:
            await handle(stop)
            sync()
            if ack.status == .rejected, engine.phase == .ready,
               engine.workout == nil, engine.sessionRecord == nil {
                // The phone refused the local-first start: run the end scene, end HealthKit
                // liveness without saving a workout, and keep the rejection visible.
                if wasActiveSession, let sessionID {
                    if let outcome = await WatchSceneAutomation.shared.run(
                        event: "ended", sessionID: sessionID
                    ), !outcome.succeeded {
                        sceneNotice = outcome.detail
                    }
                }
                await settleRefusedStartIfNeeded()
                if case .conflict(let code, let message) = stop {
                    setLocalError("\(message) (\(code))")
                }
            }
        }
        if engine.phase == .active {
            // A retried start whose handoff acknowledgement recreated the session needs liveness.
            await beginLivenessIfNeeded()
        }
        guard ack.status == .accepted else { return }
        let serverConfirmed = ack.held == false
            || (ack.held == nil && ack.result != nil)
        if pendingCount == 0, engine.pending.isEmpty {
            if serverConfirmed {
                markSyncedNow()
            } else {
                clearSyncedNow()
            }
        }
    }

    /// The phone advertised or withdrew durable handoff support.
    func handoffCapabilityChanged(supported: Bool) {
        if supported {
            forceHandoffNow()
            Task { await self.drainPendingWorkIfNeeded() }
        } else {
            cancelHandoffResend()
            sync()
            Task { await self.drainPendingWorkIfNeeded() }
        }
    }

    /// Re-sends every unacknowledged operation now and starts a fresh resend burst.
    private func forceHandoffNow() {
        guard engine.durableHandoffEnabled else { return }
        cancelHandoffResend()
        engine.handoffPendingOperations(force: true)
        sync()
    }

    /// Schedules a bounded resend of unacknowledged handoff work while the phone is reachable.
    ///
    /// WatchConnectivity owns delivery while the phone is out of range, so no timer runs then;
    /// launch, activation, reachability and capability changes force a resend instead. The delay
    /// is capped and operations never expire.
    private func scheduleHandoffResendIfNeeded() {
        guard engine.durableHandoffEnabled, !engine.pending.isEmpty else {
            cancelHandoffResend()
            return
        }
        guard phoneReachable?() == true, handoffRetryTask == nil else { return }
        scheduleHandoffResend()
    }

    /// Schedules one bounded resend of unacknowledged handoff work. The delay climbs through
    /// 2/5/10/30 seconds and then repeats; operations never expire.
    private func scheduleHandoffResend() {
        let delay = Self.handoffRetryDelays[
            min(handoffResendAttempt, Self.handoffRetryDelays.count - 1)
        ]
        handoffResendAttempt += 1
        handoffRetryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            self.handoffRetryTask = nil
            self.engine.handoffPendingOperations(force: true)
            self.sync()
        }
    }

    private func cancelHandoffResend() {
        handoffRetryTask?.cancel()
        handoffRetryTask = nil
        handoffResendAttempt = 0
    }

    private func handle(_ stop: WatchFlushStop) async {
        switch stop {
        case .credentialsMissing:
            credentialsMissing()
        case .retry(let date):
            scheduleRetry(at: date)
        case .retryWindowSpent:
            setLocalError("Offline. Saved on the watch; it will sync when you open the app at home.")
        case .permission(let code, let message):
            // A permission refusal keeps the credential and the queued work; show the server's
            // own reason instead of pairing the watch again.
            setLocalError("\(message) (\(code))")
        case .conflict(let code, let message):
            setLocalError("\(message) (\(code))")
        case .storage(let message):
            setLocalError(message)
        case .allSent, .nothingToSend:
            setLocalError(nil)
        }
    }

    /// Records a controller-owned message that a later `sync()` must not clobber with the
    /// engine's (possibly nil) error. Passing nil clears the local message and falls back to the
    /// engine's own error state.
    private func setLocalError(_ message: String?) {
        localErrorMessage = message
        lastError = message ?? engine.lastError
    }

    private func scheduleRetry(at date: Date) {
        retryTask?.cancel()
        let delay = max(0, date.timeIntervalSinceNow)
        retryTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.retryTask = nil
            // A remotely ended session only owes late sets; reconcile would stop at the ended
            // phase and never retry them.
            if self?.engine.isRemotelyEnded == true {
                await self?.flushRemotelyEndedWorkIfNeeded()
            } else if self?.engine.phase == .ready || self?.engine.phase == .abandoned {
                // A relaunched or discarded ledger can still hold a pending abandon or a
                // correction waiting for a newer phone; retry it without a live session.
                await self?.drainPendingWorkIfNeeded()
            } else {
                // A successful retry also reconciles; a failed flush stops before the snapshot.
                await self?.reconcileNow()
            }
            await self?.settleRefusedStartIfNeeded()
        }
    }

    /// Drains ledger work when no live session is active.
    ///
    /// A relaunched or discarded session keeps its operations with phase `.ready`/`.abandoned`:
    /// a pending abandon on an older phone, or a correction held until the phone advertises the
    /// full handoff set. The controller's retry ladder, launch and activation all route here so
    /// the drain never requires an active or finishing session.
    private func drainPendingWorkIfNeeded() async {
        guard engine.phase == .ready || engine.phase == .abandoned else { return }
        guard !engine.pending.isEmpty else { return }
        guard let session = currentSession() else {
            if engine.durableHandoffEnabled { forceHandoffNow() }
            return
        }
        let stop = await engine.flush(session: session)
        await handle(stop)
        sync()
        if case .conflict(let code, let message) = stop {
            setLocalError("\(message) (\(code))")
        }
        if engine.phase == .active {
            await beginLivenessIfNeeded()
        }
        await settleRefusedStartIfNeeded()
    }

    /// The engine cleared an optimistic session whose start was definitively refused.
    ///
    /// Ends HealthKit liveness without saving a workout, drops any Health fallback guard and keeps
    /// the refusal message visible, so a refused start never leaves a zombie session or writes an
    /// empty Health workout. Safe to call when no session was cleared.
    private func settleRefusedStartIfNeeded() async {
        guard engine.phase == .ready, engine.workout == nil, engine.sessionRecord == nil else {
            return
        }
        let hadLiveSession = liveness.isRunning || healthFallbackPending
            || selectedAdditionID != nil
        guard hadLiveSession else { return }
        selectedAdditionID = nil
        clearHealthFallbackGuard()
        let handledError = lastError
        await endLiveness()
        sync()
        if let error = engine.lastError ?? handledError {
            setLocalError(error)
        }
    }

    // MARK: - Private

    private func currentSession() -> IOSSession? {
        guard let stored = credentialStore.stored,
              !stored.revoked,
              let token = credentialStore.loadToken(),
              let baseURL = URL(string: stored.homeBaseURL) else { return nil }
        return IOSSession(baseURL: baseURL, token: token, deviceID: stored.deviceID)
    }

    private func credentialsMissing() {
        canSync = false
        credentialStore.markCredentialsMissing()
        onCredentialsMissing()
    }

    private func startPathMonitor() {
        guard !pathMonitorStarted else { return }
        pathMonitorStarted = true
        pathMonitor.pathUpdateHandler = { [weak self] path in
            guard path.status == .satisfied else { return }
            Task { @MainActor in
                await self?.pathBecameAvailable()
            }
        }
        pathMonitor.start(queue: DispatchQueue(label: "strength.watch.path"))
    }

    private func pathBecameAvailable() async {
        if engine.isRemotelyEnded {
            await flushRemotelyEndedWorkIfNeeded()
            return
        }
        if engine.phase == .ready || engine.phase == .abandoned {
            await drainPendingWorkIfNeeded()
            await settleRefusedStartIfNeeded()
            return
        }
        guard engine.phase == .active || engine.phase == .finishing
                || engine.isFinishAwaitingServerCommit else { return }
        // Reconnect is flush followed by authoritative reconciliation, never a flush alone.
        await reconcileNow()
    }

    /// Re-reads the watch's Health access without starting a session, so Settings shows the
    /// current required/optional split rather than the value from the last session.
    func refreshAuthorizationStatus() async {
        authorization = await anchor.authorizationStatus()
        healthKitAuthorization = anchor.authorizationDetail
    }

    /// A restored or recovered session asks HealthKit again, but claims liveness only when the
    /// anchor actually started. Otherwise the app is foreground-only and says so (contract §11.2).
    private func beginLivenessIfNeeded() async {
        guard !liveness.isRunning else { return }
        let status = await anchor.authorizationStatus()
        authorization = status
        healthKitAuthorization = anchor.authorizationDetail
        guard status == .authorized else {
            liveness.authorizationUnavailable()
            return
        }
        do {
            // The resumed segment starts now; the saved workout keeps the original dates in 6.5.
            try await anchor.begin(at: Date())
            liveness.started()
            // Relaunch while paused (#57): a watch-owned pause holds the HealthKit session
            // paused too, from the moment it exists again.
            if engine.isPaused, engine.pauseState?.owner == .watch {
                anchor.pauseSession()
            }
        } catch {
            liveness.failed((error as? LocalizedError)?.errorDescription)
        }
    }

    private func endLiveness() async {
        guard liveness.isRunning else { return }
        await anchor.end(at: Date())
        liveness.reset()
    }

    nonisolated private static func displayName(_ item: PrescriptionItem) -> String {
        displayName(forExercise: item.exerciseId ?? "")
    }

    nonisolated static func displayName(forExercise id: String) -> String {
        guard !id.isEmpty else { return "Exercise" }
        return id
            .split(separator: "_")
            .map { $0.prefix(1).uppercased() + $0.dropFirst() }
            .joined(separator: " ")
    }

    private func sync() {
        canSync = currentSession() != nil
        phase = engine.phase
        workout = engine.workout
        rest = engine.sessionRecord?.rest
        pauseState = engine.pauseState
        pendingCount = engine.pendingCount
        conflicts = engine.conflicts
        completedSetCount = engine.completedSetCount
        selectedItem = engine.selectedItem
        canUndo = engine.canUndoLastSet
        activeSet = engine.activeSet
        exerciseItemIndex = engine.exerciseItemIndex
        planUpdated = engine.planUpdated
        offPlanNoted = engine.sessionRecord?.offPlanNoted ?? false
        canLeaveExercise = engine.canLeaveExercise
        healthKitState = engine.healthKitInput()?.state
        healthKitSavedByPhone = engine.sessionRecord?.finish?.savedByPhone
            ?? engine.sessionRecord?.remoteHealth?.savedByPhone
            ?? false
        healthKitNoticeDismissed = engine.healthKitInput()?.dismissed ?? false
        healthKitFailure = engine.healthKitFailure
        effortState = engine.healthKitInput()?.effortState
        tonnageKg = engine.tonnageKg
        isStale = engine.isStale
        isOffline = engine.network == .offline
        finishDeliveryState = engine.sessionRecord?.finish?.deliveryState
        let finishCommitted = finishDeliveryState == .serverCommitted
        if finishCommitted != observedFinishCommit {
            observedFinishCommit = finishCommitted
            if finishCommitted, !WatchSmokeMode.isEnabled {
                if healthRecorder == nil {
                    Task { @MainActor [weak self] in
                        await self?.endLiveness()
                    }
                } else {
                    Task { @MainActor [weak self] in
                        await self?.finalizeHealthKit()
                    }
                }
            }
        }
        lastError = localErrorMessage ?? engine.lastError
        syncRestNotification()
        syncRestRelay()
        if engine.durableHandoffEnabled,
           pendingCount > 0 || !engine.pending.isEmpty {
            clearSyncedNow()
        }
        if !ledgerUnreadable {
            publishStatus()
        }
        scheduleHandoffResendIfNeeded()
        if phase != lastNotifiedPhase {
            lastNotifiedPhase = phase
            onPhaseChanged?()
        }
        if pauseState != lastNotifiedPause {
            lastNotifiedPause = pauseState
            onPauseChanged?()
        }
    }

    private func publishStatus() {
        let now = Date()
        let stamp: Date
        if let last = lastPublishedStatusAt, now <= last {
            stamp = last.addingTimeInterval(0.001)
        } else {
            stamp = now
        }
        lastPublishedStatusAt = stamp
        UserDefaults.standard.set(stamp, forKey: Self.lastStatusKey)
        let status = WatchWorkoutStatus(
            workoutId: engine.workout?.workoutId,
            sessionId: engine.sessionRecord?.sessionUUID,
            pendingCount: engine.pendingCount,
            conflictCount: engine.blockingConflictCount,
            phase: String(describing: engine.phase),
            // The wire flag stays commit-only for old phones: a phone-held finish is not
            // acknowledged, and its phase already tells the phone the session finished locally.
            finishAcknowledged: engine.sessionRecord?.finish?.isServerCommitted ?? false,
            // The phone skips its own Health workout only when this watch holds a live builder
            // that can save the watch's heart rate and energy.
            healthKitActive: liveness.isRunning,
            // Read from this bundle: on the watch, BuildStamp describes the watch app, so the
            // phone can tell whether an install actually reached the wrist.
            build: BuildStamp.current,
            visits: engine.sessionRecord?.exerciseVisits,
            ratings: engine.sessionRecord?.formRatings,
            handoffVersion: WatchHandoffProtocol.version,
            pause: engine.pauseState,
            updatedAt: ServerClock.encodedISO(stamp)
        )
        onStatusChanged?(status)
    }

    /// Publishes the open rest to the phone. The end date is absolute, so a late delivery still
    /// renders the right countdown; the phone never ticks on the watch's behalf.
    private func syncRestRelay() {
        let sessionId = engine.sessionRecord?.sessionUUID ?? ""
        let open = engine.sessionRecord?.rest
        // A paused rest has no wall-clock end to count down to: the phone holds its card
        // still at the frozen remaining instead (#57).
        let paused = open?.isPaused == true
        let endsAt = paused
            ? nil
            : open.map { $0.isOpen && $0.endsAt > Date() ? $0.endsAt : nil } ?? nil
        if sentRest?.sessionId == sessionId, sentRest?.endsAt == endsAt,
           sentRest?.isPaused == paused { return }
        sentRest = (sessionId, endsAt, paused)
        restSequence += 1
        let label = open.flatMap { restLabel(for: $0) }
        onRestChanged?(
            WatchRestSnapshot(
                launchId: Self.restLaunchId,
                sequence: restSequence,
                sessionId: sessionId,
                endsAt: endsAt,
                exerciseLabel: label,
                // The server workout id, not the watch's session UUID: the phone ends the
                // workout-scoped card by matching this id.
                workoutId: engine.workout?.workoutId,
                isPaused: paused ? true : nil,
                pausedRemainingSeconds: paused
                    ? Int(open!.remaining(at: Date()).rounded(.up))
                    : nil
            )
        )
    }

    private func restLabel(for rest: RestInterval) -> String? {
        guard let index = rest.planItemIndex,
              let item = engine.planItems.first(where: { $0.orderIndex == index }),
              let exerciseId = item.exerciseId,
              !exerciseId.isEmpty else {
            return nil
        }
        return Self.displayName(forExercise: exerciseId)
    }

    /// Keeps one pending notification pointed at the open rest's end, and none otherwise.
    private func syncRestNotification() {
        let rest = engine.sessionRecord?.rest
        // Paused (#57): no rest-end alert may fire while the countdown is frozen. Resume
        // reschedules it at the shifted end through this same path.
        let end = rest?.isOpen == true && rest?.isPaused != true ? rest?.endsAt : nil
        guard end != scheduledRestEnd else { return }
        scheduledRestEnd = end
        if let end, end.timeIntervalSinceNow > 0 {
            Task { WatchRestNotifications.shared.schedule(at: end) }
        } else {
            WatchRestNotifications.shared.cancel()
        }
    }
}
