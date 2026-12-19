import Combine
import Foundation
import OSLog
import StrengthCore
import StrengthIntelligence

/// A replay that collided with a different workout already active on the server. The athlete must
/// choose which workout continues; nothing is discarded automatically.
struct OfflineRecoveryConflict: Equatable {
    let currentWorkoutID: String
    let recoveredWorkoutID: String
    let pendingOperationCount: Int
}

/// A phone-authored plan change the server refused. The journal entry is already gone, so the
/// message has to outlive the replay attempt for the workout screen to explain the outcome.
struct ExecutionChangeRejection: Equatable {
    let workoutID: String
    let message: String
}

/// The result of requesting a finish: the mutation is durably queued locally and the drain
/// commits it when the server is reachable. The server's acknowledgement arrives asynchronously.
enum WorkoutCompletionOutcome {
    case durablyQueued
}

/// A finished session that did not reach Apple Health. The server record is unaffected; this is
/// shown beside the report so a missing Health workout is never silent.
struct HealthKitWorkoutNotice: Equatable, Identifiable {
    let workoutID: String
    let message: String
    let isFailure: Bool

    var id: String { workoutID }
}

/// Top-level destinations in the iPhone interface.
enum AppTab: Hashable {
    case today
    case history
    case progress
    case explain
    /// The active paired server's web UI, displayed inside the app.
    case web
    case settings
}

/// Coordinates pairing, server refresh, workout state, offline replay, and shared UI state.
///
/// Server responses remain authoritative. This model may cache and optimistically
/// display captured work, but it does not compute prescriptions or training decisions.
@MainActor
final class AppModel: ObservableObject {
    /// Top-level app state: bootstrapping, unpaired, or paired with a server.
    enum Phase: Equatable {
        case loading
        case pairing
        case paired
    }

    /// The prescription surface's state for the current request. Only the server issues a plan;
    /// the client merely renders the acknowledgement or the reason it could not issue one.
    enum PrescriptionState {
        case idle
        case illnessDecisionRequired([String: JSONValue])
        case confirmationRequired([String: JSONValue])
        case generating(PlanProgress)
        case issued(IssuedPlanResponse)
        case failed(String)
        /// No identity has an eligible main lift. The server sends the per-session reasons and
        /// the explicit fallbacks; this is not a retryable transient failure.
        case noSessionAvailable(NoSessionInfo)
    }

    /// Server-supplied reasons and fallbacks explaining why no session could be prescribed today.
    struct NoSessionInfo: Equatable {
        let message: String
        let reasons: [String: String]
        let suggestions: [String]
    }

    /// A situation that needs the athlete's decision before the intended workout can be shown.
    enum RecoveryIssue: Equatable {
        case serverActiveWorkout(workoutId: String, sessionType: String?)
        case workoutEndedElsewhere(workoutId: String)
        case prescriptionUnavailable(reason: String)
    }

    /// The result of a server refresh: success, or the message explaining the failure.
    struct RefreshOutcome: Equatable {
        let succeeded: Bool
        let message: String?

        static let success = RefreshOutcome(succeeded: true, message: nil)

        static func failure(_ message: String) -> RefreshOutcome {
            RefreshOutcome(succeeded: false, message: message)
        }
    }

    @Published private(set) var phase: Phase = .loading
    /// The pairing form is presented as a sheet while preserved offline work keeps the tab
    /// shell visible without a live session.
    @Published var showingPairingSheet = false
    @Published private(set) var bootstrap: BootstrapResponse?
    @Published private(set) var today: TodayResponse?
    /// MOD-ILL-001: the episode shown on Today. The plan read carries it for older servers that
    /// nested the episode under readiness; the top-level Today value wins when present.
    var todayIllness: IllnessState? {
        if let illness = today?.illness { return illness }
        if case .issued(let issued) = prescriptionState { return issued.illness }
        return nil
    }
    /// Every AFC-4 review nudge for today, in server order; empty when all are suppressed.
    /// (Distinct from `nudges`, the local reminder scheduler.)
    @Published private(set) var reviewNudges: [Nudge] = []

    /// The first review nudge, for surfaces that show a single card.
    var nudge: Nudge? { reviewNudges.first }
    @Published private(set) var sessions: [HistorySession] = []
    @Published private(set) var historyTotal = 0
    @Published private(set) var isPairing = false
    @Published private(set) var isRefreshing = false
    @Published private(set) var healthKitRefreshError: String?
    @Published private(set) var isLoadingHistory = false
    @Published private(set) var hasLoadedHistory = false
    @Published private(set) var device: PairingDevice?
    @Published private(set) var pairedServerURL: String?
    @Published private(set) var errorMessage: String?
    @Published private(set) var pairingError: String?
    @Published private(set) var activeWorkout: WorkoutDetail? {
        didSet {
            // A different workout starts with no open exercises and no visits; the same workout
            // keeps them.
            guard activeWorkout?.workoutId != oldValue?.workoutId else { return }
            activeExercises = []
            exerciseVisits.clear()
            formRatings.clear()
            persistActiveExercises()
        }
    }
    /// Exercises the lifter started and has not ended. Supersets keep more than one open, and a
    /// set — not a screen — is what starts one.
    @Published private(set) var activeExercises: [ActiveExercise] = []
    /// The shared exercise-visit ledger. It gates this device's start/end telemetry, so an
    /// exercise opened on one device and closed on the other is recorded once.
    private var exerciseVisits = ExerciseVisitLedger()
    /// The shared form ratings: one value per exercise, whichever device rated it first.
    private var formRatings = ExerciseFormRatingLedger()

    /// The rating either device recorded for an exercise, for the end-exercise sheet.
    func formRating(forExerciseId exerciseId: String) -> ExerciseFormRating? {
        formRatings.rating(exerciseId: exerciseId)
    }

    /// The current execution substitutions and additions for the active workout. The plan is
    /// frozen at start, so this is the only mid-session change (DEC-RESOLVER-23).
    @Published private(set) var executionView: ExecutionView?
    /// Optimistic changes from the persisted capture, applied over the server view.
    var effectiveExecutionView: ExecutionView {
        (executionView ?? .empty).merging(local: offlineCapture?.localExecutionChanges ?? [])
    }

    /// Plan rows with the execution view applied; extra work follows its anchor item.
    var executionRows: [ExecutionRow] {
        effectiveExecutionView.rows(plan: activeWorkout?.plan)
    }

    /// The execution row for one frozen plan slot, if the plan has it.
    func executionRow(forPlanIndex index: Int) -> ExecutionRow? {
        executionRows.first { $0.kind != .added && $0.planItemIndex == index }
    }

    /// Phone-authored plan changes for the active workout that the server has not confirmed yet
    /// and that can still be replayed. The watch only learns about a change after the server
    /// accepts it, so these are still local.
    var pendingExecutionChanges: [PendingMutation] {
        executionChanges(for: activeWorkout?.workoutId, state: .pending)
    }

    /// Execution changes for the active workout that the journal could not resolve. They cannot be
    /// replayed, so the workout screen explains the conflict and offers only a discard.
    var conflictedExecutionChanges: [PendingMutation] {
        executionChanges(for: activeWorkout?.workoutId, state: .conflict)
    }

    private func executionChanges(
        for workoutId: String?,
        state: PendingMutation.State
    ) -> [PendingMutation] {
        guard let workoutId else { return [] }
        return pendingMutations.filter {
            $0.kind == .executionChange && $0.targetId == workoutId && $0.state == state
        }
    }

    /// Non-execution writes that also block the next mutation. The workout screen lists them so
    /// a lost response can be retried or discarded without sending the athlete to Today.
    var blockingPendingMutations: [PendingMutation] {
        pendingMutations.filter { $0.kind != .executionChange }
    }

    /// Optimistic execution changes the server definitively refused. They stay visible until the
    /// athlete discards them; otherwise the plan row would keep a change the server never recorded.
    var rejectedExecutionChanges: [ExecutionChange] {
        (offlineCapture?.localExecutionChanges ?? []).filter {
            $0.localState == "rejected"
        }
    }

    /// Server-acknowledged sets a watch-owned session could not attach to a plan item. The server
    /// keeps them as extra work; in a mirror they normally mean the set was captured before a
    /// phone-authored substitution reached the watch.
    var unlinkedWatchSets: [WorkoutSet] {
        let rowExercises = Set(executionRows.map(\.exerciseId))
        return (activeWorkout?.sets ?? []).filter {
            ($0.setId ?? 0) > 0
                && $0.planItemIndex == nil
                && $0.substitutesPlanItemIndex == nil
                && !rowExercises.contains($0.exerciseId)
        }
    }

    @Published var narrativeEnabled: Bool = UserDefaults.standard.bool(
        forKey: "intelligence.narrative.enabled"
    ) {
        didSet { UserDefaults.standard.set(narrativeEnabled, forKey: "intelligence.narrative.enabled") }
    }
    @Published var chatEnabled: Bool = UserDefaults.standard.bool(
        forKey: "intelligence.chat.enabled"
    ) {
        didSet { UserDefaults.standard.set(chatEnabled, forKey: "intelligence.chat.enabled") }
    }
    @Published var chatModelChoice: ChatModelChoice = ChatModelChoice(
        rawValue: UserDefaults.standard.string(forKey: "intelligence.chat.model") ?? ""
    ) ?? .onDevice {
        didSet {
            UserDefaults.standard.set(chatModelChoice.rawValue, forKey: "intelligence.chat.model")
        }
    }
    @Published var chatPlanEnabled: Bool = UserDefaults.standard.bool(
        forKey: "intelligence.chat.plan"
    ) {
        didSet { UserDefaults.standard.set(chatPlanEnabled, forKey: "intelligence.chat.plan") }
    }
    /// Separate consent for health measurements (cardio minutes, time-in-zone, VO2max) leaving the
    /// device. Plan data has its own toggle; health is a different class (DEC-LONGEVITY-02).
    @Published var chatHealthEnabled: Bool = UserDefaults.standard.bool(
        forKey: "intelligence.chat.health"
    ) {
        didSet { UserDefaults.standard.set(chatHealthEnabled, forKey: "intelligence.chat.health") }
    }
    /// A nudge decision is being saved; the Today card's buttons are disabled meanwhile.
    @Published private(set) var nudgeDecisionInFlight = false
    /// The deterministic longevity facts behind the Today section; nil until loaded.
    @Published private(set) var longevity: LongevitySummary?
    /// Why the facts are missing. Nil once they load; never silently empty.
    @Published private(set) var longevityError: String?
    @Published private(set) var deepSeekKeyPresent = false
    private let deepSeekKeyStore: any DeepSeekKeyStoring = KeychainDeepSeekKeyStore()
    @Published var narrativeDetail: NarrativeDetail = NarrativeDetail(
        rawValue: UserDefaults.standard.string(forKey: "intelligence.narrative.detail") ?? ""
    ) ?? .standard {
        didSet { UserDefaults.standard.set(narrativeDetail.rawValue, forKey: "intelligence.narrative.detail") }
    }
    @Published private(set) var offlineCapture: OfflineCapture?
    @Published private(set) var offlineRecoveryError: OfflineCaptureStoreError?
    /// The capture is intact but the phone is locked, so its data-protection key is unavailable.
    /// This clears on the next activation, when the store can be read and migrated.
    @Published private(set) var offlineStorageLocked = false
    /// A locked write left the active-workout snapshot in memory newer than the file. The next
    /// successful read must write this state instead of adopting the stale snapshot back.
    private var offlineWorkoutWriteDeferred = false
    @Published private(set) var offlinePersistenceError: String?
    @Published private(set) var offlineTelemetryError: String?
    @Published private(set) var offlineRecoveryConflict: OfflineRecoveryConflict?
    @Published private(set) var isOffline = false
    /// When the last authoritative refresh succeeded, for the Today freshness row.
    @Published private(set) var lastRefreshAt: Date?
    @Published private(set) var isSyncingOffline = false
    @Published private(set) var offlineSyncError: String?
    @Published private(set) var exerciseCatalogue: [ExerciseOption] = []
    @Published private(set) var isLoadingExerciseCatalogue = false
    @Published private(set) var exerciseCatalogueError: String?
    @Published private(set) var exerciseCatalogueCachedAt: Date?
    @Published private(set) var exerciseDetail: ExerciseDetailResponse?
    @Published private(set) var isLoadingExerciseDetail = false
    @Published private(set) var exerciseDetailError: String?
    @Published private(set) var exerciseHistorySessions: [ExerciseHistorySession] = []
    @Published private(set) var exerciseHistoryIncluded: [ExerciseHistoryIncluded] = []
    @Published private(set) var exerciseHistoryTotal = 0
    @Published private(set) var exerciseHistoryHasMore = false
    @Published private(set) var isLoadingExerciseHistory = false
    @Published private(set) var exerciseHistoryError: String?
    /// Progress of the offline reference capture shown while it runs (plan §22.5 P0).
    @Published private(set) var referenceCapture: ReferenceCaptureState = .idle
    /// When the bundle held was last fetched, so the screen can say the library is ready.
    @Published private(set) var referencePreparedAt: Date?
    /// Why the last reference download failed, shown instead of a vanished progress row.
    @Published private(set) var referenceDiagnostic: String?
    /// Server set ids with a queued correction, so the row can say it is waiting to sync.
    @Published private(set) var pendingSetCorrections: Set<Int> = []
    /// Why the last finished session was not written to Apple Health, keyed by that workout. The
    /// session is already committed to the server; this only explains the missing Health record.
    @Published private(set) var healthKitWorkoutNotice: HealthKitWorkoutNotice?
    @Published private(set) var progress: ProgressResponse?
    @Published private(set) var progressError: String?
    @Published private(set) var hasLoadedProgress = false
    @Published private(set) var prescriptionState: PrescriptionState = .idle
    /// Settings the owner chose for the current request, kept for retry after a lost response.
    @Published private(set) var planSettings = PlanSettings()
    /// The issued plan's execution identity; the workout id it will bind at start.
    @Published private(set) var planExecutionID: String?
    /// The catalogue shipped with the current plan, used only for the documented prefill tail.
    @Published private(set) var loadCatalogue: LoadCatalogue?
    /// True when the shown plan came from the local cache rather than this launch's request.
    private var planIsFromCache = false
    private let logger = Logger(subsystem: "StrengthApp", category: "offline-execution")
    private var planPollTask: Task<Void, Never>?
    private var planPollFailures = 0
    private static let maxPlanPollFailures = 10
    @Published private(set) var isSaving = false {
        didSet {
            guard oldValue, !isSaving, hasPendingOfflineCapture else { return }
            scheduleOfflineDrain()
        }
    }
    /// One rest interval for the whole app; the tab shell renders it on every screen.
    let restTimer = RestTimerModel()
    @Published var selectedTab: AppTab = .today
    /// Daily reminder. The time is stored as hour and minute so a DST change follows the device clock.
    @Published var reminderEnabled: Bool = UserDefaults.standard.bool(forKey: "nudge.enabled") {
        didSet {
            UserDefaults.standard.set(reminderEnabled, forKey: "nudge.enabled")
            Task { @MainActor in
                if reminderEnabled { _ = await self.nudges.requestAuthorization() }
                await self.refreshNudges()
            }
        }
    }
    @Published var reminderHour: Int = UserDefaults.standard.object(
        forKey: "nudge.hour"
    ) as? Int ?? 18 {
        didSet {
            UserDefaults.standard.set(reminderHour, forKey: "nudge.hour")
            scheduleNudgeRefresh()
        }
    }
    @Published var reminderMinute: Int = UserDefaults.standard.object(
        forKey: "nudge.minute"
    ) as? Int ?? 0 {
        didSet {
            UserDefaults.standard.set(reminderMinute, forKey: "nudge.minute")
            scheduleNudgeRefresh()
        }
    }
    @Published private(set) var notificationsAuthorized = true
    @Published private(set) var lastReminderOutcome: String?
    @Published var todaySummaryEnabled: Bool = (UserDefaults.standard.object(
        forKey: "todaySummary.enabled"
    ) as? Bool) ?? true {
        didSet {
            UserDefaults.standard.set(todaySummaryEnabled, forKey: "todaySummary.enabled")
        }
    }
    @Published private(set) var isLoadingProgress = false
    @Published private(set) var mutationError: String?
    @Published private(set) var mutationFailureAmbiguous = false
    @Published private(set) var pendingMutations: [PendingMutation] = []
    @Published private(set) var executionChangeRejection: ExecutionChangeRejection?
    @Published private(set) var recoveryMessage: String?
    @Published private(set) var recoveryIssue: RecoveryIssue?
    @Published private(set) var isRecovering = false
    @Published private(set) var healthKitEnabled: Bool
    @Published private(set) var healthKitState: HealthKitBodyweightState
    @Published private(set) var isImportingHealthKit = false
    /// One HealthKit sync runs at a time: the bodyweight sample and the recorded-activity batch
    /// share this flag, so a Settings press cannot overlap the automatic run.
    @Published private(set) var isSyncingHealthKit = false
    @Published private(set) var activitySyncMessage: String?
    /// True when the last activity sync left rejected records on the server. The Cardio screen uses
    /// this to distinguish a partial ingestion from an ordinary success message.
    @Published private(set) var activitySyncNeedsAttention = false
    /// Keys the backend rejected and the app now skips. They need investigation; dismissing the
    /// warning does not make the missing data reappear.
    @Published private(set) var quarantinedActivityWorkoutKeys: [String] = []
    @Published private(set) var quarantinedActivitySampleKeys: [String] = []
    @Published private(set) var healthKitSelection: HealthKitBodyweightSelection?

    @Published var serverURLText: String
    @Published var homeServerText: String
    @Published var awayServerText: String
    @Published var preferHome: Bool
    @Published private(set) var activeServerRoute: ServerRoute?
    @Published private(set) var homeServerProbe: ServerProbeResult?
    /// Kept for routing and existing readers; the reason lives in homeServerProbe.
    var homeServerReachable: Bool? { homeServerProbe.map(\.isReachable) }
    @Published private(set) var isCheckingHomeServer = false
    @Published private(set) var serverSettingsError: String?
    /// An address the app accepted but the system will refuse to load. Saving still succeeds: the
    /// owner may be mid-edit, and a warning must not block an unrelated correction.
    @Published private(set) var serverSettingsWarning: String?
    @Published var pairingCodeText: String = ""
    @Published var pairingLabelText: String

    /// Kept from the readiness-era build so the owner's existing HealthKit opt-in survives; it
    /// now enables bodyweight sync only.
    private static let healthKitDefaultsKey = "healthKitReadinessEnabled"
    private static let activitySyncIssueKey = "healthkit.activity.lastIssue.v1"
    /// The server day a complete HealthKit sync last ran for; the key includes the server identity,
    /// so re-pairing starts a fresh day rather than inheriting the old server's stamp.
    private static let healthKitSyncStampKey = "healthkit.sync.stamp.v1"
    /// The last bodyweight sample this server already holds, keyed per server identity. The same
    /// sample is not re-posted on every sync; a new weigh-in has a new HealthKit UUID.
    private static let healthKitBodyweightSampleKey = "healthkit.bodyweight.sample.v1"

    /// Persisted so a partial ingestion is still visible after the app is relaunched; the in-memory
    /// message alone would make the warning easy to miss.
    private struct ActivitySyncIssue: Codable {
        let at: Date
        let workoutsRejected: Int
        let samplesRejected: Int
        let metricsSkipped: Int
        let samplesDeferred: Bool
    }
    private let client: IOSAPIClient
    private let tokens: TokenStoring
    private let store: PairedStore
    let watchPairing: WatchPairingCoordinator
    private let healthKit: any HealthKitBodyweightProviding
    private let healthKitActivity: any HealthKitActivityProviding
    private let healthKitDefaults: UserDefaults
    private let offlineStore: OfflineCaptureStore
    private let pageSize = 50
    private var session: IOSSession?
    private var historyOffset = 0
    private var workoutRefreshGrace = false
    private var healthKitOperation = OperationKey<HealthKitBodyweightRequest>()
    private var healthKitFollowUp = false
    /// The message the last HealthKit import put in `mutationError`.
    ///
    /// It is remembered so that a later sync which completes clears exactly that banner and never
    /// an error another operation raised. Health failures used to stay on Today until the app was
    /// force quit, because nothing superseded them.
    private var healthKitMutationError: String?
    private var networkMonitor: NetworkMonitor?
    private var restDoneCancellable: AnyCancellable?
    private var restActivityCancellable: AnyCancellable?
    private var nudgeTapCancellable: AnyCancellable?
    private var nudgeRefreshTask: Task<Void, Never>?
    private let nudges = NudgeScheduler.shared
    private var offlineRetryTask: Task<Void, Never>?
    private var offlineRetryAttempt = 0
    /// Set when an operation is appended while a drain pass is running. The drain loop runs one
    /// more pass before finishing, so a mutation or watch handoff that lands mid-sync is not
    /// stranded outside the pass's snapshot.
    private var offlineSyncRequested = false
    /// The single scheduled drain loop. Every local mutation appends durably and schedules this
    /// task; callers that need a deterministic drain await `syncOfflineCapture()`.
    private var offlineDrainTask: Task<Void, Never>?
    /// Bounded replay of a journaled write whose response was lost, so the athlete does not
    /// have to relaunch the app before the next write is accepted.
    private var mutationRetryTask: Task<Void, Never>?
    private var mutationRetryAttempt = 0
    /// Short-lived evidence that the server could not be reached, so the next action can take its
    /// durable local path instead of paying the request timeout first (plan §22.5 P6).
    private var offlineHint = OfflineHint()
    /// Whether the last failed read never reached the server, rather than reaching it and being
    /// refused. `isOffline` covers both, but only the first may make the app act offline: a server
    /// answering 5xx is reachable, and its next write deserves a real attempt (plan §22.6).
    private var refreshFailedOnTransport = false
    private let exerciseCatalogueCache: ExerciseCatalogueCache
    private let exerciseReferenceCache: ExerciseReferenceCache
    private let automation: WorkoutAutomation
    private let phoneHealthKitWriter: any PhoneHealthKitWorkoutWriting
    private var exerciseCatalogueLoadedServerURL: String?
    /// The bundle currently held, so a read does not decode the file each time.
    private var referenceBundle: ReferenceBundle?
    /// The last download failure, kept for diagnostics rather than shown as an action error.
    private var referenceDownloadInFlight: Task<Void, Never>?
    private var exerciseDetailCache: [String: ExerciseDetailResponse] = [:]
    private var exerciseHistoryExerciseId: String?
    private var refreshInFlight = false
    private var refreshPending = false
    private var refreshWaiters: [CheckedContinuation<RefreshOutcome, Never>] = []
    private var importLockBusy = false
    private var importLockWaiters: [CheckedContinuation<Void, Never>] = []

    init(
        client: IOSAPIClient? = nil,
        tokens: TokenStoring? = nil,
        store: PairedStore? = nil,
        healthKit: (any HealthKitBodyweightProviding)? = nil,
        healthKitDefaults: UserDefaults = .standard,
        offlineStore: OfflineCaptureStore? = nil,
        watchConnectivity: WatchConnectivitySession? = nil,
        exerciseCatalogueCache: ExerciseCatalogueCache? = nil,
        exerciseReferenceCache: ExerciseReferenceCache? = nil,
        automation: WorkoutAutomation? = nil,
        phoneHealthKitWriter: (any PhoneHealthKitWorkoutWriting)? = nil
    ) {
        let store = store ?? PairedStore()
        store.migrateServerConfigurationIfNeeded()
        // One authorisation owner for the device. The services and the finish writer share it, so
        // no user-visible request is built from a service-local type set.
        let healthKitAuthorization = PhoneHealthKitAuthorizationCoordinator()
        let bodyweight = healthKit
            ?? HealthKitBodyweightService(authorization: healthKitAuthorization)
        let activity = HealthKitActivityService(defaults: healthKitDefaults)
        let enabled = healthKitDefaults.bool(forKey: Self.healthKitDefaultsKey)
        let captureStore = offlineStore ?? OfflineCaptureStore()
        let resolvedAutomation = automation ?? WorkoutAutomation.shared
        let initialCapture: OfflineCapture?
        let initialRecoveryError: OfflineCaptureStoreError?
        let initialStorageLocked: Bool
        do {
            initialCapture = try captureStore.load()
            initialRecoveryError = nil
            initialStorageLocked = false
        } catch OfflineCaptureStoreError.deviceLocked {
            // A background wake can create the model while the phone is locked. An older build
            // protected the file with the complete class, which cannot be opened in that state.
            // Nothing is wrong with the data, so this must not look like a corrupt file: the next
            // activation retries and migrates it.
            initialCapture = nil
            initialRecoveryError = nil
            initialStorageLocked = true
        } catch let error as OfflineCaptureStoreError {
            initialCapture = nil
            initialRecoveryError = error
            initialStorageLocked = false
        } catch {
            initialCapture = nil
            initialRecoveryError = .io(error.localizedDescription)
            initialStorageLocked = false
        }
        let apiClient = client ?? IOSAPIClient(journal: MutationJournal())
        self.client = apiClient
        self.tokens = tokens ?? KeychainTokenStore()
        self.store = store
        self.watchPairing = WatchPairingCoordinator(
            client: apiClient,
            store: store,
            connectivity: watchConnectivity
        )
        self.healthKit = bodyweight
        self.healthKitActivity = activity
        self.healthKitDefaults = healthKitDefaults
        self.offlineStore = captureStore
        self.exerciseCatalogueCache = exerciseCatalogueCache ?? ExerciseCatalogueCache()
        self.exerciseReferenceCache = exerciseReferenceCache ?? ExerciseReferenceCache()
        self.automation = resolvedAutomation
        self.phoneHealthKitWriter = phoneHealthKitWriter
            ?? PhoneHealthKitWorkoutWriter(authorization: healthKitAuthorization)
        self.deepSeekKeyPresent = ((try? self.deepSeekKeyStore.load()) ?? nil)?.isEmpty == false
        self.healthKitEnabled = enabled
        self.healthKitState = enabled
            ? (bodyweight.isAvailable ? .enabled : .unavailable)
            : .featureDisabled
        self.serverURLText = store.serverURL ?? AppConfig.defaultServerURL
        self.homeServerText = store.homeServerURL ?? ""
        self.awayServerText = store.awayServerURL ?? ""
        self.preferHome = store.preferHome
        self.pairingLabelText = store.device?.label ?? "iPhone"
        self.offlineCapture = initialCapture
        self.offlineRecoveryError = initialRecoveryError
        self.offlineStorageLocked = initialStorageLocked
        self.activeWorkout = initialCapture?.activeWorkout
        if let cached = initialCapture?.cachedPlan, !cached.isExpired {
            self.prescriptionState = .issued(cached.issued)
            self.planExecutionID = cached.executionId
            self.loadCatalogue = cached.loadCatalogue
            self.planIsFromCache = true
        }
        restTimer.onFinish = { [weak self] result in
            self?.recordRestResult(result)
        }
        restTimer.onExtend = { [weak self] seconds in
            self?.recordRestExtension(seconds)
        }
        restActivityCancellable = NotificationCenter.default
            .publisher(for: .restActivityChangedExternally)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                Task { @MainActor in
                    self?.drainRestActivityChanges()
                }
            }
        restDoneCancellable = NotificationCenter.default
            .publisher(for: .restNotificationDone)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                Task { @MainActor in
                    self?.handleRestNotificationDone()
                }
            }
        nudgeTapCancellable = NotificationCenter.default
            .publisher(for: NudgeRouter.tapped)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                Task { @MainActor in
                    self?.handlePendingNudgeTap()
                }
            }
        quarantinedActivityWorkoutKeys = activity.quarantinedWorkoutKeys
        quarantinedActivitySampleKeys = activity.quarantinedSampleKeys
        if let issue = Self.loadActivitySyncIssue(from: healthKitDefaults) {
            activitySyncMessage = Self.activityIssueMessage(
                issue,
                quarantinedWorkouts: quarantinedActivityWorkoutKeys,
                quarantinedSamples: quarantinedActivitySampleKeys
            )
            activitySyncNeedsAttention = true
        } else if !quarantinedActivityWorkoutKeys.isEmpty
                    || !quarantinedActivitySampleKeys.isEmpty {
            activitySyncMessage = Self.activityQuarantineMessage(
                quarantinedWorkouts: quarantinedActivityWorkoutKeys,
                quarantinedSamples: quarantinedActivitySampleKeys
            )
            activitySyncNeedsAttention = true
        }
        restoreExerciseSession()
    }

    var hasMoreHistory: Bool {
        sessions.count < historyTotal
    }

    var appVersion: String {
        AppConfig.versionText
    }

    var pendingOfflineOperations: [OfflineOperation] {
        offlineCapture?.operations ?? []
    }

    var pendingOfflineCount: Int { pendingOfflineOperations.count }

    var hasPendingOfflineCapture: Bool { !pendingOfflineOperations.isEmpty }

    /// Saved work the server has definitively refused or that can no longer replay, which needs
    /// the athlete's attention rather than another automatic attempt.
    private var hasUnresolvedOfflineWork: Bool {
        pendingOfflineOperations.contains {
            $0.state == .conflict || $0.state == .failed || $0.state == .expired
        }
    }

    /// The durable capture contains work that must not be silently replaced: a running workout,
    /// queued operations, an issued plan, optimistic plan changes or late-work identity.
    private func captureContainsWork(_ capture: OfflineCapture) -> Bool {
        capture.activeWorkout != nil
            || !capture.operations.isEmpty
            || capture.cachedPlan != nil
            || !(capture.localExecutionChanges ?? []).isEmpty
            || !(capture.removedServerSetIds ?? []).isEmpty
            || capture.lastCompletedWorkoutId != nil
    }

    /// Any durable offline work, including work quarantined for another server.
    var hasAnyPreservedCaptureWork: Bool {
        hasPreservedJournal
            || (offlineCapture.map(captureContainsWork) ?? false)
    }

    /// Preserved mutation-journal entries for this server identity.
    var hasPreservedJournal: Bool {
        client.hasPreservedJournal(serverId: store.serverId)
    }

    /// True when the capture belongs to a different server than the current pairing. Such work
    /// is kept, never replayed or uploaded automatically.
    var isOfflineCaptureQuarantined: Bool {
        guard let capture = offlineCapture, captureContainsWork(capture),
              let owner = capture.serverId, let current = store.serverId,
              owner != current else { return false }
        return true
    }

    /// Preserved work that belongs to the current server (or has no owner yet).
    var hasPreservedOfflineWork: Bool {
        hasAnyPreservedCaptureWork && !isOfflineCaptureQuarantined
    }

    var hasValidCachedPlan: Bool {
        guard let cached = offlineCapture?.cachedPlan else { return false }
        return !cached.isExpired
    }

    /// A cached plan whose start window has closed cannot sync; it is kept only so the owner can
    /// see it and choose to discard it.
    var hasExpiredCachedPlan: Bool {
        guard let cached = offlineCapture?.cachedPlan else { return false }
        return cached.isExpired
    }

    /// Work the owner would lose by discarding local capture or the mutation journal.
    var hasUnsyncedOfflineWork: Bool {
        hasAnyPreservedCaptureWork || !pendingMutations.isEmpty || hasPreservedJournal
    }

    /// Capture without a live session is allowed for a preserved workout, preserved queued work,
    /// or a still-valid server-issued cached plan. Quarantined work is never captured into.
    var canCaptureWithoutSession: Bool {
        guard phase == .pairing, !isOfflineCaptureQuarantined else { return false }
        return activeWorkout != nil || hasPendingOfflineCapture || hasValidCachedPlan
    }

    /// The identity written on locally captured operations: the live session, the stored device,
    /// or the pairing that owns the preserved capture while unpaired.
    var captureDeviceID: String? {
        session?.deviceID ?? device?.deviceID ?? offlineCapture?.pairingDeviceId
    }

    /// The old phone pairing id sent in `X-Preserved-Pairing` while replaying or continuing
    /// preserved work for the same server under a new pairing.
    var preservedCapturePairingID: String? {
        guard let capture = offlineCapture,
              let owner = capture.serverId, let current = store.serverId, owner == current,
              let pairing = capture.pairingDeviceId,
              pairing != session?.deviceID else { return nil }
        return pairing
    }

    var offlineRecoveryUnavailable: Bool { offlineRecoveryError != nil }

    var offlineRecoveryMessage: String? { offlineRecoveryError?.errorDescription }

    var offlineFinishPending: Bool {
        pendingOfflineOperations.contains {
            $0.kind == .completeWorkout && $0.state == .pending
        }
    }

    var offlineCaptureActive: Bool { isOffline || hasPendingOfflineCapture }

    /// The session the phone can still accept work for: the live one, or the one it just
    /// finished while the watch may still be holding sets for it (review Finding 1).
    var lateSessionWorkoutId: String? {
        activeWorkout?.workoutId ?? offlineCapture?.lastCompletedWorkoutId
    }

    /// Whether the app believes the server is unreachable, for UI and read shortcuts only.
    ///
    /// Mutation decisions never consult this: every execution mutation is written to the durable
    /// ledger first, and the serialized drain is its only network path. The banner and read
    /// caches may use it to avoid a pointless wait; an explicit refresh bypasses it.
    var knownOffline: Bool {
        hasPendingOfflineCapture || offlineHint.isRecent()
            || (isOffline && refreshFailedOnTransport)
    }

    var canPrescribe: Bool {
        if let bootstrap { return bootstrap.capabilities.prescription }
        return canCaptureWithoutSession
    }

    var canWriteWorkout: Bool {
        if let bootstrap { return bootstrap.capabilities.workoutWrite }
        return canCaptureWithoutSession
    }

    var canWrite: Bool {
        canPrescribe && canWriteWorkout
    }

    /// The device ids that belong to the currently paired iPhone/watch session.
    ///
    /// A workout's `ownerDeviceId` records provenance, not ownership: either this iPhone or the
    /// linked watch may be its recorded start device, and either device may write to it. The
    /// server's device authorization and pairing checks remain authoritative.
    var currentPairingDeviceIDs: Set<String> {
        var deviceIDs: Set<String> = []
        if let phoneDeviceID = device?.deviceID {
            deviceIDs.insert(phoneDeviceID)
        }
        if let watchDeviceID = watchPairing.watchDeviceID {
            deviceIDs.insert(watchDeviceID)
        }
        return deviceIDs
    }

    /// Incremental HealthKit activity (C2). The history was promoted from an export, so this only
    /// ever carries what happened after the cutoff — the app never backfills.
    var canSyncActivity: Bool {
        healthKitActivity.isAvailable && bootstrap?.capabilities.healthkitActivity == true
    }

    /// Authenticated cardio summary for the overview screen.
    /// Loads the longevity facts on their own, without a model.
    ///
    /// They used to load inside the summary generator's facts closure, which does not run when the
    /// on-device model is unavailable — the card then showed nothing at all.
    func loadLongevity(force: Bool = false) async {
        if !force, longevity != nil { return }
        guard let session else {
            longevityError = "pair with the server to see aerobic activity."
            return
        }
        do {
            let envelope = try await client.longevity(session: session)
            if let summary = LongevitySummary(envelope: envelope) {
                longevity = summary
                longevityError = nil
            } else {
                longevityError = "the server returned no longevity assessment."
            }
        } catch is CancellationError {
            // The view went away mid-request. Cancellation is not a finding; the next appearance
            // asks again rather than displaying "cancelled".
            return
        } catch let error as URLError where error.code == .cancelled {
            return
        } catch {
            longevityError = (error as? LocalizedError)?.errorDescription
                ?? "the longevity assessment could not be loaded."
        }
    }

    func loadCardioActivity(weeks: Int = 12, tiz: Bool = false) async throws -> CardioActivityPayload {
        guard let session else { throw CardioOverviewError.notPaired }
        return try await client.cardioActivity(session: session, weeks: weeks, includeTimeInZone: tiz)
    }

    /// Cardio activity can only be read from a paired server.
    enum CardioOverviewError: LocalizedError {
        case notPaired
        var errorDescription: String? { "Pair with the server to see cardio activity." }
    }

    /// One HealthKit sync: the bodyweight sample and the recorded-activity batch.
    ///
    /// Runs at most once per server day unless forced. A run that does not complete is not
    /// stamped, so the next activation retries it. An automatic run never prompts for
    /// authorisation: the Settings switch owns that, and an unauthorised read returns nothing.
    /// - Parameters:
    ///   - force: ignore the once-per-server-day stamp (the Settings and Cardio buttons).
    ///   - authorize: issue the one full HealthKit request. Only a user action may prompt, so
    ///     automatic runs pass false and simply find nothing until the switch has asked.
    func syncHealthKit(force: Bool = false, authorize: Bool = false) async {
        guard healthKitEnabled, let session, let day = today?.date, !isSyncingHealthKit else {
            return
        }
        let stamp = Self.healthKitSyncStamp(session: session, day: day)
        if !force, healthKitDefaults.string(forKey: Self.healthKitSyncStampKey) == stamp {
            return
        }
        if authorize {
            do {
                try await healthKit.requestAuthorization()
            } catch {
                healthKitState = .importError(message(for: error))
                return
            }
        }
        isSyncingHealthKit = true
        activitySyncMessage = nil
        defer { isSyncingHealthKit = false }

        var complete = await importHealthKit()
        if canSyncActivity {
            let activityComplete = await runRecordedActivitySync(session: session)
            complete = complete && activityComplete
        }
        if complete {
            healthKitDefaults.set(stamp, forKey: Self.healthKitSyncStampKey)
            clearSupersededHealthKitMutationError()
        }
    }

    /// A health sync that completes supersedes the failure that stopped the previous one, so the
    /// banner its failed run left on Today is cleared. Any other mutation error is left alone.
    private func clearSupersededHealthKitMutationError() {
        guard let recorded = healthKitMutationError else { return }
        healthKitMutationError = nil
        if mutationError == recorded {
            _ = apply(.mutationErrorCleared)
        }
    }

    private static func healthKitSyncStamp(session: IOSSession, day: String) -> String {
        "\(session.deviceID ?? "")|\(session.baseURL.absoluteString)|\(day)"
    }

    private static func bodyweightSampleKey(session: IOSSession) -> String {
        "\(healthKitBodyweightSampleKey)|\(session.deviceID ?? "")"
            + "|\(session.baseURL.absoluteString)"
    }

    /// The recorded-activity half. Returns true when the run completed without an error, including
    /// a partial ingestion: rejected items are quarantined and must not force another run today.
    private func runRecordedActivitySync(session: IOSSession) async -> Bool {
        do {
            let now = Date()
            let report = try await HealthKitActivitySync(
                client: client, activity: healthKitActivity
            ).run(session: session, at: now)
            refreshActivityQuarantine()
            if report.isPartial {
                let issue = ActivitySyncIssue(
                    at: now,
                    workoutsRejected: report.workoutsRejected,
                    samplesRejected: report.samplesRejected,
                    metricsSkipped: report.metricsSkipped,
                    samplesDeferred: report.samplesDeferred
                )
                Self.saveActivitySyncIssue(issue, to: healthKitDefaults)
                activitySyncNeedsAttention = true
                activitySyncMessage = Self.activityIssueMessage(
                    issue,
                    quarantinedWorkouts: quarantinedActivityWorkoutKeys,
                    quarantinedSamples: quarantinedActivitySampleKeys
                )
            } else if !quarantinedActivityWorkoutKeys.isEmpty
                        || !quarantinedActivitySampleKeys.isEmpty {
                // This sync was clean, but earlier rejected records are still skipped. Keep the
                // warning rather than implying the history is complete.
                Self.clearActivitySyncIssue(from: healthKitDefaults)
                activitySyncNeedsAttention = true
                activitySyncMessage = Self.activityQuarantineMessage(
                    quarantinedWorkouts: quarantinedActivityWorkoutKeys,
                    quarantinedSamples: quarantinedActivitySampleKeys
                )
            } else {
                Self.clearActivitySyncIssue(from: healthKitDefaults)
                activitySyncNeedsAttention = false
                activitySyncMessage = Self.activitySuccessMessage(report, now: now)
            }
            return true
        } catch {
            // A transport or validation failure is eligible for retry: the coordinator advances
            // each cursor only after its own half was accepted, so a confirmed half is kept.
            refreshActivityQuarantine()
            if let activity = error as? HealthKitActivityError, activity.isTransientLock {
                // A locked store is not a cursor or data problem. Leave the warning area as it
                // was and let the next activation, after the unlock, retry the run.
                return false
            }
            activitySyncNeedsAttention = true
            activitySyncMessage = "Sync stopped before all data was confirmed: "
                + "\(error.localizedDescription) The next sync retries from the last saved cursor."
            return false
        }
    }

    /// Stop showing a quarantine warning after the owner has investigated it. The rejected records
    /// stay on the server untouched; this only clears the local warning and the skip list, so a
    /// later sync inside the overlap window can retry them.
    func dismissActivityQuarantine() {
        healthKitActivity.clearQuarantine()
        refreshActivityQuarantine()
        Self.clearActivitySyncIssue(from: healthKitDefaults)
        activitySyncNeedsAttention = false
        activitySyncMessage = nil
    }

    private func refreshActivityQuarantine() {
        quarantinedActivityWorkoutKeys = healthKitActivity.quarantinedWorkoutKeys
        quarantinedActivitySampleKeys = healthKitActivity.quarantinedSampleKeys
    }

    private static func activitySuccessMessage(
        _ report: HealthKitActivitySyncReport,
        now: Date
    ) -> String {
        if report.isEmpty {
            return "Nothing new since \(shortDate(now))."
        }
        let created = report.workoutsCreated + report.samplesCreated + report.metricsWritten
        if created == 0 {
            return "Everything in this sync window was already on the server."
        }
        var parts: [String] = []
        if report.workoutsCreated > 0 {
            parts.append("\(report.workoutsCreated) workout(s)")
        }
        if report.samplesCreated > 0 {
            parts.append("\(report.samplesCreated) heart-rate sample(s)")
        }
        if report.metricsWritten > 0 {
            parts.append("\(report.metricsWritten) VO₂max measurement(s)")
        }
        return "Synced " + parts.joined(separator: ", ") + "."
    }

    private static func activityIssueMessage(
        _ issue: ActivitySyncIssue,
        quarantinedWorkouts: [String],
        quarantinedSamples: [String]
    ) -> String {
        var counts: [String] = []
        if issue.workoutsRejected > 0 {
            counts.append("\(issue.workoutsRejected) workout(s)")
        }
        if issue.samplesRejected > 0 {
            counts.append("\(issue.samplesRejected) heart-rate sample(s)")
        }
        if issue.metricsSkipped > 0 {
            counts.append("\(issue.metricsSkipped) VO₂max measurement(s)")
        }
        let rejected = counts.isEmpty ? "Some records" : counts.joined(separator: ", ")
        var message = "Partial sync on \(shortDate(issue.at)): \(rejected) rejected or skipped "
            + "by the server."
        if issue.samplesDeferred {
            message += " The workout cursor was held and samples were deferred."
        }
        let hasQuarantine = !quarantinedWorkouts.isEmpty || !quarantinedSamples.isEmpty
        if hasQuarantine {
            message += " " + quarantineSummary(
                quarantinedWorkouts: quarantinedWorkouts,
                quarantinedSamples: quarantinedSamples
            )
            message += " The cursor advanced past the quarantined keys."
        } else if issue.metricsSkipped > 0 {
            message += " Skipped metrics are re-checked on every sync."
        } else if !issue.samplesDeferred {
            message += " The affected cursor was not advanced."
        }
        message += " Investigate before retrying."
        return message
    }

    private static func activityQuarantineMessage(
        quarantinedWorkouts: [String],
        quarantinedSamples: [String]
    ) -> String {
        quarantineSummary(
            quarantinedWorkouts: quarantinedWorkouts,
            quarantinedSamples: quarantinedSamples
        ) + " They are skipped on future syncs; dismiss this warning only after investigating."
    }

    private static func quarantineSummary(
        quarantinedWorkouts: [String],
        quarantinedSamples: [String]
    ) -> String {
        var parts: [String] = []
        if !quarantinedWorkouts.isEmpty {
            parts.append(
                "\(quarantinedWorkouts.count) workout(s) quarantined: "
                    + keyList(quarantinedWorkouts)
            )
        }
        if !quarantinedSamples.isEmpty {
            parts.append(
                "\(quarantinedSamples.count) heart-rate sample(s) quarantined: "
                    + keyList(quarantinedSamples)
            )
        }
        return parts.joined(separator: ". ") + "."
    }

    private static func keyList(_ keys: [String]) -> String {
        let shown = keys.prefix(3).joined(separator: ", ")
        guard keys.count > 3 else { return shown }
        return shown + ", +" + String(keys.count - 3) + " more"
    }

    private static func loadActivitySyncIssue(from defaults: UserDefaults) -> ActivitySyncIssue? {
        guard let data = defaults.data(forKey: activitySyncIssueKey) else { return nil }
        return try? JSONDecoder().decode(ActivitySyncIssue.self, from: data)
    }

    private static func saveActivitySyncIssue(
        _ issue: ActivitySyncIssue,
        to defaults: UserDefaults
    ) {
        guard let data = try? JSONEncoder().encode(issue) else { return }
        defaults.set(data, forKey: activitySyncIssueKey)
    }

    private static func clearActivitySyncIssue(from defaults: UserDefaults) {
        defaults.removeObject(forKey: activitySyncIssueKey)
    }

    private static func shortDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }

    var canUseHealthKit: Bool {
        healthKit.isAvailable && bootstrap?.capabilities.healthkitBodyweight == true
    }

    /// Which configured server the app is talking to, for the Today status rows.
    var serverRouteLabel: String {
        guard let url = store.serverURL, !url.isEmpty else { return "Not set" }
        if let home = store.homeServerURL, !home.isEmpty, url == home { return "Home" }
        if let away = store.awayServerURL, !away.isEmpty, url == away { return "Away" }
        return "Custom"
    }

    /// One honest sentence about whether the phone's own writes reached the server.
    var syncStatusText: String {
        if isRefreshing { return "Refreshing…" }
        if !pendingMutations.isEmpty {
            return "\(pendingMutations.count) pending"
        }
        if hasPendingOfflineCapture { return "Offline capture pending" }
        if isOffline { return "Offline" }
        if let lastRefreshAt {
            let formatter = RelativeDateTimeFormatter()
            formatter.unitsStyle = .short
            return "Synced " + formatter.localizedString(for: lastRefreshAt, relativeTo: Date())
        }
        return "Not synced yet"
    }

    var lastRefreshText: String {
        guard let lastRefreshAt else { return "Never" }
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .short
        return formatter.localizedString(for: lastRefreshAt, relativeTo: Date())
    }

    /// A paste-ready state summary for a bug report. Contains no tokens, pairing codes or
    /// health values; the server address is the owner's own home address.
    var diagnosticsText: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString")
            as? String ?? "?"
        let buildNumber = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion")
            as? String ?? "?"
        let iso = ISO8601DateFormatter()
        var lines: [String] = [
            "StrengthApp \(version) (\(buildNumber)) build \(BuildStamp.current)",
            "server: \(serverRouteLabel) \(store.serverURL ?? "not set")",
            "offline: \(isOffline ? "yes" : "no")",
            "last refresh: \(lastRefreshAt.map { iso.string(from: $0) } ?? "never")",
            "pending writes: \(pendingMutations.count)"
                + " (offline capture: \(hasPendingOfflineCapture ? "yes" : "no"))",
            "watch: \(watchPairing.statusText)"
                + " installed=\(watchPairing.isWatchAppInstalled ? "yes" : "no")"
                + " reachable=\(watchPairing.isWatchReachable ? "yes" : "no")"
                + " paired=\(watchPairing.isWatchPaired ? "yes" : "no")",
            "watch plan: \(watchPairing.planDeliveryText)",
            "watch build: \(watchPairing.watchBuild ?? "unknown")",
            "healthkit: \(healthKitEnabled ? "on" : "off")"
                + " \(healthKitState.message ?? "")",
            "workout: "
                + (activeWorkout.map { "\($0.workoutId) (\($0.status))" } ?? "none"),
            "workout card: "
                + (WorkoutLiveActivityController.shared.hasActivity ? "running" : "absent")
                + (WorkoutLiveActivityController.shared.lastProblem.map { " — " + $0 } ?? ""),
            "workout card starts: \(WorkoutLiveActivityController.shared.startRequests)"
                + ", last \(WorkoutLiveActivityController.shared.lastStartOutcome ?? "none")"
                + (WorkoutLiveActivityController.shared.lastEnd.map {
                    "; ended: \($0.text) at \(iso.string(from: $0.at))"
                } ?? "; not ended in this launch"),
        ]
        if let guidance = watchPairing.healthGuidance {
            lines.append("watch guidance: \(guidance)")
        }
        if let error = watchPairing.errorMessage { lines.append("watch error: \(error)") }
        if let error = mutationError { lines.append("mutation error: \(error)") }
        if let error = recoveryMessage { lines.append("recovery: \(error)") }
        return lines.joined(separator: "\n")
    }

    // MARK: Lifecycle

    func startNetworkMonitoring() {
        guard networkMonitor == nil else { return }
        networkMonitor = NetworkMonitor { [weak self] in
            Task { @MainActor in
                await self?.appBecameActive()
            }
        }
    }

    /// Restore the pairing on launch, wire the watch callbacks and refresh from the server.
    ///
    /// Launch is also the first moment the scene (and the owner's unlock) is available, so a
    /// capture locked out by a background wake retries here. A workout that was already running
    /// gets its card back even when the refresh fails.
    /// Let the watch hand a write to the phone when the server cannot take it (plan §22.5 P3).
    ///
    /// The operation is written into the phone's durable ledger under the watch's own device id
    /// and operation id, so the phone can flush it while the watch is suspended and a retry still
    /// dedupes. The reply carries the phone's optimistic workout, which is the state a commit
    /// would have produced, so the wrist does not need a second code path.
    private func installRelayHolding() {
        watchPairing.holdAddSet = { [weak self] body, key, deviceId, workoutId in
            guard let self else { return .declined }
            let stamped = body.withOriginDeviceId(deviceId ?? self.device?.deviceID)
            if let workout = self.activeWorkout, workout.workoutId == workoutId {
                guard self.queueAddSet(stamped, idempotencyKey: key, workout: workout) else {
                    return .declined
                }
                return .held(self.activeWorkout)
            }
            // The phone finished this session but still owns its id: the server accepts late
            // work inside the window, so the set is held rather than bounced back to the wrist.
            guard self.queueLateAddSet(stamped, idempotencyKey: key, workoutId: workoutId) else {
                return .declined
            }
            return .held(nil)
        }
        watchPairing.holdRateForm = { [weak self] body, key, _, workoutId in
            guard let self else { return .declined }
            if let workout = self.activeWorkout, workout.workoutId == workoutId {
                guard self.queueForm(body, idempotencyKey: key, workout: workout) else {
                    return .declined
                }
                self.recordFormRating(body)
                return .held(self.activeWorkout)
            }
            guard self.queueLateForm(
                body, idempotencyKey: key, workoutId: workoutId
            ) else { return .declined }
            return .held(nil)
        }
        watchPairing.holdExecutionEvents = { [weak self] events, _, workoutId in
            guard let self else { return false }
            if self.activeWorkout?.workoutId == workoutId {
                self.recordExecutionEvents(events)
                return self.offlineTelemetryError == nil
            }
            guard self.lateSessionWorkoutId == workoutId else { return false }
            do {
                self.offlineCapture = try self.offlineStore.perform { capture in
                    try OfflineCaptureStore.appendExecutionEvents(
                        events,
                        workoutId: workoutId,
                        activeWorkout: nil,
                        to: &capture,
                        now: Date()
                    )
                }
                return true
            } catch {
                self.offlineTelemetryError = self.message(for: error)
                return false
            }
        }
        watchPairing.holdFinish = { [weak self] body, key, workoutId in
            guard let self, let workout = self.activeWorkout,
                  workout.workoutId == workoutId else { return false }
            // The wrist finished the session, so it owns the Health record (D11); the phone must
            // not write a second one for the same completion.
            return await self.queueFinishAndHandOff(
                body,
                idempotencyKey: key,
                workout: workout,
                watchOwnsHealth: true
            )
        }
        watchPairing.cachedBootstrap = { [weak self] in self?.bootstrap }
        // Durable handoff ownership: the phone outbox keeps the watch's original keys, timestamps
        // and provenance, and the watch gets its acknowledgement before any server round trip.
        watchPairing.holdHandoffOperation = { [weak self] operation, watchDeviceID in
            guard let self else { return .declined }
            return await self.holdHandoffOperation(
                operation, watchDeviceID: watchDeviceID
            )
        }
        watchPairing.onHandoffOperationAttempted = { [weak self] operationId in
            self?.markHandedOffOperationAttempted(operationId)
        }
        watchPairing.outboxHoldsOperation = { [weak self] operationId in
            guard let self else { return false }
            return self.currentOutboxOperations().contains {
                $0.operationId == operationId
            }
        }
        watchPairing.outboxHasPendingWork = { [weak self] in
            guard let self else { return false }
            return self.currentOutboxOperations().contains { $0.state == .pending }
        }
        watchPairing.onHandoffOperationAccepted = { [weak self] in
            // Do not delay the watch acknowledgement on the drain; one follow-up pass picks up an
            // operation appended while another replay was in flight.
            Task { @MainActor [weak self] in
                await self?.syncOfflineCapture()
            }
        }
        watchPairing.onWatchRevoked = { [weak self] deviceID in
            self?.quarantineWatchOperations(from: deviceID)
        }
    }

    func onLaunch() async {
        guard phase == .loading else { return }
        installRelayHolding()
        // A model created by a background wake may have been locked out of the capture. This is
        // the first moment the scene (and the owner's unlock) is available to retry it.
        if offlineStorageLocked || offlineRecoveryError != nil {
            retryOfflineRecovery()
        }
        // The boundary-safe handoff inbox can append to the shared capture file before this model
        // (or its coordinator) is ready. Re-read once so those operations are in the first drain.
        reloadOfflineCaptureFromStore()
        loadServerFields()
        updateServerAddressWarning()
        let configuration = store.serverConfiguration
        let token = tokens.load()
        let pairedDevice = store.device
        let selection = await chooseServerSelection(configuration, token: token)
        let savedURL = selection?.url ?? store.serverURL
        guard let savedURL,
              let baseURL = try? IOSAPIClient.validatedBaseURL(savedURL) else {
            phase = .pairing
            return
        }
        serverURLText = baseURL.absoluteString
        activeServerRoute = selection?.route ?? .home
        guard let token, let pairedDevice else {
            phase = .pairing
            return
        }
        session = IOSSession(
            baseURL: baseURL,
            token: token,
            deviceID: pairedDevice.deviceID
        )
        device = pairedDevice
        store.serverURL = baseURL.absoluteString
        pairedServerURL = baseURL.absoluteString
        pairingLabelText = pairedDevice.label
        phase = .paired
        attachWatchCallbacks()
        stampCaptureOwner(
            serverId: store.serverId,
            pairingDeviceId: pairedDevice.deviceID
        )
        // A workout already running when the app opens gets its card back, even when the
        // refresh fails and the locally cached session is all this launch has.
        ensureWorkoutCard()
        let refreshed = await refresh()
        isOffline = !refreshed.succeeded || hasUnresolvedOfflineWork
        // The refresh may be the first time a server-side active workout is visible here.
        ensureWorkoutCard()
        await recoverPendingMutations()
        await syncOfflineCapture()
        // A removal recorded in an earlier launch still owes the watch a nudge. Watch
        // Connectivity queues it, so an unreachable watch applies it when it next connects.
        if !(offlineCapture?.removedServerSetIds ?? []).isEmpty {
            _ = pushExecutionToWatch()
        }
        if refreshed.succeeded {
            await syncHealthKit()
            // Prepare the library on the first launch that can reach the server, even before a
            // plan is issued, so the data is there when it is needed.
            if referencePreparedAt == nil {
                await downloadReferenceBundle()
            }
        }
    }

    /// Load the stored server fields into the form.
    /// Load the stored server addresses into the settings form.
        private func loadServerFields() {
        homeServerText = store.homeServerURL ?? ""
        awayServerText = store.awayServerURL ?? ""
        preferHome = store.preferHome
    }

    /// Route watch callbacks into the model and start the pairing relay for this session.
    ///
    /// Every callback hops to the main actor: watch messages arrive on a background queue, and
    /// the model's published state must only change on the main actor.
    /// Route watch callbacks into the model and start the relay for this session.
        private func attachWatchCallbacks() {
        guard let session else { return }
        watchPairing.currentWorkout = { [weak self] in self?.activeWorkout }
        watchPairing.onRelayedWorkout = { [weak self] workout in
            self?.adoptRelayedWorkout(workout)
        }
        watchPairing.onAuthenticationFailure = { [weak self] message in
            self?.forgetLocally(message: message)
        }
        watchPairing.onWatchStatus = { [weak self] status in
            Task { @MainActor in
                await self?.settleWatchReconciliation(status)
            }
        }
        watchPairing.onHealthUnsaved = { [weak self] report in
            Task { @MainActor in
                await self?.saveWatchHealthFallback(report)
            }
        }
        watchPairing.onRelayedFormRating = { [weak self] exerciseId, rating in
            self?.adoptRelayedFormRating(exerciseId: exerciseId, rating: rating)
        }
        // Every time the watch session comes up — a launch, a wake, a reinstall — the phone
        // pushes what the wrist needs to follow or start the session offline: the plan cache and
        // the current execution. Both pushes are idempotent.
        watchPairing.onActivated = { [weak self] in
            guard let self else { return }
            if case .issued(let issued) = self.prescriptionState {
                _ = self.watchPairing.pushPlanCache(issued)
            }
            _ = self.pushExecutionToWatch()
        }
        watchPairing.start(session: session, homeBaseURL: store.homeServerURL)
    }

    private func chooseServerSelection(
        _ configuration: ServerConfiguration,
        token: String?
    ) async -> (route: ServerRoute, url: String)? {
        var probe: ServerProbeResult?
        let home = configuration.homeURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let away = configuration.awayURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if configuration.preferHome, !home.isEmpty, !away.isEmpty, home != away,
           let token, let homeURL = try? IOSAPIClient.validatedBaseURL(home) {
            isCheckingHomeServer = true
            probe = await client.probeServer(baseURL: homeURL, token: token)
            isCheckingHomeServer = false
        }
        homeServerProbe = probe
        return ServerConfiguration.select(
            homeURL: configuration.homeURL,
            awayURL: configuration.awayURL,
            preferHome: configuration.preferHome,
            homeReachable: probe.map(\.isReachable)
        )
    }

    // MARK: Pairing

    /// Pair this device with a server and adopt the resulting session.
    ///
    /// Inputs are validated before any network call, so a typo never creates a half-pairing.
    /// A successful pairing stores the route, device and token together, then refreshes and
    /// replays the journal before the first Health sync.
    func pair() async {
        guard !isPairing else { return }
        pairingError = nil
        let baseURL: URL
        let code: String
        let label: String
        do {
            baseURL = try IOSAPIClient.validatedBaseURL(serverURLText)
        } catch {
            pairingError = message(for: error)
            return
        }
        do {
            code = try IOSAPIClient.normalizeCode(pairingCodeText)
        } catch {
            pairingError = message(for: error)
            return
        }
        do {
            label = try IOSAPIClient.normalizeLabel(pairingLabelText)
        } catch {
            pairingError = message(for: error)
            return
        }

        isPairing = true
        defer { isPairing = false }
        do {
            let response = try await client.pair(baseURL: baseURL, code: code, label: label)
            // Cache identity follows the pairing, not the address it was reached through.
            store.serverId = response.serverId
            try tokens.save(response.token)
            let paired = PairingDevice(
                deviceID: response.device.deviceId,
                label: response.device.label
            )
            storeServerRoute(baseURL)
            store.device = paired
            device = paired
            pairedServerURL = baseURL.absoluteString
            serverURLText = baseURL.absoluteString
            pairingLabelText = response.device.label
            pairingCodeText = ""
            session = IOSSession(
                baseURL: baseURL,
                token: response.token,
                deviceID: response.device.deviceId
            )
            phase = .paired
            showingPairingSheet = false
            store.clearWatchLink()
            watchPairing.reset()
            if let session {
                watchPairing.start(session: session, homeBaseURL: store.homeServerURL)
            }
            stampCaptureOwner(
                serverId: response.serverId,
                pairingDeviceId: response.device.deviceId
            )
            restoreOfflineStateFromCapture()
            let refreshed = await refresh()
            await recoverPendingMutations()
            await syncOfflineCapture()
            if refreshed.succeeded {
                await syncHealthKit()
            }
        } catch {
            pairingError = message(for: error)
        }
    }

    /// Record the paired URL on the route it belongs to without clobbering a configured pair.
    ///
    /// The first URL fills the empty home slot, the next fills away; after both exist the
    /// currently active route is replaced so re-pairing a server updates that route only.
    /// Record the paired URL on the route it belongs to.
        private func storeServerRoute(_ baseURL: URL) {
        let prior = store.serverConfiguration
        if prior.homeURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            store.homeServerURL = baseURL.absoluteString
        } else if prior.awayURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            store.awayServerURL = baseURL.absoluteString
        } else if activeServerRoute == .away {
            store.awayServerURL = baseURL.absoluteString
        } else {
            store.homeServerURL = baseURL.absoluteString
        }
        homeServerText = store.homeServerURL ?? ""
        awayServerText = store.awayServerURL ?? ""
        preferHome = store.preferHome
        activeServerRoute = ServerConfiguration.select(
            homeURL: store.homeServerURL ?? "",
            awayURL: store.awayServerURL ?? "",
            preferHome: store.preferHome,
            homeReachable: nil
        )?.route ?? .home
        store.serverURL = baseURL.absoluteString
    }

    var serverSelectionSummary: String {
        switch activeServerRoute {
        case .home:
            return "Using Home Server"
        case .away:
            return "Using Away Server"
        case nil:
            return "No server selected"
        }
    }

    var homeServerStatus: String {
        if !preferHome {
            return "Prefer Home Server is off; Away Server is used when configured."
        }
        if isCheckingHomeServer {
            return "Checking whether Home Server is reachable…"
        }
        switch homeServerProbe {
        case .reachable:
            return "Home Server is reachable."
        case .unauthorized:
            return "Home Server answered but refused this device credential. Re-pair if it persists."
        case .blockedByPolicy:
            return "iOS refuses the Home Server address, so it is not merely unreachable. Use https:// or a local address."
        case .serverError(let status):
            return "Home Server answered HTTP \(status); Away Server is the fallback."
        case .unreachable:
            return "Home Server is unreachable; Away Server is the fallback."
        case nil:
            return "Home Server is preferred; reachability is checked on launch, foreground and network changes."
        }
    }

    /// Re-check whatever is stored, not just what was typed: an address saved before this check
    /// existed (or on another device) is exactly the case that failed without a warning.
    private func updateServerAddressWarning() {
        serverSettingsWarning = Self.cleartextWarning(
            home: store.homeServerURL ?? "",
            away: store.awayServerURL ?? ""
        )
    }

    /// Addresses that can be stored but not loaded, named so the owner knows which field to fix.
    private static func cleartextWarning(home: String, away: String) -> String? {
        var blocked: [String] = []
        if !home.isEmpty, ServerAddressPolicy.cleartextIsBlocked(home) {
            blocked.append("Home Server")
        }
        if !away.isEmpty, ServerAddressPolicy.cleartextIsBlocked(away) {
            blocked.append("Away Server")
        }
        guard !blocked.isEmpty else { return nil }
        let subject = blocked.joined(separator: " and ")
        return "\(subject) uses http:// with an address iOS refuses. Use https://, or a "
            + "private-network address (192.168.x.x, 10.x.x.x), a .local name or a single-word "
            + "host name. A tailnet or VPN address needs https://."
    }

    /// Validate and persist the Home/Away server configuration.
    ///
    /// A paired device probes the addresses before switching, and the switch is refused while
    /// offline work is pending because a different server cannot accept it. A pairing-stage
    /// change only fills the form and selects the route.
        func saveServerSettings() async -> Bool {
        serverSettingsError = nil
        var home = homeServerText.trimmingCharacters(in: .whitespacesAndNewlines)
        var away = awayServerText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !home.isEmpty || !away.isEmpty else {
            serverSettingsError = "Enter at least a Home Server or an Away Server."
            return false
        }
        if !home.isEmpty {
            do { home = try IOSAPIClient.validatedBaseURL(home).absoluteString } catch {
                serverSettingsError = message(for: error)
                return false
            }
        }
        if !away.isEmpty {
            do { away = try IOSAPIClient.validatedBaseURL(away).absoluteString } catch {
                serverSettingsError = message(for: error)
                return false
            }
        }
        let configuration = ServerConfiguration(
            homeURL: home, awayURL: away, preferHome: preferHome
        )
        let selected: (route: ServerRoute, url: String)?
        if phase == .paired, let token = tokens.load() {
            selected = await chooseServerSelection(configuration, token: token)
        } else {
            homeServerProbe = nil
            isCheckingHomeServer = false
            selected = ServerConfiguration.select(
                homeURL: home, awayURL: away, preferHome: preferHome,
                homeReachable: nil
            )
        }
        guard let selected else {
            serverSettingsError = "Configure at least one valid server address."
            return false
        }
        if phase == .paired, let currentSession = session,
           currentSession.baseURL.absoluteString != selected.url,
           hasPendingOfflineCapture || !pendingMutations.isEmpty {
            serverSettingsError = "Sync or discard pending offline work before switching server addresses."
            return false
        }
        store.homeServerURL = home
        store.awayServerURL = away
        store.preferHome = preferHome
        store.bumpWatchConfigVersion()
        homeServerText = home
        awayServerText = away
        updateServerAddressWarning()
        if phase == .pairing {
            serverURLText = selected.url
            activeServerRoute = selected.route
            return true
        }
        await recheckServerSelection(forceRefresh: true)
        await watchPairing.configurationChanged(homeBaseURL: store.homeServerURL)
        return serverSettingsError == nil
    }

    func recheckServerSelection(forceRefresh: Bool = false) async {
        guard phase == .paired else { return }
        let configuration = store.serverConfiguration
        guard let token = tokens.load() else { return }
        guard let selected = await chooseServerSelection(configuration, token: token),
              let baseURL = try? IOSAPIClient.validatedBaseURL(selected.url) else {
            serverSettingsError = "Configure at least one valid server address."
            return
        }
        guard let currentSession = session,
              let pairedDevice = store.device else { return }
        let changed = currentSession.baseURL.absoluteString != baseURL.absoluteString
        if changed, hasPendingOfflineCapture || !pendingMutations.isEmpty {
            serverSettingsError = "Sync or discard pending offline work before switching server addresses."
            return
        }
        serverSettingsError = nil
        updateServerAddressWarning()
        activeServerRoute = selected.route
        if changed {
            session = IOSSession(
                baseURL: baseURL,
                token: token,
                deviceID: pairedDevice.deviceID
            )
            store.serverURL = baseURL.absoluteString
            serverURLText = baseURL.absoluteString
            pairedServerURL = baseURL.absoluteString
            if let session {
                watchPairing.updateSession(session, homeBaseURL: store.homeServerURL)
            }
        }
        if changed || forceRefresh {
            let outcome = await refresh()
            isOffline = !outcome.succeeded || hasUnresolvedOfflineWork
        }
    }

    /// Recovers a pairing that was stored but unreadable at launch, instead of asking for a new
    /// code. The token is device-only and readable only while unlocked, so a background wake
    /// before the first unlock makes `tokens.load()` return nil: `onLaunch` then showed Pair
    /// iPhone and left the owner there until the app was killed and reopened. On the first
    /// foreground pass the token is readable again, so adopt it and carry on with the stored
    /// device. A deliberate forget deletes the token, so it never resurrects here.
    private func resumeStoredPairingIfNeeded() -> Bool {
        guard phase == .pairing,
              let token = tokens.load(),
              let pairedDevice = store.device,
              let savedURL = store.serverURL,
              let baseURL = try? IOSAPIClient.validatedBaseURL(savedURL) else {
            return false
        }
        session = IOSSession(
            baseURL: baseURL,
            token: token,
            deviceID: pairedDevice.deviceID
        )
        device = pairedDevice
        serverURLText = savedURL
        pairedServerURL = savedURL
        pairingLabelText = pairedDevice.label
        pairingError = nil
        phase = .paired
        if let session {
            watchPairing.currentWorkout = { [weak self] in self?.activeWorkout }
            watchPairing.onRelayedWorkout = { [weak self] workout in
                self?.adoptRelayedWorkout(workout)
            }
            watchPairing.onAuthenticationFailure = { [weak self] message in
                self?.forgetLocally(message: message)
            }
            watchPairing.onWatchStatus = { [weak self] status in
                Task { @MainActor in
                    await self?.settleWatchReconciliation(status)
                }
            }
            watchPairing.onHealthUnsaved = { [weak self] report in
                Task { @MainActor in
                    await self?.saveWatchHealthFallback(report)
                }
            }
            watchPairing.onRelayedFormRating = { [weak self] exerciseId, rating in
                self?.adoptRelayedFormRating(exerciseId: exerciseId, rating: rating)
            }
            watchPairing.start(session: session, homeBaseURL: store.homeServerURL)
        }
        ensureWorkoutCard()
        return true
    }

    func appBecameActive() async {
        // A background wake can create this model before the phone is unlocked. Recover the stored
        // pairing before the ordinary launch path can decide the device is unpaired.
        if resumeStoredPairingIfNeeded() {
            await refresh()
        }
        // At most once per server day; the stamp makes the other activations cheap no-ops.
        await syncHealthKit()
        drainRestActivityChanges()
        WorkoutLiveActivityController.shared.retryPendingStartIfNeeded()
        // The scene is active now, so a card that could not start during launch or a transition
        // gets another chance.
        ensureWorkoutCard()
        await recheckServerSelection()
        // A failed read used to leave `isOffline` set until the app was relaunched: foreground
        // and network recovery re-routed but never re-read. Read again before touching a queue.
        if isOffline {
            await refresh()
        }
        // The phone is unlocked now, so a store that could not be read in the background can be
        // read, migrated and written again before anything else tries to use it.
        if offlineStorageLocked || offlineRecoveryError != nil {
            retryOfflineRecovery()
        }
        // A journaled write is older than any outbox operation that depends on it. Replay it
        // before the outbox so a change cannot arrive after the sets logged against it.
        await recoverPendingMutations()
        await syncOfflineCapture()
        if phase == .paired, let session {
            await watchPairing.foreground(session: session, homeBaseURL: store.homeServerURL)
        }
        handlePendingNudgeTap()
        scheduleNudgeRefresh()
    }

    // MARK: - Daily reminder

    var reminderTime: Date {
        get {
            var components = DateComponents()
            components.hour = reminderHour
            components.minute = reminderMinute
            return Calendar.current.date(from: components) ?? Date()
        }
        set {
            let components = Calendar.current.dateComponents([.hour, .minute], from: newValue)
            if let hour = components.hour { reminderHour = hour }
            if let minute = components.minute { reminderMinute = minute }
        }
    }

    func handlePendingNudgeTap() {
        guard NudgeRouter.shared.consume() else { return }
        handleNudgeTap()
    }

    /// A reminder tap lands on Today.
    func handleNudgeTap() {
        guard phase == .paired else { return }
        selectedTab = .today
    }

    func refreshNudges() async {
        notificationsAuthorized = await nudges.isAuthorized
        guard phase == .paired else {
            await nudges.clear()
            return
        }
        await nudges.refresh(
            enabled: reminderEnabled,
            hour: reminderHour,
            minute: reminderMinute,
            facts: reminderEnabled ? currentNudgeFacts() : nil
        )
        lastReminderOutcome = nudges.lastOutcomeSummary
    }

    private func scheduleNudgeRefresh() {
        nudgeRefreshTask?.cancel()
        nudgeRefreshTask = Task { @MainActor [weak self] in
            // Collapse the burst of refreshes a foreground or a mutation produces.
            try? await Task.sleep(for: .milliseconds(250))
            guard let self, !Task.isCancelled else { return }
            await self.refreshNudges()
        }
    }

    private func currentNudgeFacts() -> NudgeFacts {
        var planned: NudgeFacts.PlannedSession?
        if case .issued(let issued) = prescriptionState {
            let items = issued.plan.items
            let focus = items.first { ($0.loadKg ?? 0) > 0 } ?? items.first
            planned = NudgeFacts.PlannedSession(
                label: issued.plan.sessionLabel ?? Self.sessionLabel(issued.sessionType),
                exerciseCount: items.count,
                focusName: focus.flatMap { item in
                    exerciseCatalogue.first { $0.id == item.exerciseId }?.display
                },
                focusSets: focus?.sets,
                focusReps: focus?.repsLabel,
                focusLoadKg: focus?.loadKg
            )
        }
        return NudgeFacts(
            planned: planned,
            sessionInProgress: activeWorkout != nil,
            cue: today?.coaching
        )
    }

    private static func sessionLabel(_ value: String) -> String {
        value.replacingOccurrences(of: "_", with: " ").capitalized
    }

    // MARK: - Today summary

    func makeTodaySummaryModel() -> TodaySummaryModel {
        let facts: @MainActor () async -> TodaySummaryFacts = { [weak self] in
            await self?.todaySummaryFacts()
                ?? TodaySummaryFacts(date: Self.isoDate())
        }
        // The configured chat model is the configured agent. There is no silent fallback: a
        // DeepSeek selection with no key shows the reason instead of using the on-device model.
        if chatModelChoice == .deepSeek {
            let key = (try? deepSeekKeyStore.load()) ?? nil
            return TodaySummaryModel(
                generator: DeepSeekTodaySummaryGenerator(
                    // A card is not worth a 60-second wait; fall back to the server cue.
                    api: DeepSeekClient(apiKey: key, timeout: 20),
                    keyPresent: key?.isEmpty == false
                ),
                modelLabel: "DeepSeek",
                sendsFactsOffDevice: true,
                facts: facts
            )
        }
        return TodaySummaryModel(
            generator: FoundationTodaySummaryGenerator(),
            modelLabel: "On this iPhone",
            sendsFactsOffDevice: false,
            facts: facts
        )
    }

    // MARK: - Workout critique

    func makeWorkoutCritiqueModel(sessionID: String) -> WorkoutCritiqueModel {
        let facts: @MainActor () async throws -> WorkoutCritiqueFacts = { [weak self] in
            guard let self else { throw NarrativeError.failed("The app is not ready.") }
            return try await self.workoutCritiqueFacts(sessionID: sessionID)
        }
        // The configured chat model is the configured agent. There is no silent fallback: a
        // DeepSeek selection with no key shows the reason instead of using the on-device model.
        if chatModelChoice == .deepSeek {
            let key = (try? deepSeekKeyStore.load()) ?? nil
            return WorkoutCritiqueModel(
                generator: DeepSeekWorkoutCritiqueGenerator(
                    api: DeepSeekClient(apiKey: key, timeout: 30),
                    keyPresent: key?.isEmpty == false
                ),
                modelLabel: "DeepSeek",
                sendsFactsOffDevice: true,
                facts: facts
            )
        }
        return WorkoutCritiqueModel(
            generator: FoundationWorkoutCritiqueGenerator(),
            modelLabel: "On this iPhone",
            sendsFactsOffDevice: false,
            facts: facts
        )
    }

    /// The server facts for one completed workout. The summary report adds the server's own
    /// feedback and observation, which can carry plan/adherence data, so it is withheld when the
    /// athlete has not consented to sending plan-derived facts off the device. The performed sets
    /// and execution timing alone are still enough for a critique.
    ///
    /// Notes, form ratings and symptoms come from the health-class review-facts route. They are
    /// fetched only for the on-device model: the existing health toggle covers cardio and VO₂max,
    /// not these, so it is not consent to send them to DeepSeek.
    func workoutCritiqueFacts(sessionID: String) async throws -> WorkoutCritiqueFacts {
        let detail = try await historyDetail(sessionID: sessionID)
        let includeReport = chatModelChoice == .onDevice || chatPlanEnabled
        var report: WorkoutSummary?
        let workoutID = detail.workoutId.flatMap { $0.isEmpty ? nil : $0 }
        if includeReport, let workoutID {
            report = try? await workoutSummary(workoutId: workoutID)
        }
        let execution = try? await executionAnalytics(workoutId: sessionID)
        var reviewFacts: IntelligenceEnvelope?
        if chatModelChoice == .onDevice, let session {
            // Exactly one identifier: prefer the workout, fall back to the session row.
            reviewFacts = try? await client.intelligenceSessionReviewFacts(
                session: session,
                workoutID: workoutID,
                sessionID: workoutID == nil ? detail.sessionId : nil
            )
        }
        return WorkoutCritiqueFacts(
            detail: detail,
            report: report,
            execution: execution,
            reviewFacts: reviewFacts
        )
    }

    /// One consent decision for everything the Today summary may hand to its generator.
    ///
    /// The chat plan toggle is the athlete's consent for plan, prescription, programme and
    /// adherence data leaving the device. The planned session, the four-week overview and the
    /// server cue all sit inside that boundary: the cue can name an injury signal, a deload or
    /// attendance, and the overview carries training and adherence facts. Deriving all three from
    /// one value means no later edit can re-open the gap by gating only one of them. All three
    /// stay available locally for the Today card and the on-device reminder.
    struct TodaySummaryConsent: Equatable {
        let includesPlanData: Bool

        init(modelChoice: ChatModelChoice, planEnabled: Bool) {
            includesPlanData = modelChoice == .onDevice || planEnabled
        }
    }

    func todaySummaryFacts() async -> TodaySummaryFacts {
        let consent = TodaySummaryConsent(
            modelChoice: chatModelChoice, planEnabled: chatPlanEnabled
        )
        let planned = consent.includesPlanData ? currentNudgeFacts().planned : nil
        var overview: String?
        var longevityFacts: String?
        await loadLongevity()
        var completedWorkout: String?
        if consent.includesPlanData {
            completedWorkout = await completedWorkoutFactText()
        }
        if consent.includesPlanData, let session {
            let toolbox = ChatToolbox(client: client, session: session)
            overview = try? await toolbox.trainingOverview(asOf: nil, windowWeeks: 4)
        }
        // The numbers come from the athlete's own server; the consent governs only what is handed
        // to an off-device model.
        if let longevity, chatModelChoice == .onDevice || chatHealthEnabled {
            longevityFacts = longevity.detail
        }
        return TodaySummaryFacts(
            date: today?.date ?? Self.isoDate(),
            sessionLabel: planned?.label,
            exerciseCount: planned?.exerciseCount,
            leadLift: planned?.focusName,
            leadLoadKg: planned?.focusLoadKg,
            overviewFacts: overview,
            completedWorkout: completedWorkout,
            longevity: longevityFacts,
            cue: consent.includesPlanData ? today?.coaching : nil
        )
    }

    /// The server's compact history row for the session completed today. The summary card needs
    /// this because the plan is consumed at workout start: after a finish the facts otherwise
    /// describe a day with no session, and the model writes as if the training were still ahead.
    private func completedWorkoutFactText() async -> String? {
        let day = today?.date ?? Self.isoDate()
        if let completed = sessions.first(where: { $0.occurredOn == day }) {
            return Self.completedWorkoutText(completed)
        }
        guard let session else { return nil }
        guard let page = try? await client.history(session: session, limit: 5) else {
            return nil
        }
        guard let completed = page.sessions.first(where: { $0.occurredOn == day }) else {
            return nil
        }
        return Self.completedWorkoutText(completed)
    }

    private static func completedWorkoutText(_ session: HistorySession) -> String {
        var parts: [String] = []
        if let label = session.workoutLabel, !label.isEmpty {
            parts.append(label)
        } else if let type = session.sessionType, !type.isEmpty {
            parts.append(sessionLabel(type))
        } else {
            parts.append("Workout")
        }
        if let working = session.workingSetCount {
            parts.append("\(working) working sets")
        } else if let sets = session.setCount {
            parts.append("\(sets) sets")
        }
        if let tonnage = session.tonnageKg, tonnage > 0 {
            parts.append("\(summaryNumber(tonnage)) kg tonnage")
        }
        if let minutes = session.durationMin, minutes > 0 {
            parts.append("\(summaryNumber(minutes)) min")
        }
        var text = parts.joined(separator: ", ")
        if let lifts = session.mainLifts, !lifts.isEmpty {
            // The summary prompt forbids canonical ids; hand it ordinary names from the start so
            // the model cannot leak one into the card.
            text += ". Main lifts: " + lifts.map(sessionLabel).joined(separator: ", ")
        }
        return text + "."
    }

    private static func summaryNumber(_ value: Double) -> String {
        value == value.rounded() ? String(Int(value)) : String(format: "%.1f", value)
    }

    /// The day, the issued plan, the consent choices, the server cue and the model choice. A
    /// change in any of them is a different summary, so the card reloads; nothing else does. The
    /// cue is included field by field because attendance, an injury signal or an accepted deload
    /// can change it without changing the issued plan id, and consent changes what may be sent.
    var todaySummaryFingerprint: String {
        let planId: String
        if case .issued(let issued) = prescriptionState {
            planId = issued.issuedPlanId
        } else {
            planId = "-"
        }
        let cue = today?.coaching
        let completedWorkout = sessions.first {
            $0.occurredOn == (today?.date ?? "")
        }?.sessionId ?? "-"
        return [
            today?.date ?? "",
            completedWorkout,
            planId,
            chatModelChoice.rawValue,
            String(chatPlanEnabled),
            String(chatHealthEnabled),
            cue?.reasonCode ?? "-",
            cue?.title ?? "-",
            cue?.body ?? "-",
            cue?.validUntil ?? "-",
            longevity?.headline ?? "-",
        ].joined(separator: "|")
    }

    private static func isoDate() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: Date())
    }

    // MARK: Reads

    /// Coalescing authoritative refresh. A request arriving while another refresh is in
    /// flight is never dropped: it forces one more GET after the current one and every caller
    /// receives the final outcome.
    @discardableResult
    func refresh() async -> RefreshOutcome {
        guard session != nil else {
            return .failure("Pair this device before refreshing.")
        }
        refreshPending = true
        if !refreshInFlight {
            refreshInFlight = true
            isRefreshing = true
            Task { await self.runRefreshLoop() }
        }
        return await withCheckedContinuation { continuation in
            refreshWaiters.append(continuation)
        }
    }

    func readPlanStateForIntent() async throws -> PlansStateResponse? {
        guard let session else { return nil }
        return try await client.planState(session: session)
    }

    private func runRefreshLoop() async {
        var last = RefreshOutcome.failure("Refresh did not complete.")
        while refreshPending {
            refreshPending = false
            last = await performRefresh()
        }
        refreshInFlight = false
        isRefreshing = false
        // A refresh can be the first place a server-side active workout appears, or the point
        // where an earlier foreground start becomes safe to retry.
        ensureWorkoutCard()
        let waiters = refreshWaiters
        refreshWaiters = []
        for waiter in waiters {
            waiter.resume(returning: last)
        }
    }

    private func performRefresh() async -> RefreshOutcome {
        await acquireImportLock()
        defer { releaseImportLock() }
        guard let session else {
            return .failure("Pair this device before refreshing.")
        }
        do {
            async let bootstrapTask = client.bootstrap(session: session)
            async let todayTask = client.today(session: session)
            let (newBootstrap, newToday) = try await (bootstrapTask, todayTask)
            bootstrap = newBootstrap
            if let serverId = newBootstrap.serverId {
                store.serverId = serverId
                if let device {
                    stampCaptureOwner(
                        serverId: serverId,
                        pairingDeviceId: device.deviceID
                    )
                }
            }
            today = newToday
            lastRefreshAt = Date()
            // The nudge is a separate, non-blocking read: a slow observation pass must not
            // delay the Today refresh, and a failure must not fail it.
            Task { @MainActor [weak self] in
                guard let self, self.session != nil else { return }
                self.reviewNudges = (try? await self.client.nudge(session: session))?.all ?? []
            }
            await refreshPlanArea(newToday: newToday, session: session)
            let reconciled = reconcileActiveWorkout(newToday: newToday)
            _ = apply(.activeWorkoutChanged(reconciled))
            isOffline = hasUnresolvedOfflineWork
            refreshFailedOnTransport = false
            offlineHint.noteSuccess()
            scheduleNudgeRefresh()
            settleHealthKitState()
            errorMessage = nil
            return .success
        } catch {
            isOffline = true
            refreshFailedOnTransport = Self.isUnreachable(error)
            noteOfflineHint(for: error)
            if activeWorkout == nil, let cached = offlineCapture?.activeWorkout {
                _ = apply(.activeWorkoutChanged(cached))
            }
            handle(error)
            return .failure(message(for: error))
        }
    }

    /// Render the plan area from the authoritative read (contract §6).
    ///
    /// A running workout wins: `plans/current` reports none once a start consumes the plan, and
    /// clearing the state here would dismiss the workout sheet mid-session. A stale cached plan
    /// must never drive the preview either.
    /// Render the plan area from the authoritative read, never from the cached Today payload.
        private func refreshPlanArea(newToday: TodayResponse, session: IOSSession) async {
        guard let planStateResponse = try? await client.planState(session: session) else {
            return
        }
        if newToday.activeWorkout == nil {
            applyPlanState(planStateResponse)
            resumePlanPollingIfNeeded()
            // The plan download is the one guaranteed-online moment: capture the reference data
            // the workout screens need offline, in the background so Start is not delayed.
            if planStateResponse.status == "ready" {
                Task { await downloadReferenceBundle() }
            }
        } else {
            stopPlanPolling()
        }
    }

    /// Decide which active workout the UI should show after a server read.
    ///
    /// Pending offline work owns the local view, because a completed finish leaves the server
    /// with no active workout while failed operations still need attention. Otherwise a
    /// server-active workout wins; a locally shown workout the server no longer has is
    /// surfaced for reconciliation rather than silently kept, and the grace window keeps a
    /// just-returned mutation from being treated as externally ended.
    private func reconcileActiveWorkout(newToday: TodayResponse) -> WorkoutDetail? {
        let previousActive = activeWorkout
        if hasPendingOfflineCapture {
            workoutRefreshGrace = false
            return offlineCapture?.activeWorkout
        }
        if let serverActive = newToday.activeWorkout {
            if previousActive?.workoutId != serverActive.workoutId {
                if let previousActive {
                    WorkoutLiveActivityController.shared.endWorkout(previousActive.workoutId)
                }
                recoveryIssue = .serverActiveWorkout(
                    workoutId: serverActive.workoutId,
                    sessionType: serverActive.sessionType
                )
            }
            workoutRefreshGrace = false
            return serverActive
        }
        guard let previousActive, previousActive.status == "in_progress" else {
            workoutRefreshGrace = false
            return nil
        }
        if workoutRefreshGrace {
            // A mutation just returned an in-progress workout. Keep it for this read; the next
            // refresh can still reconcile an externally finished workout.
            workoutRefreshGrace = false
            return previousActive
        }
        // The server no longer has the workout this session was showing. Do not silently keep
        // stale local state; surface it for reconciliation. The workout-scoped card belongs to
        // that workout, so it goes with it.
        WorkoutLiveActivityController.shared.endWorkout(previousActive.workoutId)
        recoveryIssue = .workoutEndedElsewhere(workoutId: previousActive.workoutId)
        return nil
    }

    /// Reflect Health availability without overriding a real error with a generic state.
    private func settleHealthKitState() {
        if !healthKitEnabled {
            healthKitState = .featureDisabled
        } else if !canUseHealthKit && !canSyncActivity {
            healthKitState = .unavailable
        } else if healthKitState == .featureDisabled || healthKitState == .unavailable {
            healthKitState = .enabled
        }
        healthKitRefreshError = nil
    }

    /// A workout was started, changed or ended on the watch and this phone committed it. A
    /// pairing-scoped plan is consumed by that start, so the phone's preview and on-disk cache
    /// must not survive it; a terminal result also refreshes Today and History.
    private func adoptRelayedWorkout(_ workout: WorkoutDetail) {
        if workout.status == "in_progress" {
            let catalogue = loadCatalogue ?? offlineCapture?.cachedPlan?.loadCatalogue
            clearConsumedPlanState()
            if let catalogue {
                offlineCapture = try? offlineStore.setActiveCatalogue(catalogue)
            }
            activeWorkout = workout
            recoveryIssue = nil
            persistActiveWorkout()
            // A watch workout started while the phone was visible gets its card straight away;
            // an existing card (for example one started from a rest notification) is left alone.
            if !WorkoutLiveActivityController.shared.hasActivity {
                WorkoutLiveActivityController.shared.startActive(
                    source: .watch,
                    workoutId: workout.workoutId
                )
            }
            return
        }
        // The watch finished or abandoned the session; no local workout is active any more. A
        // duplicate terminal receipt for an older session must not clear the plan preview of a
        // newer in-progress workout the phone has already started.
        WorkoutLiveActivityController.shared.endWorkout(workout.workoutId)
        if activeWorkout == nil || activeWorkout?.workoutId == workout.workoutId {
            activeWorkout = nil
            clearConsumedPlanState()
        }
        persistActiveWorkout()
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.refresh()
            await self.loadHistory(reset: true)
        }
    }

    /// Drops an issued preview once the pairing's plan has been started elsewhere. Idempotent:
    /// relayed set updates arrive for every set and must not rewrite the capture once cleared.
    private func clearConsumedPlanState() {
        if case .issued = prescriptionState {
            prescriptionState = .idle
        }
        if case .generating = prescriptionState {
            stopPlanPolling()
            prescriptionState = .idle
        }
        let hasPlanState = planIsFromCache
            || planExecutionID != nil
            || loadCatalogue != nil
            || offlineCapture?.cachedPlan != nil
        guard hasPlanState else { return }
        clearCachedPlan()
    }

    /// Re-attempts the workout card after the person changed a setting or came back to the screen.
    func retryWorkoutCard() {
        WorkoutLiveActivityController.shared.retryPendingStartIfNeeded()
        ensureWorkoutCard()
    }

    /// Starts the workout card when no card (including a rest card) exists. A card is started at
    /// workout start, but ActivityKit only accepts that while the scene is active; retrying here
    /// on every refresh and foreground activation means a missed start cannot leave the session
    /// without a Lock Screen card until the owner opens Control Center.
    @discardableResult
    private func ensureWorkoutCard() -> Bool {
        guard let workout = activeWorkout,
              workout.status == "in_progress",
              !offlineFinishPending else { return false }
        guard !WorkoutLiveActivityController.shared.isStartingCard else { return true }
        guard !WorkoutLiveActivityController.shared.hasActivity else { return true }
        if let endDate = restTimer.endDate, restTimer.isRunning {
            return WorkoutLiveActivityController.shared.startRest(
                source: .phone,
                endDate: endDate,
                exerciseLabel: WorkoutLiveActivityController.label(
                    forExerciseId: restTimer.exerciseId
                ),
                workoutId: workout.workoutId
            )
        }
        return WorkoutLiveActivityController.shared.startActive(
            source: activitySource(for: workout),
            workoutId: workout.workoutId
        )
    }

    /// Which device the card should name while the session is active. Ownership is provenance
    /// after S5, which is exactly the start device this label wants.
    private func activitySource(
        for workout: WorkoutDetail
    ) -> WorkoutActivityAttributes.Source {
        if let watchDevice = watchPairing.watchDeviceID,
           workout.ownerDeviceId == watchDevice {
            return .watch
        }
        if watchPairing.watchStatus?.workoutId == workout.workoutId {
            return .watch
        }
        return .phone
    }

    private func persistActiveWorkout() {
        guard offlineRecoveryError == nil, offlineRecoveryConflict == nil else { return }
        guard activeWorkout != nil
                || offlineCapture?.activeWorkout != nil
                || !(offlineCapture?.operations.isEmpty ?? true) else {
            return
        }
        do {
            offlineCapture = try offlineStore.setActiveWorkout(activeWorkout)
            offlinePersistenceError = nil
            offlineStorageLocked = false
            offlineWorkoutWriteDeferred = false
        } catch OfflineCaptureStoreError.deviceLocked {
            // Keep the in-memory workout: the next activation persists it once unlocked. A
            // transient lock is not a write failure the owner must resolve.
            offlineStorageLocked = true
            offlineWorkoutWriteDeferred = true
        } catch let error as OfflineCaptureStoreError {
            offlinePersistenceError = error.errorDescription
        } catch {
            offlinePersistenceError = OfflineCaptureStoreError.io(
                error.localizedDescription
            ).errorDescription
        }
    }

    /// Retry a failed initial recovery read. A successful read adopts the capture, but never
    /// replaces an active workout that is already authoritative in memory.
    @discardableResult
    func retryOfflineRecovery() -> Bool {
        do {
            let recovered = try offlineStore.load()
            offlineCapture = recovered
            offlineRecoveryError = nil
            offlineStorageLocked = false
            if offlineWorkoutWriteDeferred {
                // The lock stopped a start or finish from reaching the file. The in-memory
                // workout is newer than the recovered snapshot, so write it instead of adopting
                // the stale one (which would resurrect a workout finished while locked).
                offlineWorkoutWriteDeferred = false
                offlineRecoveryConflict = nil
                persistActiveWorkout()
                return true
            }
            if activeWorkout == nil {
                offlineRecoveryConflict = nil
                activeWorkout = recovered.activeWorkout
                return true
            }
            if let currentID = activeWorkout?.workoutId,
               let recoveredID = recovered.activeWorkout?.workoutId
                    ?? recovered.operations.first?.workoutId,
               currentID != recoveredID,
               !recovered.operations.isEmpty {
                offlineRecoveryConflict = OfflineRecoveryConflict(
                    currentWorkoutID: currentID,
                    recoveredWorkoutID: recoveredID,
                    pendingOperationCount: recovered.operations.count
                )
                return true
            }
            offlineRecoveryConflict = nil
            return true
        } catch OfflineCaptureStoreError.deviceLocked {
            offlineStorageLocked = true
            return false
        } catch let error as OfflineCaptureStoreError {
            offlineRecoveryError = error
            return false
        } catch {
            offlineRecoveryError = .io(error.localizedDescription)
            return false
        }
    }

    /// Resolve the loaded-capture/current-workout mismatch without silently replaying work
    /// against the wrong workout. This discards only the recovered capture and keeps the
    /// server-authoritative workout that is already in memory.
    @discardableResult
    func keepCurrentWorkoutAndDiscardRecoveredWork() async -> Bool {
        guard let current = activeWorkout, offlineRecoveryConflict != nil else {
            return false
        }
        do {
            try offlineStore.clear()
        } catch let error as OfflineCaptureStoreError {
            offlinePersistenceError = error.errorDescription
            return false
        } catch {
            offlinePersistenceError = OfflineCaptureStoreError.io(
                error.localizedDescription
            ).errorDescription
            return false
        }
        do {
            offlineCapture = try offlineStore.load()
            offlineRecoveryConflict = nil
            offlineRecoveryError = nil
            offlineTelemetryError = nil
            activeWorkout = current
            persistActiveWorkout()
            await refresh()
            return offlinePersistenceError == nil
        } catch let error as OfflineCaptureStoreError {
            offlineRecoveryError = error
            return false
        } catch {
            offlineRecoveryError = .io(error.localizedDescription)
            return false
        }
    }

    /// Keep the recovered capture and make its workout the in-memory active workout. The next
    /// refresh still reconciles it with the server's authoritative state.
    @discardableResult
    func useRecoveredWorkoutAfterConflict() -> Bool {
        guard offlineRecoveryConflict != nil,
              let recovered = offlineCapture?.activeWorkout else {
            return false
        }
        activeWorkout = recovered
        offlineRecoveryConflict = nil
        offlineTelemetryError = nil
        return true
    }

    /// Server-confirmed start/complete/abandon may clear the local capture only when recovery is
    /// healthy. An unreadable file must not be overwritten by an automatic completion path.
    /// Clears the capture once the server has confirmed the finish.
    ///
    /// - Parameter workoutId: when set, undelivered execution events for that workout survive the
    ///   clear: the server accepts a late event for a finished session, and dropping the batch
    ///   here lost a completion exactly when the finish succeeded (review P2 follow-up). The
    ///   discard paths pass nothing and keep nothing.
    private func clearOfflineCaptureAfterServerCompletion(
        keepingExecutionEventsFor workoutId: String? = nil
    ) {
        guard offlineRecoveryError == nil, offlineRecoveryConflict == nil else { return }
        do {
            try offlineStore.clear(keepingExecutionEventsFor: workoutId)
        } catch let error as OfflineCaptureStoreError {
            offlinePersistenceError = error.errorDescription
            return
        } catch {
            offlinePersistenceError = OfflineCaptureStoreError.io(
                error.localizedDescription
            ).errorDescription
            return
        }
        do {
            offlineCapture = try offlineStore.load()
            offlinePersistenceError = nil
        } catch let error as OfflineCaptureStoreError {
            offlineRecoveryError = error
        } catch {
            offlineRecoveryError = .io(error.localizedDescription)
        }
    }

    private func acquireImportLock() async {
        if !importLockBusy {
            importLockBusy = true
            return
        }
        await withCheckedContinuation { continuation in
            importLockWaiters.append(continuation)
        }
    }

    private func releaseImportLock() {
        if importLockWaiters.isEmpty {
            importLockBusy = false
        } else {
            let next = importLockWaiters.removeFirst()
            next.resume()
        }
    }

    func loadHistory(reset: Bool = false) async {
        guard let session, !isLoadingHistory else { return }
        if reset {
            historyOffset = 0
        }
        isLoadingHistory = true
        defer { isLoadingHistory = false }
        do {
            let page = try await client.history(
                session: session,
                limit: pageSize,
                offset: historyOffset
            )
            historyTotal = page.total
            if reset {
                sessions = page.sessions
            } else {
                sessions.append(contentsOf: page.sessions)
            }
            // The server pages by a stable order; de-duplicating keeps a refresh/load-more race
            // from showing the same session twice.
            var seen = Set<String>()
            sessions = sessions.filter { seen.insert($0.sessionId).inserted }
            historyOffset = sessions.count
            hasLoadedHistory = true
            errorMessage = nil
        } catch {
            handle(error)
        }
    }

    func loadMoreHistory() async {
        guard hasMoreHistory else { return }
        await loadHistory(reset: false)
    }

    func historyDetail(sessionID: String) async throws -> HistoryDetail {
        guard let session else { throw APIError.transport("Pair this device first.") }
        do {
            return try await client.historyDetail(sessionID: sessionID, session: session)
        } catch {
            handle(error)
            throw error
        }
    }

    func workoutSummary(workoutId: String) async throws -> WorkoutSummary {
        guard let session else { throw APIError.transport("Pair this device first.") }
        do {
            return try await client.workoutSummary(
                workoutId: workoutId, session: session
            ).summary
        } catch {
            handle(error)
            throw error
        }
    }

    func executionAnalytics(workoutId: String) async throws -> ExecutionAnalyticsResponse {
        guard let session else { throw APIError.transport("Pair this device first.") }
        do {
            return try await client.executionAnalytics(
                workoutId: workoutId, session: session
            )
        } catch {
            handle(error)
            throw error
        }
    }

    /// Persist execution telemetry before the UI acknowledges the action. The existing Phase 4
    /// outbox owns delivery, ordering and retry; this method never waits for the network.
    ///
    /// - Returns: whether the events are now durably in the outbox. A refusal or a storage failure
    ///   leaves nothing queued, and the caller must not commit state those events describe: an
    ///   ended visit whose completion event was never written cannot be retried (review P2).
    @discardableResult
    func recordExecutionEvents(_ events: [ExecutionEvent]) -> Bool {
        guard offlineRecoveryError == nil, offlineRecoveryConflict == nil else {
            offlineTelemetryError = "Execution timing was not recorded because offline recovery needs attention."
            return false
        }
        guard !events.isEmpty, let activeWorkout else { return false }
        let mutation = OfflineMutation(
            operationId: nil,
            workoutId: activeWorkout.workoutId,
            body: .executionEvents(events),
            deviceId: captureDeviceID,
            planWatermark: executionView?.watermark,
            optimisticWorkout: activeWorkout
        )
        do {
            offlineCapture = try offlineStore.recordMutation(mutation)
            offlineSyncError = nil
            offlineTelemetryError = nil
            scheduleOfflineDrain()
            return true
        } catch {
            offlineSyncError = message(for: error)
            return false
        }
    }

    @discardableResult
    func recordExecutionEvent(_ event: ExecutionEvent) -> Bool {
        recordExecutionEvents([event])
    }

    /// Queues completion events for a workout that is no longer active.
    ///
    /// The outbox replays by the operation's workout id and the server accepts a late event for a
    /// finished session, so a completion the finish could not write while the workout was active
    /// is still delivered after it ends (review P2 follow-up).
    @discardableResult
    func queueCompletionsAfterFinish(_ events: [ExecutionEvent], workoutId: String) -> Bool {
        guard !events.isEmpty else { return true }
        do {
            offlineCapture = try offlineStore.recordMutation(OfflineMutation(
                operationId: nil,
                workoutId: workoutId,
                body: .executionEvents(events),
                deviceId: captureDeviceID,
                planWatermark: executionView?.watermark
            ))
            offlineTelemetryError = nil
            scheduleOfflineDrain()
            return true
        } catch {
            offlineTelemetryError = "The completion timing could not be saved after the finish."
            offlineSyncError = message(for: error)
            return false
        }
    }

    // MARK: Active exercises

    private static let activeExerciseKey = "workout.activeExercises"

    /// The first set starts the exercise; a warm-up counts, because RIR 6 classifies the set, it
    /// does not decide whether an exercise is under way.
    func startExercise(planItemIndex: Int?, exerciseId: String, at date: Date = Date()) {
        guard activeWorkout != nil else { return }
        let key = ActiveExercise.key(planItemIndex: planItemIndex, exerciseId: exerciseId)
        guard !activeExercises.contains(where: { $0.key == key }) else { return }
        activeExercises.append(
            ActiveExercise(
                key: key,
                planItemIndex: planItemIndex,
                exerciseId: exerciseId,
                startedAt: date
            )
        )
        // The first start of a visit is recorded once, by whichever device started it.
        if exerciseVisits.start(
            planItemIndex: planItemIndex,
            exerciseId: exerciseId,
            at: date
        ) {
            recordExecutionEvent(ExecutionEvent(
                eventType: .exerciseStarted,
                occurredAt: ServerClock.encodedISO(date),
                planItemIndex: planItemIndex,
                payload: ["exercise_id": .string(exerciseId)]
            ))
        }
        persistActiveExercises()
        pushExecutionToWatch()
    }

    @discardableResult
    func endExercise(planItemIndex: Int?, exerciseId: String, at date: Date = Date()) -> Bool {
        let key = ActiveExercise.key(planItemIndex: planItemIndex, exerciseId: exerciseId)
        guard let position = activeExercises.firstIndex(where: { $0.key == key }) else {
            return false
        }
        let exercise = activeExercises[position]
        // Durable first: if the completion write fails the visit stays open and the exercise is
        // still active, so the athlete can end it again. The first end of a visit wins, so the
        // other device's earlier end suppresses this one (review P2).
        if Self.visitIsOpen(exercise, in: exerciseVisits) {
            guard recordExecutionEvent(Self.completionEvent(for: exercise, at: date)) else {
                return false
            }
            _ = exerciseVisits.end(
                planItemIndex: exercise.planItemIndex,
                exerciseId: exercise.exerciseId,
                at: date,
                startedAt: exercise.startedAt
            )
        }
        activeExercises.remove(at: position)
        persistActiveExercises()
        closeRest(for: exercise)
        pushExecutionToWatch()
        return true
    }

    func isExerciseActive(planItemIndex: Int?, exerciseId: String) -> Bool {
        let key = ActiveExercise.key(planItemIndex: planItemIndex, exerciseId: exerciseId)
        return activeExercises.contains { $0.key == key }
    }

    /// Finishing the workout closes whatever is still open, so a session never ends with an
    /// exercise started and never completed.
    ///
    /// The completion events are written in one batch before any visit is committed. If that
    /// write fails, every unrecorded exercise stays open for a later retry (review P2).
    @discardableResult
    func endAllExercises(at date: Date = Date()) -> Bool {
        guard !activeExercises.isEmpty else { return true }
        let open = activeExercises.filter { Self.visitIsOpen($0, in: exerciseVisits) }
        let events = open.map { Self.completionEvent(for: $0, at: date) }
        if !events.isEmpty, !recordExecutionEvents(events) {
            return false
        }
        for exercise in open {
            _ = exerciseVisits.end(
                planItemIndex: exercise.planItemIndex,
                exerciseId: exercise.exerciseId,
                at: date,
                startedAt: exercise.startedAt
            )
        }
        activeExercises = []
        persistActiveExercises()
        return true
    }

    /// Completion events still owed for the active exercises: every exercise whose visit has no
    /// end. A finish that cannot write them asks for them instead of dropping them with the
    /// captures it clears (review P2 follow-up).
    func unrecordedCompletionEvents(at date: Date) -> [ExecutionEvent] {
        activeExercises
            .filter { Self.visitIsOpen($0, in: exerciseVisits) }
            .map { Self.completionEvent(for: $0, at: date) }
    }

    /// Whether this device still owes the visit's completion event: no visit, or one with no end.
    private static func visitIsOpen(
        _ exercise: ActiveExercise,
        in ledger: ExerciseVisitLedger
    ) -> Bool {
        ledger.visit(
            planItemIndex: exercise.planItemIndex,
            exerciseId: exercise.exerciseId
        )?.endedAt == nil
    }

    /// The completion event for one visit. The id is derived from the visit, so a retry after a
    /// failed ledger commit replays the same event instead of recording a second end (review P2).
    private static func completionEvent(
        for exercise: ActiveExercise,
        at date: Date
    ) -> ExecutionEvent {
        ExecutionEvent(
            eventId: OperationID.derived(
                "exercise-completed:\(exercise.key):\(exercise.startedAt.timeIntervalSince1970)"
            ),
            eventType: .exerciseCompleted,
            occurredAt: ServerClock.encodedISO(date),
            planItemIndex: exercise.planItemIndex,
            payload: ["exercise_id": .string(exercise.exerciseId)]
        )
    }

    private func closeRest(for exercise: ActiveExercise) {
        guard restTimer.startedAt != nil else { return }
        let sameExercise = restTimer.exerciseId.map { $0 == exercise.exerciseId } ?? false
        let sameItem = restTimer.planItemIndex.map { $0 == exercise.planItemIndex } ?? false
        guard sameExercise || sameItem else { return }
        _ = restTimer.finish(outcome: "completed")
    }

    private func persistActiveExercises() {
        let visits = exerciseVisits.all
        guard let workoutId = activeWorkout?.workoutId,
              !activeExercises.isEmpty || !visits.isEmpty || !formRatings.all.isEmpty else {
            UserDefaults.standard.removeObject(forKey: Self.activeExerciseKey)
            return
        }
        let session = ActiveExerciseSession(
            workoutId: workoutId,
            exercises: activeExercises,
            visits: visits.isEmpty ? nil : visits,
            ratings: formRatings.all.isEmpty ? nil : formRatings.all
        )
        if let data = try? JSONEncoder().encode(session) {
            UserDefaults.standard.set(data, forKey: Self.activeExerciseKey)
        }
    }

    /// A relaunch keeps the open exercises and a rest that outlived the app, so neither the
    /// completion event nor the rest interval is lost.
    private func restoreExerciseSession() {
        guard let data = UserDefaults.standard.data(forKey: Self.activeExerciseKey),
              let saved = try? JSONDecoder().decode(ActiveExerciseSession.self, from: data),
              let workout = activeWorkout,
              saved.workoutId == workout.workoutId else {
            UserDefaults.standard.removeObject(forKey: Self.activeExerciseKey)
            activeExercises = []
            exerciseVisits.clear()
            formRatings.clear()
            _ = restTimer.restore(workoutId: nil)
            return
        }
        activeExercises = saved.exercises
        exerciseVisits = ExerciseVisitLedger(visits: Dictionary(
            (saved.visits ?? []).map { ($0.key, $0) },
            uniquingKeysWith: { _, latest in latest }
        ))
        formRatings = ExerciseFormRatingLedger(ratings: Dictionary(
            (saved.ratings ?? []).map { ($0.exerciseId, $0) },
            uniquingKeysWith: { _, latest in latest }
        ))
        if let result = restTimer.restore(workoutId: workout.workoutId) {
            recordRestResult(result)
        }
    }

    // MARK: Rest timer

    /// Starts the single app-level rest interval and records its telemetry in one place, so a
    /// rest that finishes on Today is indistinguishable from one that finishes in the workout.
    func startRest(
        seconds: Int,
        planItemIndex: Int?,
        exerciseId: String?,
        startedAt: Date? = nil
    ) {
        guard seconds > 0 else { return }
        restTimer.start(
            seconds: seconds,
            planItemIndex: planItemIndex,
            exerciseId: exerciseId,
            startedAt: startedAt,
            workoutId: activeWorkout?.workoutId
        )
        recordExecutionEvent(ExecutionEvent(
            eventType: .restStarted,
            planItemIndex: planItemIndex,
            payload: [
                "prescribed_rest_s": .number(Double(seconds)),
            ]
        ))
    }

    func interruptRest() {
        _ = restTimer.finish(
            outcome: "interrupted",
            reason: "interrupted by next set"
        )
    }

    private func recordRestResult(_ result: RestTimerResult) {
        var payload: [String: JSONValue] = [
            "prescribed_rest_s": .number(Double(result.prescribedSeconds)),
            "actual_rest_s": .number(Double(result.actualSeconds)),
            "outcome": .string(result.outcome),
        ]
        if let reason = result.reason {
            payload["reason"] = .string(reason)
        }
        recordExecutionEvent(ExecutionEvent(
            eventType: result.outcome == "completed" ? .restCompleted : .restSkipped,
            occurredAt: restISO(result.endedAt),
            planItemIndex: result.planItemIndex,
            payload: payload
        ))
    }

    private func recordRestExtension(_ seconds: Int) {
        recordExecutionEvent(ExecutionEvent(
            eventType: .restExtended,
            planItemIndex: restTimer.planItemIndex,
            payload: ["added_s": .number(Double(seconds))]
        ))
    }

    /// Applies a change made from the rest Live Activity. The added time is recorded once, and a
    /// rest the activity ended is recorded with the outcome it ended with.
    func drainRestActivityChanges() {
        guard let workoutId = activeWorkout?.workoutId else {
            // Nothing to attribute: discard anything the activity left behind rather than
            // recording it against a finished workout.
            _ = RestActivityStore.takeExtension()
            _ = RestActivityStore.takeCompletion()
            return
        }
        if let seconds = RestActivityStore.takeExtension() {
            recordRestExtension(seconds)
        }
        if let result = restTimer.reconcileExternalChanges(workoutId: workoutId) {
            recordRestResult(result)
        }
    }

    private func handleRestNotificationDone() {
        if restTimer.startedAt != nil {
            _ = restTimer.finish(outcome: "completed")
        } else {
            RestNotificationManager.shared.acknowledgeDelivered()
        }
    }

    private func restISO(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    // MARK: Phase 2 mutations

    /// Start or end an illness episode. The server owns the state; this only records the choice.
    ///
    /// A failure is surfaced rather than swallowed: while an episode is active the plan request
    /// needs an explicit decision, so a silent write failure would leave the athlete stuck.
    func recordIllness(_ action: String, idempotencyKey: String) async {
        guard !isSaving, let session else { return }
        guard permitsMutation(kind: .illness, operationId: idempotencyKey) else { return }
        isSaving = true
        mutationFailureAmbiguous = false
        defer {
            isSaving = false
            refreshPendingMutations()
        }
        do {
            _ = try await client.writeIllness(
                IllnessWriteRequest(action: action),
                session: session,
                idempotencyKey: idempotencyKey
            )
            mutationError = nil
            await refresh()
        } catch {
            handleMutation(error)
        }
    }

    /// Record a scheduled-deload decision from Today, without requesting a plan
    /// (DEC-PROGRAMME-19). The server stores it as "unissued"; the next prescription spends a
    /// deferral, and an acceptance applies to it.
    func decideScheduledDeload(_ decision: String, idempotencyKey: String) async {
        guard !isSaving, let session else { return }
        guard let deload = today?.programmeHeader?.deload,
              let eventId = deload.scheduledEventId else { return }
        isSaving = true
        defer { isSaving = false }
        do {
            _ = try await client.decideScheduledDeload(
                ScheduledDeloadDecisionRequest(
                    eventId: eventId,
                    decision: decision,
                    expectedDecisionId: deload.expectedDecisionId
                ),
                session: session,
                idempotencyKey: idempotencyKey
            )
            mutationError = nil
            await refresh()
        } catch {
            handleMutation(error)
        }
    }

    /// Move the scheduled deload week from Today, re-anchoring the cycle (DEC-PROGRAMME-19).
    func postponeScheduledDeload(_ until: String, idempotencyKey: String) async {
        guard !isSaving, let session else { return }
        guard let eventId = today?.programmeHeader?.deload?.scheduledEventId else { return }
        isSaving = true
        defer { isSaving = false }
        do {
            _ = try await client.postponeScheduledDeload(
                ScheduledDeloadPostponeRequest(
                    eventId: eventId,
                    postponedUntil: until
                ),
                session: session,
                idempotencyKey: idempotencyKey
            )
            mutationError = nil
            await refresh()
        } catch {
            handleMutation(error)
        }
    }

    // MARK: HealthKit bodyweight (Phase 3A)

    func setHealthKitEnabled(_ enabled: Bool) async {
        guard enabled != healthKitEnabled else { return }
        if !enabled {
            healthKitDefaults.set(false, forKey: Self.healthKitDefaultsKey)
            healthKitEnabled = false
            healthKitSelection = nil
            healthKitState = .featureDisabled
            healthKitOperation = OperationKey<HealthKitBodyweightRequest>()
            healthKitFollowUp = false
            return
        }
        guard canUseHealthKit || canSyncActivity else {
            healthKitState = .unavailable
            return
        }
        healthKitDefaults.set(true, forKey: Self.healthKitDefaultsKey)
        healthKitEnabled = true
        healthKitState = .enabled
        healthKitOperation = OperationKey<HealthKitBodyweightRequest>()
        do {
            try await healthKit.requestAuthorization()
        } catch {
            healthKitState = .importError(message(for: error))
            return
        }
        // The one full request above already covered the recorded-activity reads; a separate
        // service-local request would be a second prompt for the same switch.
        await syncHealthKit(force: true)
    }

    func refreshWithHealthKit() async {
        let outcome = await refresh()
        guard outcome.succeeded, healthKitEnabled else { return }
        await syncHealthKit()
    }

    /// The athlete-initiated refresh (plan §22.4.1 trigger 4).
    ///
    /// It repairs the three things that can be repaired on demand: the authoritative reads, any
    /// write still waiting, and the offline reference data. The capture is TTL-bounded, so a
    /// repeated tap costs little; it never creates, starts or finishes a workout.
    func manualRefresh() async {
        await refreshWithHealthKit()
        if hasPendingOfflineCapture || !pendingMutations.isEmpty {
            await syncOfflineCapture()
        }
        await downloadReferenceBundle(force: true)
    }

    /// Import the newest eligible bodyweight sample.
    ///
    /// Returns true when the run completed, including the "nothing to import" cases; only a real
    /// query, upload or refresh failure returns false, so the daily sync can tell a completed run
    /// from an interrupted one.
    @discardableResult
    func importHealthKit() async -> Bool {
        guard healthKitEnabled else {
            healthKitState = .featureDisabled
            return true
        }
        guard canUseHealthKit else {
            // A server that offers only recorded-activity sync is still a working HealthKit
            // opt-in; there is simply no bodyweight half to import.
            healthKitState = canSyncActivity ? .enabled : .unavailable
            return true
        }
        guard let session, let date = today?.date else {
            healthKitState = .importError("Refresh Today before importing bodyweight.")
            return false
        }
        if isImportingHealthKit {
            healthKitFollowUp = true
            return true
        }
        var completed = await runHealthKitImport(session: session, date: date)
        while healthKitFollowUp {
            healthKitFollowUp = false
            guard healthKitEnabled, canUseHealthKit,
                  let currentSession = self.session,
                  let currentDate = today?.date else { break }
            let followUp = await runHealthKitImport(
                session: currentSession, date: currentDate
            )
            completed = completed && followUp
        }
        return completed
    }

    /// A queued HealthKit import is always superseded by the next one: its body may carry a date
    /// the server no longer accepts, so it can never replay, and leaving it in place blocks every
    /// later import behind a write that cannot succeed. The new import is idempotent and carries
    /// today's values, so dropping the old one loses nothing.
    private func discardSupersededHealthKitWrites(session: IOSSession) {
        let pending = client.pendingMutations(for: session)
        guard pending.contains(where: { $0.kind == .healthkitBodyweight }) else { return }
        for entry in pending where entry.kind == .healthkitBodyweight {
            client.discard(entry)
        }
        refreshPendingMutations()
        if pendingMutations.isEmpty {
            recoveryMessage = nil
        }
    }

    /// Import today's HealthKit bodyweight sample, de-duplicated by its HealthKit UUID.
    ///
    /// A transient lock leaves the day unstamped so the next unlock retries; the import lock is
    /// released before the refresh so a failed GET cannot make an acknowledged POST re-send.
        private func runHealthKitImport(session: IOSSession, date: String) async -> Bool {
        isImportingHealthKit = true
        healthKitRefreshError = nil
        var lockHeld = false
        defer {
            if lockHeld { releaseImportLock() }
            isImportingHealthKit = false
            refreshPendingMutations()
        }
        await acquireImportLock()
        lockHeld = true
        discardSupersededHealthKitWrites(session: session)
        do {
            guard let sample = try await eligibleBodyweightSample() else {
                return true
            }
            // The same weight is not re-posted on every sync. The server keeps the sample by its
            // HealthKit UUID, and a new weigh-in arrives with a new one.
            let sampleKey = Self.bodyweightSampleKey(session: session)
            if healthKitDefaults.string(forKey: sampleKey) == sample.sampleId {
                return true
            }
            let request = HealthKitBodyweightRequest(date: date, samples: [sample])
            let key = healthKitOperation.use(request)
            guard permitsMutation(kind: .healthkitBodyweight, operationId: key) else {
                healthKitState = .importError(
                    mutationError
                        ?? "A previous write was not confirmed. Retry or discard it before syncing again."
                )
                return false
            }
            _ = try await client.importHealthKitBodyweight(
                request,
                session: session,
                idempotencyKey: key
            )
            healthKitOperation.acknowledged()
            healthKitDefaults.set(sample.sampleId, forKey: sampleKey)
            mutationError = nil
            // The mutation is acknowledged and journaled before the refresh. A failed GET is
            // recoverable and must not turn a successful POST into a retry.
            lockHeld = false
            releaseImportLock()
            return await refreshAfterHealthKitWrite()
        } catch {
            if let bodyweight = error as? HealthKitBodyweightError, bodyweight.isTransientLock {
                // The store cannot be read while the iPhone is locked; the request and the stored
                // sample are intact. Nothing is reported and the day stays unstamped, so the next
                // activation, after the unlock, retries it.
                return false
            }
            healthKitState = .importError(message(for: error))
            handleMutation(error)
            healthKitMutationError = mutationError
            return false
        }
    }

    /// Resolve the sample to import, or record why there is none.
    private func eligibleBodyweightSample() async throws -> HealthKitBodyweightSample? {
        let selection = try await healthKit.selectBodyweight(now: Date())
        healthKitSelection = selection
        guard let sample = selection.payload else {
            healthKitState = selection.hasStaleSample ? .staleSample : .noEligibleSample
            return nil
        }
        healthKitState = .eligibleSample
        return sample
    }

    /// Refresh after an acknowledged import without turning a failed GET into a retry.
    private func refreshAfterHealthKitWrite() async -> Bool {
        let outcome = await refresh()
        if outcome.succeeded {
            healthKitRefreshError = nil
        } else {
            healthKitRefreshError = outcome.message
                ?? "Bodyweight was saved, but the authoritative refresh failed."
        }
        return outcome.succeeded
    }

    /// Request a prescription and wait for the server's background build to settle.
    ///
    /// The request is acknowledged as queued, so the model publishes the generating card and
    /// polls `plans/current`; the athlete is never blocked and "Stop waiting"/expiry cancels the
    /// poll. A decision the server still needs is surfaced as a distinct state, never a generic
    /// failure.
    func issuePrescription(
        confirmations: [String: Bool]? = nil,
        scheduledDeloadDecision: ScheduledDeloadDecisionRequest? = nil,
        settings: PlanSettings? = nil,
        illnessRecovery: Bool? = nil,
        illnessAck: Bool? = nil,
        idempotencyKey: String
    ) async {
        guard !isSaving, let session else { return }
        guard !hasPendingOfflineCapture else {
            mutationError = "Resolve or discard the pending offline capture before requesting another workout."
            return
        }
        guard permitsMutation(kind: .prescription, operationId: idempotencyKey) else {
            return
        }
        let settings = settings ?? PlanSettings()
        planIsFromCache = false
        isSaving = true
        mutationFailureAmbiguous = false
        defer {
            isSaving = false
            refreshPendingMutations()
        }
        mutationError = nil
        do {
            let ack = try await client.issuePrescription(
                IssuePrescriptionRequest(
                    confirmations: confirmations,
                    settings: settings,
                    scheduledDeloadDecision: scheduledDeloadDecision,
                    illnessRecovery: illnessRecovery,
                    illnessAck: illnessAck
                ),
                session: session,
                idempotencyKey: idempotencyKey
            )
            adoptPlanAcknowledgement(ack, fallbackSettings: settings)
            // Wait for the request to settle. The UI is not blocked — the model publishes the
            // generating card while this awaits — and "Stop waiting"/expiry cancels the poll.
            await planPollTask?.value
            await refresh()
        } catch let error as APIError {
            if error.isAuthenticationFailure {
                handle(error)
                return
            }
            applyPrescriptionError(error)
        } catch {
            handleMutation(error)
            prescriptionState = .failed(message(for: error))
        }
    }

    /// Publish the queued request and begin polling for the built plan.
    private func adoptPlanAcknowledgement(
        _ ack: PlanRequestAck, fallbackSettings: PlanSettings
    ) {
        planSettings = ack.settings ?? fallbackSettings
        planExecutionID = ack.executionId ?? planExecutionID
        prescriptionState = .generating(
            PlanProgress(
                issuedPlanId: ack.issuedPlanId,
                status: ack.status,
                elapsedSeconds: 0,
                settings: planSettings
            )
        )
        startPlanPolling()
    }

    /// Translate a plan-request rejection into the state the Today screen renders.
    ///
    /// A required athlete decision is not an error: it is a prompt, so it gets its own state
    /// with the server's details rather than a generic failure banner.
    private func applyPrescriptionError(_ error: APIError) {
        switch error.code {
        case "illness_decision_required":
            prescriptionState = .illnessDecisionRequired(error.details ?? [:])
        case "confirmation_required":
            prescriptionState = .confirmationRequired(error.details ?? [:])
        case "no_session_available":
            let details = error.details ?? [:]
            let reasons = details["reasons"]?.objectValue?
                .compactMapValues { $0.stringValue } ?? [:]
            let suggestions = details["suggestions"]?.arrayValue?
                .compactMap { $0.stringValue } ?? []
            prescriptionState = .noSessionAvailable(
                NoSessionInfo(
                    message: message(for: error),
                    reasons: reasons,
                    suggestions: suggestions
                )
            )
        default:
            handleMutation(error)
            prescriptionState = .failed(message(for: error))
        }
    }

    func clearPrescription() {
        stopPlanPolling()
        prescriptionState = .idle
        mutationError = nil
        mutationFailureAmbiguous = false
    }

    func clearMutationError() {
        mutationError = nil
    }

    // MARK: Plan request (R7)

    /// Poll cadence for a request in flight. 60 s is a copy threshold, not a timeout, so a slow
    /// build keeps polling until the server reports a terminal state (contract section 5).
    static func planPollIntervalMs(elapsedSeconds: Int) -> Int {
        if elapsedSeconds < 10 { return 1_000 }
        if elapsedSeconds < 60 { return 2_000 }
        if elapsedSeconds < 300 { return 5_000 }
        return 10_000
    }

    private func startPlanPolling() {
        planPollTask?.cancel()
        planPollTask = Task { [weak self] in
            guard let self else { return }
            await self.pollPlanUntilSettled()
        }
    }

    private func stopPlanPolling() {
        planPollTask?.cancel()
        planPollTask = nil
    }

    private var planElapsedSeconds: Int {
        if case .generating(let progress) = prescriptionState {
            return progress.elapsedSeconds
        }
        return 0
    }

    private func pollPlanUntilSettled() async {
        while !Task.isCancelled {
            let interval = Self.planPollIntervalMs(elapsedSeconds: planElapsedSeconds)
            try? await Task.sleep(nanoseconds: UInt64(interval) * 1_000_000)
            if Task.isCancelled { return }
            if await pollPlanOnce() { return }
        }
    }

    /// One authoritative read. Returns true when the request reached a terminal state.
    private func pollPlanOnce() async -> Bool {
        guard let session else { return true }
        do {
            let state = try await client.planState(session: session)
            planPollFailures = 0
            applyPlanState(state)
            switch state.status {
            case "queued", "building":
                return false
            default:
                return true
            }
        } catch let error as APIError where error.isAuthenticationFailure {
            handle(error)
            return true
        } catch {
            // A failed read is not a failed request: the plan may already exist, so keep
            // waiting. Ten consecutive failures is not a blip though, and spinning forever
            // would hide a real problem behind a card that never resolves.
            planPollFailures += 1
            if planPollFailures >= Self.maxPlanPollFailures {
                stopPlanPolling()
                prescriptionState = .failed(
                    "Could not read the plan state. The request may still finish; refresh to check."
                )
                return true
            }
            return false
        }
    }

    /// Apply the authoritative plan state. The server, not a local copy, decides what is shown.
    func applyPlanState(_ state: PlansStateResponse) {
        switch state.status {
        case "ready":
            if let issued = state.issuedPlan {
                stopPlanPolling()
                planIsFromCache = false
                planExecutionID = issued.executionID
                loadCatalogue = issued.loadCatalogue
                prescriptionState = .issued(issued)
                cacheIssuedPlan(issued)
                watchPairing.pushPlanCache(issued)
            } else {
                stopPlanPolling()
                prescriptionState = .failed("The server reported a ready plan without a plan body.")
            }
        case "queued", "building":
            prescriptionState = .generating(
                PlanProgress(
                    issuedPlanId: state.issuedPlanId ?? planElapsedSettingsID,
                    status: state.status,
                    elapsedSeconds: state.elapsedSeconds ?? 0,
                    settings: state.settings ?? planSettings
                )
            )
        case "error":
            stopPlanPolling()
            if let error = state.error, error.code == "no_session_available" {
                prescriptionState = .noSessionAvailable(
                    NoSessionInfo(
                        message: error.message,
                        reasons: error.reasons ?? [:],
                        suggestions: error.suggestions ?? []
                    )
                )
            } else {
                prescriptionState = .failed(
                    state.error?.message ?? "The plan could not be generated."
                )
            }
        default:
            // "none": no live request. A successful read is authoritative, so drop the preview
            // and its on-disk cache instead of offering Start on a plan the server no longer has.
            stopPlanPolling()
            if case .issued = prescriptionState {
                prescriptionState = .idle
            }
            if case .generating = prescriptionState {
                prescriptionState = .idle
            }
            clearCachedPlan()
        }
    }

    private func cacheIssuedPlan(_ issued: IssuedPlanResponse) {
        guard let executionID = issued.executionID, !executionID.isEmpty else { return }
        let cached = CachedIssuedPlan(
            issuedPlanId: issued.issuedPlanId,
            executionId: executionID,
            forDate: issued.forDate,
            sessionType: issued.sessionType,
            expiresAt: issued.expiresAt,
            plan: issued.plan,
            warnings: issued.warnings,
            loadCatalogue: issued.loadCatalogue
        )
        do {
            offlineCapture = try offlineStore.setCachedPlan(cached)
        } catch {
            offlinePersistenceError = message(for: error)
        }
    }

    private func clearCachedPlan() {
        do {
            offlineCapture = try offlineStore.setCachedPlan(nil)
        } catch {
            offlinePersistenceError = message(for: error)
        }
        planExecutionID = nil
        loadCatalogue = nil
        planIsFromCache = false
    }

    /// Retire an issued plan once its start window has closed.
    ///
    /// The server refuses a start recorded outside the window (`410 plan_expired`), so the card
    /// and the cached copy go with the window instead of lingering until the next launch. Clearing
    /// the cache matches what a relaunch would do anyway (`CachedIssuedPlan.isExpired`), and the
    /// message says how to get a new plan. A call when nothing is issued is a no-op.
    func expireIssuedPlan() {
        guard case .issued = prescriptionState else { return }
        stopPlanPolling()
        prescriptionState = .idle
        clearCachedPlan()
        mutationError = "The start window for this plan closed. Request a new workout."
    }

    private var planElapsedSettingsID: String {
        if case .generating(let progress) = prescriptionState {
            return progress.issuedPlanId
        }
        return ""
    }

    /// Reconcile against the server after launch or foreground. Never overrides a live request
    /// with local state (contract section 6).
    func reconcilePlanState() async {
        guard let session else { return }
        guard let state = try? await client.planState(session: session) else { return }
        applyPlanState(state)
        resumePlanPollingIfNeeded()
    }

    private func resumePlanPollingIfNeeded() {
        if case .generating = prescriptionState {
            startPlanPolling()
        }
    }

    /// Start locally first, then drain. The plan's execution id binds the optimistic session;
    /// no start waits on the server to become durable (OFFLINE-EXECUTION-RELIABILITY D-R1).
    func startWorkout(idempotencyKey: String) async -> Bool {
        guard !isSaving, case .issued(let issued) = prescriptionState else {
            return false
        }
        guard let deviceID = captureDeviceID else {
            mutationError = "This workout cannot be captured until this iPhone is paired."
            return false
        }
        guard !isOfflineCaptureQuarantined else {
            mutationError = "Saved offline work belongs to a different server. Pair that server or discard it before starting a workout."
            return false
        }
        guard !hasPendingOfflineCapture else {
            mutationError = "Resolve or discard the pending offline capture before starting another workout."
            return false
        }
        guard !offlineRecoveryBlocksWrites() else { return false }
        // A fresh server-issued plan belongs to the current pairing. A cached plan keeps the
        // preserved pairing that owns it until the old plan is consumed or discarded.
        if !planIsFromCache, let session, let serverId = store.serverId,
           offlineCapture?.serverId == serverId,
           offlineCapture?.pairingDeviceId != session.deviceID,
           offlineCapture?.activeWorkout == nil,
           offlineCapture?.operations.isEmpty == true {
            offlineCapture = try? offlineStore.perform { capture in
                capture.pairingDeviceId = session.deviceID
            }
        }
        guard let executionID = issued.executionID ?? planExecutionID,
              !executionID.isEmpty else {
            prescriptionState = .idle
            clearCachedPlan()
            recoveryIssue = .prescriptionUnavailable(
                reason: "This plan has no execution id. Request a fresh workout."
            )
            return false
        }
        let recordedStart = Date()
        // A cached plan is the athlete's recorded start; a fresh one binds at the server's now.
        let requestStart = planIsFromCache ? ServerClock.encodedISO(recordedStart) : nil
        let workout = WorkoutDetail(
            workoutId: executionID,
            prescriptionId: issued.issuedPlanId,
            forDate: issued.forDate,
            sessionType: issued.sessionType,
            status: "in_progress",
            plan: issued.plan,
            sets: [],
            forms: [],
            elapsedSeconds: 0,
            sessionRpe: nil,
            startedAt: ServerClock.encodedISO(recordedStart),
            ownerDeviceId: deviceID,
            planRevision: 0
        )
        let mutation = OfflineMutation(
            operationId: idempotencyKey,
            workoutId: executionID,
            body: .start(StartWorkoutRequest(
                issuedPlanId: issued.issuedPlanId,
                executionId: executionID,
                startedAt: requestStart
            )),
            createdAt: recordedStart,
            deviceId: deviceID,
            planWatermark: executionView?.watermark,
            optimisticWorkout: workout
        )
        do {
            let capture = try offlineStore.recordMutation(mutation)
            offlineCapture = capture
            _ = apply(.operationQueued(capture.activeWorkout ?? workout))
            prescriptionState = .idle
            // An offline start still has a local workout; the card needs no server round trip.
            ensureWorkoutCard()
            // Watch Connectivity is local, so the watch can continue this workout even when the
            // phone and the watch are both offline and the server has not seen the start yet.
            if session != nil {
                _ = watchPairing.pushStartedWorkout(workout)
            }
            await automation.handle(.started, sessionID: executionID)
            RestNotificationManager.shared.requestAuthorizationIfNeeded()
            scheduleOfflineDrain()
            return true
        } catch {
            _ = apply(.operationFailed(message: message(for: error), ambiguous: false))
            return false
        }
    }

    func addSet(_ body: AddSetRequest, idempotencyKey: String) async -> Bool {
        guard !isSaving, let deviceID = captureDeviceID else { return false }
        let body = body.withOriginDeviceId(deviceID)
        guard let workout = activeWorkout else { return false }
        guard !offlineRecoveryBlocksWrites() else { return false }
        guard !offlineFinishPending else {
            mutationError = "This workout is already queued for finish."
            return false
        }
        await makeQueueRoom()
        let mutation = OfflineMutation(
            operationId: idempotencyKey,
            workoutId: workout.workoutId,
            body: .addSet(body),
            deviceId: deviceID,
            planWatermark: executionView?.watermark
        )
        do {
            let capture = try offlineStore.recordMutation(mutation)
            offlineCapture = capture
            _ = apply(.operationQueued(capture.activeWorkout ?? workout))
            scheduleOfflineDrain()
            return true
        } catch {
            _ = apply(.operationFailed(message: message(for: error), ambiguous: false))
            return false
        }
    }

    /// One correction event, keeping the server set identity. A refused late correction is
    /// shown as unsent and never retried automatically. Offline, the correction is queued and
    /// replayed under the same identity (plan §22.5 P1).
    func updateSet(
        workoutId: String,
        body: UpdateSetRequest,
        idempotencyKey: String
    ) async -> Bool {
        guard !isSaving, let deviceID = captureDeviceID else { return false }
        guard let workout = activeWorkout, workout.workoutId == workoutId else {
            mutationError = "This workout is no longer active on this phone."
            return false
        }
        guard !offlineRecoveryBlocksWrites() else { return false }
        guard !offlineFinishPending else {
            mutationError = "This workout is already queued for finish."
            return false
        }
        await makeQueueRoom()
        let mutation = OfflineMutation(
            operationId: idempotencyKey,
            workoutId: workout.workoutId,
            body: .updateSet(body),
            deviceId: deviceID,
            planWatermark: executionView?.watermark
        )
        do {
            let capture = try offlineStore.recordMutation(mutation)
            offlineCapture = capture
            if body.setId > 0 { pendingSetCorrections.insert(body.setId) }
            _ = apply(.operationQueued(capture.activeWorkout ?? workout))
            scheduleOfflineDrain()
            return true
        } catch {
            _ = apply(.operationFailed(message: message(for: error), ambiguous: false))
            return false
        }
    }

    /// One removal event, keeping the append-only record. Offline, the removal is queued and
    /// the row leaves the local view immediately (plan §22.5 P1).
    func removeSet(
        workoutId: String,
        setId: Int,
        idempotencyKey: String
    ) async -> Bool {
        guard !isSaving, let deviceID = captureDeviceID else { return false }
        guard let workout = activeWorkout, workout.workoutId == workoutId else {
            mutationError = "This workout is no longer active on this phone."
            return false
        }
        guard !offlineRecoveryBlocksWrites() else { return false }
        guard !offlineFinishPending else {
            mutationError = "This workout is already queued for finish."
            return false
        }
        await makeQueueRoom()
        let mutation = OfflineMutation(
            operationId: idempotencyKey,
            workoutId: workout.workoutId,
            body: .removeSet(RemoveSetRequest(setId: setId)),
            deviceId: deviceID,
            planWatermark: executionView?.watermark
        )
        do {
            let capture = try offlineStore.recordMutation(mutation)
            offlineCapture = capture
            pendingSetCorrections.remove(setId)
            _ = apply(.operationQueued(capture.activeWorkout ?? workout))
            scheduleOfflineDrain()
            return true
        } catch {
            _ = apply(.operationFailed(message: message(for: error), ambiguous: false))
            return false
        }
    }

    func rateForm(_ body: FormRatingRequest, idempotencyKey: String) async -> Bool {
        guard !isSaving, let deviceID = captureDeviceID else { return false }
        // The first rating of an exercise wins. A rating the watch already recorded is kept and
        // this one is not sent, so the session has one value instead of two competing rows.
        if let existing = formRatings.rating(exerciseId: body.exerciseId),
           existing.source != .phone {
            return true
        }
        guard let workout = activeWorkout else { return false }
        guard !offlineRecoveryBlocksWrites() else { return false }
        guard !offlineFinishPending else {
            mutationError = "This workout is already queued for finish."
            return false
        }
        await makeQueueRoom()
        let mutation = OfflineMutation(
            operationId: idempotencyKey,
            workoutId: workout.workoutId,
            body: .rateForm(body),
            deviceId: deviceID,
            planWatermark: executionView?.watermark
        )
        do {
            let capture = try offlineStore.recordMutation(mutation)
            offlineCapture = capture
            _ = apply(.operationQueued(capture.activeWorkout ?? workout))
            recordFormRating(body)
            scheduleOfflineDrain()
            return true
        } catch {
            _ = apply(.operationFailed(message: message(for: error), ambiguous: false))
            return false
        }
    }

    /// Remembers a rating this phone actually stored, and sends it to the watch so the wrist
    /// shows the value instead of asking for a second one.
    private func recordFormRating(_ body: FormRatingRequest) {
        guard formRatings.record(
            exerciseId: body.exerciseId,
            rating: body.rating,
            source: .phone
        ) else { return }
        persistActiveExercises()
        pushExecutionToWatch()
    }

    /// A rating the watch relayed: the phone committed it, so it is the visit's one value.
    private func adoptRelayedFormRating(exerciseId: String, rating: Int) {
        guard formRatings.record(
            exerciseId: exerciseId, rating: rating, source: .watch
        ) else { return }
        persistActiveExercises()
    }

    func loadExerciseCatalogue(force: Bool = false) async {
        guard let session else { return }
        // The cache follows the pairing's server identity, so Home and Away share one catalogue.
        let server = referenceServerId ?? session.baseURL.absoluteString
        if !force && !exerciseCatalogue.isEmpty { return }
        if force {
            // Configuration is cached in memory for the session; an explicit catalogue
            // refresh invalidates it so detail screens do not keep showing old taxonomy.
            exerciseDetailCache.removeAll()
        }
        if exerciseCatalogue.isEmpty, exerciseCatalogueLoadedServerURL != server {
            // A catalogue cached before the scope became the server identity is still valid for
            // this server; without this fallback the offline picker is empty until the next
            // online fetch, which is exactly when it cannot be done.
            let legacy = session.baseURL.absoluteString
            if let cached = exerciseCatalogueCache.load(scope: server)
                ?? (legacy == server ? nil : exerciseCatalogueCache.load(scope: legacy)) {
                exerciseCatalogue = cached.exercises
                exerciseCatalogueCachedAt = cached.fetchedAt
                await ExerciseSpotlightIndexer.index(cached.exercises)
                if legacy != server {
                    try? exerciseCatalogueCache.save(
                        scope: server, exercises: cached.exercises, fetchedAt: cached.fetchedAt
                    )
                }
            }
            exerciseCatalogueLoadedServerURL = server
        }
        guard !isLoadingExerciseCatalogue else { return }
        isLoadingExerciseCatalogue = true
        exerciseCatalogueError = nil
        defer { isLoadingExerciseCatalogue = false }
        do {
            let exercises = try await client.exerciseCatalogue(session: session).exercises
            exerciseCatalogue = exercises
            exerciseCatalogueCachedAt = nil
            exerciseCatalogueLoadedServerURL = server
            try? exerciseCatalogueCache.save(scope: server, exercises: exercises)
            await ExerciseSpotlightIndexer.index(exercises)
        } catch {
            noteOfflineHint(for: error)
            if exerciseCatalogue.isEmpty {
                // The reference bundle already carries every exercise's display and pattern, so
                // the picker can offer the library offline even when the catalogue cache is
                // absent — a fresh install, or before the first online catalogue fetch.
                let bundle = referenceBundle
                    ?? referenceServerId.flatMap {
                        exerciseReferenceCache.load(serverId: $0)?.bundle
                    }
                if let bundle {
                    let options = bundle.entries.values.map { entry in
                        ExerciseOption(
                            id: entry.detail.exercise.id,
                            display: entry.detail.exercise.display,
                            pattern: entry.detail.exercise.pattern
                        )
                    }
                    .sorted {
                        $0.display.localizedStandardCompare($1.display) == .orderedAscending
                    }
                    if !options.isEmpty {
                        exerciseCatalogue = options
                        exerciseCatalogueCachedAt = nil
                        exerciseCatalogueError = nil
                        await ExerciseSpotlightIndexer.index(options)
                        return
                    }
                }
                exerciseCatalogueError = message(for: error)
            }
            if let api = error as? APIError, api.isAuthenticationFailure {
                forgetLocally(message: api.errorDescription)
            }
        }
    }
    /// The server identity the reference caches belong to.
    var referenceServerId: String? { store.serverId ?? bootstrap?.serverId }

    /// Download the whole reference bundle, or reuse the one held.
    ///
    /// One request replaces the per-exercise sweep (plan §22.5 P0c). While the server assembles
    /// its first bundle it answers 503 `bundle_building`; that is a wait, not a failure, so this
    /// retries for about a minute before giving up. A failure leaves the previous bundle exactly
    /// as it was.
    func downloadReferenceBundle(force: Bool = false) async {
        // A launch, a plan download and a tap can arrive together; one download serves them.
        if let inFlight = referenceDownloadInFlight {
            await inFlight.value
            guard force else { return }
        }
        let task = Task { await self.runReferenceDownload(force: force) }
        referenceDownloadInFlight = task
        await task.value
        referenceDownloadInFlight = nil
    }

    private func runReferenceDownload(force: Bool) async {
        guard let session, let serverId = referenceServerId else { return }
        let cached = exerciseReferenceCache.load(serverId: serverId)
        if let cached {
            referenceBundle = cached.bundle
            referencePreparedAt = cached.fetchedAt
        }
        // The conditional read is cheap, so a plan download can always ask; a 304 means the
        // bundle held is still current. A forced refresh still names the held bundle, so the
        // server can answer with a delta rather than the whole library.
        let held = cached?.bundle.asOf
        let conditional = force ? nil : held
        referenceCapture = .running(done: 0, total: 1)
        for attempt in 1...20 {
            do {
                let fetch = try await client.referenceBundle(
                    session: session, ifNoneMatch: conditional, since: held
                )
                switch fetch {
                case .unchanged:
                    referenceCapture = .finished(at: Date(), failed: 0)
                    referenceDiagnostic = nil
                    return
                case .bundle(let incoming):
                    let merged = Self.mergedReferenceBundle(incoming, into: cached?.bundle)
                    try exerciseReferenceCache.save(merged)
                    referenceBundle = merged
                    referencePreparedAt = Date()
                    referenceCapture = .finished(at: Date(), failed: 0)
                    referenceDiagnostic = nil
                    return
                }
            } catch let api as APIError where Self.isBundleWait(api) {
                if attempt == 20 { break }
                try? await Task.sleep(nanoseconds: 3_000_000_000)
            } catch {
                referenceCapture = .finished(at: Date(), failed: 1)
                referenceDiagnostic = Self.referenceFailureMessage(error, message: message(for: error))
                return
            }
        }
        referenceCapture = .finished(at: Date(), failed: 1)
        referenceDiagnostic = "The server is still assembling its reference data."
    }

    /// Turn a failed download into the sentence the screen shows.
    ///
    /// A 404 is not a network problem: it means the paired server predates the bundle route.
    private static func referenceFailureMessage(_ error: Error, message: String) -> String {
        if let api = error as? APIError {
            switch api {
            case .http(404, _, _), .server(404, _, _, _, _):
                return "This server does not offer the offline exercise library yet. Update it, then try again."
            default:
                break
            }
        }
        return message
    }

    /// Apply a delta to the bundle already held, or take a full replacement.
    ///
    /// A delta names only the entries that changed and the ids that disappeared; anything it does
    /// not mention is already current on this phone.
    private static func mergedReferenceBundle(
        _ incoming: ReferenceBundle,
        into cached: ReferenceBundle?
    ) -> ReferenceBundle {
        guard incoming.delta == true, let cached,
              cached.serverId == incoming.serverId else { return incoming }
        var entries = cached.entries
        for (exerciseId, entry) in incoming.entries {
            entries[exerciseId] = entry
        }
        for exerciseId in incoming.removed ?? [] {
            entries.removeValue(forKey: exerciseId)
        }
        return ReferenceBundle(
            bundleVersion: incoming.bundleVersion,
            serverId: incoming.serverId,
            asOf: incoming.asOf,
            entries: entries,
            stale: incoming.stale
        )
    }

    /// Whether the server is still building its bundle, which is a wait rather than a failure.
    private static func isBundleWait(_ api: APIError) -> Bool {
        guard case .server(_, let code, _, _, _) = api else { return false }
        return ["bundle_building", "bundle_unavailable", "bundle_build_failed"]
            .contains(code)
    }

    /// The cached entry for one exercise, from memory or the stored bundle.
    private func cachedReference(_ exerciseId: String) -> ReferenceBundleEntry? {
        if referenceBundle == nil, let serverId = referenceServerId {
            referenceBundle = exerciseReferenceCache.load(serverId: serverId)?.bundle
        }
        return referenceBundle?.entries[exerciseId]
    }

    /// Refresh one cached entry after a live read.
    ///
    /// Only an existing entry is updated: the bundle is the unit the server builds, so a single
    /// read cannot create a half-filled entry that would look complete.
    private func cacheReference(
        exerciseId: String,
        detail: ExerciseDetailResponse? = nil,
        history: ExerciseHistoryResponse? = nil
    ) {
        guard let serverId = referenceServerId else { return }
        guard var bundle = referenceBundle
            ?? exerciseReferenceCache.load(serverId: serverId)?.bundle,
            let existing = bundle.entries[exerciseId] else { return }
        bundle.entries[exerciseId] = ReferenceBundleEntry(
            detail: detail ?? existing.detail,
            history: history ?? existing.history
        )
        referenceBundle = bundle
        try? exerciseReferenceCache.save(bundle)
    }

    /// - Parameter forceNetwork: ask the server even when the app already believes it is offline.
    func loadExerciseDetail(exerciseId: String, forceNetwork: Bool = false) async {
        guard let session else { return }
        exerciseDetail = exerciseDetailCache[exerciseId]
        // Answer from the captured bundle instead of waiting for a request that cannot land.
        if !forceNetwork, knownOffline {
            if let cached = cachedReference(exerciseId)?.detail {
                exerciseDetail = cached
                exerciseDetailError = nil
            } else if exerciseDetail == nil {
                exerciseDetailError = "This exercise's detail needs the server. It will load when it is reachable."
            }
            return
        }
        guard !isLoadingExerciseDetail else { return }
        isLoadingExerciseDetail = true
        exerciseDetailError = nil
        defer { isLoadingExerciseDetail = false }
        do {
            let detail = try await client.exerciseDetail(
                exerciseId: exerciseId, session: session
            )
            exerciseDetailCache[exerciseId] = detail
            exerciseDetail = detail
            cacheReference(exerciseId: exerciseId, detail: detail)
            offlineHint.noteSuccess()
        } catch {
            noteOfflineHint(for: error)
            exerciseDetailError = message(for: error)
            if let api = error as? APIError, api.isAuthenticationFailure {
                forgetLocally(message: api.errorDescription)
            }
        }
    }

    /// Which exercise the shared history slice belongs to, so a second screen never renders
    /// another exercise's sessions while its own request is in flight.
    var exerciseHistoryExerciseID: String? { exerciseHistoryExerciseId }

    /// - Parameter forceNetwork: ask the server even when the app already believes it is offline.
    func loadExerciseHistory(
        exerciseId: String, reset: Bool = false, forceNetwork: Bool = false
    ) async {
        guard let session else { return }
        if reset || exerciseHistoryExerciseId != exerciseId {
            exerciseHistoryExerciseId = exerciseId
            exerciseHistorySessions = []
            exerciseHistoryIncluded = []
            exerciseHistoryTotal = 0
            exerciseHistoryHasMore = false
            exerciseHistoryError = nil
        }
        // A reset may replace a request for a different exercise; only pagination is blocked
        // while another page is in flight. The response is applied only if this exercise is
        // still the one on screen, so a slow reply cannot overwrite another screen's history.
        // Answer from the captured bundle instead of waiting for a request that cannot land. A
        // later page has nothing cached, so pagination simply stops until the server is back.
        if !forceNetwork, knownOffline {
            if reset, let cached = cachedReference(exerciseId)?.history {
                exerciseHistorySessions = cached.sessions
                exerciseHistoryIncluded = cached.includedExercises
                exerciseHistoryTotal = cached.total
                exerciseHistoryHasMore = cached.hasMore
                exerciseHistoryError = nil
            } else if exerciseHistorySessions.isEmpty {
                exerciseHistoryError = "History needs the server. It will load when it is reachable."
                exerciseHistoryHasMore = false
            }
            return
        }
        guard !isLoadingExerciseHistory || reset else { return }
        isLoadingExerciseHistory = true
        if reset {
            exerciseHistoryError = nil
        }
        defer { isLoadingExerciseHistory = false }
        do {
            let offset = reset ? 0 : exerciseHistorySessions.count
            let response = try await client.exerciseHistory(
                exerciseId: exerciseId,
                limit: 20,
                offset: offset,
                session: session
            )
            guard exerciseHistoryExerciseId == exerciseId else { return }
            if reset {
                exerciseHistorySessions = response.sessions
            } else {
                let existing = Set(exerciseHistorySessions.map(\.sessionId))
                exerciseHistorySessions += response.sessions.filter {
                    !existing.contains($0.sessionId)
                }
            }
            exerciseHistoryIncluded = response.includedExercises
            exerciseHistoryTotal = response.total
            exerciseHistoryHasMore = response.hasMore
            if offset == 0 {
                cacheReference(exerciseId: exerciseId, history: response)
            }
            offlineHint.noteSuccess()
        } catch {
            guard exerciseHistoryExerciseId == exerciseId else { return }
            noteOfflineHint(for: error)
            exerciseHistoryError = message(for: error)
            if let api = error as? APIError, api.isAuthenticationFailure {
                forgetLocally(message: api.errorDescription)
            }
        }
    }

    /// Appends a phone-authored substitution or addition and refreshes the execution view.
    /// A catalogue value is verified against the issued snapshot; a catalogue miss sends the
    /// version with no value; no catalogue sends neither and the server solves (DEC-RESOLVER-23).
    /// Record one substitution or addition and return whether it is now durable.
    ///
    /// The change is shown optimistically before the request. An ambiguous failure keeps it and
    /// syncs later; a definitive rejection stays visible as unresolved rather than reverting.
        func recordExecutionChange(
        workoutId: String,
        planItemIndex: Int? = nil,
        afterItemIndex: Int? = nil,
        exerciseId: String,
        repsLow: Int? = nil,
        repsHigh: Int? = nil,
        rirTarget: Int? = nil,
        idempotencyKey: String
    ) async -> Bool {
        guard !isSaving, let workout = activeWorkout,
              workout.workoutId == workoutId else { return false }
        guard let deviceID = captureDeviceID else { return false }
        guard !offlineRecoveryBlocksWrites() else { return false }
        guard !offlineFinishPending else {
            mutationError = "This workout is already queued for finish."
            return false
        }
        let body = executionChangeRequest(
            planItemIndex: planItemIndex,
            afterItemIndex: afterItemIndex,
            exerciseId: exerciseId,
            repsLow: repsLow,
            repsHigh: repsHigh,
            rirTarget: rirTarget,
            idempotencyKey: idempotencyKey
        )
        let local = localExecutionChange(
            workoutId: workoutId,
            planItemIndex: planItemIndex,
            afterItemIndex: afterItemIndex,
            exerciseId: exerciseId,
            repsLow: repsLow,
            repsHigh: repsHigh,
            rirTarget: rirTarget,
            idempotencyKey: idempotencyKey
        )
        await makeQueueRoom()
        let mutation = OfflineMutation(
            operationId: idempotencyKey,
            workoutId: workoutId,
            body: .executionChange(body),
            deviceId: deviceID,
            planWatermark: executionView?.watermark,
            optimisticChange: local
        )
        do {
            let capture = try offlineStore.recordMutation(mutation)
            offlineCapture = capture
            _ = apply(.operationQueued(capture.activeWorkout ?? workout))
            scheduleOfflineDrain()
            return true
        } catch {
            if let local {
                appendLocalExecutionChange(local)
                markLocalExecutionChange(operationId: idempotencyKey, state: "rejected")
            }
            _ = apply(.operationFailed(message: message(for: error), ambiguous: false))
            return false
        }
    }

    /// Build the wire request for a substitution or addition, including the cached catalogue
    /// prefill the server verifies against its own snapshot.
    /// Build the wire request for a substitution or addition.
        private func executionChangeRequest(
        planItemIndex: Int?,
        afterItemIndex: Int?,
        exerciseId: String,
        repsLow: Int?,
        repsHigh: Int?,
        rirTarget: Int?,
        idempotencyKey: String
    ) -> ExecutionChangeRequest {
        let prefill = cataloguePrefill(
            exerciseId: exerciseId,
            planItemIndex: planItemIndex,
            repsLow: repsLow,
            repsHigh: repsHigh,
            rirTarget: rirTarget
        )
        if let prefill, let load = prefill.loadKg {
            logger.debug("prefill \(exerciseId, privacy: .public): \(load, privacy: .public) kg (\(prefill.reason, privacy: .public))")
        } else if let prefill {
            logger.notice("prefill unavailable for \(exerciseId, privacy: .public): \(prefill.reason, privacy: .public)")
        }
        return ExecutionChangeRequest(
            eventId: idempotencyKey,
            change: planItemIndex == nil ? "addition" : "substitution",
            planItemIndex: planItemIndex,
            afterItemIndex: afterItemIndex,
            exerciseId: exerciseId,
            repsLow: repsLow,
            repsHigh: repsHigh,
            rirTarget: rirTarget,
            prefillLoadKg: prefill?.loadKg,
            // A version with no value records a catalogue miss; with no catalogue at all both
            // stay nil and the server solves. There is no legacy request flag.
            prefillCatalogueVersion: loadCatalogue?.version,
            prefillAsOf: loadCatalogue?.asOf
        )
    }

    private func localExecutionChange(
        workoutId: String,
        planItemIndex: Int?,
        afterItemIndex: Int?,
        exerciseId: String,
        repsLow: Int?,
        repsHigh: Int?,
        rirTarget: Int?,
        idempotencyKey: String
    ) -> ExecutionChange? {
        guard activeWorkout?.workoutId == workoutId else { return nil }
        let item = planItemIndex.flatMap { index in
            activeWorkout?.plan?.items.first { ($0.orderIndex ?? -1) == index }
        }
        let reps = repsLow ?? item?.repsLow ?? 0
        let rir = rirTarget ?? item?.rirTarget
        let sets = planItemIndex == nil ? 1 : (item?.sets ?? 1)
        let groups = planItemIndex == nil ? [] : (item?.setGroups ?? [])
        let essential = planItemIndex != nil && item?.essential == true
        let catalogue = loadCatalogue ?? cachedCatalogueForActiveWorkout()
        let prescription = catalogue?.prescription(
            exerciseId: exerciseId,
            essential: essential,
            reps: reps,
            rir: rir,
            sets: sets,
            groups: groups
        )
        let localId = -Int(Date().timeIntervalSince1970 * 1000)
        return ExecutionChange(
            eventId: localId,
            kind: planItemIndex == nil ? "addition" : "substitution",
            planItemIndex: planItemIndex,
            afterItemIndex: afterItemIndex,
            exerciseId: exerciseId,
            repsLow: repsLow ?? item?.repsLow,
            repsHigh: repsHigh ?? item?.repsHigh,
            rirTarget: rir,
            prefillLoadKg: prescription?.loadKg,
            prefillReason: prescription?.reason,
            resolvedBy: prescription?.resolvedBy ?? "pending",
            sets: prescription?.sets ?? sets,
            setGroups: prescription?.groups ?? [],
            topSet: prescription?.topSet ?? TopSetStatus(
                status: "not_applicable", reasonCode: "substituted"
            ),
            vbtTarget: prescription?.vbtTarget,
            createdAt: nowISO(),
            localState: "pending",
            localOperationId: idempotencyKey
        )
    }

    private func appendLocalExecutionChange(_ change: ExecutionChange) {
        var changes = offlineCapture?.localExecutionChanges ?? []
        changes.removeAll { $0.localOperationId == change.localOperationId }
        changes.append(change)
        persistLocalExecutionChanges(changes)
    }

    private func markLocalExecutionChange(operationId: String, state: String) {
        var changes = offlineCapture?.localExecutionChanges ?? []
        guard let index = changes.firstIndex(where: { $0.localOperationId == operationId }) else {
            return
        }
        let old = changes[index]
        changes[index] = ExecutionChange(
            eventId: old.eventId,
            kind: old.kind,
            planItemIndex: old.planItemIndex,
            afterItemIndex: old.afterItemIndex,
            exerciseId: old.exerciseId,
            repsLow: old.repsLow,
            repsHigh: old.repsHigh,
            rirTarget: old.rirTarget,
            prefillLoadKg: old.prefillLoadKg,
            prefillReason: old.prefillReason,
            prefillVerified: old.prefillVerified,
            prefillExpectedLoadKg: old.prefillExpectedLoadKg,
            prefillMismatchReason: old.prefillMismatchReason,
            resolvedBy: old.resolvedBy,
            sets: old.sets,
            setGroups: old.setGroups,
            topSet: old.topSet,
            vbtTarget: old.vbtTarget,
            vbt: old.vbt,
            createdAt: old.createdAt,
            localState: state,
            localOperationId: old.localOperationId
        )
        persistLocalExecutionChanges(changes)
    }

    private func removeLocalExecutionChange(operationId: String) {
        var changes = offlineCapture?.localExecutionChanges ?? []
        let before = changes.count
        changes.removeAll { $0.localOperationId == operationId }
        guard changes.count != before else { return }
        persistLocalExecutionChanges(changes)
    }

    private func persistLocalExecutionChanges(_ changes: [ExecutionChange]) {
        do {
            offlineCapture = try offlineStore.setLocalExecutionChanges(changes)
        } catch {
            offlinePersistenceError = error.localizedDescription
        }
    }

    /// A mismatch is recorded by the server as a diagnostic. The number the athlete saw is
    /// kept; this only makes the drift visible in the device log.
    private func logPrefillVerification(_ execution: ExecutionView?) {
        guard let execution else { return }
        for change in execution.substitutions + execution.additions {
            guard change.prefillVerified == false else { continue }
            logger.notice(
                "prefill mismatch for \(change.exerciseId ?? "exercise", privacy: .public): kept \(change.prefillLoadKg ?? 0, privacy: .public) kg, expected \(change.prefillExpectedLoadKg ?? 0, privacy: .public) kg (\(change.prefillMismatchReason ?? "unknown", privacy: .public))"
            )
        }
    }

    /// The only arithmetic the client may do: the documented D9 tail over the shipped catalogue.
    private func cataloguePrefill(
        exerciseId: String,
        planItemIndex: Int?,
        repsLow: Int?,
        repsHigh: Int?,
        rirTarget: Int?
    ) -> LoadPrefill? {
        guard let catalogue = loadCatalogue ?? cachedCatalogueForActiveWorkout() else {
            return nil
        }
        let item = planItemIndex.flatMap { index in
            activeWorkout?.plan?.items.first { ($0.orderIndex ?? -1) == index }
        }
        let essential = planItemIndex != nil && item?.essential == true
        let reps = repsLow ?? item?.repsLow ?? 0
        let rir = rirTarget ?? item?.rirTarget
        guard reps > 0 else { return LoadPrefill(loadKg: nil, reason: "no_reps") }
        return catalogue.prefill(
            exerciseId: exerciseId,
            essential: essential,
            reps: reps,
            rir: rir
        )
    }

    private func cachedCatalogueForActiveWorkout() -> LoadCatalogue? {
        if let catalogue = offlineCapture?.activeCatalogue {
            return catalogue
        }
        guard let workoutID = activeWorkout?.workoutId,
              let cached = offlineCapture?.cachedPlan,
              cached.executionId == workoutID || cached.issuedPlanId == workoutID else {
            return nil
        }
        return cached.loadCatalogue
    }

    /// Reads the current execution view so a reopened workout shows the changes.
    func refreshExecutionView(workoutId: String) async {
        guard let session, activeWorkout?.workoutId == workoutId else { return }
        do {
            let envelope = try await client.executionAnalytics(
                workoutId: workoutId,
                session: session
            )
            executionView = envelope.execution ?? executionView
        } catch {
            // A read failure is not a session failure; the next foreground refresh retries. But a
            // workout the server has never heard of never becomes readable, so retrying is a loop
            // that never ends. Surface the recovery banner, whose clear action discards the whole
            // local workout.
            if let api = error as? APIError, api.isNotFound {
                recoveryIssue = .workoutEndedElsewhere(workoutId: workoutId)
                return
            }
        }
    }

    func completeWorkout(
        _ request: CompleteWorkoutRequest,
        idempotencyKey: String
    ) async -> Bool {
        if let _ = await completeWorkoutWithOutcome(request, idempotencyKey: idempotencyKey) {
            return true
        }
        return false
    }

    /// Finish the workout and report how it was accepted.
    ///
    /// When the watch is unreachable or still holds unsent sets, the finish is queued durably
    /// and the server keeps a reconciliation window. A watch that owns Health keeps the Health
    /// save, so the phone never writes a second sample-less record.
        func completeWorkoutWithOutcome(
        _ request: CompleteWorkoutRequest,
        idempotencyKey: String
    ) async -> WorkoutCompletionOutcome? {
        guard !isSaving, let workout = activeWorkout else { return nil }
        guard !offlineRecoveryBlocksWrites() else { return nil }
        // If the watch is unreachable or still holds unsent work, this finish must not declare
        // the session final. The server records the window and accepts the late sets.
        let body = CompleteWorkoutRequest(
            sessionRpe: request.sessionRpe,
            notRecorded: request.notRecorded,
            durationMin: request.durationMin,
            notes: request.notes,
            endedAt: request.endedAt ?? nowISO(),
            productivity: request.productivity,
            pendingDevices: pendingWatchDevices(for: workout.workoutId)
        )
        // The watch has the heart-rate and energy samples. When its latest heartbeat says it is
        // still recording, it owns the Health workout and the phone must not write a second,
        // sample-less record.
        let watchOwnsHealth = watchPairing.watchIsRecordingHealth(for: workout.workoutId)
        guard !offlineFinishPending else {
            mutationError = "This workout is already queued for finish."
            return nil
        }
        // An open exercise would otherwise be recorded as started and never completed. When the
        // completion cannot be written the finish still happens, so the events are owed and are
        // queued once the session is over instead of being dropped with the capture (review P2
        // follow-up).
        let finishDate = Date()
        let owedCompletions = endAllExercises(at: finishDate)
            ? []
            : unrecordedCompletionEvents(at: finishDate)
        let queued = await queueFinishAndHandOff(
            body, idempotencyKey: idempotencyKey, workout: workout,
            watchOwnsHealth: watchOwnsHealth, owedCompletions: owedCompletions
        )
        return queued ? .durablyQueued : nil
    }

    /// Queue a finish durably and apply its local aftermath; the scheduled drain commits it.
        private func queueFinishAndHandOff(
        _ body: CompleteWorkoutRequest,
        idempotencyKey: String,
        workout: WorkoutDetail,
        watchOwnsHealth: Bool,
        owedCompletions: [ExecutionEvent] = []
    ) async -> Bool {
        let queued = queueFinish(body, idempotencyKey: idempotencyKey, workout: workout)
        guard queued else { return false }
        // The finish is durable, so a completion it could not record can still be queued against
        // the same workout: the outbox replays both once the session is over (review P2
        // follow-up).
        if !owedCompletions.isEmpty {
            queueCompletionsAfterFinish(owedCompletions, workoutId: workout.workoutId)
        }
        let handedOff = notifyWatchOfFinish(
            workout.workoutId, body: body, saveHealth: watchOwnsHealth
        )
        await savePhoneHealthKit(
            workout: workout,
            endedAt: body.endedAt,
            watchOwnsHealth: watchOwnsHealth && handedOff
        )
        await automation.handle(.ended, sessionID: workout.workoutId)
        recoveryIssue = nil
        workoutRefreshGrace = false
        restTimer.dismiss()
        WorkoutLiveActivityController.shared.endWorkout(workout.workoutId)
        nudges.recordSessionCompleted()
        scheduleOfflineDrain()
        return true
    }

    /// Stops the watch and, when it recorded the session, hands the Health save to it. The
    /// message is local and queued, so it works with the server offline.
    @discardableResult
    private func notifyWatchOfFinish(
        _ workoutID: String,
        body: CompleteWorkoutRequest,
        saveHealth: Bool
    ) -> Bool {
        // Without Health ownership the watch is stopped only when it cannot still hold unsent
        // sets; otherwise it stays active so its queue can flush into the reconciliation window.
        guard saveHealth || body.pendingDevices == nil else { return false }
        return watchPairing.pushEndedWorkout(WatchSessionEnd(
            workoutID: workoutID,
            status: "completed",
            endedAt: Self.parseISO8601(body.endedAt),
            sessionRpe: body.sessionRpe,
            saveHealth: saveHealth
        ))
    }

    /// A watch-owned Health save reached `unsaved`. Write a minimal fallback so the session is
    /// still in Health; the watch has already shown its failure and will offer a manual retry.
    private func saveWatchHealthFallback(_ report: WatchHealthUnsaved) async {
        guard let started = ServerClock.parse(report.startedAt),
              let ended = ServerClock.parse(report.endedAt),
              ended > started else {
            return
        }
        let result = await phoneHealthKitWriter.save(
            workoutID: report.workoutID,
            externalUUID: report.healthKitExternalUUID,
            startedAt: started,
            endedAt: ended
        )
        switch result {
        case .saved:
            if healthKitWorkoutNotice?.workoutID == report.workoutID {
                healthKitWorkoutNotice = nil
            }
            watchPairing.pushHealthFallbackSaved(report.workoutID)
        case .skipped(let message), .failed(let message):
            healthKitWorkoutNotice = HealthKitWorkoutNotice(
                workoutID: report.workoutID,
                message: message,
                isFailure: true
            )
        }
    }

    /// One phone-side HealthKit workout for a finished session. When the watch was recording, it
    /// owns the save instead: its live builder holds heart rate and energy that a phone-authored
    /// workout cannot reproduce. Both devices still never delete, merge or correct a record.
    private func savePhoneHealthKit(
        workout: WorkoutDetail,
        endedAt: String?,
        watchOwnsHealth: Bool
    ) async {
        if watchOwnsHealth {
            if healthKitWorkoutNotice?.workoutID == workout.workoutId {
                healthKitWorkoutNotice = nil
            }
            return
        }
        guard let started = Self.parseISO8601(workout.startedAt) else {
            healthKitWorkoutNotice = HealthKitWorkoutNotice(
                workoutID: workout.workoutId,
                message: "The workout start time is missing, so no Apple Health record was written.",
                isFailure: true
            )
            return
        }
        let ended = Self.parseISO8601(endedAt) ?? Date()
        // The writer asks for the workout write itself, so finishing does not depend on the
        // bodyweight/activity import opt-in having ever been switched on.
        let result = await phoneHealthKitWriter.save(
            workoutID: workout.workoutId,
            startedAt: started,
            endedAt: max(ended, started)
        )
        switch result {
        case .saved:
            if healthKitWorkoutNotice?.workoutID == workout.workoutId {
                healthKitWorkoutNotice = nil
            }
        case .skipped(let message):
            healthKitWorkoutNotice = HealthKitWorkoutNotice(
                workoutID: workout.workoutId,
                message: message,
                isFailure: false
            )
        case .failed(let message):
            healthKitWorkoutNotice = HealthKitWorkoutNotice(
                workoutID: workout.workoutId,
                message: message,
                isFailure: true
            )
        }
    }

    private static func parseISO8601(_ value: String?) -> Date? {
        guard let value else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: value) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: value)
    }

    func abandonWorkout(idempotencyKey: String) async -> Bool {
        guard !isSaving, let deviceID = captureDeviceID, let workout = activeWorkout else { return false }
        guard !offlineRecoveryBlocksWrites() else { return false }
        let mutation = OfflineMutation(
            operationId: idempotencyKey,
            workoutId: workout.workoutId,
            body: .abandon,
            deviceId: deviceID,
            planWatermark: executionView?.watermark
        )
        do {
            let capture = try offlineStore.recordMutation(mutation)
            offlineCapture = capture
            activeWorkout = nil
            mutationError = nil
            mutationFailureAmbiguous = false
            watchPairing.pushEndedWorkout(WatchSessionEnd(
                workoutID: workout.workoutId,
                status: "abandoned"
            ))
            await automation.handle(.ended, sessionID: workout.workoutId)
            recoveryIssue = nil
            workoutRefreshGrace = false
            restTimer.dismiss()
            WorkoutLiveActivityController.shared.endWorkout(workout.workoutId)
            activeExercises = []
            persistActiveExercises()
            pendingSetCorrections = []
            clearConsumedPlanState()
            scheduleOfflineDrain()
            return true
        } catch {
            _ = apply(.operationFailed(message: message(for: error), ambiguous: false))
            return false
        }
    }

    /// Discard a workout the server has never heard of.
    ///
    /// The execution fetch answers 404 for a session created on this phone that never reached
    /// the server. No server call can close it, so everything that belongs to it is cleared in
    /// one step — its queued operations, the local capture, the live activity and the watch —
    /// leaving nothing that can 404 again.
    @discardableResult
    func discardLocalWorkout() async -> Bool {
        guard let workout = activeWorkout else { return false }
        let workoutID = workout.workoutId
        for operation in pendingOfflineOperations where operation.workoutId == workoutID {
            _ = try? offlineStore.remove(operation.operationId)
        }
        watchPairing.pushEndedWorkout(WatchSessionEnd(
            workoutID: workoutID,
            status: "abandoned"
        ))
        await automation.handle(.ended, sessionID: workoutID)
        clearOfflineCaptureAfterServerCompletion()
        recoveryIssue = nil
        workoutRefreshGrace = false
        restTimer.dismiss()
        WorkoutLiveActivityController.shared.endWorkout(workoutID)
        activeExercises = []
        persistActiveExercises()
        await refresh()
        return true
    }

    func loadProgress(weeks: Int = 8) async {
        guard let session, !isLoadingProgress else { return }
        isLoadingProgress = true
        defer { isLoadingProgress = false }
        do {
            progress = try await client.progress(weeks: weeks, session: session)
            progressError = nil
            hasLoadedProgress = true
        } catch {
            if let api = error as? APIError, api.isAuthenticationFailure {
                handle(error)
            } else {
                progressError = message(for: error)
            }
        }
    }

    /// A shortcut or Action button asked to see the running workout. The Today screen observes this
    /// and pushes the active workout, which is where finish and sRPE live.
    @Published private(set) var openActiveWorkoutRequest = 0

    func requestOpenActiveWorkout() {
        openActiveWorkoutRequest += 1
    }

    /// Pushes a changed scene choice to the watch. Best-effort; pairing errors are already surfaced
    /// by the watch section.
    func syncSceneMappingToWatch() {
        Task { await watchPairing.syncSceneMapping() }
    }

    func makeNarrativeGenerator() -> any NarrativeGenerating {
        FoundationNarrativeGenerator()
    }

    func explain(_ question: String) async throws -> ExplainResponse {
        guard let session else {
            throw APIError.transport("Pair this iPhone with the server first.")
        }
        return try await client.explain(question: question, session: session)
    }

    func makeChatModel() -> TrainingChatModel {
        guard let session else {
            return TrainingChatModel(
                generator: UnavailableChatGenerator(), modelLabel: "Unavailable"
            )
        }
        if chatModelChoice == .deepSeek {
            let key = (try? deepSeekKeyStore.load()) ?? nil
            return TrainingChatModel(
                generator: DeepSeekChatGenerator(
                    api: DeepSeekClient(apiKey: key),
                    keyPresent: key?.isEmpty == false,
                    facts: ChatToolbox(client: client, session: session),
                    includePlan: chatPlanEnabled,
                    includeHealth: chatHealthEnabled
                ),
                modelLabel: "DeepSeek",
                planEnabled: chatPlanEnabled
            )
        }
        return TrainingChatModel(
            generator: FoundationChatGenerator(
                facts: ChatToolbox(client: client, session: session),
                includePlan: chatPlanEnabled
            ),
            modelLabel: "On-device",
            planEnabled: chatPlanEnabled
        )
    }

    func saveDeepSeekKey(_ key: String) -> String {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "Enter an API key first." }
        do {
            try deepSeekKeyStore.save(trimmed)
            deepSeekKeyPresent = true
            return "Key saved in this iPhone's Keychain."
        } catch {
            return (error as? LocalizedError)?.errorDescription ?? "The key could not be saved."
        }
    }

    func removeDeepSeekKey() -> String {
        do {
            try deepSeekKeyStore.delete()
            deepSeekKeyPresent = false
            return "Key removed."
        } catch {
            return (error as? LocalizedError)?.errorDescription ?? "The key could not be removed."
        }
    }

    func testDeepSeekKey(_ key: String) async -> String {
        let stored = (try? deepSeekKeyStore.load()) ?? nil
        let candidate = key.trimmingCharacters(in: .whitespacesAndNewlines)
        let selected = candidate.isEmpty ? stored : candidate
        guard let selected, !selected.isEmpty else { return "Enter an API key first." }
        do {
            try await DeepSeekClient(apiKey: selected).validateKey()
            return "Key works."
        } catch {
            return (error as? LocalizedError)?.errorDescription ?? "The key could not be checked."
        }
    }

    func loadOverviewEnvelope() async throws -> IntelligenceEnvelope {
        guard let session else { throw APIError.unauthorized }
        return try await client.overview(session: session)
    }

    /// The weekly review reads through the same paired session; the view owns its load state.
    func makeWeeklyReviewModel() -> WeeklyReviewViewModel {
        WeeklyReviewViewModel { [weak self] weekEnd in
            guard let self, let session = self.session else {
                throw APIError.unauthorized
            }
            return try await self.client.weeklyReview(session: session, weekEnd: weekEnd)
        }
    }

    // MARK: Durable pending operations

    /// Accepts any JSON object; the replayed upload's payload is not needed here.
    private struct JournalReplayAck: Decodable {}

    /// Replay the journaled mutations the server may not have received yet.
    ///
    /// Ambiguous failures keep the optimistic row and the journal entry for a later retry;
    /// definitive rejections stay visible as unresolved. A replayed set or plan change is
    /// pushed to the watch so both devices agree before the next action.
        func recoverPendingMutations() async {
        guard let session, !isRecovering, !isSaving else { return }
        guard !isOfflineCaptureQuarantined else {
            recoveryMessage = "Saved offline work belongs to a different server. Pair that server or discard it."
            return
        }
        let entries = client.pendingMutations(
            for: session, preservedServerId: store.serverId
        )
        pendingMutations = entries
        guard !entries.isEmpty else {
            recoveryMessage = nil
            resetMutationRetry()
            return
        }
        isRecovering = true
        defer {
            isRecovering = false
            refreshPendingMutations()
        }
        var message: String?
        var pendingWatchPush = false
        for entry in entries {
            // A queued HealthKit import is always superseded: the next import carries today's
            // values, while the queued body may carry a date the server no longer accepts. Left
            // in place it can never replay and blocks every later write.
            if entry.kind == .healthkitBodyweight {
                client.discard(entry)
                continue
            }
            guard entry.state == .pending else {
                message = "\(entry.kind.label) has an unresolved conflict."
                continue
            }
            guard entry.isReplayable else {
                client.markConflict(entry)
                message = "\(entry.kind.label) is older than the safe replay window. Discard it and verify the server state."
                continue
            }
            do {
                if let pushOwed = try await replayMutation(entry, session: session) {
                    pendingWatchPush = pushOwed
                }
            } catch let api as APIError {
                let outcome = mutationFailureOutcome(api, entry: entry)
                message = outcome.message
                if outcome.stop { break }
            } catch {
                message = self.message(for: error)
                break
            }
        }
        recoveryMessage = message
        await refresh()
        // The deferred refresh reads the journal again; use the same read to decide whether a
        // retry is still owed. Conflicts and expired entries are not retried.
        let remaining = client.pendingMutations(
            for: session, preservedServerId: store.serverId
        )
        pendingMutations = remaining
        if remaining.contains(where: { $0.state == .pending }) {
            scheduleMutationRetry()
        } else {
            resetMutationRetry()
        }
        // If the active workout was not loaded when the change replayed, try the nudge once the
        // authoritative read has restored it. A successful early push is not sent twice.
        if pendingWatchPush {
            _ = pushExecutionToWatch()
        }
    }

    /// Replay one journal entry.
    ///
    /// Returns `nil` when the entry does not affect the watch push, or the new
    /// `pendingWatchPush` value when it does. The distinction preserves the original rule:
    /// only a replay that reaches the server may change whether a push is still owed.
    private func replayMutation(
        _ entry: PendingMutation, session: IOSSession
    ) async throws -> Bool? {
        switch entry.kind {
        case .healthkitBodyweight:
            let _: HealthKitBodyweightUploadResult = try await client.replay(
                entry, session: session, preservedServerId: store.serverId
            )
            return nil
        case .explain:
            let _: EmptyResponse = try await client.replay(entry, session: session, preservedServerId: store.serverId)
            return nil
        case .prescription:
            // The journal only proves the request was accepted. A Phase 2 receipt may still
            // return the old synchronous body, so decode the shared field only and let the
            // authoritative read decide what to show.
            let ack: PlanAckEnvelope = try await client.replay(entry, session: session, preservedServerId: store.serverId)
            _ = ack
            await reconcilePlanState()
            return nil
        case .startWorkout, .addSet, .removeSet, .updateSet, .rateForm:
            activeWorkout = try await client.replay(
                entry, session: session, preservedServerId: store.serverId
            )
            workoutRefreshGrace = true
            // A replayed set reached the server now, so the watch must see it now.
            return !pushExecutionToWatch()
        case .executionChange:
            let response: ExecutionChangeResponse = try await client.replay(
                entry, session: session, preservedServerId: store.serverId
            )
            executionView = response.execution
            removeLocalExecutionChange(operationId: entry.operationId)
            if executionChangeRejection?.workoutID == (entry.targetId ?? "") {
                executionChangeRejection = nil
            }
            // A replayed change has not been sent to the watch yet: the direct path pushes
            // after the server accepts it, but recovery bypassed that path.
            return !pushExecutionToWatch()
        case .completeWorkout, .abandonWorkout:
            activeWorkout = try await client.replay(
                entry, session: session, preservedServerId: store.serverId
            )
            workoutRefreshGrace = false
            return nil
        case .reconciliation:
            let _: JournalReplayAck = try await client.replay(entry, session: session, preservedServerId: store.serverId)
            return nil
        case .illness:
            // The journal only proves the write was sent. Decode the acknowledgement so a
            // replayed episode start or end resolves; the authoritative read refreshes the
            // episode shown on Today.
            let _: IllnessResponse = try await client.replay(entry, session: session, preservedServerId: store.serverId)
            return nil
        case .executionEvents, .healthkitActivity:
            // Both are idempotent batch uploads. Leaving them unreplayed stranded the entry
            // forever and blocked every later write; replay resolves it, and a rejected batch
            // is removed by the journal failure rules.
            let _: JournalReplayAck = try await client.replay(entry, session: session, preservedServerId: store.serverId)
            return nil
        }
    }

    /// Map one replay failure to the recovery message and whether the loop must stop.
    private func mutationFailureOutcome(
        _ api: APIError, entry: PendingMutation
    ) -> (message: String?, stop: Bool) {
        if entry.kind == .executionChange,
           !Self.isAmbiguous(api),
           !api.isAuthenticationFailure {
            markLocalExecutionChange(operationId: entry.operationId, state: "rejected")
            executionChangeRejection = ExecutionChangeRejection(
                workoutID: entry.targetId ?? "",
                message: api.errorDescription
                    ?? "The plan change could not be applied."
            )
        }
        if api.code == "idempotency_conflict" {
            return (
                "A pending \(entry.kind.label.lowercased()) conflicts with a previous request. Discard it and refresh.",
                true
            )
        }
        if !Self.isAmbiguous(api) {
            return (api.errorDescription, false)
        }
        return (api.errorDescription, true)
    }

    func retryPendingMutations() async {
        await recoverPendingMutations()
    }

    func discardPendingMutations() {
        guard let session else { return }
        let discarded = Set(pendingMutations.map(\.operationId))
        client.discardAll(for: session)
        client.discardAllPreserved(serverId: nil)
        pendingMutations = []
        discardLocalExecutionChanges(for: discarded)
        resetMutationRetry()
        recoveryMessage = nil
        mutationError = nil
        mutationFailureAmbiguous = false
    }

    /// Drops one queued plan change without touching the other pending operations.
    func discardPendingMutation(_ entry: PendingMutation) {
        client.discard(entry)
        discardLocalExecutionChanges(for: [entry.operationId])
        refreshPendingMutations()
    }

    /// Removes every optimistic change the server refused and restores its execution view.
    /// Without this the rejected row had no exit and stayed on screen across launches.
    func discardRejectedExecutionChanges() async {
        let changes = offlineCapture?.localExecutionChanges ?? []
        let kept = changes.filter { $0.localState != "rejected" }
        guard kept.count != changes.count else {
            executionChangeRejection = nil
            return
        }
        persistLocalExecutionChanges(kept)
        executionChangeRejection = nil
        if let workoutID = activeWorkout?.workoutId {
            await refreshExecutionView(workoutId: workoutID)
        }
    }

    /// Removes the optimistic execution rows owned by journal entries that were just discarded.
    /// Leaving them behind made a discarded change stay on screen as pending or rejected.
    private func discardLocalExecutionChanges(for operationIds: Set<String>) {
        let changes = offlineCapture?.localExecutionChanges ?? []
        let kept = changes.filter { change in
            guard let id = change.localOperationId else { return true }
            return !operationIds.contains(id)
        }
        guard kept.count != changes.count else { return }
        persistLocalExecutionChanges(kept)
        if executionChangeRejection?.workoutID == activeWorkout?.workoutId {
            executionChangeRejection = nil
        }
    }

    func dismissExecutionChangeRejection() {
        executionChangeRejection = nil
    }

    func clearRecoveryIssue() {
        recoveryIssue = nil
    }

    func clearWorkoutRecovery() {
        // Clear stale local state; the server remains the authority on the next refresh. A
        // workout that still exists locally is discarded through discardLocalWorkout, which also
        // removes its queued operations — clearing only the in-memory copy brought the state
        // straight back on the next refresh.
        WorkoutLiveActivityController.shared.endAll()
        activeWorkout = nil
        activeExercises = []
        recoveryIssue = nil
        workoutRefreshGrace = false
        mutationError = nil
        persistActiveWorkout()
        persistActiveExercises()
    }

    func abandonRecoveredWorkout() async {
        guard !isSaving, activeWorkout != nil else { return }
        let key = UUID().uuidString.lowercased()
        if await abandonWorkout(idempotencyKey: key) {
            recoveryIssue = nil
        }
    }

    @discardableResult
    private func apply(_ event: SessionEvent) -> [SessionEffect] {
        let current = SessionState(
            activeWorkout: activeWorkout,
            isSaving: isSaving,
            mutationError: mutationError,
            mutationFailureAmbiguous: mutationFailureAmbiguous
        )
        let (next, effects) = SessionReducer.reduce(current, event)
        activeWorkout = next.activeWorkout
        isSaving = next.isSaving
        mutationError = next.mutationError
        mutationFailureAmbiguous = next.mutationFailureAmbiguous
        for effect in effects {
            execute(effect)
        }
        // A queued write is authoritative locally, so the wrist must see it before its next
        // refresh. Without this an offline set, rating, correction or finish never reaches the
        // watch until the phone reconnects (plan §22.5 P6).
        if case .operationQueued = event {
            pushExecutionToWatch()
        }
        return effects
    }

    private func execute(_ effect: SessionEffect) {
        switch effect {
        case .persistActiveWorkout:
            persistActiveWorkout()
        case .refreshPendingMutations:
            refreshPendingMutations()
        }
    }

    private func refreshPendingMutations() {
        guard let session else {
            pendingMutations = []
            return
        }
        pendingMutations = client.pendingMutations(
            for: session, preservedServerId: store.serverId
        )
    }

    /// Remember that a request never reached the server, so the next action can skip it.
    ///
    /// Only a transport failure counts: a 4xx, a 5xx or a decoding failure means the server
    /// answered, and the next request deserves a real attempt.
    private func noteOfflineHint(for error: Error) {
        guard Self.isUnreachable(error) else { return }
        offlineHint.noteTransportFailure()
    }

    /// Whether an error means the request never reached the server, as opposed to a server that
    /// answered with a failure. Only the first is an outage.
    private static func isUnreachable(_ error: Error) -> Bool {
        guard let api = error as? APIError else { return false }
        if case .transport(_) = api { return true }
        return false
    }

    private func shouldQueueOffline(_ error: Error) -> Bool {
        guard let api = error as? APIError else { return true }
        switch api {
        case .transport, .decoding:
            return true
        case .server(let status, _, _, _, _):
            return status >= 500
        case .http(let status, _, _):
            return status >= 500
        default:
            return false
        }
    }

    private func nowISO() -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: Date())
    }

    private func offlineRecoveryBlocksWrites() -> Bool {
        if offlineRecoveryConflict != nil {
            mutationError = "Resolve the offline recovery conflict before adding offline work."
            return true
        }
        if isOfflineCaptureQuarantined {
            mutationError = "Saved offline work belongs to a different server. Pair that server or discard it before recording new work."
            return true
        }
        guard offlineRecoveryError != nil else { return false }
        mutationError = "Offline recovery data could not be read. Retry recovery or discard the local capture before adding offline work."
        return true
    }

    /// Remember a session this phone finished, so late work can still be accepted for it.
    private func rememberCompletedWorkout(_ workoutId: String) {
        _ = try? offlineStore.perform { capture in
            capture.lastCompletedWorkoutId = workoutId
        }
        offlineCapture = try? offlineStore.load()
    }

    /// Hold a set for a session this phone already finished (review Finding 1).
    ///
    /// The server accepts late work inside the reconciliation window, so the phone needs the
    /// session's identity, not a live snapshot, to queue and replay it. A failed hold declines and
    /// the watch keeps its own copy.
    private func queueLateAddSet(
        _ body: AddSetRequest,
        idempotencyKey: String,
        workoutId: String
    ) -> Bool {
        guard lateSessionWorkoutId == workoutId else { return false }
        do {
            let operation = OfflineOperation(
                operationId: idempotencyKey,
                workoutId: workoutId,
                body: .addSet(body),
                createdAt: Date(),
                localSetId: try offlineStore.nextLocalSetId(),
                deviceId: captureDeviceID
            )
            offlineCapture = try offlineStore.record(operation)
            isOffline = true
            return true
        } catch {
            _ = apply(.operationFailed(message: message(for: error), ambiguous: false))
            return false
        }
    }

    /// Hold a form rating for a session this phone already finished (review Finding 1).
    private func queueLateForm(
        _ body: FormRatingRequest,
        idempotencyKey: String,
        workoutId: String
    ) -> Bool {
        guard lateSessionWorkoutId == workoutId else { return false }
        do {
            let operation = OfflineOperation(
                operationId: idempotencyKey,
                workoutId: workoutId,
                body: .rateForm(body),
                createdAt: Date(),
                deviceId: captureDeviceID
            )
            offlineCapture = try offlineStore.record(operation)
            isOffline = true
            return true
        } catch {
            _ = apply(.operationFailed(message: message(for: error), ambiguous: false))
            return false
        }
    }

    /// The server id a watch-logged set was committed as, if the phone recorded it.
    ///
    /// The watch's local ids are its own; the map is the only bridge from a row the phone shows
    /// as local to the set the server knows.
    func serverSetId(forLocalSetId localSetId: Int, deviceId: String?) -> Int? {
        if let mapped = offlineCapture?.localSetMappings?[String(localSetId)] {
            return mapped
        }
        guard let deviceId else { return nil }
        return watchPairing.localSetMap.serverSetId(
            deviceId: deviceId, localSetId: String(localSetId)
        )
    }

    func correctPendingSet(localSetId: Int, body: UpdateSetRequest) -> Bool {
        guard let workout = activeWorkout else { return false }
        // Never rewrite an add that may already have reached the server. Its idempotency key is
        // tied to the body that was sent; a correction is a new operation against the server set
        // id once the add resolves. A rewrite during a replay is refused for the same reason.
        guard !isSyncingOffline else {
            mutationError = "The queue is syncing. Correct the set again in a moment."
            return false
        }
        guard let queued = pendingOfflineOperations.first(where: {
            $0.localSetId == localSetId
                && $0.state == .pending
                && $0.kind == .addSet
        }) else {
            mutationError = "This set has already synced, so it cannot be changed offline."
            return false
        }
        guard queued.attemptedAt == nil else {
            mutationError = "This set has already been sent. Wait for the sync to finish, then correct it."
            return false
        }
        let mutation = OfflineMutation(
            operationId: queued.operationId,
            workoutId: queued.workoutId,
            body: .updateSet(UpdateSetRequest(
                setId: localSetId,
                loadKg: body.loadKg,
                reps: body.reps,
                rir: body.rir,
                velocityMps: body.velocityMps
            )),
            deviceId: queued.deviceId,
            planWatermark: queued.planWatermark
        )
        do {
            let capture = try offlineStore.recordMutation(mutation)
            offlineCapture = capture
            _ = apply(.operationQueued(capture.activeWorkout ?? workout))
            scheduleOfflineDrain()
            return true
        } catch {
            _ = apply(.operationFailed(message: message(for: error), ambiguous: false))
            return false
        }
    }

    /// Queue one set locally with a stable id, so the UI can show it before the server has it.
    ///
    /// The local set id is minted by the offline store and carried in the operation, which is
    /// what lets the replay replace the placeholder instead of adding a duplicate.
    private func queueAddSet(
        _ body: AddSetRequest,
        idempotencyKey: String,
        workout: WorkoutDetail
    ) -> Bool {
        guard !offlineRecoveryBlocksWrites() else { return false }
        guard !offlineFinishPending else {
            mutationError = "This workout is already queued for finish."
            return false
        }
        let mutation = OfflineMutation(
            operationId: idempotencyKey,
            workoutId: workout.workoutId,
            body: .addSet(body),
            deviceId: captureDeviceID,
            planWatermark: executionView?.watermark
        )
        do {
            let capture = try offlineStore.recordMutation(mutation)
            offlineCapture = capture
            _ = apply(.operationQueued(capture.activeWorkout ?? workout))
            isOffline = true
            return true
        } catch {
            _ = apply(.operationFailed(message: message(for: error), ambiguous: false))
            return false
        }
    }

    private func queueForm(
        _ body: FormRatingRequest,
        idempotencyKey: String,
        workout: WorkoutDetail
    ) -> Bool {
        guard !offlineRecoveryBlocksWrites() else { return false }
        guard !offlineFinishPending else {
            mutationError = "This workout is already queued for finish."
            return false
        }
        let mutation = OfflineMutation(
            operationId: idempotencyKey,
            workoutId: workout.workoutId,
            body: .rateForm(body),
            deviceId: captureDeviceID,
            planWatermark: executionView?.watermark
        )
        do {
            let capture = try offlineStore.recordMutation(mutation)
            offlineCapture = capture
            _ = apply(.operationQueued(capture.activeWorkout ?? workout))
            isOffline = true
            return true
        } catch {
            _ = apply(.operationFailed(message: message(for: error), ambiguous: false))
            return false
        }
    }

    private func queueFinish(
        _ body: CompleteWorkoutRequest,
        idempotencyKey: String,
        workout: WorkoutDetail
    ) -> Bool {
        guard !offlineRecoveryBlocksWrites() else { return false }
        guard !offlineFinishPending else {
            mutationError = "This workout is already queued for finish."
            return false
        }
        let request = CompleteWorkoutRequest(
            sessionRpe: body.sessionRpe,
            notRecorded: body.notRecorded,
            durationMin: body.durationMin,
            notes: body.notes,
            endedAt: body.endedAt ?? nowISO(),
            productivity: body.productivity,
            pendingDevices: body.pendingDevices
        )
        let mutation = OfflineMutation(
            operationId: idempotencyKey,
            workoutId: workout.workoutId,
            body: .completeWorkout(request),
            deviceId: captureDeviceID,
            planWatermark: executionView?.watermark
        )
        do {
            let capture = try offlineStore.recordMutation(mutation)
            offlineCapture = capture
            _ = apply(.operationQueued(capture.activeWorkout ?? workout))
            isOffline = true
            return true
        } catch {
            _ = apply(.operationFailed(message: message(for: error), ambiguous: false))
            return false
        }
    }

    // MARK: Durable watch handoff

    /// The plan a held watch start can show optimistically while the server is unreachable.
    private struct HandoffStartPlan {
        let issuedPlanId: String
        let forDate: String
        let sessionType: String
        let plan: PrescriptionPlan
    }

    /// Takes durable ownership of one verified watch handoff operation.
    ///
    /// The original operation id (idempotency key), timestamps and captured-device provenance are
    /// written to the phone's outbox unchanged; only the phone-local negative ids its own view
    /// needs are minted here. The append is local and returns before any server round trip, so the
    /// coordinator acknowledges the watch immediately and drains the outbox asynchronously.
    private func holdHandoffOperation(
        _ operation: WatchHandoffOperation,
        watchDeviceID: String
    ) async -> WatchPairingCoordinator.HeldReply {
        guard watchPairing.link?.revoked != true,
              watchPairing.link?.deviceID == watchDeviceID else { return .declined }
        guard offlineRecoveryError == nil, offlineRecoveryConflict == nil else { return .declined }
        // A phone mutation is in flight. Declining makes the watch keep the operation and re-send;
        // holding now could let a finish or abandon clear the capture, or let this operation
        // overtake a write already on its way to the server.
        guard !isSaving else { return .declined }
        let deviceID = operation.deviceId ?? watchDeviceID
        guard let body = operation.decodedBody(stampingOriginDeviceId: deviceID) else {
            return .declined
        }
        do {
            switch body {
            case .start(let start):
                return try holdHandoffStart(operation, body: start, deviceID: deviceID)
            case .addSet(let addSet):
                return try holdHandoffAddSet(
                    operation,
                    body: addSet.withOriginDeviceId(deviceID),
                    deviceID: deviceID
                )
            case .executionEvents(let events):
                return try holdHandoffExecutionEvents(
                    operation, events: events, deviceID: deviceID
                )
            case .rateForm(let form):
                return try holdHandoffForm(operation, body: form, deviceID: deviceID)
            case .completeWorkout(let finish):
                return try await holdHandoffFinish(
                    operation, body: finish, deviceID: deviceID
                )
            case .updateSet(let update):
                return try holdHandoffUpdateSet(
                    operation, body: update, deviceID: deviceID
                )
            case .removeSet(let removal):
                return try holdHandoffRemoveSet(
                    operation, body: removal, deviceID: deviceID
                )
            case .abandon:
                return try await holdHandoffAbandon(operation, deviceID: deviceID)
            case .executionChange:
                // The watch ledger never hands over phone-authored plan changes; an unexpected
                // one is malformed and must not be appended.
                return .declined
            }
        } catch {
            offlineSyncError = message(for: error)
            return .declined
        }
    }

    /// The durable outbox entry for one watch handoff, keeping the watch's operation id, timestamps
    /// and provenance. The verified envelope device id fills a nil operation device id.
    private func handoffEntry(
        _ operation: WatchHandoffOperation,
        deviceID: String,
        localSetId: Int? = nil,
        localFormId: Int? = nil
    ) -> OfflineOperation? {
        guard var entry = operation.outboxOperation(
            localSetId: localSetId,
            localFormId: localFormId,
            stampingOriginDeviceId: deviceID
        ) else { return nil }
        if entry.deviceId == nil { entry.deviceId = deviceID }
        return entry
    }

    /// Records that a held watch operation was already sent in a failed relay attempt.
    ///
    /// The server may have committed that request before its response was lost. Keeping the
    /// outbox entry attempted prevents replay from renumbering a colliding add-set, which would
    /// change the body under the same idempotency key and turn an idempotent replay into a
    /// conflict instead of the stored receipt.
    private func markHandedOffOperationAttempted(_ operationId: String) {
        do {
            offlineCapture = try offlineStore.markAttempted(operationId)
        } catch {
            // The operation may already have been acknowledged or removed.
        }
    }

    /// Quarantines saved work that a watch handed over before its credential was revoked.
    ///
    /// The entries stay visible as conflicts so the athlete can inspect or discard them, but they
    /// are no longer replayable and will not be committed with this phone's credential. Removing
    /// them instead would drop the local set rows and active-workout overlays that earlier
    /// acknowledgements already promised the watch, leaving the phone view inconsistent.
    private func quarantineWatchOperations(from deviceID: String) {
        guard !deviceID.isEmpty else { return }
        guard currentOutboxOperations().contains(where: {
            $0.deviceId == deviceID && $0.state == .pending
        }) else { return }
        do {
            var quarantined = 0
            let updated = try offlineStore.perform { capture in
                for index in capture.operations.indices
                where capture.operations[index].deviceId == deviceID
                    && capture.operations[index].state == .pending {
                    capture.operations[index].state = .conflict
                    capture.operations[index].ackState = .conflict
                    capture.operations[index].lastError =
                        "The Apple Watch credential was revoked before this operation was sent."
                    capture.operations[index].lastErrorStatus = 403
                    capture.operations[index].lastErrorCode = "watch_revoked"
                    quarantined += 1
                }
            }
            offlineCapture = updated
            if quarantined > 0 {
                offlineSyncError = "The Apple Watch credential was revoked; its unsent operations were stopped."
            }
        } catch {
            offlineSyncError = message(for: error)
        }
    }

    /// Holds a watch start, showing the cached or issued plan when this phone has the same one.
    private func holdHandoffStart(
        _ operation: WatchHandoffOperation,
        body: StartWorkoutRequest,
        deviceID: String
    ) throws -> WatchPairingCoordinator.HeldReply {
        guard let entry = handoffEntry(operation, deviceID: deviceID) else { return .declined }
        if let current = activeWorkout {
            guard current.workoutId == operation.workoutId else {
                // Another session is active on the phone. The watch keeps its start and retries
                // rather than having the phone's in-progress workout replaced.
                return .declined
            }
            offlineCapture = try offlineStore.record(entry, activeWorkout: current)
            isOffline = true
            return .held(current)
        }
        guard let plan = handoffStartPlan(for: operation, body: body) else {
            // The watch started from a plan this phone does not have cached. The operation is still
            // owned durably; the replay binds the server's workout before later sets and finish.
            offlineCapture = try offlineStore.record(entry)
            isOffline = true
            return .held(nil)
        }
        let workout = WorkoutDetail(
            workoutId: operation.workoutId,
            prescriptionId: plan.issuedPlanId,
            forDate: plan.forDate,
            sessionType: plan.sessionType,
            status: "in_progress",
            plan: plan.plan,
            sets: [],
            forms: [],
            elapsedSeconds: 0,
            sessionRpe: nil,
            startedAt: body.startedAt ?? operation.createdAt,
            ownerDeviceId: deviceID,
            planRevision: 0
        )
        offlineCapture = try offlineStore.record(entry, activeWorkout: workout)
        activeWorkout = workout
        if case .issued = prescriptionState { prescriptionState = .idle }
        isOffline = true
        ensureWorkoutCard()
        return .held(workout)
    }

    /// The plan that matches a watch start, from the phone's issued preview or its cached plan.
    private func handoffStartPlan(
        for operation: WatchHandoffOperation,
        body: StartWorkoutRequest
    ) -> HandoffStartPlan? {
        let executionID = body.executionId ?? operation.workoutId
        if case .issued(let issued) = prescriptionState,
           issued.issuedPlanId == body.issuedPlanId,
           issued.executionID == nil || issued.executionID == executionID {
            return HandoffStartPlan(
                issuedPlanId: issued.issuedPlanId,
                forDate: issued.forDate,
                sessionType: issued.sessionType,
                plan: issued.plan
            )
        }
        if let cached = offlineCapture?.cachedPlan,
           cached.issuedPlanId == body.issuedPlanId,
           cached.executionId == executionID {
            return HandoffStartPlan(
                issuedPlanId: cached.issuedPlanId,
                forDate: cached.forDate,
                sessionType: cached.sessionType,
                plan: cached.plan
            )
        }
        return nil
    }

    /// Holds a watch set, adding the phone-local negative row the UI renders before replay.
    private func holdHandoffAddSet(
        _ operation: WatchHandoffOperation,
        body: AddSetRequest,
        deviceID: String
    ) throws -> WatchPairingCoordinator.HeldReply {
        let localSetId = try offlineStore.nextLocalSetId()
        guard var entry = handoffEntry(
            operation, deviceID: deviceID, localSetId: localSetId
        ), case .addSet = entry.body else { return .declined }
        // Match the live relay: the phone stamps the capturing watch device as the set's origin.
        entry.body = .addSet(body.withOriginDeviceId(deviceID))
        guard let workout = activeWorkout, workout.workoutId == operation.workoutId else {
            offlineCapture = try offlineStore.record(entry)
            isOffline = true
            return .held(nil)
        }
        let localSet = WorkoutSet(
            setId: localSetId,
            exerciseId: body.exerciseId,
            setIndex: body.setIndex,
            planItemIndex: body.planItemIndex,
            loadKg: body.loadKg,
            reps: body.reps,
            rir: body.rir,
            velocity: body.velocityMps,
            source: "manual",
            repsDetail: nil,
            repSummary: nil,
            substitutesPlanItemIndex: body.substitutesPlanItemIndex,
            originDeviceId: body.originDeviceId
        )
        let updated = handoffWorkout(workout, sets: (workout.sets ?? []) + [localSet])
        offlineCapture = try offlineStore.record(entry, activeWorkout: updated)
        activeWorkout = updated
        isOffline = true
        return .held(updated)
    }

    /// Holds watch telemetry with the watch's original event ids and timestamps.
    private func holdHandoffExecutionEvents(
        _ operation: WatchHandoffOperation,
        events: [ExecutionEvent],
        deviceID: String
    ) throws -> WatchPairingCoordinator.HeldReply {
        guard !events.isEmpty else { return .held(nil) }
        guard let entry = handoffEntry(operation, deviceID: deviceID) else { return .declined }
        offlineCapture = try offlineStore.record(entry)
        offlineTelemetryError = nil
        isOffline = true
        return .held(nil)
    }

    /// Holds a watch form rating, updating the phone view's forms and rating ledger.
    private func holdHandoffForm(
        _ operation: WatchHandoffOperation,
        body: FormRatingRequest,
        deviceID: String
    ) throws -> WatchPairingCoordinator.HeldReply {
        let localFormId = nextLocalFormId(in: activeWorkout)
        guard let entry = handoffEntry(
            operation, deviceID: deviceID, localFormId: localFormId
        ) else { return .declined }
        guard let workout = activeWorkout, workout.workoutId == operation.workoutId else {
            offlineCapture = try offlineStore.record(entry)
            isOffline = true
            return .held(nil)
        }
        let localForm = WorkoutForm(
            formId: localFormId,
            workoutId: workout.workoutId,
            exerciseId: body.exerciseId,
            rating: body.rating,
            note: body.note
        )
        var forms = (workout.forms ?? []).filter { $0.exerciseId != body.exerciseId }
        forms.append(localForm)
        let updated = handoffWorkout(workout, forms: forms)
        offlineCapture = try offlineStore.record(entry, activeWorkout: updated)
        activeWorkout = updated
        // The wrist captured the rating, so the phone keeps it as the watch's value and does not
        // later append a competing phone rating for the same exercise.
        if formRatings.record(
            exerciseId: body.exerciseId, rating: body.rating, source: .watch
        ) {
            persistActiveExercises()
        }
        isOffline = true
        return .held(updated)
    }

    /// Holds a watch finish, preserving the watch-owned Health and late-session behaviour of the
    /// live `holdFinish` path and remembering the completed workout id for late work.
    private func holdHandoffFinish(
        _ operation: WatchHandoffOperation,
        body: CompleteWorkoutRequest,
        deviceID: String
    ) async throws -> WatchPairingCoordinator.HeldReply {
        guard let entry = handoffEntry(operation, deviceID: deviceID) else { return .declined }
        guard !pendingOfflineOperations.contains(where: {
            $0.kind == .completeWorkout
                && $0.workoutId == operation.workoutId
                && $0.state == .pending
        }) else { return .declined }
        if let workout = activeWorkout, workout.workoutId == operation.workoutId {
            offlineCapture = try offlineStore.record(entry, activeWorkout: workout)
            isOffline = true
            // The wrist finished the session, so it owns the Health record (D11); the phone must
            // not write a second one for the same completion when the end reached the watch.
            let handedOff = notifyWatchOfFinish(
                workout.workoutId, body: body, saveHealth: true
            )
            await savePhoneHealthKit(
                workout: workout,
                endedAt: body.endedAt,
                watchOwnsHealth: handedOff
            )
            await automation.handle(.ended, sessionID: workout.workoutId)
            return .held(workout)
        }
        // A start held without a plan has no optimistic active workout yet; the finish still
        // follows that queued start in FIFO order and the replay binds both.
        let hasPendingStart = pendingOfflineOperations.contains {
            $0.kind == .start && $0.workoutId == operation.workoutId && $0.state == .pending
        }
        guard hasPendingStart else { return .declined }
        offlineCapture = try offlineStore.record(entry)
        isOffline = true
        return .held(nil)
    }

    /// Holds a watch correction, applying the corrected values to the matching phone row so the
    /// wrist's view stays visible while the phone owns the replay. A correction for a row this
    /// phone does not show is still owned durably and appended in FIFO order.
    private func holdHandoffUpdateSet(
        _ operation: WatchHandoffOperation,
        body: UpdateSetRequest,
        deviceID: String
    ) throws -> WatchPairingCoordinator.HeldReply {
        guard let entry = handoffEntry(operation, deviceID: deviceID) else { return .declined }
        guard let workout = activeWorkout, workout.workoutId == operation.workoutId else {
            offlineCapture = try offlineStore.record(entry)
            isOffline = true
            return .held(nil)
        }
        guard let sets = workout.sets,
              let index = sets.firstIndex(where: { $0.setId == body.setId }) else {
            offlineCapture = try offlineStore.record(entry)
            isOffline = true
            return .held(workout)
        }
        var corrected = sets
        corrected[index] = sets[index].corrected(
            loadKg: body.loadKg,
            reps: body.reps,
            rir: body.rir,
            velocity: body.velocityMps
        )
        let updated = handoffWorkout(workout, sets: corrected)
        offlineCapture = try offlineStore.record(entry, activeWorkout: updated)
        activeWorkout = updated
        // Match the phone's own queued correction so the row shows it as pending.
        pendingSetCorrections.insert(body.setId)
        isOffline = true
        return .held(updated)
    }

    /// Holds a watch removal, dropping the row from the phone view at once.
    ///
    /// The removed server id is deliberately not recorded until the replay is acknowledged, so an
    /// uncommitted removal never tells the watch to drop a row the server still holds.
    private func holdHandoffRemoveSet(
        _ operation: WatchHandoffOperation,
        body: RemoveSetRequest,
        deviceID: String
    ) throws -> WatchPairingCoordinator.HeldReply {
        guard let entry = handoffEntry(operation, deviceID: deviceID) else { return .declined }
        guard let workout = activeWorkout, workout.workoutId == operation.workoutId else {
            offlineCapture = try offlineStore.record(entry)
            isOffline = true
            return .held(nil)
        }
        let sets = (workout.sets ?? []).filter { $0.setId != body.setId }
        let updated = handoffWorkout(workout, sets: sets)
        offlineCapture = try offlineStore.record(entry, activeWorkout: updated)
        activeWorkout = updated
        pendingSetCorrections.remove(body.setId)
        isOffline = true
        return .held(updated)
    }

    /// Holds a watch abandon, clearing the ended session from the phone view while keeping every
    /// earlier queued operation in FIFO order. The wrist owns the Health record for a session it
    /// ended, so the phone writes none (D11), and the abandon settles only when the replay reaches
    /// the server or finds the session already gone.
    private func holdHandoffAbandon(
        _ operation: WatchHandoffOperation,
        deviceID: String
    ) async throws -> WatchPairingCoordinator.HeldReply {
        guard let entry = handoffEntry(operation, deviceID: deviceID) else { return .declined }
        let activeBefore = activeWorkout
        let endsCurrentSession = activeBefore == nil
            || activeBefore?.workoutId == operation.workoutId
        offlineCapture = try offlineStore.appendHandoffOperation(
            entry, clearingActiveWorkoutFor: operation.workoutId
        )
        WorkoutLiveActivityController.shared.endWorkout(operation.workoutId)
        if endsCurrentSession {
            activeWorkout = nil
            pendingSetCorrections = []
            clearConsumedPlanState()
            restTimer.dismiss()
            activeExercises = []
            persistActiveExercises()
            recoveryIssue = nil
            workoutRefreshGrace = false
            await automation.handle(.ended, sessionID: operation.workoutId)
        }
        isOffline = true
        return .held(nil)
    }

    /// A copy of an optimistic workout with replaced sets or forms, keeping the watch provenance
    /// (`ownerDeviceId`, `planRevision`, `lastActivityAt`) that `WorkoutDetail.replacing` drops.
    private func handoffWorkout(
        _ workout: WorkoutDetail,
        sets: [WorkoutSet]? = nil,
        forms: [WorkoutForm]? = nil
    ) -> WorkoutDetail {
        handoffWorkoutPreservingProvenance(workout, sets: sets, forms: forms)
    }

    /// The phone's outbox as the shared capture currently stores it. The background handoff inbox
    /// writes the same file without an `AppModel`, so a handoff callback must not trust a possibly
    /// stale in-memory mirror.
    private func currentOutboxOperations() -> [OfflineOperation] {
        (try? offlineStore.load())?.operations ?? pendingOfflineOperations
    }

    /// Re-reads the capture after another path may have appended to the shared file. The store is
    /// the source of truth; the published mirror only reflects writes made through it. A read
    /// failure leaves the mirror alone for the ordinary recovery path to report.
    private func reloadOfflineCaptureFromStore() {
        guard offlineRecoveryError == nil, offlineRecoveryConflict == nil else { return }
        if let snapshot = try? offlineStore.load() {
            offlineCapture = snapshot
        }
    }

    /// The next phone-local negative form id, avoiding the active view and any queued form.
    private func nextLocalFormId(in workout: WorkoutDetail?) -> Int {
        var used = Set((workout?.forms ?? []).compactMap(\.formId).filter { $0 < 0 })
        used.formUnion(pendingOfflineOperations.compactMap(\.localFormId).filter { $0 < 0 })
        var candidate = -1
        while used.contains(candidate) { candidate -= 1 }
        return candidate
    }

    /// Free ledger capacity before an offline write is queued (plan §22.6).
    ///
    /// `maxOperations` is a runaway guard, not a session policy, so a full queue is the one
    /// moment the network is attempted while the app believes it is offline: a flush is what
    /// frees room. One attempt only — if the queue is still full the write proceeds and its
    /// refusal names the manual refresh, so nothing is dropped silently.
    private func makeQueueRoom() async {
        guard pendingOfflineOperations.count >= OfflineCaptureStore.maxOperations else { return }
        await syncOfflineCapture()
    }

    /// Replay the mutation journal, then flush the offline outbox to the server.
    ///
    /// Journaled writes go first because a substitution precedes the sets logged against it.
    /// An offline start binds the plan's execution id before anything references it. Anything
    /// that cannot replay is kept and surfaced; it is never silently discarded. The drain is
    /// serialized as one task; callers that need the result await this method, which joins the
    /// running drain and requests one more pass if work arrived while it ran.
    func syncOfflineCapture() async {
        offlineSyncRequested = true
        scheduleOfflineDrain()
        await offlineDrainTask?.value
    }

    /// Starts the single drain task unless one is already running.
    ///
    /// A mutation or handoff sets `offlineSyncRequested` so the running loop takes one more pass
    /// after its current snapshot. The drain is the only code that talks to the server.
    private func scheduleOfflineDrain() {
        if offlineDrainTask != nil {
            offlineSyncRequested = true
            return
        }
        offlineDrainTask = Task { @MainActor [weak self] in
            guard let self else { return }
            repeat {
                self.offlineSyncRequested = false
                await self.performOfflineSyncPass()
            } while self.offlineSyncRequested
            self.offlineDrainTask = nil
        }
    }

    /// One serialized drain pass. Guaranteed not to overlap another by the task loop above.
    private func performOfflineSyncPass() async {
        guard offlineRecoveryError == nil, offlineRecoveryConflict == nil else { return }
        guard !isOfflineCaptureQuarantined else {
            offlineSyncError = "Saved offline work belongs to a different server. Pair that server or discard it."
            return
        }
        // A journaled write precedes any outbox operation that depends on it (a substitution
        // precedes the sets logged against it). Replay it first; flushing the outbox ahead of it
        // made the server see the sets before the change and reject the change as late.
        if !pendingMutations.isEmpty {
            await recoverPendingMutations()
            guard pendingMutations.isEmpty else {
                scheduleMutationRetry()
                return
            }
        }
        // A queued write can outlive the active workout: after a finish the phone still owns the
        // session's id, and the watch may hand over work for it (review Finding 1).
        guard !isSaving, let session else { return }
        // The background handoff inbox writes the same capture file without an `AppModel`; read
        // the store before deciding there is nothing to drain.
        reloadOfflineCaptureFromStore()
        guard hasPendingOfflineCapture else { return }
        isSyncingOffline = true
        // Keep a conflict summary visible across a pass that skips the conflicted entries.
        offlineSyncError = pendingOfflineOperations.first(where: {
            $0.state == .conflict || $0.state == .failed || $0.state == .expired
        })?.lastError
        defer { finishOfflineSyncPass() }
        do {
            // An offline start must bind the plan's execution id before any set references it.
            guard try await replayPendingStart(session: session) else {
                finishOfflineSync()
                return
            }
            let serverToday = try await client.today(session: session)
            // A session completed elsewhere still accepts late work inside its reconciliation
            // window. The server's answer is the only way to know, so the queued writes are
            // attempted instead of being refused here; a refusal preserves the payload for audit
            // and stops the replay (§22.5 P1). With no active workout at all there is nothing to
            // finish, so a queued finish is settled instead of sent.
            let sessionCompletedElsewhere = serverToday.activeWorkout == nil
            // Snapshot once for ordering and add-set index planning. Every send reads its
            // operation again through `claimForSend`, which is the body actually sent: events
            // merged into a still-unattempted batch before that claim are included, and events
            // that land after it become a new operation instead of changing a sent body.
            let replaySnapshot = pendingOfflineOperations
            let snapshotIds = Set(replaySnapshot.map(\.operationId))
            var settledSatisfiedAbandon = false
            var stoppedByFailure = false
            for (position, snapshotOperation) in replaySnapshot.enumerated() {
                // The snapshot fixes the order only. Re-read the entry for its current state and
                // body; an entry removed by an acknowledgement or another writer is skipped.
                guard let operation = pendingOfflineOperations.first(where: {
                    $0.operationId == snapshotOperation.operationId
                }) else { continue }
                // Only pending entries replay. A failed or conflicting entry is surfaced for the
                // athlete to retry or discard; a legacy non-pending state is skipped, never allowed
                // to stall the entries behind it.
                // A refused entry is preserved for the athlete to retry or discard, but it must
                // not stop the entries behind it: one bad write used to freeze the whole outbox
                // (§22.1.1).
                if operation.state == .failed || operation.state == .expired { continue }
                if operation.state == .conflict { continue }
                if sessionCompletedElsewhere, operation.kind == .completeWorkout {
                    offlineCapture = try? offlineStore.updateState(
                        operationId: operation.operationId,
                        state: .conflict,
                        error: "The workout is no longer active on the server, so this finish was not needed."
                    )
                    continue
                }
                if sessionCompletedElsewhere, operation.kind == .abandon {
                    // The pre-check already sees no active session, so the discard is satisfied:
                    // settle it locally instead of sending a request that can only fail.
                    try await settleAbandonedOperation(operation)
                    settledSatisfiedAbandon = true
                    break
                }
                // A never-attempted add-set may collide with a set the phone already knows (for
                // example one written by the background inbox while the watch's view was stale).
                // Renumber it before its first send; a previously attempted operation keeps its
                // exact body because a lost response may already have a server receipt for it.
                var replayOperation = operation
                if operation.kind == .addSet, operation.attemptedAt == nil {
                    let earlierAddSetIds = Set(
                        replaySnapshot[..<position]
                            .filter { $0.kind == .addSet }
                            .map(\.operationId)
                    )
                    let plan = planReplayAddSet(
                        operation,
                        serverWorkout: serverToday.activeWorkout,
                        earlierAddSetIds: earlierAddSetIds
                    )
                    replayOperation = plan.operation
                    if plan.bodyChanged {
                        do {
                            try persistReplayAddSet(plan, operation: operation)
                        } catch {
                            if handleReplayFailure(error, operation: operation) {
                                stoppedByFailure = true
                                break
                            }
                            continue
                        }
                    }
                    if let setIndex = plan.setIndex,
                       isWatchCapturedOperation(operation) {
                        watchPairing.rememberHandoffAddSetIndex(
                            setIndex,
                            operationId: operation.operationId,
                            workoutId: operation.workoutId
                        )
                    }
                }
                let claimed = try offlineStore.claimForSend(replayOperation.operationId)
                offlineCapture = claimed.capture
                let claimedOperation = claimed.operation
                do {
                    if try await applyOfflineOperation(claimedOperation, session: session) {
                        requestFollowUpDrain(since: snapshotIds)
                        await refresh()
                        await loadHistory(reset: true)
                        return
                    }
                } catch {
                    if handleReplayFailure(error, operation: claimedOperation) {
                        stoppedByFailure = true
                        break
                    }
                }
            }
            finishOfflineSync()
            if settledSatisfiedAbandon {
                requestFollowUpDrain(since: snapshotIds)
                await refresh()
                await loadHistory(reset: true)
                return
            }
            if !stoppedByFailure {
                requestFollowUpDrain(since: snapshotIds)
            }
        } catch {
            isOffline = true
            offlineSyncError = message(for: error)
        }
    }

    /// Asks the drain loop for one more pass when work was appended outside this pass's snapshot.
    ///
    /// The background handoff inbox writes the shared capture without going through this model,
    /// so it cannot set `offlineSyncRequested`. Comparing pending ids after the pass catches a
    /// batch created while a send was awaiting and sends it without waiting for another trigger.
    private func requestFollowUpDrain(since snapshotIds: Set<String>) {
        guard pendingOfflineOperations.contains(where: {
            $0.state == .pending && !snapshotIds.contains($0.operationId)
        }) else { return }
        offlineSyncRequested = true
    }

    /// Bind an offline start before replaying anything that references its execution id.
    ///
    /// Returns false when the server definitively refused the start and its recovery policy has
    /// already been applied, so the pass must stop. The start remains a preserved conflict entry.
    private func replayPendingStart(session: IOSSession) async throws -> Bool {
        guard let queuedStart = pendingOfflineOperations.first(where: {
            $0.kind == .start && $0.isReplayable
        }) else { return true }
        let claimed = try offlineStore.claimForSend(queuedStart.operationId)
        offlineCapture = claimed.capture
        let start = claimed.operation
        guard case .start(let body) = start.body else { return true }
        let detail: WorkoutDetail
        do {
            detail = try await client.startWorkout(
                issuedPlanId: body.issuedPlanId,
                executionId: body.executionId,
                startedAt: body.startedAt,
                session: session,
                idempotencyKey: start.operationId,
                journaling: false,
                preservedPairingDeviceId: preservedCapturePairingID
            )
        } catch {
            if error is APIError, !shouldQueueOffline(error) {
                await handleStartRejection(start, error: error)
                return false
            }
            throw error
        }
        let catalogue = offlineCapture?.cachedPlan?.loadCatalogue
        let live = detail.status == "in_progress"
        let updatedCapture = try offlineStore.perform { capture in
            capture.operations.removeAll { $0.operationId == start.operationId }
            let projected = OfflineWorkoutProjection.applyingPending(
                capture.operations, to: detail
            )
            capture.activeWorkout = live ? projected : nil
            if let catalogue { capture.activeCatalogue = catalogue }
            capture.cachedPlan = nil
            capture.localSetMappings = nil
        }
        offlineCapture = updatedCapture
        activeWorkout = live ? updatedCapture.activeWorkout : nil
        if let catalogue { loadCatalogue = catalogue }
        planExecutionID = nil
        planIsFromCache = false
        if case .issued = prescriptionState { prescriptionState = .idle }
        guard live, let workout = activeWorkout else { return true }
        recoveryIssue = nil
        healthKitWorkoutNotice = nil
        WorkoutLiveActivityController.shared.startActive(
            source: .phone, workoutId: workout.workoutId
        )
        _ = watchPairing.pushStartedWorkout(workout)
        ensureWorkoutCard()
        return true
    }

    /// Applies the start refusal policy to a queued start the server rejected.
    ///
    /// The entry stays in the ledger as a conflict with the server's message; an unusable plan
    /// is retired and the local session is cleared so a phantom workout is not shown. Later
    /// queued operations stay durable and visible in the outbox.
    private func handleStartRejection(
        _ start: OfflineOperation,
        error: Error
    ) async {
        let reason = message(for: error)
        _ = try? offlineStore.updateState(
            operationId: start.operationId, state: .conflict, error: reason
        )
        offlineCapture = try? offlineStore.load()
        if let api = error as? APIError, api.isAuthenticationFailure {
            handle(error)
        } else if let api = error as? APIError {
            let code = api.code ?? ""
            if code == "plan_not_bindable" {
                prescriptionState = .idle
                clearCachedPlan()
                recoveryIssue = .prescriptionUnavailable(
                    reason: "This plan has no execution id. Request a fresh workout."
                )
            } else if ["plan_consumed", "plan_expired", "plan_superseded"].contains(code) {
                prescriptionState = .idle
                clearCachedPlan()
                recoveryIssue = .prescriptionUnavailable(
                    reason: "This prescription is no longer available. Refresh to load the current server state."
                )
                await refresh()
            } else if code == "workout_active" {
                prescriptionState = .idle
                await refresh()
            }
        }
        if activeWorkout?.workoutId == start.workoutId {
            if let updated = try? offlineStore.setActiveWorkout(nil) {
                offlineCapture = updated
            }
            activeWorkout = nil
        }
        offlineSyncError = reason
        mutationError = reason
    }

    /// Resolves the server set one acknowledged add-set created and pairs it with the
    /// phone-local id, so a later correction targets that exact set.
    private func resolveLocalSetMapping(
        operation: OfflineOperation,
        body: AddSetRequest,
        updated: WorkoutDetail
    ) -> (localSetId: Int, serverSetId: Int)? {
        guard let localSetId = operation.localSetId else { return nil }
        let known = Set((activeWorkout?.sets ?? []).compactMap(\.setId).filter { $0 > 0 })
        let mapped = Set((offlineCapture?.localSetMappings ?? [:]).values)
        guard let serverSetId = AddSetTargetResolver.serverSetID(
            for: body,
            originDeviceId: operation.deviceId ?? body.originDeviceId,
            in: updated,
            knownServerSetIDs: known,
            mappedSetIDs: mapped
        ) else { return nil }
        return (localSetId, serverSetId)
    }

    /// Apply one outbox operation. Returns true when it completed the workout, so the caller
    /// must refresh and stop replaying.
    /// Publish an acknowledged snapshot, keeping the session active only while it is live.
    ///
    /// A late write can arrive after the phone finished. Assigning that completed workout back to
    /// `activeWorkout` would reopen a finished session on screen, so only an in-progress answer
    /// becomes the active workout (plan §22.5, review Finding 1).
    private func acknowledgeOperation(
        _ operationId: String,
        with updated: WorkoutDetail,
        notingRemovedSetId: Int? = nil,
        notingLocalSetMapping: (localSetId: Int, serverSetId: Int)? = nil
    ) throws {
        let pendingAbandon = currentOutboxOperations().contains {
            $0.kind == .abandon && $0.workoutId == updated.workoutId
        }
        let keepActive = updated.status == "in_progress" && !pendingAbandon
        let capture = try offlineStore.acknowledge(
            operationId,
            activeWorkout: keepActive ? updated : nil,
            notingRemovedSetId: notingRemovedSetId,
            notingLocalSetMapping: notingLocalSetMapping
        )
        let abandoned = capture.operations.contains {
            $0.kind == .abandon && $0.workoutId == updated.workoutId
        }
        let live = updated.status == "in_progress" && !abandoned && !pendingAbandon
        if live {
            // The server confirms only the operation it just answered. Work still queued for the
            // same session stays visible optimistically until its own acknowledgement, retry or
            // discard removes it.
            let projected = OfflineWorkoutProjection.applyingPending(
                capture.operations, to: updated
            )
            offlineCapture = try offlineStore.setActiveWorkout(projected)
            activeWorkout = projected
            workoutRefreshGrace = true
        } else {
            offlineCapture = capture
            if activeWorkout?.workoutId == updated.workoutId {
                activeWorkout = nil
            }
        }
    }

    /// The renumbering plan for one never-attempted outgoing add-set.
    private struct ReplayAddSetPlan {
        /// The operation carrying the body to send.
        let operation: OfflineOperation
        /// The set index the request will carry, when the body specified one.
        let setIndex: Int?
        /// True when the outbox body and the optimistic row must be updated before sending.
        let bodyChanged: Bool
    }

    /// Plans the set index for one replay add-set before its first send.
    ///
    /// The background handoff inbox appends watch add-sets without merging them against the
    /// phone's view, so a watch whose view was stale can hand over an index the phone already
    /// uses. The server refuses that collision with `set_index_conflict` (400
    /// `validation_failed`), which the outbox would otherwise preserve as a conflicting entry
    /// instead of applying the client's merge rule. The known indexes come from the fresh server
    /// snapshot, the optimistic rows in the phone view and the earlier queued add-sets that are
    /// committed first, all excluding this operation's own local row.
    ///
    /// Only never-attempted entries are renumbered: a previous attempt may already have a server
    /// receipt for its body, and changing that body under the same idempotency key would turn a
    /// lost response into an idempotency conflict. The assigned index is remembered by the
    /// caller for watch-captured sets so a duplicate handoff resend uses the identical body.
    ///
    /// Residual gap: a late set for a completed session has no server-active workout and no
    /// phone `activeWorkout` to read indexes from; if the server already holds a set at that
    /// exercise/index, its `set_index_conflict` is still preserved as a conflict as before.
    private func planReplayAddSet(
        _ operation: OfflineOperation,
        serverWorkout: WorkoutDetail?,
        earlierAddSetIds: Set<String>
    ) -> ReplayAddSetPlan {
        guard case .addSet(let body) = operation.body, let originalIndex = body.setIndex else {
            return ReplayAddSetPlan(operation: operation, setIndex: nil, bodyChanged: false)
        }
        var existing: [(exerciseId: String, setIndex: Int)] = []
        if let serverWorkout, serverWorkout.workoutId == operation.workoutId {
            for set in serverWorkout.sets ?? [] {
                guard let setIndex = set.setIndex else { continue }
                existing.append((set.exerciseId, setIndex))
            }
        }
        if let active = activeWorkout, active.workoutId == operation.workoutId {
            for set in active.sets ?? [] {
                if let localSetId = operation.localSetId, set.setId == localSetId { continue }
                guard let setIndex = set.setIndex else { continue }
                existing.append((set.exerciseId, setIndex))
            }
        }
        for queued in currentOutboxOperations()
        where earlierAddSetIds.contains(queued.operationId) {
            guard queued.workoutId == operation.workoutId,
                  case .addSet(let queuedBody) = queued.body,
                  let queuedIndex = queuedBody.setIndex else { continue }
            existing.append((queuedBody.exerciseId, queuedIndex))
        }
        let provisional = ProvisionalSet(
            deviceId: operation.deviceId ?? "watch",
            localSetId: operation.operationId,
            exerciseId: body.exerciseId,
            setIndex: originalIndex,
            planItemIndex: body.planItemIndex,
            performedAt: body.performedAt
        )
        let merged = SetMerge.renumber([provisional], existing: existing)
        guard let assigned = merged.first?.setIndex, assigned != originalIndex else {
            return ReplayAddSetPlan(
                operation: operation, setIndex: originalIndex, bodyChanged: false
            )
        }
        var updated = operation
        updated.body = .addSet(body.withSetIndex(assigned))
        return ReplayAddSetPlan(operation: updated, setIndex: assigned, bodyChanged: true)
    }

    /// Persists a renumbered replay add-set body and its optimistic local row in one write, so a
    /// kill cannot leave the outbox and the phone view disagreeing about the index.
    private func persistReplayAddSet(
        _ plan: ReplayAddSetPlan,
        operation: OfflineOperation
    ) throws {
        guard case .addSet(let body) = plan.operation.body else { return }
        let updatedCapture = try offlineStore.perform { capture in
            guard let index = capture.operations.firstIndex(where: {
                $0.operationId == operation.operationId
            }) else {
                throw OfflineCaptureStoreError.operationNotFound(operation.operationId)
            }
            capture.operations[index].body = .addSet(body)
            if let localSetId = operation.localSetId,
               let current = capture.activeWorkout,
               current.workoutId == operation.workoutId,
               var sets = current.sets,
               let setIndex = sets.firstIndex(where: { $0.setId == localSetId }) {
                sets[setIndex] = sets[setIndex].renumbered(to: body.setIndex)
                capture.activeWorkout = handoffWorkout(current, sets: sets)
            }
        }
        offlineCapture = updatedCapture
        if let localSetId = operation.localSetId,
           let current = activeWorkout,
           current.workoutId == operation.workoutId,
           var sets = current.sets,
           let setIndex = sets.firstIndex(where: { $0.setId == localSetId }) {
            sets[setIndex] = sets[setIndex].renumbered(to: body.setIndex)
            activeWorkout = handoffWorkout(current, sets: sets)
        }
    }

    /// True when the outbox entry was captured by the paired watch rather than this phone. Only
    /// watch-captured sets need their replayed index remembered for a duplicate handoff resend;
    /// phone-authored sets use the phone's own keys.
    private func isWatchCapturedOperation(_ operation: OfflineOperation) -> Bool {
        var phoneIDs: Set<String> = []
        if let sessionDeviceID = session?.deviceID { phoneIDs.insert(sessionDeviceID) }
        if let storedDeviceID = device?.deviceID { phoneIDs.insert(storedDeviceID) }
        if let preservedPairing = offlineCapture?.pairingDeviceId {
            phoneIDs.insert(preservedPairing)
        }
        guard !phoneIDs.isEmpty, let operationDeviceID = operation.deviceId else {
            return true
        }
        return !phoneIDs.contains(operationDeviceID)
    }
    private func applyOfflineOperation(
        _ operation: OfflineOperation, session: IOSSession
    ) async throws -> Bool {
        switch operation.body {
        case .start:
            // A start is handled before the server-active check above; reaching here means it
            // was already acknowledged and removed.
            offlineCapture = try offlineStore.remove(operation.operationId)
            return false
        case .addSet(let body):
            let updated = try await client.addSet(
                workoutId: operation.workoutId,
                body: body,
                session: session,
                idempotencyKey: operation.operationId,
                journaling: false,
                preservedPairingDeviceId: preservedCapturePairingID
            )
            try acknowledgeOperation(
                operation.operationId,
                with: updated,
                notingLocalSetMapping: resolveLocalSetMapping(
                    operation: operation, body: body, updated: updated
                )
            )
            pushExecutionToWatch()
            return false
        case .executionChange(let body):
            let response = try await client.recordExecutionChange(
                workoutId: operation.workoutId,
                body: body,
                session: session,
                idempotencyKey: operation.operationId,
                journaling: false,
                preservedPairingDeviceId: preservedCapturePairingID
            )
            executionView = response.execution
            removeLocalExecutionChange(operationId: operation.operationId)
            logPrefillVerification(response.execution)
            offlineCapture = try offlineStore.acknowledge(
                operation.operationId, activeWorkout: nil
            )
            if executionChangeRejection?.workoutID == operation.workoutId {
                executionChangeRejection = nil
            }
            mutationError = nil
            pushExecutionToWatch()
            return false
        case .updateSet(let body):
            let updated = try await client.updateSet(
                workoutId: operation.workoutId,
                body: body,
                session: session,
                idempotencyKey: operation.operationId,
                journaling: false,
                preservedPairingDeviceId: preservedCapturePairingID
            )
            pendingSetCorrections.remove(body.setId)
            try acknowledgeOperation(operation.operationId, with: updated)
            pushExecutionToWatch()
            return false
        case .removeSet(let body):
            let updated = try await client.removeSet(
                workoutId: operation.workoutId,
                body: body,
                session: session,
                idempotencyKey: operation.operationId,
                journaling: false,
                preservedPairingDeviceId: preservedCapturePairingID
            )
            pendingSetCorrections.remove(body.setId)
            try acknowledgeOperation(
                operation.operationId, with: updated, notingRemovedSetId: body.setId
            )
            // A union cannot express the deletion: the wrist drops the row only when told.
            _ = pushExecutionToWatch(addingRemovedSetIds: [body.setId])
            return false
        case .executionEvents(let events):
            _ = try await client.submitExecutionEvents(
                workoutId: operation.workoutId,
                events: events,
                session: session,
                idempotencyKey: operation.operationId,
                preservedPairingDeviceId: preservedCapturePairingID
            )
            offlineCapture = try offlineStore.remove(operation.operationId)
            return false
        case .rateForm(let body):
            let updated = try await client.rateForm(
                workoutId: operation.workoutId,
                body: body,
                session: session,
                idempotencyKey: operation.operationId,
                journaling: false,
                preservedPairingDeviceId: preservedCapturePairingID
            )
            try acknowledgeOperation(operation.operationId, with: updated)
            pushExecutionToWatch()
            return false
        case .completeWorkout(let body):
            _ = try await client.completeWorkout(
                workoutId: operation.workoutId,
                body: body,
                session: session,
                idempotencyKey: operation.operationId,
                journaling: false,
                preservedPairingDeviceId: preservedCapturePairingID
            )
            offlineCapture = try offlineStore.acknowledgeCompletion(operation.operationId)
            if activeWorkout?.workoutId == operation.workoutId {
                activeWorkout = nil
            }
            recoveryIssue = nil
            workoutRefreshGrace = false
            restTimer.dismiss()
            WorkoutLiveActivityController.shared.endWorkout(operation.workoutId)
            let remaining = pendingOfflineOperations
            if remaining.isEmpty {
                clearOfflineCaptureAfterServerCompletion()
                // The clear removes the capture's last-completed identity; keep it so the watch
                // can still hand over late work for the session it just finished.
                rememberCompletedWorkout(operation.workoutId)
            }
            // A completion the finish owed is telemetry for a session the server has just
            // finished, and it is accepted late: that is not work needing attention, so the
            // replay carries on and sends it in this pass (review P2 follow-up).
            let onlyOwedTelemetry = !remaining.isEmpty && remaining.allSatisfy {
                $0.kind == .executionEvents && $0.workoutId == operation.workoutId
            }
            if !remaining.isEmpty, !onlyOwedTelemetry {
                offlineSyncError = "The workout finished on the server, but some local operations still need attention."
            }
            return !onlyOwedTelemetry
        case .abandon:
            do {
                _ = try await client.abandonWorkout(
                    workoutId: operation.workoutId,
                    session: session,
                    idempotencyKey: operation.operationId,
                    journaling: false,
                    preservedPairingDeviceId: preservedCapturePairingID
                )
            } catch {
                // A discard of a session the server has already ended or no longer knows is
                // already satisfied; settling it avoids stranding a conflict the athlete can
                // never resolve.
                let alreadySatisfied: Bool
                if let api = error as? APIError {
                    alreadySatisfied = ["workout_not_active", "workout_not_found"]
                        .contains(api.code ?? "")
                } else {
                    alreadySatisfied = false
                }
                guard alreadySatisfied else { throw error }
            }
            try await settleAbandonedOperation(operation)
            return true
        }
    }

    /// Applies the local aftermath of an abandon the server accepted or no longer needs.
    ///
    /// The abandon entry and the ended session snapshot leave the capture while every earlier
    /// pending operation stays queued; only the ended workout clears. The Live Activity, consumed
    /// plan state, pending correction marks and rest timer follow the session out, and the watch
    /// owns the Health record for a session it ended (D11).
    private func settleAbandonedOperation(_ operation: OfflineOperation) async throws {
        let activeBefore = activeWorkout
        let endsCurrentSession = activeBefore == nil
            || activeBefore?.workoutId == operation.workoutId
        offlineCapture = try offlineStore.perform { capture in
            capture.operations.removeAll { $0.operationId == operation.operationId }
            if capture.activeWorkout?.workoutId == operation.workoutId {
                capture.activeWorkout = nil
                capture.removedServerSetIds = nil
                capture.localSetMappings = nil
            }
        }
        WorkoutLiveActivityController.shared.endWorkout(operation.workoutId)
        guard endsCurrentSession else { return }
        activeWorkout = nil
        pendingSetCorrections = []
        clearConsumedPlanState()
        restTimer.dismiss()
        activeExercises = []
        persistActiveExercises()
        recoveryIssue = nil
        workoutRefreshGrace = false
        await automation.handle(.ended, sessionID: operation.workoutId)
    }

    /// Apply the replay policy for one failed operation. Returns true when replay must stop.
    private func handleReplayFailure(
        _ error: Error, operation: OfflineOperation
    ) -> Bool {
        if error is APIError, !shouldQueueOffline(error) {
            let api = error as? APIError
            let reason = replayFailureMessage(for: operation, error: error)
            let state: OfflineOperationState = operation.kind == .rateForm
                ? .failed : .conflict
            offlineCapture = try? offlineStore.updateState(
                operationId: operation.operationId,
                state: state,
                error: reason
            )
            if operation.kind == .executionChange {
                markLocalExecutionChange(operationId: operation.operationId, state: "rejected")
                executionChangeRejection = ExecutionChangeRejection(
                    workoutID: operation.workoutId,
                    message: api?.errorDescription ?? reason
                )
            }
            if let api, api.isAuthenticationFailure {
                handle(error)
            }
            offlineSyncError = reason
            mutationError = reason
            // Keep going: a definitive refusal for one entry says nothing about the next one, and
            // an idempotency conflict in particular is local to its own key.
            return false
        }
        _ = try? offlineStore.updateState(
            operationId: operation.operationId,
            state: .pending,
            error: message(for: error)
        )
        offlineCapture = try? offlineStore.load()
        isOffline = true
        offlineSyncError = message(for: error)
        scheduleOfflineRetry()
        return true
    }

    /// The user-facing message for a definitive replay refusal of one operation kind.
    private func replayFailureMessage(for operation: OfflineOperation, error: Error) -> String {
        if let api = error as? APIError {
            let code = api.code ?? ""
            switch operation.kind {
            case .updateSet:
                if code == "late_event_rejected" {
                    return "This correction was not sent: the server preserved it for audit and refused to change a removed set. It will not be retried."
                }
                if code == "reconciliation_window_closed" {
                    return "This correction was not sent: the reconciliation window has closed. The server preserved it for audit; it will not be retried."
                }
            case .removeSet:
                if code == "reconciliation_window_closed" {
                    return "This removal was not sent: the reconciliation window has closed. The server preserved it for audit; it will not be retried."
                }
                if code == "late_event_rejected" {
                    return "This removal was not sent: the server preserved the event for audit and refused the change."
                }
            default:
                break
            }
        }
        return message(for: error)
    }

    /// Settle the published offline flags after a replay pass that made no terminal move.
    private func finishOfflineSync() {
        offlineCapture = try? offlineStore.load()
        adoptCurrentCaptureOwnerIfSettled()
        if !hasPendingOfflineCapture {
            offlineRetryAttempt = 0
            offlineRetryTask?.cancel()
            isOffline = false
            offlineSyncError = nil
            return
        }
        let unresolved = pendingOfflineOperations.filter {
            $0.state == .conflict || $0.state == .failed || $0.state == .expired
        }
        guard unresolved.isEmpty else {
            if offlineSyncError == nil {
                offlineSyncError = unresolved.compactMap(\.lastError).first
            }
            isOffline = true
            return
        }
        if offlineSyncError == nil {
            isOffline = false
        }
    }

    /// Release the single-flight replay flag; the drain loop decides whether another pass runs.
    private func finishOfflineSyncPass() {
        isSyncingOffline = false
    }

    func retryOfflineOperation(_ operationId: String) async -> Bool {
        guard pendingOfflineOperations.first(where: {
            $0.operationId == operationId
        })?.state != .expired else {
            mutationError = "Expired offline work cannot be replayed; reconcile or discard it."
            return false
        }
        do {
            offlineCapture = try offlineStore.updateState(
                operationId: operationId,
                state: .pending,
                error: nil
            )
            offlineSyncError = nil
            await syncOfflineCapture()
            return true
        } catch {
            mutationError = message(for: error)
            return false
        }
    }

    private func scheduleOfflineRetry() {
        guard hasPendingOfflineCapture, offlineRetryAttempt < 4 else { return }
        let delay = [2, 5, 10, 30][offlineRetryAttempt]
        offlineRetryAttempt += 1
        offlineRetryTask?.cancel()
        offlineRetryTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay) * 1_000_000_000)
            guard !Task.isCancelled else { return }
            await self?.syncOfflineCapture()
        }
    }

    /// Replays a journaled write after a lost response. Without this the entry waited for the
    /// next launch, and every write in between was refused as an unconfirmed previous write.
    private func scheduleMutationRetry() {
        guard pendingMutations.contains(where: { $0.state == .pending }),
              mutationRetryAttempt < 4 else { return }
        let delay = [2, 5, 10, 30][mutationRetryAttempt]
        mutationRetryAttempt += 1
        mutationRetryTask?.cancel()
        mutationRetryTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay) * 1_000_000_000)
            guard !Task.isCancelled else { return }
            await self?.recoverPendingMutations()
        }
    }

    private func resetMutationRetry() {
        mutationRetryAttempt = 0
        mutationRetryTask?.cancel()
        mutationRetryTask = nil
    }

    func discardOfflineOperation(_ operationId: String) async -> Bool {
        guard let operation = pendingOfflineOperations.first(where: {
            $0.operationId == operationId
        }) else { return false }
        // A live workout's operations are not independent of it. Discarding one leaves the
        // workout on this phone without the work it needs to reach the server, which is how a
        // workout the server has never heard of survives and then 404s forever. Finish or
        // discard the workout as a whole instead.
        if let live = activeWorkout?.workoutId, operation.workoutId == live {
            // A plan change is independent of the workout's data and can be undone on its own.
            if case .executionChange = operation.body {
                // falls through to the normal removal below
            } else {
                offlineSyncError = "This belongs to the workout on this phone. Finish the workout, or discard the workout as a whole."
                return false
            }
        }
        do {
            var updated = activeWorkout
            if let localSetId = operation.localSetId {
                updated = updated?.replacing(sets: (updated?.sets ?? []).filter {
                    $0.setId != localSetId
                })
            }
            if let localFormId = operation.localFormId {
                updated = updated?.replacing(forms: (updated?.forms ?? []).filter {
                    $0.formId != localFormId
                })
            }
            // A discarded plan change takes its optimistic row with it; otherwise the screen keeps
            // showing a substitution the athlete just discarded.
            if case .executionChange = operation.body {
                removeLocalExecutionChange(operationId: operationId)
            }
            _ = try offlineStore.remove(operationId)
            if let updated {
                offlineCapture = try offlineStore.setActiveWorkout(updated)
                activeWorkout = updated
            } else {
                offlineCapture = try offlineStore.load()
            }
            if !hasPendingOfflineCapture {
                isOffline = false
                offlineSyncError = nil
            }
            return true
        } catch {
            mutationError = message(for: error)
            return false
        }
    }

    func discardAllOfflineCapture() async -> Bool {
        do {
            try offlineStore.clear()
        } catch let error as OfflineCaptureStoreError {
            offlinePersistenceError = error.errorDescription
            mutationError = message(for: error)
            return false
        } catch {
            offlinePersistenceError = OfflineCaptureStoreError.io(
                error.localizedDescription
            ).errorDescription
            mutationError = message(for: error)
            return false
        }
        do {
            offlineCapture = try offlineStore.load()
            offlineRecoveryError = nil
            offlinePersistenceError = nil
            offlineRecoveryConflict = nil
            offlineTelemetryError = nil
            activeWorkout = nil
            offlineSyncError = nil
            isOffline = false
            prescriptionState = .idle
            planExecutionID = nil
            planIsFromCache = false
            loadCatalogue = nil
            pendingSetCorrections = []
            if let session { client.discardAll(for: session) }
            client.discardAllPreserved(serverId: nil)
            pendingMutations = []
            recoveryMessage = nil
            mutationError = nil
            resetMutationRetry()
            await refresh()
            return true
        } catch let error as OfflineCaptureStoreError {
            offlineRecoveryError = error
            mutationError = message(for: error)
            return false
        } catch {
            offlineRecoveryError = .io(error.localizedDescription)
            mutationError = message(for: error)
            return false
        }
    }

    func cancelOfflineOperation(_ operationId: String) async -> Bool {
        guard let operation = pendingOfflineOperations.first(where: {
            $0.operationId == operationId
        }), operation.isCancellable else {
            mutationError = "Only unsent offline work can be cancelled."
            return false
        }
        if operation.kind == .abandon {
            // The watch already ended its session and dropped its own copy when it accepted the
            // held acknowledgement; cancelling the phone's queued discard would leave the server
            // session open with no device left to close it.
            mutationError = "The watch already ended this workout. The iPhone must finish discarding it."
            return false
        }
        do {
            var updated = activeWorkout
            if let localSetId = operation.localSetId {
                updated = updated?.replacing(sets: (updated?.sets ?? []).filter {
                    $0.setId != localSetId
                })
            }
            if let localFormId = operation.localFormId {
                updated = updated?.replacing(forms: (updated?.forms ?? []).filter {
                    $0.formId != localFormId
                })
            }
            _ = try offlineStore.cancel(operationId)
            if let updated {
                offlineCapture = try offlineStore.setActiveWorkout(updated)
                activeWorkout = updated
            } else {
                offlineCapture = try offlineStore.load()
            }
            if !hasPendingOfflineCapture { isOffline = false }
            mutationError = nil
            return true
        } catch {
            mutationError = message(for: error)
            return false
        }
    }

    func cancelOfflineSet(localSetId: Int) async -> Bool {
        guard let operation = pendingOfflineOperations.first(where: {
            $0.localSetId == localSetId
        }) else { return false }
        return await cancelOfflineOperation(operation.operationId)
    }

    func cancelOfflineFinish() async -> Bool {
        guard let operation = pendingOfflineOperations.first(where: {
            $0.kind == .completeWorkout
        }) else { return false }
        return await cancelOfflineOperation(operation.operationId)
    }

    /// A synced watch has nothing left to send, so settle the window explicitly instead of
    /// leaving the finished session "pending" for the rest of the seven days.
    private func settleWatchReconciliation(_ status: WatchWorkoutStatus) async {
        // The wrist's exercise visits gate this phone's start/end telemetry, so an exercise it
        // already closed is not recorded twice.
        if let visits = status.visits, !visits.isEmpty {
            let before = exerciseVisits
            exerciseVisits.observe(visits)
            if exerciseVisits != before {
                persistActiveExercises()
            }
        }
        // The wrist's rating is the one value for that exercise; this phone will not send another.
        if let ratings = status.ratings, !ratings.isEmpty {
            let before = formRatings
            formRatings.observe(ratings)
            if formRatings != before {
                persistActiveExercises()
            }
        }
        guard let session,
              let workout = activeWorkout,
              workout.status == "completed",
              let deviceID = watchPairing.watchDeviceID,
              status.pendingCount == 0,
              !status.hasUnresolvedConflicts else {
            return
        }
        // The watch either finished this workout or has no session at all. A status naming a
        // different workout must not settle this one.
        let isThisWorkout = status.workoutId == workout.workoutId
        let hasNoWorkout = status.workoutId == nil
        guard (isThisWorkout && status.finishAcknowledged) || hasNoWorkout else {
            return
        }
        _ = try? await client.reconcileDevice(
            workoutId: workout.workoutId,
            deviceId: deviceID,
            session: session,
            idempotencyKey: UUID().uuidString.lowercased()
        )
    }

    /// The watch device whose events have not arrived, or nil when the phone can account for it.
    private func pendingWatchDevices(for workoutId: String) -> [String]? {
        guard let deviceID = watchPairing.watchDeviceID,
              watchPairing.watchMayHavePendingWork(for: workoutId) else {
            return nil
        }
        return [deviceID]
    }

    /// Nudges the watch with the phone's plan and recorded sets after an edit or a logged set.
    /// Best effort and redundant by design: the watch also refreshes on foreground and on demand
    /// (contract §10.2), so a dropped payload costs one stale view, never a lost edit or set.
    @discardableResult
    private func pushExecutionToWatch(addingRemovedSetIds: [Int] = []) -> Bool {
        guard let workout = activeWorkout else { return false }
        var removed = Set(offlineCapture?.removedServerSetIds ?? [])
        removed.formUnion(addingRemovedSetIds)
        return watchPairing.pushExecution(
            workout,
            execution: effectiveExecutionView,
            visits: exerciseVisits.all,
            ratings: formRatings.all,
            removedSetIds: removed.isEmpty ? nil : removed.sorted()
        )
    }

    /// Records a confirmed removal in the capture, so a relaunch still tells the watch to drop the
    /// row. The live push carries the id even when this write fails.
    private func noteRemovedSetId(_ setId: Int, workout: WorkoutDetail) {
        do {
            offlineCapture = try offlineStore.noteRemovedServerSetIds(
                [setId], activeWorkout: workout
            )
        } catch {
            offlinePersistenceError = error.localizedDescription
        }
    }

    /// A new mutation may proceed only when there is no unresolved operation, or when this is
    /// the exact operation being retried. This keeps the journal bounded and ordered.
    private func permitsMutation(kind: MutationKind, operationId: String) -> Bool {
        // A HealthKit import is read-derived, idempotent and independent of queued writes. Blocking
        // it behind an unrelated pending operation would strand the owner with nothing to retry.
        if kind == .healthkitBodyweight {
            return true
        }
        let unresolved = pendingMutations
        guard !unresolved.isEmpty else { return true }
        if unresolved.contains(where: {
            $0.kind == kind && $0.operationId == operationId && $0.state == .pending
        }) {
            return true
        }
        mutationError = "A previous write was not confirmed. Retry or discard it before starting another."
        return false
    }

    // MARK: Local credential management

    /// Dismiss or snooze one review nudge. The server owns the append-only decision and
    /// returns the remaining list, which replaces the cards instead of a local removal.
    func dismissNudge(_ nudge: Nudge) async {
        await decideNudge(nudge, action: "dismiss")
    }

    func snoozeNudge(_ nudge: Nudge) async {
        await decideNudge(nudge, action: "snooze")
    }

    private func decideNudge(_ nudge: Nudge, action: String) async {
        // Every decision appends a review row, so a second tap while the first is in flight
        // would record the same dismissal twice. The buttons read this to disable themselves.
        guard !nudgeDecisionInFlight else { return }
        guard let session, let day = today?.date else { return }
        nudgeDecisionInFlight = true
        defer { nudgeDecisionInFlight = false }
        do {
            self.reviewNudges = try await client.recordNudge(
                key: nudge.key,
                action: action,
                evidenceId: action == "dismiss" ? nudge.evidenceId : nil,
                date: day,
                session: session
            ).all
            mutationError = nil
        } catch {
            mutationError = message(for: error)
        }
    }

    func forgetDevice() {
        forgetLocally(message: nil)
    }

    /// Forget the credentials after a revoked or invalid credential, or an explicit forget.
    ///
    /// Only credentials and session identity are dropped. The offline capture and mutation
    /// journal are kept so captured work survives and can sync after a re-pair; in-memory
    /// surfaces are reset and the app returns to pairing with the preserved capture available.
    private func forgetLocally(message: String?) {
        revokeCredentials()
        clearSecuredState()
        resetExerciseState()
        resetProgressState()
        resetHealthKitState()
        restoreOfflineStateFromCapture()
        pairedServerURL = store.serverURL
        phase = .pairing
        errorMessage = nil
        pairingError = message
    }

    /// Drop the watch link, token and device identity; keep the journal and offline capture
    /// and mark both with the server/pairing identity they belong to.
    private func revokeCredentials() {
        if let session {
            let pairing = session.deviceID ?? device?.deviceID ?? offlineCapture?.pairingDeviceId
            stampCaptureOwner(serverId: store.serverId, pairingDeviceId: pairing)
            client.preserveJournal(
                for: session,
                serverId: store.serverId,
                pairingDeviceId: pairing
            )
        }
        watchPairing.reset()
        tokens.delete()
        store.device = nil
        store.clearWatchLink()
        device = nil
        session = nil
    }

    /// Stamp the capture with its server/pairing while it is empty or unowned. Never overwrites
    /// work that belongs to another server or pairing.
    private func stampCaptureOwner(serverId: String?, pairingDeviceId: String?) {
        guard let serverId, !serverId.isEmpty,
              let pairingDeviceId, !pairingDeviceId.isEmpty else { return }
        do {
            let capture = try offlineStore.load()
            let hasWork = captureContainsWork(capture)
            let shouldStamp: Bool
            if capture.serverId == nil {
                shouldStamp = true
            } else if capture.serverId == serverId {
                shouldStamp = capture.pairingDeviceId == nil
                    || (!hasWork && capture.pairingDeviceId != pairingDeviceId)
            } else {
                // Another server's work is quarantined; only an empty capture may switch owner.
                shouldStamp = !hasWork
            }
            guard shouldStamp,
                  capture.serverId != serverId || capture.pairingDeviceId != pairingDeviceId else {
                return
            }
            offlineCapture = try offlineStore.perform { capture in
                capture.serverId = serverId
                capture.pairingDeviceId = pairingDeviceId
            }
        } catch {
            offlinePersistenceError = message(for: error)
        }
    }

    /// Rebuild the in-memory workout/plan surfaces from the preserved capture without touching
    /// disk. Quarantined work is kept on disk but not shown as the active server's workout.
    private func restoreOfflineStateFromCapture() {
        do {
            let capture = try offlineStore.load()
            offlineCapture = capture
            if isOfflineCaptureQuarantined {
                activeWorkout = nil
                if case .issued = prescriptionState { prescriptionState = .idle }
                planExecutionID = nil
                planIsFromCache = false
                loadCatalogue = nil
            } else {
                activeWorkout = capture.activeWorkout
                if loadCatalogue == nil {
                    loadCatalogue = capture.activeCatalogue ?? capture.cachedPlan?.loadCatalogue
                }
                if case .idle = prescriptionState,
                   let cached = capture.cachedPlan, !cached.isExpired {
                    prescriptionState = .issued(cached.issued)
                    planExecutionID = cached.executionId
                    loadCatalogue = cached.loadCatalogue ?? loadCatalogue
                    planIsFromCache = true
                }
            }
            if let session {
                pendingMutations = client.pendingMutations(
                    for: session, preservedServerId: store.serverId
                )
            }
        } catch let error as OfflineCaptureStoreError {
            offlineRecoveryError = error
        } catch {
            offlineRecoveryError = .io(error.localizedDescription)
        }
    }

    /// Once preserved work has completely settled, let the current pairing own the now-empty
    /// capture so subsequent work uses the new pairing without a preserved-replay header.
    private func adoptCurrentCaptureOwnerIfSettled() {
        guard let session, let serverId = store.serverId,
              let capture = offlineCapture,
              capture.serverId == serverId,
              capture.pairingDeviceId != session.deviceID,
              capture.activeWorkout == nil,
              capture.operations.isEmpty,
              capture.cachedPlan == nil,
              (capture.localExecutionChanges ?? []).isEmpty else { return }
        do {
            offlineCapture = try offlineStore.perform { capture in
                capture.pairingDeviceId = session.deviceID
            }
        } catch {
            offlinePersistenceError = message(for: error)
        }
    }

    /// Clear every authenticated read that belonged to the old pairing.
    private func clearSecuredState() {
        bootstrap = nil
        today = nil
        reviewNudges = []
        sessions = []
        historyTotal = 0
        historyOffset = 0
        hasLoadedHistory = false
        WorkoutLiveActivityController.shared.endAll()
        activeWorkout = nil
    }

    /// Clear the offline store and reload it so the UI reflects the real disk state.
    private func clearOfflineState() {
        pendingSetCorrections = []
        var cleared = false
        do {
            try offlineStore.clear()
            cleared = true
        } catch let error as OfflineCaptureStoreError {
            offlinePersistenceError = error.errorDescription
        } catch {
            offlinePersistenceError = OfflineCaptureStoreError.io(
                error.localizedDescription
            ).errorDescription
        }
        do {
            offlineCapture = try offlineStore.load()
            offlineRecoveryError = nil
            offlineRecoveryConflict = nil
            offlineTelemetryError = nil
            if cleared {
                offlinePersistenceError = nil
            }
        } catch let error as OfflineCaptureStoreError {
            offlineRecoveryError = error
        } catch {
            offlineRecoveryError = .io(error.localizedDescription)
        }
        isOffline = false
    }

    /// Clear exercise catalogue, detail and history state.
    private func resetExerciseState() {
        exerciseCatalogue = []
        isLoadingExerciseCatalogue = false
        exerciseCatalogueError = nil
        exerciseCatalogueCachedAt = nil
        exerciseCatalogueLoadedServerURL = nil
        exerciseCatalogueCache.clear()
        exerciseDetail = nil
        isLoadingExerciseDetail = false
        exerciseDetailError = nil
        exerciseHistorySessions = []
        exerciseHistoryIncluded = []
        exerciseHistoryTotal = 0
        exerciseHistoryHasMore = false
        isLoadingExerciseHistory = false
        exerciseHistoryError = nil
        exerciseHistoryExerciseId = nil
        exerciseDetailCache = [:]
    }

    /// Clear progress, prescription and mutation state.
    private func resetProgressState() {
        progress = nil
        progressError = nil
        hasLoadedProgress = false
        prescriptionState = .idle
        isSaving = false
        isLoadingProgress = false
        mutationError = nil
        mutationFailureAmbiguous = false
        pendingMutations = []
        recoveryMessage = nil
        recoveryIssue = nil
        isRecovering = false
        workoutRefreshGrace = false
    }

    /// Turn Health integration off for a device that is no longer paired.
    private func resetHealthKitState() {
        healthKitDefaults.set(false, forKey: Self.healthKitDefaultsKey)
        healthKitEnabled = false
        healthKitState = .featureDisabled
        healthKitSelection = nil
        healthKitRefreshError = nil
        healthKitOperation = OperationKey<HealthKitBodyweightRequest>()
        healthKitFollowUp = false
    }

    private func handleMutation(_ error: Error) {
        noteOfflineHint(for: error)
        if let api = error as? APIError, api.isAuthenticationFailure {
            _ = apply(.mutationErrorCleared)
            forgetLocally(message: api.errorDescription)
        } else {
            _ = apply(.operationFailed(
                message: message(for: error),
                ambiguous: Self.isAmbiguous(error)
            ))
            // A mutation the client could not confirm may still be in the journal. Retry it in
            // the background instead of leaving every later write blocked until a relaunch.
            if Self.isAmbiguous(error) {
                refreshPendingMutations()
                scheduleMutationRetry()
            }
        }
    }

    /// A transport failure, a decoding failure, or a 5xx may have reached the server even though
    /// the client has no definitive response. A 4xx without a response body is definitive.
    private static func isAmbiguous(_ error: Error) -> Bool {
        guard let api = error as? APIError else { return true }
        switch api {
        case .transport, .decoding:
            return true
        case .http(let status, _, _), .server(let status, _, _, _, _):
            return status >= 500
        case .invalidBaseURL, .invalidPairingCode, .invalidLabel,
             .journal, .unauthorized, .forbidden:
            return false
        }
    }

    private func handle(_ error: Error) {
        noteOfflineHint(for: error)
        if let api = error as? APIError, api.isAuthenticationFailure {
            forgetLocally(message: api.errorDescription)
        } else {
            errorMessage = message(for: error)
        }
    }

    private func message(for error: Error) -> String {
        if let localized = error as? LocalizedError,
           let description = localized.errorDescription {
            return description
        }
        return error.localizedDescription
    }
}

private extension WorkoutSet {
    /// A copy with a different set index, keeping identity, load, velocity and provenance.
    func renumbered(to setIndex: Int?) -> WorkoutSet {
        WorkoutSet(
            setId: setId,
            exerciseId: exerciseId,
            setIndex: setIndex,
            planItemIndex: planItemIndex,
            loadKg: loadKg,
            reps: reps,
            rir: rir,
            velocity: velocity,
            source: source,
            repsDetail: repsDetail,
            repSummary: repSummary,
            substitutesPlanItemIndex: substitutesPlanItemIndex,
            originDeviceId: originDeviceId
        )
    }
}
