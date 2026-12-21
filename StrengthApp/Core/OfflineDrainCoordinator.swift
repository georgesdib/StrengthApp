import Combine
import Foundation
import StrengthCore

/// AppModel-owned state and actions the offline drain coordinator drives (A1c #31).
///
/// The coordinator schedules and serializes drain passes, binds an offline start, retries and
/// discards queued operations. `AppModel` keeps its published workout, plan and recovery state
/// and supplies these hooks instead of mirroring coordinator state.
@MainActor
protocol OfflineDrainCoordinatorHosting: AnyObject {
    /// The active workout owned by `AppModel`; start binding and discard update it.
    var drainHostActiveWorkout: WorkoutDetail? { get set }
    /// The prescription surface owned by `AppModel`; start binding and rejection update it.
    var drainHostPrescriptionState: AppModel.PrescriptionState { get set }
    /// The issued plan's execution identity owned by `AppModel`.
    var drainHostPlanExecutionID: String? { get set }
    /// True when the shown plan came from the local cache.
    var drainHostPlanIsFromCache: Bool { get set }
    /// The catalogue shipped with the current plan.
    var drainHostLoadCatalogue: LoadCatalogue? { get set }
    /// The recovery issue owned by `AppModel`; a refused start sets it.
    var drainHostRecoveryIssue: AppModel.RecoveryIssue? { get set }
    /// The finished-workout Health notice owned by `AppModel`; a bound start clears it.
    var drainHostHealthKitWorkoutNotice: HealthKitWorkoutNotice? { get set }
    /// The live session that scopes the drain request.
    var drainHostSession: IOSSession? { get }
    /// The global save lock owned by `AppModel`; its `didSet` drain trigger stays there.
    var drainHostIsSaving: Bool { get }
    /// The old phone pairing id sent while replaying preserved work under a new pairing.
    var drainHostPreservedCapturePairingID: String? { get }

    /// Re-read the authoritative server state after a completed or settled workout.
    func drainHostRefresh() async
    /// Reload history after a completed or settled workout.
    func drainHostLoadHistory() async
    /// Apply the AppModel-owned authentication handling for a refusal.
    func drainHostHandle(_ error: Error)
    /// Retire the cached issued plan after a refused start.
    func drainHostClearCachedPlan()
    /// Show or retry the workout card after a bound start creates the workout.
    func drainHostEnsureWorkoutCard()
    /// Remove one optimistic execution-change row after a discarded plan change.
    func drainHostRemoveLocalExecutionChange(operationId: String)
}

/// Serialized offline drain scheduling, ordering, start binding, retry and queue actions (A1c #31).
///
/// `AppModel` remains the `ObservableObject` facade and state host. The one published state
/// here is the manual-save offer (issue #6): Today observes this coordinator directly for
/// it, so `AppModel` does not grow. It holds no `OfflineCaptureStore`: every capture
/// read and write goes through `OfflineCaptureCoordinator`'s transaction seam, and every
/// operation send goes through `OfflineReplayCoordinator`. It is created by `AppModel`, never
/// a `.shared` singleton.
@MainActor
final class OfflineDrainCoordinator: ObservableObject {
    private let client: IOSAPIClient
    private let offline: OfflineCaptureCoordinator
    private let mutations: PendingMutationCoordinator
    private let watchPairing: WatchPairingCoordinator
    private let replay: OfflineReplayCoordinator
    /// AppModel-owned state and action hooks; wired by `AppModel` after initialization.
    weak var host: (any OfflineDrainCoordinatorHosting)?
    private var offlineRetryTask: Task<Void, Never>?
    private var offlineRetryAttempt = 0
    /// Set when an operation is appended while a drain pass is running. The drain loop runs one
    /// more pass before finishing, so a mutation or watch handoff that lands mid-sync is not
    /// stranded outside the pass's snapshot.
    private var offlineSyncRequested = false
    /// The single scheduled drain loop. Every local mutation appends durably and schedules this
    /// task; callers that need a deterministic drain await `syncOfflineCapture()`.
    private var offlineDrainTask: Task<Void, Never>?
    /// The manual save the athlete can confirm for a definitively refused start group
    /// (issue #6), derived from the capture whenever it changes. Nil when no group is
    /// eligible; nothing is sent until `confirmManualSave()` transforms the group.
    @Published private(set) var manualSaveOffer: ManualSaveOffer?
    private var captureCancellable: AnyCancellable?

    /// Creates the coordinator with the shared client, capture, journal and replay collaborators.
    ///
    /// `host` is assigned by `AppModel` after initialization because it supplies itself; tests
    /// can pass a fake directly.
    init(
        client: IOSAPIClient,
        offline: OfflineCaptureCoordinator,
        mutations: PendingMutationCoordinator,
        watchPairing: WatchPairingCoordinator,
        replay: OfflineReplayCoordinator,
        host: (any OfflineDrainCoordinatorHosting)? = nil
    ) {
        self.client = client
        self.offline = offline
        self.mutations = mutations
        self.watchPairing = watchPairing
        self.replay = replay
        self.host = host
        // The offer is a pure derivation of the capture; re-derive it on every published
        // capture change so a refusal, a held watch operation joining the group, a confirm
        // and a decline all update Today without `AppModel` mirroring anything.
        captureCancellable = offline.$capture.sink { [weak self] _ in
            Task { @MainActor in
                self?.refreshManualSaveOffer()
            }
        }
        refreshManualSaveOffer()
    }

    /// Re-derives the manual-save offer from the current capture.
    func refreshManualSaveOffer() {
        guard let capture = offline.capture else {
            if manualSaveOffer != nil { manualSaveOffer = nil }
            return
        }
        let offer = ManualSaveOfferBuilder.offer(
            in: capture,
            quarantined: offline.isQuarantined,
            phoneDeviceId: host?.drainHostSession?.deviceID ?? capture.pairingDeviceId,
            watchDeviceId: watchPairing.watchDeviceID
        )
        if offer != manualSaveOffer { manualSaveOffer = offer }
    }

    /// Free ledger capacity before an offline write is queued (plan §22.6).
    ///
    /// `maxOperations` is a runaway guard, not a session policy, so a full queue is the one
    /// moment the network is attempted while the app believes it is offline: a flush is what
    /// frees room. One attempt only — if the queue is still full the write proceeds and its
    /// refusal names the manual refresh, so nothing is dropped silently.
    func makeQueueRoom() async {
        guard offline.pendingOperations.count >= OfflineCaptureStore.maxOperations else { return }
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
    func scheduleOfflineDrain() {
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
        guard let host else {
            assertionFailure("OfflineDrainCoordinator must be wired to its host.")
            return
        }
        guard offline.recoveryError == nil, offline.recoveryConflict == nil else { return }
        guard !offline.isQuarantined else {
            offline.setSyncError("Saved offline work belongs to a different server. Pair that server or discard it.")
            return
        }
        // A journaled write precedes any outbox operation that depends on it (a substitution
        // precedes the sets logged against it). Replay it first. An entry that remains pending
        // keeps retrying, and a conflicted entry stays visible; either one quarantines only the
        // outbox work for the workout it targets, so unrelated work still drains.
        mutations.refreshPendingMutations()
        if !mutations.pendingMutations.isEmpty {
            await mutations.recoverPendingMutations()
            if mutations.pendingMutations.contains(where: { $0.state == .pending }) {
                mutations.scheduleMutationRetry()
            }
        }
        // A queued write can outlive the active workout: after a finish the phone still owns the
        // session's id, and the watch may hand over work for it (review Finding 1).
        guard !host.drainHostIsSaving, let session = host.drainHostSession else { return }
        // The background handoff inbox writes the same capture file without an `AppModel`; read
        // the store before deciding there is nothing to drain.
        offline.reloadOfflineCaptureFromStore()
        guard offline.hasPendingCapture else { return }
        let blockedWorkoutIDs = journalBlockedWorkoutIDs()
        offline.setSyncing(true)
        // Keep a conflict summary visible across a pass that skips the conflicted entries.
        offline.setSyncError(offline.pendingOperations.first(where: {
            $0.state == .conflict || $0.state == .failed || $0.state == .expired
        })?.lastError)
        defer { finishOfflineSyncPass() }
        do {
            // A `plan_consumed` start that did not name its consuming workout is verified
            // before anything replays: a 404 makes its group eligible for the manual-save
            // offer, a 200 settles the start so its dependents replay in this pass, and
            // anything else leaves the group gated for a later recheck (issue #6).
            await verifyUnverifiedConsumedStarts(session: session)
            // An offline start must bind the plan's execution id before any set references it.
            guard try await replayPendingStart(
                session: session, blockedWorkoutIDs: blockedWorkoutIDs
            ) else {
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
            let replaySnapshot = offline.pendingOperations
            let snapshotIds = Set(replaySnapshot.map(\.operationId))
            // Dependents of a group whose start was definitively refused stay pending and
            // pristine until the athlete confirms or declines the manual save; replaying
            // them into a workout the server never bound would only conflict them one by
            // one. The manual-completion operation itself always drains.
            let gatedWorkoutIDs = ManualRecoveryPolicy.gatedWorkoutIds(
                in: offline.pendingOperations
            )
            var settledSatisfiedAbandon = false
            var stoppedByFailure = false
            for (position, snapshotOperation) in replaySnapshot.enumerated() {
                // The snapshot fixes the order only. Re-read the entry for its current state and
                // body; an entry removed by an acknowledgement or another writer is skipped.
                guard let operation = offline.pendingOperations.first(where: {
                    $0.operationId == snapshotOperation.operationId
                }) else { continue }
                // An unresolved journal entry for this workout gates every outbox operation for
                // it: journaled plan/session writes precede the sets logged against them. Paired
                // work for another workout is independent and continues.
                if blockedWorkoutIDs.contains(operation.workoutId) { continue }
                if gatedWorkoutIDs.contains(operation.workoutId),
                   operation.kind != .manualCompletion { continue }
                // Only pending entries replay. A failed or conflicting entry is surfaced for the
                // athlete to retry or discard; a legacy non-pending state is skipped, never allowed
                // to stall the entries behind it.
                // A refused entry is preserved for the athlete to retry or discard, but it must
                // not stop the entries behind it: one bad write used to freeze the whole outbox
                // (§22.1.1).
                if operation.state == .failed || operation.state == .expired { continue }
                if operation.state == .conflict { continue }
                if sessionCompletedElsewhere, operation.kind == .abandon {
                    // The pre-check already sees no active session, so the discard is satisfied:
                    // settle it locally instead of sending a request that can only fail.
                    try await replay.settleAbandonedOperation(operation)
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
                    let plan = replay.planReplayAddSet(
                        operation,
                        serverWorkout: serverToday.activeWorkout,
                        earlierAddSetIds: earlierAddSetIds
                    )
                    replayOperation = plan.operation
                    if plan.bodyChanged {
                        do {
                            try replay.persistReplayAddSet(plan, operation: operation)
                        } catch {
                            if replay.handleReplayFailure(error, operation: operation) {
                                stoppedByFailure = true
                                break
                            }
                            continue
                        }
                    }
                    if let setIndex = plan.setIndex,
                       replay.isWatchCapturedOperation(operation) {
                        watchPairing.rememberHandoffAddSetIndex(
                            setIndex,
                            operationId: operation.operationId,
                            workoutId: operation.workoutId
                        )
                    }
                }
                if operation.kind == .executionEvents, operation.attemptedAt == nil {
                    do {
                        replayOperation = try replay.enrichQueuedExecutionEvents(operation)
                    } catch {
                        if replay.handleReplayFailure(error, operation: operation) {
                            stoppedByFailure = true
                            break
                        }
                        continue
                    }
                }
                let claimed = try offline.claimForSend(replayOperation.operationId)
                let claimedOperation = claimed.operation
                do {
                    if try await replay.applyOfflineOperation(claimedOperation, session: session) {
                        requestFollowUpDrain(since: snapshotIds)
                        if claimedOperation.kind == .manualCompletion,
                           offline.pendingOperations.contains(where: { $0.state == .pending }) {
                            // The manual save settled ahead of other queued work; one more
                            // pass drains what was behind it instead of stranding it until
                            // the next trigger.
                            offlineSyncRequested = true
                        }
                        await host.drainHostRefresh()
                        await host.drainHostLoadHistory()
                        return
                    }
                } catch {
                    if replay.handleReplayFailure(error, operation: claimedOperation) {
                        stoppedByFailure = true
                        break
                    }
                }
            }
            finishOfflineSync()
            if settledSatisfiedAbandon {
                requestFollowUpDrain(since: snapshotIds)
                await host.drainHostRefresh()
                await host.drainHostLoadHistory()
                return
            }
            if !stoppedByFailure {
                requestFollowUpDrain(since: snapshotIds)
            }
        } catch {
            offline.setOffline(true)
            offline.setSyncError(message(for: error))
            if let api = error as? APIError, api.isAuthenticationFailure {
                // The read that starts a drain can be the first request to meet a revoked
                // credential. Keep every queued operation pending and hand the credential
                // failure to the app instead of surfacing it as a generic sync error.
                host.drainHostHandle(error)
            }
        }
    }

    /// The workout ids whose outbox work waits on an unresolved journal entry.
    ///
    /// Most journal entries target a workout id. A start entry names its issued plan id, so it
    /// maps to the queued start for that plan and to the active workout started from it. Entries
    /// without a workout (prescription, HealthKit, illness, explanation) gate no outbox work, and
    /// a conflict for an older workout cannot stall the current one.
    private func journalBlockedWorkoutIDs() -> Set<String> {
        var blocked = Set<String>()
        var startPlanIDs = Set<String>()
        for entry in mutations.pendingMutations {
            guard Self.journalKindTargetsWorkout(entry.kind),
                  let target = entry.targetId, !target.isEmpty else { continue }
            if entry.kind == .startWorkout {
                startPlanIDs.insert(target)
            } else {
                blocked.insert(target)
            }
        }
        guard !startPlanIDs.isEmpty else { return blocked }
        if let active = host?.drainHostActiveWorkout,
           let planID = active.prescriptionId,
           startPlanIDs.contains(planID) {
            blocked.insert(active.workoutId)
        }
        for operation in offline.pendingOperations {
            if case .start(let body) = operation.body,
               startPlanIDs.contains(body.issuedPlanId) {
                blocked.insert(operation.workoutId)
            }
        }
        return blocked
    }

    /// Whether this journal kind can target workout-scoped outbox work. A start entry carries a
    /// plan id rather than a workout id, but still gates the start it belongs to.
    private static func journalKindTargetsWorkout(_ kind: MutationKind) -> Bool {
        switch kind {
        case .startWorkout, .addSet, .removeSet, .updateSet, .rateForm,
             .executionEvents, .executionChange, .completeWorkout, .reconciliation,
             .abandonWorkout, .manualRecovery:
            return true
        case .healthkitBodyweight, .healthkitActivity, .prescription, .illness,
             .exerciseNote, .explain:
            return false
        }
    }

    /// Asks the drain loop for one more pass when work was appended outside this pass's snapshot.
    ///
    /// The background handoff inbox writes the shared capture without going through this model,
    /// so it cannot set `offlineSyncRequested`. Comparing pending ids after the pass catches a
    /// batch created while a send was awaiting and sends it without waiting for another trigger.
    private func requestFollowUpDrain(since snapshotIds: Set<String>) {
        guard offline.pendingOperations.contains(where: {
            $0.state == .pending && !snapshotIds.contains($0.operationId)
        }) else { return }
        offlineSyncRequested = true
    }

    /// Bind an offline start before replaying anything that references its execution id.
    ///
    /// Returns false when the server definitively refused the start and its recovery policy has
    /// already been applied, so the pass must stop. The start remains a preserved conflict entry.
    private func replayPendingStart(
        session: IOSSession,
        blockedWorkoutIDs: Set<String>
    ) async throws -> Bool {
        guard let host else {
            assertionFailure("OfflineDrainCoordinator must be wired to its host.")
            return false
        }
        let gatedWorkoutIDs = ManualRecoveryPolicy.gatedWorkoutIds(
            in: offline.pendingOperations
        )
        guard let queuedStart = offline.pendingOperations.first(where: {
            $0.kind == .start && $0.isReplayable
                && !blockedWorkoutIDs.contains($0.workoutId)
                && !gatedWorkoutIDs.contains($0.workoutId)
        }) else { return true }
        let claimed = try offline.claimForSend(queuedStart.operationId)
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
                preservedPairingDeviceId: host.drainHostPreservedCapturePairingID
            )
        } catch {
            if let api = error as? APIError,
               api.statusCode == 408 || api.statusCode == 429 {
                // A retryable refusal keeps the start pending with its status and code
                // recorded; it is never a conflict and never a manual-save offer.
                _ = try? offline.updateState(
                    operationId: start.operationId,
                    state: .pending,
                    error: message(for: error),
                    status: api.statusCode,
                    code: api.code
                )
                offline.refreshCaptureFromStore()
                scheduleOfflineRetry()
                throw error
            }
            if error is APIError, !OfflineReplayCoordinator.shouldQueueOffline(error) {
                await handleStartRejection(start, error: error, session: session)
                return false
            }
            throw error
        }
        let activeIDs = [
            host.drainHostActiveWorkout?.workoutId,
            offline.capture?.activeWorkout?.workoutId
        ].compactMap { $0 }
        if activeIDs.contains(where: { $0 != detail.workoutId }) {
            // The server accepted the old start, but the phone has moved on to another workout.
            // Settle the stale operation without replacing that newer view, plan, card or watch
            // state with a receipt for the superseded workout.
            _ = try offline.perform { capture in
                capture.operations.removeAll { $0.operationId == start.operationId }
            }
            return true
        }
        let catalogue = offline.capture?.cachedPlan?.loadCatalogue
        let live = detail.status == "in_progress"
        let updatedCapture = try offline.perform { capture in
            capture.operations.removeAll { $0.operationId == start.operationId }
            let projected = OfflineWorkoutProjection.applyingPending(
                capture.operations, to: detail
            )
            capture.activeWorkout = live ? projected : nil
            if let catalogue { capture.activeCatalogue = catalogue }
            capture.cachedPlan = nil
            capture.localSetMappings = nil
        }
        host.drainHostActiveWorkout = live ? updatedCapture.activeWorkout : nil
        if let catalogue { host.drainHostLoadCatalogue = catalogue }
        host.drainHostPlanExecutionID = nil
        host.drainHostPlanIsFromCache = false
        if case .issued = host.drainHostPrescriptionState { host.drainHostPrescriptionState = .idle }
        guard live, let workout = host.drainHostActiveWorkout else { return true }
        host.drainHostRecoveryIssue = nil
        host.drainHostHealthKitWorkoutNotice = nil
        WorkoutLiveActivityController.shared.startActive(
            source: .phone, workoutId: workout.workoutId
        )
        _ = watchPairing.pushStartedWorkout(workout)
        host.drainHostEnsureWorkoutCard()
        return true
    }

    /// Applies the start refusal policy to a queued start the server rejected.
    ///
    /// The refusal's status and code are persisted on the entry in every branch, so the
    /// conflict and any manual-save offer survive a relaunch. A definitive refusal that
    /// says the plan can no longer bind (issue #6) preserves the whole group as a gated
    /// conflict and derives the manual-save offer; its dependents stay pending and
    /// pristine until the athlete confirms or declines. A `plan_consumed` refusal naming
    /// this execution settles the start instead, and one naming no workout is verified
    /// against the execution read before anything is offered. Authentication and
    /// permission refusals keep the start pending. An unusable plan is retired and the
    /// local session cleared so a phantom workout is not shown.
    private func handleStartRejection(
        _ start: OfflineOperation,
        error: Error,
        session: IOSSession
    ) async {
        guard let host else {
            assertionFailure("OfflineDrainCoordinator must be wired to its host.")
            return
        }
        let reason = message(for: error)
        let api = error as? APIError
        guard case .start(let body) = start.body else { return }
        let executionId = body.executionId ?? start.workoutId
        let disposition = ManualRecoveryPolicy.disposition(
            for: error, executionId: executionId
        )
        switch disposition {
        case .authentication:
            // The start belongs to captured work, not a conflict: keep it pending for the
            // preserved replay after re-pairing and hand the credential failure to the app.
            _ = try? offline.updateState(
                operationId: start.operationId,
                state: .pending,
                error: api?.errorDescription ?? reason,
                status: api?.statusCode,
                code: api?.code
            )
            offline.refreshCaptureFromStore()
            offline.setSyncError(api?.errorDescription ?? reason)
            host.drainHostHandle(error)
            return
        case .keepPending, .notDefinitive:
            // A transient refusal (or a failure that was not a server answer) says nothing
            // about the plan: the start stays pending and no offer is derived.
            _ = try? offline.updateState(
                operationId: start.operationId,
                state: .pending,
                error: reason,
                status: api?.statusCode,
                code: api?.code
            )
            offline.refreshCaptureFromStore()
            offline.setSyncError(reason)
            return
        case .consumedByThisExecution:
            settleConsumedStart(start)
            host.drainHostPrescriptionState = .idle
            host.drainHostClearCachedPlan()
            await host.drainHostRefresh()
            scheduleOfflineDrain()
            return
        case .offer, .consumedByOtherWorkout, .consumedUnverified, .conflictNoOffer:
            break
        }
        // Preserve the plan's session type and date on the start before the refusal
        // retires the cached plan and active workout they came from, so the manual-save
        // request and summary still carry them.
        let cachedPlan = offline.capture?.cachedPlan.flatMap {
            $0.issuedPlanId == body.issuedPlanId ? $0 : nil
        }
        let activeWorkout = offline.capture?.activeWorkout.flatMap {
            $0.workoutId == start.workoutId ? $0 : nil
        }
        _ = try? offline.perform { capture in
            guard let index = capture.operations.firstIndex(where: {
                $0.operationId == start.operationId
            }) else { return }
            capture.operations[index].state = .conflict
            capture.operations[index].ackState = .conflict
            capture.operations[index].lastError = reason
            capture.operations[index].lastErrorStatus = api?.statusCode
            capture.operations[index].lastErrorCode = api?.code
            if disposition == .consumedByOtherWorkout {
                capture.operations[index].manualRecoveryVerified = true
            }
            capture.operations[index].manualRecoverySessionType =
                cachedPlan?.sessionType ?? activeWorkout?.sessionType
                ?? capture.operations[index].manualRecoverySessionType
            capture.operations[index].manualRecoveryForDate =
                cachedPlan?.forDate ?? activeWorkout?.forDate
                ?? capture.operations[index].manualRecoveryForDate
        }
        offline.refreshCaptureFromStore()
        if disposition == .consumedUnverified {
            // Verify now; an inconclusive read leaves the group gated and unverified for
            // the next drain pass to recheck, and offers nothing meanwhile.
            if await verifyConsumedStart(start, session: session) {
                host.drainHostPrescriptionState = .idle
                host.drainHostClearCachedPlan()
                await host.drainHostRefresh()
                scheduleOfflineDrain()
                return
            }
        }
        let code = api?.code ?? ""
        let planRefusal = disposition == .offer
            || disposition == .consumedByOtherWorkout
            || disposition == .consumedUnverified
        if planRefusal {
            host.drainHostPrescriptionState = .idle
            host.drainHostClearCachedPlan()
            refreshManualSaveOffer()
            if manualSaveOffer?.startOperationId == start.operationId {
                // The offer section explains the refusal and the choice; the duplicate
                // prescription-unavailable recovery section is suppressed for it.
                if case .prescriptionUnavailable = host.drainHostRecoveryIssue {
                    host.drainHostRecoveryIssue = nil
                }
            } else if code == "plan_not_bindable" {
                host.drainHostRecoveryIssue = .prescriptionUnavailable(
                    reason: "This plan has no execution id. Request a fresh workout."
                )
            } else {
                host.drainHostRecoveryIssue = .prescriptionUnavailable(
                    reason: "This prescription is no longer available. Refresh to load the current server state."
                )
            }
            // Refresh the authoritative plan area only for the refusals that can change
            // the server's current plan. The other eligible refusals already cleared the
            // local plan, and refreshing there could re-issue a plan the server still
            // reports ready after refusing to bind it.
            if code == "plan_consumed" || code == "plan_expired"
                || code == "plan_superseded" {
                await host.drainHostRefresh()
            }
            refreshManualSaveOffer()
            if manualSaveOffer?.startOperationId == start.operationId,
               case .prescriptionUnavailable = host.drainHostRecoveryIssue {
                host.drainHostRecoveryIssue = nil
            }
        } else if code == "workout_active" {
            host.drainHostPrescriptionState = .idle
            await host.drainHostRefresh()
        }
        if host.drainHostActiveWorkout?.workoutId == start.workoutId {
            _ = try? offline.setActiveWorkout(nil)
            host.drainHostActiveWorkout = nil
        }
        offline.setSyncError(reason)
        mutations.setMutationError(reason)
        refreshManualSaveOffer()
    }

    /// Settles a start the server says was consumed by this very execution: the workout
    /// exists, so the start entry goes and its dependents replay normally. No offer.
    private func settleConsumedStart(_ start: OfflineOperation) {
        _ = try? offline.perform { capture in
            capture.operations.removeAll { $0.operationId == start.operationId }
        }
        offline.refreshCaptureFromStore()
        refreshManualSaveOffer()
    }

    /// Verifies every unverified `plan_consumed` start against the execution read.
    private func verifyUnverifiedConsumedStarts(session: IOSSession) async {
        let unverified = offline.pendingOperations.filter {
            ManualRecoveryPolicy.isUnverifiedConsumedStart($0)
        }
        for start in unverified {
            _ = await verifyConsumedStart(start, session: session)
        }
    }

    /// Verifies one unverified `plan_consumed` start with `GET .../execution`.
    ///
    /// A 404 proves no workout holds this execution, so the group becomes eligible for
    /// the manual-save offer. A 200 proves the workout exists, so the start settles and
    /// its dependents replay. Anything else — transport, auth, 5xx, an unreadable body —
    /// offers nothing and leaves the start unverified for a later recheck. Returns true
    /// when the start settled.
    @discardableResult
    private func verifyConsumedStart(
        _ start: OfflineOperation,
        session: IOSSession
    ) async -> Bool {
        guard case .start(let body) = start.body else { return false }
        let executionId = body.executionId ?? start.workoutId
        do {
            _ = try await client.executionAnalytics(
                workoutId: executionId, session: session
            )
            settleConsumedStart(start)
            return true
        } catch let api as APIError where api.isNotFound {
            let stored = offline.pendingOperations.first(where: {
                $0.operationId == start.operationId
            }) ?? start
            _ = try? offline.updateState(
                operationId: start.operationId,
                state: .conflict,
                error: stored.lastError,
                status: stored.lastErrorStatus,
                code: stored.lastErrorCode,
                manualRecoveryVerified: true
            )
            offline.refreshCaptureFromStore()
            refreshManualSaveOffer()
            return false
        } catch {
            return false
        }
    }

    /// Confirms the manual save: atomically transforms the refused group into one pending
    /// manual-completion operation and schedules the drain.
    ///
    /// The transform is one capture write, so a termination cannot leave half the group
    /// beside the manual operation. The operation id is derived deterministically from
    /// the refused start, making it the idempotency key a retry replays. Nothing was sent
    /// before this confirmation; the drain sends the manual operation like any other, and
    /// a transient or authentication failure keeps it pending while a definitive refusal
    /// surfaces as a visible conflict with the ordinary retry and discard.
    @discardableResult
    func confirmManualSave() async -> Bool {
        guard let host else {
            assertionFailure("OfflineDrainCoordinator must be wired to its host.")
            return false
        }
        refreshManualSaveOffer()
        guard let offer = manualSaveOffer else { return false }
        let groupIds = Set(offer.groupOperationIds)
        do {
            _ = try offline.perform { capture in
                guard let start = capture.operations.first(where: {
                    $0.operationId == offer.startOperationId
                }), ManualRecoveryPolicy.isEligibleStart(start),
                      groupIds.isSubset(of: Set(capture.operations.map(\.operationId))),
                      !capture.operations.contains(where: {
                          $0.operationId == offer.manualOperationId
                      }) else {
                    throw OfflineCaptureStoreError.invalidOperation(
                        "This workout can no longer be saved as a manual workout."
                    )
                }
                let insertIndex = capture.operations.firstIndex(where: {
                    groupIds.contains($0.operationId)
                }) ?? capture.operations.count
                capture.operations.removeAll { groupIds.contains($0.operationId) }
                let manual = OfflineOperation(
                    operationId: offer.manualOperationId,
                    workoutId: offer.workoutId,
                    body: .manualCompletion(offer.request),
                    createdAt: Date(),
                    deviceId: host.drainHostSession?.deviceID ?? capture.pairingDeviceId,
                    deviceSeq: (capture.operations.compactMap(\.deviceSeq).max() ?? -1) + 1
                )
                capture.operations.insert(
                    manual, at: min(insertIndex, capture.operations.count)
                )
                if capture.activeWorkout?.workoutId == offer.workoutId {
                    capture.activeWorkout = nil
                    capture.removedServerSetIds = nil
                    capture.localSetMappings = nil
                }
                if capture.cachedPlan?.issuedPlanId == offer.request.issuedPlanId {
                    capture.cachedPlan = nil
                }
                if var changes = capture.localExecutionChanges {
                    changes.removeAll {
                        $0.localOperationId.map(groupIds.contains) ?? false
                    }
                    capture.localExecutionChanges = changes.isEmpty ? nil : changes
                }
            }
        } catch {
            mutations.setMutationError(message(for: error))
            return false
        }
        if host.drainHostActiveWorkout?.workoutId == offer.workoutId {
            host.drainHostActiveWorkout = nil
        }
        if case .prescriptionUnavailable = host.drainHostRecoveryIssue {
            host.drainHostRecoveryIssue = nil
        }
        offline.setSyncError(nil)
        mutations.setMutationError(nil)
        refreshManualSaveOffer()
        scheduleOfflineDrain()
        return true
    }

    /// Declines the manual save: discards exactly the refused group, in reverse ledger
    /// order through the ordinary per-operation discard. Other queued work is untouched;
    /// this is never the discard-all path.
    @discardableResult
    func declineManualSave() async -> Bool {
        guard let host else {
            assertionFailure("OfflineDrainCoordinator must be wired to its host.")
            return false
        }
        refreshManualSaveOffer()
        guard let offer = manualSaveOffer else { return false }
        // Discarding the workout as a whole takes its local snapshot with it; without
        // this the live-workout guard would refuse each operation in the group.
        if offline.capture?.activeWorkout?.workoutId == offer.workoutId {
            _ = try? offline.perform { capture in
                if capture.activeWorkout?.workoutId == offer.workoutId {
                    capture.activeWorkout = nil
                    capture.removedServerSetIds = nil
                    capture.localSetMappings = nil
                }
            }
        }
        if host.drainHostActiveWorkout?.workoutId == offer.workoutId {
            host.drainHostActiveWorkout = nil
        }
        var discardedAll = true
        for operationId in offer.groupOperationIds.reversed() {
            if !(await discardOfflineOperation(operationId)) {
                discardedAll = false
            }
        }
        if case .prescriptionUnavailable = host.drainHostRecoveryIssue {
            host.drainHostRecoveryIssue = nil
        }
        refreshManualSaveOffer()
        return discardedAll
    }

    /// Settle the published offline flags after a replay pass that made no terminal move.
    private func finishOfflineSync() {
        offline.refreshCaptureFromStore()
        offline.adoptCurrentCaptureOwnerIfSettled(session: host?.drainHostSession)
        if !offline.hasPendingCapture {
            offlineRetryAttempt = 0
            offlineRetryTask?.cancel()
            offline.setOffline(false)
            offline.setSyncError(nil)
            return
        }
        let unresolved = offline.pendingOperations.filter {
            $0.state == .conflict || $0.state == .failed || $0.state == .expired
        }
        guard unresolved.isEmpty else {
            if offline.syncError == nil {
                offline.setSyncError(unresolved.compactMap(\.lastError).first)
            }
            offline.setOffline(true)
            return
        }
        if offline.syncError == nil {
            offline.setOffline(false)
        }
    }

    /// Release the single-flight replay flag; the drain loop decides whether another pass runs.
    private func finishOfflineSyncPass() {
        offline.setSyncing(false)
    }

    /// Retry one preserved operation by returning it to pending and draining again.
    func retryOfflineOperation(_ operationId: String) async -> Bool {
        guard offline.pendingOperations.first(where: {
            $0.operationId == operationId
        })?.state != .expired else {
            mutations.setMutationError("Expired offline work cannot be replayed; reconcile or discard it.")
            return false
        }
        do {
            _ = try offline.updateState(
                operationId: operationId,
                state: .pending,
                error: nil
            )
            offline.setSyncError(nil)
            await syncOfflineCapture()
            return true
        } catch {
            mutations.setMutationError(message(for: error))
            return false
        }
    }

    /// Schedule the bounded retry backoff after a transient replay failure.
    func scheduleOfflineRetry() {
        guard offline.hasPendingCapture, offlineRetryAttempt < 4 else { return }
        let delay = [2, 5, 10, 30][offlineRetryAttempt]
        offlineRetryAttempt += 1
        offlineRetryTask?.cancel()
        offlineRetryTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay) * 1_000_000_000)
            guard !Task.isCancelled else { return }
            await self?.syncOfflineCapture()
        }
    }

    /// Discard one queued operation, unless it belongs to the live workout on this phone.
    func discardOfflineOperation(_ operationId: String) async -> Bool {
        guard let host else {
            assertionFailure("OfflineDrainCoordinator must be wired to its host.")
            return false
        }
        guard let operation = offline.pendingOperations.first(where: {
            $0.operationId == operationId
        }) else { return false }
        // A live workout's operations are not independent of it. Discarding one leaves the
        // workout on this phone without the work it needs to reach the server, which is how a
        // workout the server has never heard of survives and then 404s forever. Finish or
        // discard the workout as a whole instead.
        if let live = host.drainHostActiveWorkout?.workoutId, operation.workoutId == live {
            // A plan change is independent of the workout's data and can be undone on its own.
            if case .executionChange = operation.body {
                // falls through to the normal removal below
            } else {
                offline.setSyncError("This belongs to the workout on this phone. Finish the workout, or discard the workout as a whole.")
                return false
            }
        }
        do {
            var updated = host.drainHostActiveWorkout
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
                host.drainHostRemoveLocalExecutionChange(operationId: operationId)
            }
            _ = try offline.remove(operationId)
            if let updated {
                _ = try offline.setActiveWorkout(updated)
                host.drainHostActiveWorkout = updated
            } else {
                _ = try offline.loadFromStore()
            }
            offline.clearSyncStatusIfQueueEmpty()
            return true
        } catch {
            mutations.setMutationError(message(for: error))
            return false
        }
    }

    /// The localized message for a drain failure.
    private func message(for error: Error) -> String {
        if let localized = error as? LocalizedError,
           let description = localized.errorDescription {
            return description
        }
        return error.localizedDescription
    }
}
