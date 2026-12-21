import Combine
import Foundation
import StrengthCore

/// AppModel-owned state and actions the pending-mutation coordinator drives (#29).
@MainActor
protocol PendingMutationCoordinatorHosting: AnyObject {
    /// The active workout owned by `AppModel`.
    var pendingHostActiveWorkout: WorkoutDetail? { get set }
    /// The global save lock owned by `AppModel`; its `didSet` drain trigger stays there.
    var pendingHostIsSaving: Bool { get }
    /// The execution view owned by `AppModel`; replayed plan changes publish here.
    var pendingHostExecutionView: ExecutionView? { get set }
    /// Whether the next authoritative read keeps an in-progress workout.
    var pendingHostWorkoutRefreshGrace: Bool { get set }
    /// The live session that scopes the journal and requests.
    var pendingHostSession: IOSSession? { get }
    /// Device identity written on queued phone operations.
    var pendingHostCaptureDeviceID: String? { get }
    /// The workout id that can still accept late watch work.
    var pendingHostLateSessionWorkoutId: String? { get }

    /// Apply one session reducer event through the AppModel state adapter.
    @discardableResult func pendingHostApply(_ event: SessionEvent) -> [SessionEffect]
    /// Re-read the authoritative server state after replaying a journal entry.
    func pendingHostRefresh() async
    /// Reconcile the plan preview after replaying a prescription request.
    func pendingHostReconcilePlanState() async
    /// Refresh the execution view after removing rejected local plan changes.
    func pendingHostRefreshExecutionView(workoutId: String) async
    /// Push the current execution view to the watch; returns whether the push succeeded.
    @discardableResult func pendingHostPushExecutionToWatch() -> Bool
    /// Ask `AppModel` to schedule the serialized offline drain.
    func pendingHostScheduleOfflineDrain()
    /// Persist optimistic execution-change rows through `AppModel`.
    func pendingHostPersistLocalExecutionChanges(_ changes: [ExecutionChange])
    /// Mark one optimistic execution-change row rejected.
    func pendingHostMarkLocalExecutionChange(operationId: String, state: String)
    /// Remove one optimistic execution-change row.
    func pendingHostRemoveLocalExecutionChange(operationId: String)
}

/// The local outcome of saving an exercise setup note.
enum ExerciseNoteSaveOutcome: Equatable {
    case saved
    case queued
    case failed(String)
}

/// Pending-mutation journal, local-first queue and recovery coordinator (A1c #29); `AppModel`
/// remains the facade and state host, and views rendering this state observe it directly.
@MainActor
final class PendingMutationCoordinator: ObservableObject {
    /// The latest mutation failure shown on Today and the workout screens.
    @Published private(set) var mutationError: String?
    /// Whether the last failure may have reached the server, so the next write waits for it.
    @Published private(set) var mutationFailureAmbiguous = false
    /// Journaled writes waiting for replay, in creation order.
    @Published private(set) var pendingMutations: [PendingMutation] = []
    /// A rejected execution change that must stay visible until the athlete dismisses it.
    @Published private(set) var executionChangeRejection: ExecutionChangeRejection?
    /// The latest journal replay message shown beside the pending work.
    @Published private(set) var recoveryMessage: String?
    /// Whether the journal replay loop is running.
    @Published private(set) var isRecovering = false
    /// Setup notes by exercise, including saves still waiting in the mutation journal.
    @Published private(set) var exerciseNotes: [String: String] = [:]
    private let client: IOSAPIClient
    private let pairedStore: PairedStore
    private let offline: OfflineCaptureCoordinator
    private let watchPairing: WatchPairingCoordinator
    private let referenceCache: ExerciseReferenceCache
    private let noteCache: ExerciseNoteCache
    /// AppModel-owned state and action hooks.
    weak var host: (any PendingMutationCoordinatorHosting)?
    private var mutationRetryTask: Task<Void, Never>?
    private var mutationRetryAttempt = 0
    /// Creates the coordinator; `host` is wired by `AppModel` after initialization (tests pass a fake).
    init(
        client: IOSAPIClient,
        pairedStore: PairedStore,
        offline: OfflineCaptureCoordinator,
        watchPairing: WatchPairingCoordinator,
        referenceCache: ExerciseReferenceCache? = nil,
        host: (any PendingMutationCoordinatorHosting)? = nil
    ) {
        let resolvedReferenceCache = referenceCache ?? ExerciseReferenceCache()
        self.client = client
        self.pairedStore = pairedStore
        self.offline = offline
        self.watchPairing = watchPairing
        self.referenceCache = resolvedReferenceCache
        self.noteCache = ExerciseNoteCache(
            fileURL: resolvedReferenceCache.fileURL
                .deletingLastPathComponent()
                .appendingPathComponent("exercise-notes.json")
        )
        self.host = host
    }

    // MARK: Pending-mutation state for AppModel
    /// Sets the mutation error shown by the facade and views.
    func setMutationError(_ message: String?) { mutationError = message }
    /// Sets whether the last mutation failure may have reached the server.
    func setMutationFailureAmbiguous(_ value: Bool) { mutationFailureAmbiguous = value }
    /// Sets the journal replay message shown beside pending work.
    func setRecoveryMessage(_ message: String?) { recoveryMessage = message }
    /// Replaces the pending-journal mirror from a caller that already read the journal.
    func setPendingMutations(_ entries: [PendingMutation]) { pendingMutations = entries }
    /// Clears the mutation state after a credential wipe or pairing reset, preserving retry work.
    func resetMutationPresentationState() {
        mutationError = nil
        mutationFailureAmbiguous = false
        pendingMutations = []
        exerciseNotes = [:]
        recoveryMessage = nil
        isRecovering = false
    }
    /// Clears journal mirrors and retry work after an explicit discard of all offline capture.
    func resetAfterCaptureDiscard() {
        pendingMutations = []
        recoveryMessage = nil
        mutationError = nil
        resetMutationRetry()
    }
    /// Records that an execution change was refused and must remain visible.
    func rejectExecutionChange(workoutID: String, message: String) {
        executionChangeRejection = ExecutionChangeRejection(workoutID: workoutID, message: message)
    }
    /// Clears a rejection that belongs to one workout after that change is accepted.
    func clearExecutionChangeRejection(forWorkoutID workoutID: String) {
        if executionChangeRejection?.workoutID == workoutID { executionChangeRejection = nil }
    }
    /// Clears the visible execution-change rejection.
    func dismissExecutionChangeRejection() { executionChangeRejection = nil }

    // MARK: Exercise setup notes

    /// The athlete's setup note for one exercise, or the empty string when it has none.
    func exerciseNote(for exerciseId: String) -> String {
        exerciseNotes[exerciseId] ?? ""
    }

    /// Reload notes from the cached reference bundle, then overlay unsynced journal saves.
    ///
    /// The bundle cache is written by the app's reference download; a pending journal entry is
    /// newer than that cache and must stay visible until its replay is acknowledged.
    func refreshExerciseNotes() {
        var notes: [String: String] = pairedStore.serverId.map {
            noteCache.load(serverId: $0)
        } ?? [:]
        if let serverId = pairedStore.serverId,
           let cached = referenceCache.load(serverId: serverId)?.bundle {
            for (exerciseId, entry) in cached.entries {
                if let note = entry.detail.note, !note.isEmpty {
                    notes[exerciseId] = note
                } else {
                    notes.removeValue(forKey: exerciseId)
                }
            }
        }
        if let session = host?.pendingHostSession {
            let decoder = JSONDecoder()
            for entry in client.pendingMutations(
                for: session, preservedServerId: pairedStore.serverId
            ) where entry.kind == .exerciseNote && entry.state == .pending {
                guard let exerciseId = entry.targetId,
                      let body = try? decoder.decode(
                        ExerciseNoteRequest.self, from: entry.bodyData
                      ) else { continue }
                let note = body.note.trimmingCharacters(in: .whitespacesAndNewlines)
                if note.isEmpty {
                    notes.removeValue(forKey: exerciseId)
                } else {
                    notes[exerciseId] = note
                }
            }
        }
        exerciseNotes = notes
    }

    /// Persist one exercise's setup note, journaling it when the server is unreachable.
    ///
    /// A transport failure, ambiguous 5xx or credential/permission refusal leaves the journal
    /// entry pending and the optimistic note visible. A definitive rejection reverts the local
    /// note and returns the server's message.
    func saveExerciseNote(
        exerciseId: String, note: String
    ) async -> ExerciseNoteSaveOutcome {
        guard let session = host?.pendingHostSession else {
            return .failed("Pair this phone with the server first.")
        }
        let trimmed = note.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.unicodeScalars.count <= 2000 else {
            return .failed("The note must be at most 2000 characters.")
        }
        let previous = exerciseNote(for: exerciseId)
        applyLocalExerciseNote(exerciseId: exerciseId, note: trimmed)
        do {
            let response = try await client.updateExerciseNote(
                exerciseId: exerciseId, note: trimmed, session: session
            )
            applyLocalExerciseNote(exerciseId: exerciseId, note: response.note)
            persistExerciseNoteToCache(exerciseId: exerciseId, note: response.note)
            refreshPendingMutations()
            return .saved
        } catch {
            let retainLocal = (error as? APIError).map { api in
                Self.isAmbiguous(api)
                    || api.isAuthenticationFailure
                    || api.isPermissionFailure
            } ?? false
            if retainLocal {
                refreshPendingMutations()
                scheduleMutationRetry()
                return .queued
            }
            applyLocalExerciseNote(exerciseId: exerciseId, note: previous)
            refreshPendingMutations()
            return .failed(message(for: error))
        }
    }

    /// Apply a note to the published map before or after the server answers.
    private func applyLocalExerciseNote(exerciseId: String, note: String) {
        let trimmed = note.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            exerciseNotes.removeValue(forKey: exerciseId)
        } else {
            exerciseNotes[exerciseId] = trimmed
        }
    }

    /// Persist an acknowledged note into the cached reference bundle entry.
    private func persistExerciseNoteToCache(exerciseId: String, note: String) {
        let trimmed = note.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let serverId = pairedStore.serverId else { return }
        var stored = noteCache.load(serverId: serverId)
        if trimmed.isEmpty {
            stored.removeValue(forKey: exerciseId)
        } else {
            stored[exerciseId] = trimmed
        }
        try? noteCache.save(serverId: serverId, notes: stored)
        guard let cached = referenceCache.load(serverId: serverId),
              let existing = cached.bundle.entries[exerciseId] else { return }
        var bundle = cached.bundle
        bundle.entries[exerciseId] = ReferenceBundleEntry(
            detail: existing.detail.withNote(trimmed),
            history: existing.history
        )
        try? referenceCache.save(bundle, fetchedAt: cached.fetchedAt)
    }

    // MARK: Durable pending operations
    /// Accepts any JSON object; the replayed upload's payload is not needed here.
    private struct JournalReplayAck: Decodable {}
    /// Replay the journaled mutations the server may not have received yet.
    /// Ambiguous failures keep the entry for retry; definitive rejections stay visible.
    func recoverPendingMutations() async {
        guard let host, let session = host.pendingHostSession,
              !isRecovering, !host.pendingHostIsSaving else { return }
        guard !offline.isQuarantined else {
            recoveryMessage = "Saved offline work belongs to a different server. Pair that server or discard it."
            return
        }
        let entries = client.pendingMutations(
            for: session, preservedServerId: pairedStore.serverId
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
            // Recorded-activity sync is cursor-driven and each upload is idempotent on the
            // HealthKit UUID. A legacy journal entry cannot add safety, and keeping it would
            // consume a bounded journal slot; the next sync re-sends from the saved cursor.
            if entry.kind == .healthkitActivity {
                client.discard(entry)
                continue
            }
            // A queued HealthKit import is superseded: its body may be stale and block writes.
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
        await host.pendingHostRefresh()
        // The deferred refresh reads the journal again to decide whether a retry is still owed.
        let remaining = client.pendingMutations(
            for: session, preservedServerId: pairedStore.serverId
        )
        pendingMutations = remaining
        if remaining.contains(where: { $0.state == .pending }) {
            scheduleMutationRetry()
        } else {
            resetMutationRetry()
        }
        refreshExerciseNotes()
        // Retry the watch nudge once the authoritative read has restored the workout.
        if pendingWatchPush {
            _ = host.pendingHostPushExecutionToWatch()
        }
    }
    /// Replay one journal entry; returns the new watch-push state when it changes.
    private func replayMutation(
        _ entry: PendingMutation, session: IOSSession
    ) async throws -> Bool? {
        guard let host else {
            assertionFailure("PendingMutationCoordinator must be wired to its host.")
            return nil
        }
        switch entry.kind {
        case .healthkitBodyweight:
            let _: HealthKitBodyweightUploadResult = try await client.replay(
                entry, session: session, preservedServerId: pairedStore.serverId
            )
            return nil
        case .explain:
            let _: EmptyResponse = try await client.replay(entry, session: session, preservedServerId: pairedStore.serverId)
            return nil
        case .prescription:
            // Decode only the shared acknowledgement; the authoritative read decides the plan.
            let ack: PlanAckEnvelope = try await client.replay(entry, session: session, preservedServerId: pairedStore.serverId)
            _ = ack
            await host.pendingHostReconcilePlanState()
            return nil
        case .startWorkout, .addSet, .removeSet, .updateSet, .rateForm:
            let updated: WorkoutDetail = try await client.replay(
                entry, session: session, preservedServerId: pairedStore.serverId
            )
            host.pendingHostActiveWorkout = updated
            if entry.kind == .addSet, updated.attributionDropped != nil {
                mutationError = "The set was saved as extra work: the plan slot it named no longer matches."
            }
            host.pendingHostWorkoutRefreshGrace = true
            // A replayed set reached the server now, so the watch must see it now.
            return !host.pendingHostPushExecutionToWatch()
        case .executionChange:
            let response: ExecutionChangeResponse = try await client.replay(
                entry, session: session, preservedServerId: pairedStore.serverId
            )
            host.pendingHostExecutionView = response.execution
            host.pendingHostRemoveLocalExecutionChange(operationId: entry.operationId)
            clearExecutionChangeRejection(forWorkoutID: entry.targetId ?? "")
            // A replayed change has not been sent to the watch yet: the direct path pushes
            // after the server accepts it, but recovery bypassed that path.
            return !host.pendingHostPushExecutionToWatch()
        case .completeWorkout, .abandonWorkout:
            host.pendingHostActiveWorkout = try await client.replay(
                entry, session: session, preservedServerId: pairedStore.serverId
            )
            host.pendingHostWorkoutRefreshGrace = false
            return nil
        case .manualRecovery, .reconciliation:
            let _: JournalReplayAck = try await client.replay(entry, session: session, preservedServerId: pairedStore.serverId)
            return nil
        case .illness:
            // Decode the acknowledgement; the authoritative read refreshes the episode.
            let _: IllnessResponse = try await client.replay(entry, session: session, preservedServerId: pairedStore.serverId)
            return nil
        case .exerciseNote:
            // The note is display state, not a workout snapshot. Keep the optimistic local
            // note and persist the acknowledged value into the cached reference bundle.
            let response: ExerciseNoteResponse = try await client.replay(
                entry, session: session, preservedServerId: pairedStore.serverId
            )
            applyLocalExerciseNote(
                exerciseId: response.exerciseId, note: response.note
            )
            persistExerciseNoteToCache(
                exerciseId: response.exerciseId, note: response.note
            )
            return nil
        case .executionEvents, .healthkitActivity:
            // Idempotent batch uploads; replay resolves the entry or removes a rejected batch.
            let _: JournalReplayAck = try await client.replay(entry, session: session, preservedServerId: pairedStore.serverId)
            return nil
        }
    }
    /// Map one replay failure to the recovery message and whether the loop must stop.
    private func mutationFailureOutcome(
        _ api: APIError, entry: PendingMutation
    ) -> (message: String?, stop: Bool) {
        if api.isAuthenticationFailure {
            // The journal entry stays pending for the preserved replay after re-pairing.
            // Stop this pass: every later entry would fail against the same dead credential.
            return (api.errorDescription, true)
        }
        if entry.kind == .executionChange,
           !Self.isAmbiguous(api),
           !api.isAuthenticationFailure {
            host?.pendingHostMarkLocalExecutionChange(
                operationId: entry.operationId, state: "rejected"
            )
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
    /// Retry every pending journal entry now.
    func retryPendingMutations() async {
        await recoverPendingMutations()
        if !pendingMutations.contains(where: { $0.state == .pending }) {
            host?.pendingHostScheduleOfflineDrain()
        }
    }
    /// Discard every pending journal entry and its optimistic execution-change rows.
    func discardPendingMutations() {
        guard let session = host?.pendingHostSession else { return }
        let discarded = Set(pendingMutations.map(\.operationId))
        client.discardAll(for: session)
        client.discardAllPreserved(serverId: nil)
        pendingMutations = []
        discardLocalExecutionChanges(for: discarded)
        refreshExerciseNotes()
        resetMutationRetry()
        recoveryMessage = nil
        mutationError = nil
        mutationFailureAmbiguous = false
        host?.pendingHostScheduleOfflineDrain()
    }
    /// Drops one queued plan change without touching the other pending operations.
    func discardPendingMutation(_ entry: PendingMutation) {
        client.discard(entry)
        discardLocalExecutionChanges(for: [entry.operationId])
        refreshPendingMutations()
        refreshExerciseNotes()
        host?.pendingHostScheduleOfflineDrain()
    }
    /// Removes every optimistic change the server refused and restores its execution view.
    func discardRejectedExecutionChanges() async {
        let changes = offline.capture?.localExecutionChanges ?? []
        let kept = changes.filter { $0.localState != "rejected" }
        guard kept.count != changes.count else {
            executionChangeRejection = nil
            return
        }
        host?.pendingHostPersistLocalExecutionChanges(kept)
        executionChangeRejection = nil
        if let workoutID = host?.pendingHostActiveWorkout?.workoutId {
            await host?.pendingHostRefreshExecutionView(workoutId: workoutID)
        }
    }
    /// Removes the optimistic execution rows owned by journal entries just discarded.
    private func discardLocalExecutionChanges(for operationIds: Set<String>) {
        let changes = offline.capture?.localExecutionChanges ?? []
        let kept = changes.filter { change in
            guard let id = change.localOperationId else { return true }
            return !operationIds.contains(id)
        }
        guard kept.count != changes.count else { return }
        host?.pendingHostPersistLocalExecutionChanges(kept)
        if let workoutID = host?.pendingHostActiveWorkout?.workoutId {
            clearExecutionChangeRejection(forWorkoutID: workoutID)
        }
    }
    /// Refresh the pending-journal mirror for the current session.
    func refreshPendingMutations() {
        guard let session = host?.pendingHostSession else {
            pendingMutations = []
            return
        }
        pendingMutations = client.pendingMutations(
            for: session, preservedServerId: pairedStore.serverId
        )
    }

    // MARK: Retry, session reducer and offline hint
    /// Replays a journaled write after a lost response with bounded backoff.
    func scheduleMutationRetry() {
        guard pendingMutations.contains(where: { $0.state == .pending }),
              mutationRetryAttempt < 4 else { return }
        let delay = [2, 5, 10, 30][mutationRetryAttempt]
        mutationRetryAttempt += 1
        mutationRetryTask?.cancel()
        mutationRetryTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay) * 1_000_000_000)
            guard !Task.isCancelled else { return }
            await self?.recoverPendingMutations()
            guard let self else { return }
            if !self.pendingMutations.contains(where: { $0.state == .pending }) {
                self.host?.pendingHostScheduleOfflineDrain()
            }
        }
    }
    /// Resets the journal retry backoff and cancels its pending task.
    func resetMutationRetry() {
        mutationRetryAttempt = 0
        mutationRetryTask?.cancel()
        mutationRetryTask = nil
    }
    /// A transport, decoding or 5xx failure may have reached the server; a 4xx is definitive.
    static func isAmbiguous(_ error: Error) -> Bool {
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
    /// The current timestamp with fractional seconds for request bodies and local rows.
    func nowISO() -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: Date())
    }
    /// Whether offline recovery state blocks recording new offline work.
    func offlineRecoveryBlocksWrites() -> Bool {
        if offline.recoveryConflict != nil {
            mutationError = "Resolve the offline recovery conflict before adding offline work."
            return true
        }
        if offline.isQuarantined {
            mutationError = "Saved offline work belongs to a different server. Pair that server or discard it before recording new work."
            return true
        }
        guard offline.recoveryError != nil else { return false }
        mutationError = "Offline recovery data could not be read. Retry recovery or discard the local capture before adding offline work."
        return true
    }
    /// Remember a session this phone finished, so late work can still be accepted for it.
    func rememberCompletedWorkout(_ workoutId: String) {
        _ = try? offline.perform { capture in
            capture.lastCompletedWorkoutId = workoutId
        }
        offline.refreshCaptureFromStore()
    }

    // MARK: Local-first queue entry points
    /// The server id a watch-logged set was committed as, if the phone recorded it.
    func serverSetId(forLocalSetId localSetId: Int, deviceId: String?) -> Int? {
        if let mapped = offline.capture?.localSetMappings?[String(localSetId)] {
            return mapped
        }
        guard let deviceId else { return nil }
        return watchPairing.localSetMap.serverSetId(
            deviceId: deviceId, localSetId: String(localSetId)
        )
    }
    /// Hold a set for a session this phone already finished (review Finding 1).
    func queueLateAddSet(
        _ body: AddSetRequest,
        idempotencyKey: String,
        workoutId: String
    ) -> Bool {
        guard let host, host.pendingHostLateSessionWorkoutId == workoutId else { return false }
        do {
            let operation = OfflineOperation(
                operationId: idempotencyKey,
                workoutId: workoutId,
                body: .addSet(body),
                createdAt: Date(),
                localSetId: try offline.nextLocalSetId(),
                deviceId: host.pendingHostCaptureDeviceID
            )
            return recordLateOperation(operation, host: host)
        } catch {
            _ = host.pendingHostApply(.operationFailed(message: message(for: error), ambiguous: false))
            return false
        }
    }
    /// Hold a form rating for a session this phone already finished (review Finding 1).
    func queueLateForm(
        _ body: FormRatingRequest,
        idempotencyKey: String,
        workoutId: String
    ) -> Bool {
        guard let host, host.pendingHostLateSessionWorkoutId == workoutId else { return false }
        let operation = OfflineOperation(
            operationId: idempotencyKey,
            workoutId: workoutId,
            body: .rateForm(body),
            createdAt: Date(),
            deviceId: host.pendingHostCaptureDeviceID
        )
        return recordLateOperation(operation, host: host)
    }
    /// Record one late (post-finish) operation and mark the outbox offline on success.
    private func recordLateOperation(
        _ operation: OfflineOperation,
        host: any PendingMutationCoordinatorHosting
    ) -> Bool {
        do {
            _ = try offline.record(operation)
            offline.setOffline(true)
            return true
        } catch {
            _ = host.pendingHostApply(.operationFailed(message: message(for: error), ambiguous: false))
            return false
        }
    }
    /// Correct a set that is still waiting in the offline queue.
    func correctPendingSet(localSetId: Int, body: UpdateSetRequest) -> Bool {
        guard let host, let workout = host.pendingHostActiveWorkout else { return false }
        // Never rewrite an add that may already have reached the server. Its idempotency key is
        // tied to the body that was sent; a correction is a new operation against the server set
        // id once the add resolves. A rewrite during a replay is refused for the same reason.
        guard !offline.isSyncing else {
            mutationError = "The queue is syncing. Correct the set again in a moment."
            return false
        }
        guard let queued = offline.pendingOperations.first(where: {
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
        return queueMutation(mutation, workout: workout, host: host, marksOffline: false)
    }
    /// Queue one set locally with a stable id so the UI can show it before the server has it.
    func queueAddSet(
        _ body: AddSetRequest,
        idempotencyKey: String,
        workout: WorkoutDetail
    ) -> Bool {
        guard let host, queueAllowed() else { return false }
        let mutation = OfflineMutation(
            operationId: idempotencyKey,
            workoutId: workout.workoutId,
            body: .addSet(body),
            deviceId: host.pendingHostCaptureDeviceID,
            planWatermark: host.pendingHostExecutionView?.watermark
        )
        return queueMutation(mutation, workout: workout, host: host, marksOffline: true)
    }
    /// Queue one form rating locally with a stable id.
    func queueForm(
        _ body: FormRatingRequest,
        idempotencyKey: String,
        workout: WorkoutDetail
    ) -> Bool {
        guard let host, queueAllowed() else { return false }
        let mutation = OfflineMutation(
            operationId: idempotencyKey,
            workoutId: workout.workoutId,
            body: .rateForm(body),
            deviceId: host.pendingHostCaptureDeviceID,
            planWatermark: host.pendingHostExecutionView?.watermark
        )
        return queueMutation(mutation, workout: workout, host: host, marksOffline: true)
    }
    /// Queue one finish locally and report whether it is now durable.
    func queueFinish(
        _ body: CompleteWorkoutRequest,
        idempotencyKey: String,
        workout: WorkoutDetail
    ) -> Bool {
        guard let host, queueAllowed() else { return false }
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
            deviceId: host.pendingHostCaptureDeviceID,
            planWatermark: host.pendingHostExecutionView?.watermark
        )
        return queueMutation(mutation, workout: workout, host: host, marksOffline: true)
    }

    // MARK: Helpers
    /// Whether a new phone mutation may be queued alongside the current capture.
    private func queueAllowed() -> Bool {
        guard !offlineRecoveryBlocksWrites() else { return false }
        guard !offline.finishPending else {
            mutationError = "This workout is already queued for finish."
            return false
        }
        return true
    }
    /// Records one phone mutation, applies its optimistic state and schedules the drain.
    private func queueMutation(
        _ mutation: OfflineMutation,
        workout: WorkoutDetail,
        host: any PendingMutationCoordinatorHosting,
        marksOffline: Bool
    ) -> Bool {
        do {
            let capture = try offline.recordMutation(mutation)
            _ = host.pendingHostApply(.operationQueued(capture.activeWorkout ?? workout))
            if marksOffline { offline.setOffline(true) }
            host.pendingHostScheduleOfflineDrain()
            return true
        } catch {
            _ = host.pendingHostApply(.operationFailed(message: message(for: error), ambiguous: false))
            return false
        }
    }
    /// The localized message for a store or API failure.
    private func message(for error: Error) -> String {
        if let localized = error as? LocalizedError,
           let description = localized.errorDescription {
            return description
        }
        return error.localizedDescription
    }
}
