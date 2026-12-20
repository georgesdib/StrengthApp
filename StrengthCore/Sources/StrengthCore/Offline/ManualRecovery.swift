import Foundation

/// Manual-workout recovery for a definitively refused offline start (umbrella issue #6).
///
/// When the server definitively refuses to bind an offline start because its issued plan can
/// no longer be started (expired, superseded, missing, not executable or not bindable, or
/// consumed by a different workout), the captured work is not lost and is not silently
/// attached to another workout either. The phone offers to save the captured group as a
/// manual workout through `POST api/ios/v1/workouts/manual-recovery`, or to discard exactly
/// that group. Nothing is sent until the athlete confirms the save.
///
/// This file is the pure half: the wire models, the refusal classification, the offer
/// derivation from a capture, and the builder that folds a queued group into one request.
/// The drain coordinator owns the state transitions; the Today view renders the summary.

// MARK: - Wire models

/// One performed set inside a manual-recovery request.
///
/// The shape mirrors ``AddSetRequest`` plus the provenance the server needs to audit where
/// the set came from: the capturing device and the queued operation that authored it.
public struct ManualRecoverySet: Codable, Equatable, Sendable {
    /// The exercise performed.
    public let exerciseId: String
    /// The load in kilograms; nil for bodyweight work.
    public let loadKg: Double?
    /// The reps performed.
    public let reps: Int
    /// Reps in reserve, when recorded.
    public let rir: Int?
    /// Mean concentric velocity in metres per second, when recorded.
    public let velocityMps: Double?
    /// The set's index within its exercise, as captured.
    public let setIndex: Int
    /// When the set was performed (ISO-8601), when captured.
    public let performedAt: String?
    /// The device that captured the set: the add-set body's origin, else the operation's
    /// device. Nil only when neither was recorded.
    public let originDeviceId: String?
    /// The queued operation that authored this set, for audit.
    public let sourceOperationId: String?
    /// Per-rep velocities, when captured.
    public let repVelocities: [RepVelocity]?
    /// The frozen plan slot this set was attributed to, when it named one.
    public let planItemIndex: Int?
    /// The frozen plan slot this set replaced, for an annotated substitution.
    public let substitutesPlanItemIndex: Int?

    /// Creates one manual-recovery set.
    public init(
        exerciseId: String,
        loadKg: Double?,
        reps: Int,
        rir: Int?,
        velocityMps: Double?,
        setIndex: Int,
        performedAt: String? = nil,
        originDeviceId: String? = nil,
        sourceOperationId: String? = nil,
        repVelocities: [RepVelocity]? = nil,
        planItemIndex: Int? = nil,
        substitutesPlanItemIndex: Int? = nil
    ) {
        self.exerciseId = exerciseId
        self.loadKg = loadKg
        self.reps = reps
        self.rir = rir
        self.velocityMps = velocityMps
        self.setIndex = setIndex
        self.performedAt = performedAt
        self.originDeviceId = originDeviceId
        self.sourceOperationId = sourceOperationId
        self.repVelocities = repVelocities
        self.planItemIndex = planItemIndex
        self.substitutesPlanItemIndex = substitutesPlanItemIndex
    }
}

/// One form rating inside a manual-recovery request, with its capture provenance.
///
/// Every queued rating is sent, including ones a later rating for the same exercise
/// superseded; the summary shows only the latest per exercise.
public struct ManualRecoveryFormRating: Codable, Equatable, Sendable {
    /// The exercise rated.
    public let exerciseId: String
    /// The form-quality rating.
    public let rating: Int
    /// The athlete's note, when recorded.
    public let note: String?
    /// The device that captured the rating, when known.
    public let originDeviceId: String?
    /// The queued operation that authored this rating, for audit.
    public let sourceOperationId: String?

    /// Creates one manual-recovery form rating.
    public init(
        exerciseId: String,
        rating: Int,
        note: String? = nil,
        originDeviceId: String? = nil,
        sourceOperationId: String? = nil
    ) {
        self.exerciseId = exerciseId
        self.rating = rating
        self.note = note
        self.originDeviceId = originDeviceId
        self.sourceOperationId = sourceOperationId
    }
}

/// One queued execution change carried into a manual-recovery request as audit.
///
/// The change itself is never applied to a manual workout — there is no bound plan to
/// change — but the server records that the athlete made it, with the operation that
/// authored it. The fields mirror ``ExecutionChangeRequest``.
public struct ManualRecoveryExecutionChange: Codable, Equatable, Sendable {
    /// The change event's own identity.
    public let eventId: String
    /// The change kind, as captured (for example `substitution`).
    public let change: String
    /// The plan slot the change targeted, when it named one.
    public let planItemIndex: Int?
    /// The slot the change was inserted after, for an addition.
    public let afterItemIndex: Int?
    /// The exercise the change named.
    public let exerciseId: String
    /// The low end of the changed rep range, when recorded.
    public let repsLow: Int?
    /// The high end of the changed rep range, when recorded.
    public let repsHigh: Int?
    /// The changed RIR target, when recorded.
    public let rirTarget: Int?
    /// The client-applied load from the shipped catalogue, when recorded.
    public let prefillLoadKg: Double?
    /// The catalogue snapshot the prefill came from, when recorded.
    public let prefillCatalogueVersion: String?
    /// When the prefill snapshot was taken, when recorded.
    public let prefillAsOf: String?
    /// The device that captured the change, when known.
    public let originDeviceId: String?
    /// The queued operation that authored this change, for audit.
    public let sourceOperationId: String?

    /// Creates one audited execution change from its queued request body.
    public init(
        body: ExecutionChangeRequest,
        originDeviceId: String? = nil,
        sourceOperationId: String? = nil
    ) {
        self.eventId = body.eventId
        self.change = body.change
        self.planItemIndex = body.planItemIndex
        self.afterItemIndex = body.afterItemIndex
        self.exerciseId = body.exerciseId
        self.repsLow = body.repsLow
        self.repsHigh = body.repsHigh
        self.rirTarget = body.rirTarget
        self.prefillLoadKg = body.prefillLoadKg
        self.prefillCatalogueVersion = body.prefillCatalogueVersion
        self.prefillAsOf = body.prefillAsOf
        self.originDeviceId = originDeviceId
        self.sourceOperationId = sourceOperationId
    }
}

/// The body of `POST api/ios/v1/workouts/manual-recovery`.
///
/// Snake-case on the wire through the client's encoder. The finish fields come from the
/// group's queued finish when one exists; without a finish, `endedAt` is derived from the
/// last captured activity and `notRecorded` defaults to true, because no device recorded
/// the session's end. `sourceOperationIds` names every queued operation folded into the
/// request, including corrections that could not be applied to a set in the group, so the
/// server can audit the whole group the athlete confirmed.
public struct ManualRecoveryRequest: Codable, Equatable, Sendable {
    /// The issued plan whose start was refused.
    public let issuedPlanId: String
    /// The execution identity the refused start tried to bind.
    public let executionId: String
    /// The server error code that refused the start.
    public let refusalCode: String
    /// When the workout started (ISO-8601), as captured.
    public let startedAt: String
    /// When the workout ended (ISO-8601): the finish's end, or the last captured activity.
    public let endedAt: String
    /// The session type, from the cached plan or active workout when still present.
    public let sessionType: String?
    /// The plan's date, from the cached plan or active workout when still present.
    public let forDate: String?
    /// The session duration in minutes, from the finish when it recorded one.
    public let durationMin: Double?
    /// The session RPE, from the finish when it recorded one.
    public let sessionRpe: Double?
    /// True when no device recorded the session end to end.
    public let notRecorded: Bool
    /// The finish notes, when recorded.
    public let notes: String?
    /// The finish productivity rating, when recorded.
    public let productivity: Int?
    /// Devices whose events had not arrived when the group was finished.
    public let pendingDevices: [String]?
    /// Every queued operation folded into this request, in ledger order.
    public let sourceOperationIds: [String]
    /// The performed sets, folded from the group's add, correction and removal operations.
    public let sets: [ManualRecoverySet]
    /// Every queued form rating, in ledger order.
    public let formRatings: [ManualRecoveryFormRating]
    /// The group's execution events, verbatim and in ledger order.
    public let executionEvents: [ExecutionEvent]
    /// The group's execution changes, as audit only.
    public let executionChanges: [ManualRecoveryExecutionChange]

    /// Creates one manual-recovery request.
    public init(
        issuedPlanId: String,
        executionId: String,
        refusalCode: String,
        startedAt: String,
        endedAt: String,
        sessionType: String? = nil,
        forDate: String? = nil,
        durationMin: Double? = nil,
        sessionRpe: Double? = nil,
        notRecorded: Bool,
        notes: String? = nil,
        productivity: Int? = nil,
        pendingDevices: [String]? = nil,
        sourceOperationIds: [String],
        sets: [ManualRecoverySet],
        formRatings: [ManualRecoveryFormRating],
        executionEvents: [ExecutionEvent],
        executionChanges: [ManualRecoveryExecutionChange]
    ) {
        self.issuedPlanId = issuedPlanId
        self.executionId = executionId
        self.refusalCode = refusalCode
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.sessionType = sessionType
        self.forDate = forDate
        self.durationMin = durationMin
        self.sessionRpe = sessionRpe
        self.notRecorded = notRecorded
        self.notes = notes
        self.productivity = productivity
        self.pendingDevices = pendingDevices
        self.sourceOperationIds = sourceOperationIds
        self.sets = sets
        self.formRatings = formRatings
        self.executionEvents = executionEvents
        self.executionChanges = executionChanges
    }
}

/// The server's answer to a manual-recovery save: the saved workout detail plus the
/// recovery provenance. Decoded tolerantly — the detail may sit at the top level or under
/// a `workout` key, and the provenance fields may be absent on an older server — because
/// the acknowledgement, not the exact envelope, is what settles the queued operation.
public struct ManualRecoveryResponse: Decodable, Sendable {
    /// The saved manual workout.
    public let workout: WorkoutDetail
    /// How the server recorded the recovery's provenance, when it reports one.
    public let provenance: JSONValue?
    /// What the workout was recovered from, when the server reports it.
    public let recoveredFrom: JSONValue?
    /// True when this execution had already been recovered and the stored workout was
    /// replayed instead of a second one being created.
    public let alreadyRecovered: Bool

    private enum CodingKeys: String, CodingKey {
        case workout
        case provenance
        case recoveredFrom
        case alreadyRecovered
    }

    /// Decodes the detail from either envelope shape and the provenance tolerantly.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if container.contains(.workout) {
            workout = try container.decode(WorkoutDetail.self, forKey: .workout)
        } else {
            workout = try WorkoutDetail(from: decoder)
        }
        provenance = (try? container.decodeIfPresent(JSONValue.self, forKey: .provenance)) ?? nil
        recoveredFrom = (try? container.decodeIfPresent(
            JSONValue.self, forKey: .recoveredFrom
        )) ?? nil
        alreadyRecovered = (try? container.decodeIfPresent(
            Bool.self, forKey: .alreadyRecovered
        )) ?? nil ?? false
    }
}

// MARK: - Refusal classification

/// What a refused start means for manual recovery.
///
/// Only a definitive refusal that says the issued plan itself can no longer be started may
/// offer a manual save. Authentication and permission refusals, transport and decoding
/// failures, 5xx, 408 and 429, and every other code never offer: authentication and
/// retryable refusals stay queued for their ordinary replay, and permission or other
/// definitive refusals stay visible conflicts instead of being reclassified on a guess.
public enum ManualRecoveryStartDisposition: Equatable, Sendable {
    /// The plan can never bind this start; offer the manual save.
    case offer
    /// `plan_consumed` by this very execution: the workout exists, so the start settles
    /// and its dependents replay normally. No offer.
    case consumedByThisExecution
    /// `plan_consumed` by a different workout; offer the manual save.
    case consumedByOtherWorkout
    /// `plan_consumed` without naming the consuming workout. The caller verifies with a
    /// `GET` of the execution: 404 offers, 200 settles, anything else offers nothing and
    /// is rechecked on a later drain.
    case consumedUnverified
    /// A transient refusal (408, 429): keep the start pending for a later retry.
    case keepPending
    /// Credential death; the ordinary authentication handling owns it.
    case authentication
    /// A definitive refusal that is not a manual-recovery case; preserve the conflict.
    case conflictNoOffer
    /// Not a server answer at all (transport, decoding, journal): stays queued.
    case notDefinitive
}

/// One definitive start refusal carried to the phone outbox when a watch handoff
/// envelope's start is refused (issue #6): the phone holds the start as a conflict with
/// this code and status and acknowledges held, so the watch's later operations join the
/// group on the phone and the manual-save offer appears on iOS.
public struct ManualRecoveryRefusal: Equatable, Sendable {
    /// The server error code that refused the start.
    public let code: String
    /// The HTTP status the server answered with.
    public let status: Int
    /// The server's message, shown with the conflict.
    public let message: String
    /// True when a `plan_consumed` refusal already proved the consuming workout is not
    /// this execution; false while verification is still owed.
    public let verified: Bool

    /// Creates one refusal record.
    public init(code: String, status: Int, message: String, verified: Bool) {
        self.code = code
        self.status = status
        self.message = message
        self.verified = verified
    }
}

/// The refusal codes that make a captured group eligible for a manual save, and the plain
/// reasons shown for them.
public enum ManualRecoveryPolicy {
    /// Codes that definitively say the issued plan can no longer be started.
    public static let eligibleCodes: Set<String> = [
        "plan_expired",
        "plan_superseded",
        "plan_not_found",
        "plan_not_executable",
        "plan_not_bindable",
    ]

    /// The consumed-plan code, eligible only once the consuming workout is known not to
    /// be this execution.
    public static let consumedCode = "plan_consumed"

    /// Classifies one start failure for manual recovery.
    ///
    /// - Parameters:
    ///   - error: The failure the start attempt met.
    ///   - executionId: The execution identity the start tried to bind, compared against
    ///     a `plan_consumed` refusal's `details.workout_id`.
    public static func disposition(
        for error: Error,
        executionId: String
    ) -> ManualRecoveryStartDisposition {
        guard let api = error as? APIError else { return .notDefinitive }
        if api.isAuthenticationFailure { return .authentication }
        if api.isPermissionFailure { return .conflictNoOffer }
        switch api {
        case .transport, .decoding, .journal, .invalidBaseURL, .invalidPairingCode,
             .invalidLabel:
            return .notDefinitive
        case .unauthorized:
            return .authentication
        case .forbidden:
            return .conflictNoOffer
        case .http(let status, _, _):
            return disposition(status: status, code: nil, details: [:], executionId: executionId)
        case .server(let status, let code, _, _, let details):
            return disposition(
                status: status, code: code, details: details, executionId: executionId
            )
        }
    }

    /// The status-and-code core of ``disposition(for:executionId:)``, shared with the
    /// watch-handoff path where the refusal arrives as status, code and details.
    public static func disposition(
        status: Int,
        code: String?,
        details: [String: JSONValue],
        executionId: String
    ) -> ManualRecoveryStartDisposition {
        if status == 401 { return .authentication }
        // A permission refusal is permanent: surface it as a conflict the athlete can act
        // on, never as a manual-save offer and never as an endless pending retry.
        if status == 403 { return .conflictNoOffer }
        if status == 408 || status == 429 { return .keepPending }
        // A 5xx, or anything outside the definitive 4xx range, says nothing about whether
        // the plan can still bind; it must never produce an offer.
        guard (400..<500).contains(status), let code else {
            return status >= 500 ? .notDefinitive : .conflictNoOffer
        }
        if eligibleCodes.contains(code) { return .offer }
        guard code == consumedCode else { return .conflictNoOffer }
        guard let consuming = details["workout_id"]?.stringValue else {
            return .consumedUnverified
        }
        return consuming == executionId ? .consumedByThisExecution : .consumedByOtherWorkout
    }

    /// Whether a stored conflicted start is eligible for the offer right now.
    ///
    /// A `plan_consumed` start is eligible only after verification proved the consuming
    /// workout is not this execution (`manualRecoveryVerified`); an unverified one gates
    /// its dependents but offers nothing yet.
    public static func isEligibleStart(_ operation: OfflineOperation) -> Bool {
        guard operation.kind == .start, operation.state == .conflict,
              let code = operation.lastErrorCode else { return false }
        if eligibleCodes.contains(code) { return true }
        return code == consumedCode && operation.manualRecoveryVerified == true
    }

    /// Whether a stored conflicted start is a `plan_consumed` refusal still awaiting its
    /// verification read.
    public static func isUnverifiedConsumedStart(_ operation: OfflineOperation) -> Bool {
        operation.kind == .start
            && operation.state == .conflict
            && operation.lastErrorCode == consumedCode
            && operation.manualRecoveryVerified != true
    }

    /// The workout ids whose dependent operations must not replay yet.
    ///
    /// A group with an eligible (or still-unverified consumed) conflicted start is gated:
    /// its dependents stay pending and pristine until the athlete confirms the manual
    /// save, declines it, or verification settles the start. A group holding an abandon is
    /// not gated — the athlete already chose to discard it, so the abandon drains and
    /// settles as usual. The manual-completion operation itself is never gated: by the
    /// time it exists the refused start is gone.
    public static func gatedWorkoutIds(in operations: [OfflineOperation]) -> Set<String> {
        var gated = Set<String>()
        for operation in operations
        where isEligibleStart(operation) || isUnverifiedConsumedStart(operation) {
            let group = operations.filter { $0.workoutId == operation.workoutId }
            if group.contains(where: { $0.kind == .abandon }) { continue }
            gated.insert(operation.workoutId)
        }
        return gated
    }

    /// Whether incoming watch work must be held into the outbox instead of relayed.
    ///
    /// Any pending work already forces FIFO holding; a gated manual-recovery group does
    /// too, so watch dependents join the group the offer summarises instead of relaying
    /// into a workout the server never bound and being refused on the wrist.
    public static func requiresHold(operations: [OfflineOperation]) -> Bool {
        operations.contains { $0.state == .pending }
            || !gatedWorkoutIds(in: operations).isEmpty
    }

    /// The plain-language reason a refusal code is shown with.
    public static func plainReason(forCode code: String) -> String {
        switch code {
        case "plan_expired":
            return "The plan for this workout had expired before it could be started on the server."
        case "plan_superseded":
            return "A newer plan replaced the plan for this workout before it could be started on the server."
        case "plan_not_found":
            return "The server no longer has the plan for this workout."
        case "plan_not_executable":
            return "The server says the plan for this workout cannot be started."
        case "plan_not_bindable":
            return "The plan for this workout has no execution id the server can bind."
        case consumedCode:
            return "The plan for this workout was already used by a different workout."
        default:
            return "The server refused to start this workout (\(code))."
        }
    }

    /// The deterministic operation id (and idempotency key) for one group's manual save,
    /// derived from the refused start's operation id so a confirm retried after a crash
    /// transforms into the same operation instead of a second save.
    public static func manualOperationId(forStartOperationId startOperationId: String) -> String {
        OperationID.derived("manual-recovery.\(startOperationId)")
    }
}

// MARK: - Summary

/// One exercise's folded sets, as the offer summary lists them.
public struct ManualSaveExerciseSummary: Equatable, Sendable, Identifiable {
    /// The exercise performed.
    public let exerciseId: String
    /// The humanised exercise name shown in the summary.
    public let displayName: String
    /// One line per folded set, in capture order.
    public let setLines: [String]

    /// The exercise identity, for list rendering.
    public var id: String { exerciseId }

    /// Creates one exercise summary.
    public init(exerciseId: String, displayName: String, setLines: [String]) {
        self.exerciseId = exerciseId
        self.displayName = displayName
        self.setLines = setLines
    }
}

/// What the athlete is being asked to save, in plain terms.
///
/// The summary is derived from the same fold as the request, so what is shown is what
/// confirming sends — including the warnings: no recorded finish, devices still pending,
/// corrections that could not be applied to a set in the group, and a group with no sets.
public struct ManualSaveSummary: Equatable, Sendable {
    /// The workout's date (`yyyy-MM-dd`), from the plan when present else the start.
    public let dateLabel: String?
    /// When the workout started, when the captured stamp parses.
    public let startedAt: Date?
    /// When the workout ended, or the last captured activity when no finish was recorded.
    public let endedAt: Date?
    /// The session duration in minutes: the finish's, else derived from start and end.
    public let durationMinutes: Double?
    /// True when the end was derived from captured activity rather than a recorded finish.
    public let endIsDerived: Bool
    /// The plain-language refusal reason.
    public let refusalReason: String
    /// The folded sets grouped by exercise, in first-capture order.
    public let exercises: [ManualSaveExerciseSummary]
    /// The latest form rating per exercise, as display lines.
    public let formLines: [String]
    /// The session RPE from the finish, when recorded.
    public let sessionRpe: Double?
    /// Where the work was captured: `iPhone`, `Apple Watch`, or both.
    public let originLabels: [String]
    /// The warnings the athlete should see before confirming.
    public let warnings: [String]
    /// How many sets the save carries.
    public let setCount: Int

    /// Creates one offer summary.
    public init(
        dateLabel: String?,
        startedAt: Date?,
        endedAt: Date?,
        durationMinutes: Double?,
        endIsDerived: Bool,
        refusalReason: String,
        exercises: [ManualSaveExerciseSummary],
        formLines: [String],
        sessionRpe: Double?,
        originLabels: [String],
        warnings: [String],
        setCount: Int
    ) {
        self.dateLabel = dateLabel
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.durationMinutes = durationMinutes
        self.endIsDerived = endIsDerived
        self.refusalReason = refusalReason
        self.exercises = exercises
        self.formLines = formLines
        self.sessionRpe = sessionRpe
        self.originLabels = originLabels
        self.warnings = warnings
        self.setCount = setCount
    }
}

/// One derived manual-save offer: the refused group, the request confirming would queue,
/// and the summary shown for it.
public struct ManualSaveOffer: Equatable, Sendable {
    /// The refused start operation at the head of the group.
    public let startOperationId: String
    /// The workout identity the group captured against.
    public let workoutId: String
    /// The execution identity the start tried to bind.
    public let executionId: String
    /// The refusal code persisted on the start.
    public let refusalCode: String
    /// The refusal's HTTP status, when known.
    public let refusalStatus: Int?
    /// Every operation in the group, in ledger order. Declining discards exactly these.
    public let groupOperationIds: [String]
    /// The request confirming queues as one manual-completion operation.
    public let request: ManualRecoveryRequest
    /// The plain-language summary of what confirming saves.
    public let summary: ManualSaveSummary

    /// The deterministic operation id confirming queues the manual save under.
    public var manualOperationId: String {
        ManualRecoveryPolicy.manualOperationId(forStartOperationId: startOperationId)
    }

    /// Creates one offer.
    public init(
        startOperationId: String,
        workoutId: String,
        executionId: String,
        refusalCode: String,
        refusalStatus: Int?,
        groupOperationIds: [String],
        request: ManualRecoveryRequest,
        summary: ManualSaveSummary
    ) {
        self.startOperationId = startOperationId
        self.workoutId = workoutId
        self.executionId = executionId
        self.refusalCode = refusalCode
        self.refusalStatus = refusalStatus
        self.groupOperationIds = groupOperationIds
        self.request = request
        self.summary = summary
    }
}

// MARK: - Builder

/// Derives the manual-save offer from a capture, folding the refused group in ledger order.
///
/// The fold is pure: the same capture always derives the same offer, so the Today section,
/// the confirm transform and the tests all read one definition of what would be saved.
public enum ManualSaveOfferBuilder {
    /// The offer for the first eligible refused group in the capture, or nil when there is
    /// none. No offer is derived for a quarantined capture (the work belongs to a
    /// different server) or a group holding an abandon (the athlete already discarded it).
    ///
    /// - Parameters:
    ///   - capture: The durable capture to derive from.
    ///   - quarantined: True when the capture belongs to a different server.
    ///   - phoneDeviceId: This phone's pairing device id, for origin labelling.
    ///   - watchDeviceId: The paired watch's device id, for origin labelling.
    public static func offer(
        in capture: OfflineCapture,
        quarantined: Bool,
        phoneDeviceId: String? = nil,
        watchDeviceId: String? = nil
    ) -> ManualSaveOffer? {
        guard !quarantined else { return nil }
        guard let start = capture.operations.first(where: {
            ManualRecoveryPolicy.isEligibleStart($0)
        }) else { return nil }
        let group = capture.operations.filter { $0.workoutId == start.workoutId }
        guard !group.contains(where: { $0.kind == .abandon }) else { return nil }
        return build(
            start: start,
            group: group,
            capture: capture,
            phoneDeviceId: phoneDeviceId,
            watchDeviceId: watchDeviceId
        )
    }

    /// Folds one refused group into its request and summary.
    ///
    /// Add-sets become the saved sets. A correction or removal that names a set in the
    /// group — by the add-set operation's local set id, or by a server set id the local
    /// mappings tie to a group add-set — folds into that set. One that names no group set
    /// cannot be applied: it is listed in the summary warnings and its operation id stays
    /// in the request's audit list. Form ratings are all sent; the summary shows the
    /// latest per exercise. Execution events travel verbatim; execution changes travel as
    /// audit. The finish supplies the end fields; without one the end is derived from the
    /// last captured activity and labelled as such.
    static func build(
        start: OfflineOperation,
        group: [OfflineOperation],
        capture: OfflineCapture,
        phoneDeviceId: String?,
        watchDeviceId: String?
    ) -> ManualSaveOffer? {
        guard case .start(let startBody) = start.body,
              let refusalCode = start.lastErrorCode else { return nil }
        let executionId = startBody.executionId ?? start.workoutId
        let startedAt = startBody.startedAt ?? ServerClock.encodedISO(start.createdAt)

        // Fold the sets. A group set is addressed by its add-set operation's local id and,
        // once the mappings know it, by the server id that local id was committed as.
        var folded: [(operationId: String, set: ManualRecoverySet)] = []
        var indexByLocalSetId: [Int: Int] = [:]
        var indexByServerSetId: [Int: Int] = [:]
        let mappings = capture.localSetMappings ?? [:]
        var unappliedCorrections: [String] = []
        var formRatings: [ManualRecoveryFormRating] = []
        var events: [ExecutionEvent] = []
        var changes: [ManualRecoveryExecutionChange] = []
        var finish: CompleteWorkoutRequest?
        var lastActivity = start.createdAt
        var originDeviceIds: [String] = []

        func noteOrigin(_ deviceId: String?) {
            guard let deviceId, !originDeviceIds.contains(deviceId) else { return }
            originDeviceIds.append(deviceId)
        }
        func foldedIndex(forSetId setId: Int) -> Int? {
            if setId < 0 { return indexByLocalSetId[setId] }
            return indexByServerSetId[setId]
        }

        for operation in group {
            lastActivity = max(lastActivity, operation.createdAt)
            switch operation.body {
            case .start:
                noteOrigin(operation.deviceId)
            case .addSet(let body):
                let origin = body.originDeviceId ?? operation.deviceId
                noteOrigin(origin)
                let set = ManualRecoverySet(
                    exerciseId: body.exerciseId,
                    loadKg: body.loadKg,
                    reps: body.reps,
                    rir: body.rir,
                    velocityMps: body.velocityMps,
                    setIndex: body.setIndex ?? folded.filter {
                        $0.set.exerciseId == body.exerciseId
                    }.count + 1,
                    performedAt: body.performedAt,
                    originDeviceId: origin,
                    sourceOperationId: operation.operationId,
                    repVelocities: body.repVelocities,
                    planItemIndex: body.planItemIndex,
                    substitutesPlanItemIndex: body.substitutesPlanItemIndex
                )
                if let localSetId = operation.localSetId {
                    indexByLocalSetId[localSetId] = folded.count
                    if let serverSetId = mappings[String(localSetId)] {
                        indexByServerSetId[serverSetId] = folded.count
                    }
                }
                folded.append((operation.operationId, set))
                if let performedAt = body.performedAt.flatMap(ServerClock.parse) {
                    lastActivity = max(lastActivity, performedAt)
                }
            case .updateSet(let body):
                noteOrigin(operation.deviceId)
                guard let index = foldedIndex(forSetId: body.setId) else {
                    unappliedCorrections.append(operation.operationId)
                    continue
                }
                let existing = folded[index].set
                // A correction is a full snapshot of its optional fields: nil clears the
                // load (bodyweight), RIR or velocity rather than leaving the old value.
                // Reps are required by the manual-save contract, so a nil reps value
                // keeps the captured count instead of making the set unsendable.
                folded[index].set = ManualRecoverySet(
                    exerciseId: existing.exerciseId,
                    loadKg: body.loadKg,
                    reps: body.reps ?? existing.reps,
                    rir: body.rir,
                    velocityMps: body.velocityMps,
                    setIndex: existing.setIndex,
                    performedAt: existing.performedAt,
                    originDeviceId: existing.originDeviceId,
                    sourceOperationId: existing.sourceOperationId,
                    repVelocities: existing.repVelocities,
                    planItemIndex: existing.planItemIndex,
                    substitutesPlanItemIndex: existing.substitutesPlanItemIndex
                )
            case .removeSet(let body):
                noteOrigin(operation.deviceId)
                guard let index = foldedIndex(forSetId: body.setId) else {
                    unappliedCorrections.append(operation.operationId)
                    continue
                }
                folded.remove(at: index)
                // Rebuild the address maps: removal shifts every later index.
                indexByLocalSetId = [:]
                indexByServerSetId = [:]
                for (position, entry) in folded.enumerated() {
                    guard let addOperation = group.first(where: {
                        $0.operationId == entry.operationId
                    }), let localSetId = addOperation.localSetId else { continue }
                    indexByLocalSetId[localSetId] = position
                    if let serverSetId = mappings[String(localSetId)] {
                        indexByServerSetId[serverSetId] = position
                    }
                }
            case .rateForm(let body):
                noteOrigin(operation.deviceId)
                formRatings.append(ManualRecoveryFormRating(
                    exerciseId: body.exerciseId,
                    rating: body.rating,
                    note: body.note,
                    originDeviceId: operation.deviceId,
                    sourceOperationId: operation.operationId
                ))
            case .executionEvents(let batch):
                noteOrigin(operation.deviceId)
                events.append(contentsOf: batch)
                for event in batch {
                    if let occurredAt = ServerClock.parse(event.occurredAt) {
                        lastActivity = max(lastActivity, occurredAt)
                    }
                }
            case .executionChange(let body):
                noteOrigin(operation.deviceId)
                changes.append(ManualRecoveryExecutionChange(
                    body: body,
                    originDeviceId: operation.deviceId,
                    sourceOperationId: operation.operationId
                ))
            case .completeWorkout(let body):
                noteOrigin(operation.deviceId)
                finish = body
            case .abandon, .manualCompletion:
                // An abandon suppresses the offer before the fold; a manual completion is
                // the confirmed save itself and never part of a refused group.
                continue
            }
        }

        let cachedPlan = capture.cachedPlan.flatMap {
            $0.issuedPlanId == startBody.issuedPlanId ? $0 : nil
        }
        let activeWorkout = capture.activeWorkout.flatMap {
            $0.workoutId == start.workoutId ? $0 : nil
        }
        let sessionType = start.manualRecoverySessionType
            ?? cachedPlan?.sessionType ?? activeWorkout?.sessionType
        let forDate = start.manualRecoveryForDate
            ?? cachedPlan?.forDate ?? activeWorkout?.forDate

        let endedAt: String
        let endIsDerived: Bool
        if let finishEndedAt = finish?.endedAt {
            endedAt = finishEndedAt
            endIsDerived = false
        } else if finish != nil {
            // A finish that recorded no end stamp: the finish operation's own capture
            // instant is the honest end, still derived rather than recorded.
            endedAt = ServerClock.encodedISO(lastActivity)
            endIsDerived = true
        } else {
            endedAt = ServerClock.encodedISO(lastActivity)
            endIsDerived = true
        }

        let sets = folded.map(\.set)
        let request = ManualRecoveryRequest(
            issuedPlanId: startBody.issuedPlanId,
            executionId: executionId,
            refusalCode: refusalCode,
            startedAt: startedAt,
            endedAt: endedAt,
            sessionType: sessionType,
            forDate: forDate,
            durationMin: finish?.durationMin,
            sessionRpe: finish?.sessionRpe,
            notRecorded: finish?.notRecorded ?? true,
            notes: finish?.notes,
            productivity: finish?.productivity,
            pendingDevices: finish?.pendingDevices,
            sourceOperationIds: group.map(\.operationId),
            sets: sets,
            formRatings: formRatings,
            executionEvents: events,
            executionChanges: changes
        )

        let startedDate = ServerClock.parse(startedAt)
        let endedDate = ServerClock.parse(endedAt)
        let derivedDuration: Double? = if let startedDate, let endedDate {
            max(0, endedDate.timeIntervalSince(startedDate) / 60)
        } else {
            nil
        }
        var warnings: [String] = []
        if finish == nil {
            warnings.append(
                "No finish was recorded. The end time is the last captured activity, "
                    + "and the workout is saved as not recorded end to end."
            )
        } else if endIsDerived {
            warnings.append("The finish recorded no end time; the last captured activity is used.")
        }
        if let pendingDevices = finish?.pendingDevices, !pendingDevices.isEmpty {
            warnings.append(
                "Some device work had not arrived when this workout was finished; "
                    + "it may not all be included."
            )
        }
        if !unappliedCorrections.isEmpty {
            warnings.append(
                "\(unappliedCorrections.count) correction(s) could not be applied to a set "
                    + "in this workout and will not change the saved sets."
            )
        }
        if sets.isEmpty {
            warnings.append("This workout has no sets. Saving keeps only its timing and ratings.")
        }

        var exerciseOrder: [String] = []
        var linesByExercise: [String: [String]] = [:]
        for set in sets {
            if linesByExercise[set.exerciseId] == nil {
                exerciseOrder.append(set.exerciseId)
                linesByExercise[set.exerciseId] = []
            }
            linesByExercise[set.exerciseId]?.append(setLine(set))
        }
        var latestFormByExercise: [String: ManualRecoveryFormRating] = [:]
        var formOrder: [String] = []
        for rating in formRatings {
            if latestFormByExercise[rating.exerciseId] == nil {
                formOrder.append(rating.exerciseId)
            }
            latestFormByExercise[rating.exerciseId] = rating
        }
        let formLines = formOrder.compactMap { exerciseId -> String? in
            guard let rating = latestFormByExercise[exerciseId] else { return nil }
            var line = "\(humanized(exerciseId)): form \(rating.rating)"
            if let note = rating.note, !note.isEmpty { line += " — \(note)" }
            return line
        }
        let originLabels = originDeviceIds.map { deviceId -> String in
            if let watchDeviceId, deviceId == watchDeviceId { return "Apple Watch" }
            if let phoneDeviceId, deviceId == phoneDeviceId { return "iPhone" }
            return "Paired device"
        }.reduce(into: [String]()) { labels, label in
            if !labels.contains(label) { labels.append(label) }
        }

        let summary = ManualSaveSummary(
            dateLabel: forDate ?? startedDate.map { Self.dateLabel($0) },
            startedAt: startedDate,
            endedAt: endedDate,
            durationMinutes: finish?.durationMin ?? derivedDuration,
            endIsDerived: endIsDerived,
            refusalReason: ManualRecoveryPolicy.plainReason(forCode: refusalCode),
            exercises: exerciseOrder.map {
                ManualSaveExerciseSummary(
                    exerciseId: $0,
                    displayName: humanized($0),
                    setLines: linesByExercise[$0] ?? []
                )
            },
            formLines: formLines,
            sessionRpe: finish?.sessionRpe,
            originLabels: originLabels,
            warnings: warnings,
            setCount: sets.count
        )
        return ManualSaveOffer(
            startOperationId: start.operationId,
            workoutId: start.workoutId,
            executionId: executionId,
            refusalCode: refusalCode,
            refusalStatus: start.lastErrorStatus,
            groupOperationIds: group.map(\.operationId),
            request: request,
            summary: summary
        )
    }

    /// One folded set as a summary line, mirroring `WorkoutSet.summary`.
    private static func setLine(_ set: ManualRecoverySet) -> String {
        let load = if let loadKg = set.loadKg, loadKg > 0 {
            String(format: "%.1f kg", loadKg)
        } else {
            "bodyweight"
        }
        var parts = ["\(load) × \(set.reps)"]
        if let rir = set.rir { parts.append("RIR \(rir)") }
        if let velocity = set.velocityMps, velocity > 0 {
            parts.append(String(format: "%.2f m/s", velocity))
        }
        return parts.joined(separator: " · ")
    }

    /// An exercise id as a display name, mirroring the history and plan surfaces.
    private static func humanized(_ exerciseId: String) -> String {
        exerciseId.replacingOccurrences(of: "_", with: " ").capitalized
    }

    /// A `yyyy-MM-dd` label in UTC, matching the server's date stamps.
    private static func dateLabel(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }
}
