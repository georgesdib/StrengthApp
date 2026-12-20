import XCTest

@testable import StrengthCore

/// Manual-save offer derivation and group folding for a definitively refused start
/// (umbrella issue #6). The builder is pure, so these tests pin exactly what confirming
/// would send and what the summary would show, without a server.
final class ManualSaveOfferTests: XCTestCase {
    private let phoneId = "phone-1"
    private let watchId = "watch-1"
    private let startDate = Date(timeIntervalSince1970: 1_793_000_000)

    private func startOperation(
        code: String? = "plan_expired",
        status: Int? = 410,
        state: OfflineOperationState = .conflict,
        verified: Bool? = nil
    ) -> OfflineOperation {
        OfflineOperation(
            operationId: "op-start",
            workoutId: "workout-1",
            body: .start(StartWorkoutRequest(
                issuedPlanId: "plan-1",
                executionId: "workout-1",
                startedAt: "2026-11-07T16:00:00.000Z"
            )),
            createdAt: startDate,
            state: state,
            lastError: "refused",
            lastErrorStatus: status,
            lastErrorCode: code,
            deviceId: phoneId,
            manualRecoveryVerified: verified,
            manualRecoverySessionType: "squat",
            manualRecoveryForDate: "2026-11-07"
        )
    }

    private func addSetOperation(
        id: String,
        localSetId: Int,
        exerciseId: String = "competition_squat",
        loadKg: Double? = 140,
        reps: Int = 3,
        setIndex: Int? = 1,
        originDeviceId: String? = nil,
        deviceId: String? = nil,
        performedAt: String? = "2026-11-07T16:10:00.000Z"
    ) -> OfflineOperation {
        OfflineOperation(
            operationId: id,
            workoutId: "workout-1",
            body: .addSet(AddSetRequest(
                exerciseId: exerciseId,
                loadKg: loadKg,
                reps: reps,
                rir: 2,
                velocityMps: nil,
                setIndex: setIndex,
                planItemIndex: 0,
                performedAt: performedAt,
                originDeviceId: originDeviceId
            )),
            createdAt: startDate.addingTimeInterval(600),
            localSetId: localSetId,
            deviceId: deviceId
        )
    }

    private func capture(
        _ operations: [OfflineOperation],
        localSetMappings: [String: Int]? = nil
    ) -> OfflineCapture {
        OfflineCapture(
            operations: operations,
            updatedAt: startDate,
            localSetMappings: localSetMappings
        )
    }

    private func offer(
        _ operations: [OfflineOperation],
        quarantined: Bool = false,
        localSetMappings: [String: Int]? = nil
    ) -> ManualSaveOffer? {
        ManualSaveOfferBuilder.offer(
            in: capture(operations, localSetMappings: localSetMappings),
            quarantined: quarantined,
            phoneDeviceId: phoneId,
            watchDeviceId: watchId
        )
    }

    /// The fold applies corrections and removals that name a group set, keeps every form
    /// rating in the request while summarising the latest, carries events verbatim and
    /// changes as audit, and takes the finish fields from the queued finish.
    func testBuilderFoldsGroupInLedgerOrder() throws {
        let event = ExecutionEvent(
            eventId: "event-1",
            eventType: .setCompleted,
            occurredAt: "2026-11-07T16:10:30.000Z",
            planItemIndex: 0,
            localSetId: "op-add-1"
        )
        let operations: [OfflineOperation] = [
            startOperation(),
            addSetOperation(id: "op-add-1", localSetId: -1, originDeviceId: watchId),
            addSetOperation(
                id: "op-add-2", localSetId: -2, loadKg: 150, reps: 2, setIndex: 2,
                deviceId: phoneId, performedAt: "2026-11-07T16:20:00.000Z"
            ),
            addSetOperation(
                id: "op-add-3", localSetId: -3, exerciseId: "competition_bench_press",
                loadKg: 100, reps: 5, setIndex: 1, deviceId: phoneId,
                performedAt: "2026-11-07T16:30:00.000Z"
            ),
            OfflineOperation(
                operationId: "op-correct",
                workoutId: "workout-1",
                body: .updateSet(UpdateSetRequest(setId: -2, loadKg: 152.5, reps: 2)),
                createdAt: startDate.addingTimeInterval(1_800),
                deviceId: phoneId
            ),
            OfflineOperation(
                operationId: "op-remove",
                workoutId: "workout-1",
                body: .removeSet(RemoveSetRequest(setId: -3)),
                createdAt: startDate.addingTimeInterval(1_900),
                deviceId: phoneId
            ),
            OfflineOperation(
                operationId: "op-form-1",
                workoutId: "workout-1",
                body: .rateForm(FormRatingRequest(
                    exerciseId: "competition_squat", rating: 3, note: nil
                )),
                createdAt: startDate.addingTimeInterval(2_000),
                localFormId: -1,
                deviceId: watchId
            ),
            OfflineOperation(
                operationId: "op-form-2",
                workoutId: "workout-1",
                body: .rateForm(FormRatingRequest(
                    exerciseId: "competition_squat", rating: 4, note: "better"
                )),
                createdAt: startDate.addingTimeInterval(2_100),
                localFormId: -2,
                deviceId: phoneId
            ),
            OfflineOperation(
                operationId: "op-change",
                workoutId: "workout-1",
                body: .executionChange(ExecutionChangeRequest(
                    eventId: "change-1",
                    change: "substitution",
                    planItemIndex: 1,
                    exerciseId: "paused_squat"
                )),
                createdAt: startDate.addingTimeInterval(2_200),
                deviceId: phoneId
            ),
            OfflineOperation(
                operationId: "op-events",
                workoutId: "workout-1",
                body: .executionEvents([event]),
                createdAt: startDate.addingTimeInterval(2_300),
                deviceId: watchId
            ),
            OfflineOperation(
                operationId: "op-finish",
                workoutId: "workout-1",
                body: .completeWorkout(CompleteWorkoutRequest(
                    sessionRpe: 8,
                    notRecorded: false,
                    durationMin: 55,
                    notes: "solid",
                    endedAt: "2026-11-07T17:00:00.000Z",
                    productivity: 4,
                    pendingDevices: [watchId]
                )),
                createdAt: startDate.addingTimeInterval(3_600),
                deviceId: phoneId
            ),
        ]

        let derived = try XCTUnwrap(offer(operations))
        let request = derived.request

        XCTAssertEqual(request.issuedPlanId, "plan-1")
        XCTAssertEqual(request.executionId, "workout-1")
        XCTAssertEqual(request.refusalCode, "plan_expired")
        XCTAssertEqual(request.startedAt, "2026-11-07T16:00:00.000Z")
        XCTAssertEqual(request.endedAt, "2026-11-07T17:00:00.000Z")
        XCTAssertEqual(request.sessionType, "squat")
        XCTAssertEqual(request.forDate, "2026-11-07")
        XCTAssertEqual(request.durationMin, 55)
        XCTAssertEqual(request.sessionRpe, 8)
        XCTAssertFalse(request.notRecorded)
        XCTAssertEqual(request.notes, "solid")
        XCTAssertEqual(request.productivity, 4)
        XCTAssertEqual(request.pendingDevices, [watchId])
        XCTAssertEqual(request.sourceOperationIds, operations.map(\.operationId))
        XCTAssertEqual(derived.groupOperationIds, operations.map(\.operationId))

        // The bench set was removed; the second squat set carries its correction.
        XCTAssertEqual(request.sets.count, 2)
        XCTAssertEqual(request.sets[0].loadKg, 140)
        XCTAssertEqual(request.sets[0].originDeviceId, watchId)
        XCTAssertEqual(request.sets[0].sourceOperationId, "op-add-1")
        XCTAssertEqual(request.sets[1].loadKg, 152.5)
        XCTAssertEqual(request.sets[1].reps, 2)
        // The correction is a full snapshot: its nil RIR clears the captured value.
        XCTAssertNil(request.sets[1].rir)
        XCTAssertEqual(request.sets[1].originDeviceId, phoneId)

        // Every rating is sent; the summary shows only the latest per exercise.
        XCTAssertEqual(request.formRatings.map(\.rating), [3, 4])
        XCTAssertEqual(request.formRatings[0].originDeviceId, watchId)
        XCTAssertEqual(
            derived.summary.formLines, ["Competition Squat: form 4 — better"]
        )

        XCTAssertEqual(request.executionEvents, [event])
        XCTAssertEqual(request.executionChanges.count, 1)
        XCTAssertEqual(request.executionChanges[0].exerciseId, "paused_squat")
        XCTAssertEqual(request.executionChanges[0].sourceOperationId, "op-change")

        let summary = derived.summary
        XCTAssertEqual(summary.dateLabel, "2026-11-07")
        XCTAssertEqual(summary.durationMinutes, 55)
        XCTAssertFalse(summary.endIsDerived)
        XCTAssertEqual(summary.sessionRpe, 8)
        XCTAssertEqual(summary.setCount, 2)
        XCTAssertEqual(summary.exercises.map(\.displayName), ["Competition Squat"])
        XCTAssertEqual(summary.exercises[0].setLines.count, 2)
        XCTAssertEqual(Set(summary.originLabels), ["iPhone", "Apple Watch"])
        XCTAssertTrue(summary.warnings.contains { $0.contains("had not arrived") })
        XCTAssertTrue(summary.refusalReason.contains("expired"))
    }

    /// A correction naming a server set id the local mappings tie to a group add-set
    /// folds into that set; one naming no group set is unapplied, warned about, and kept
    /// in the audit list.
    func testBuilderAppliesMappedCorrectionAndListsUnapplied() throws {
        let operations: [OfflineOperation] = [
            startOperation(),
            addSetOperation(id: "op-add-1", localSetId: -1, deviceId: phoneId),
            OfflineOperation(
                operationId: "op-correct-mapped",
                workoutId: "workout-1",
                body: .updateSet(UpdateSetRequest(setId: 42, loadKg: 145)),
                createdAt: startDate.addingTimeInterval(900),
                deviceId: phoneId
            ),
            OfflineOperation(
                operationId: "op-correct-unknown",
                workoutId: "workout-1",
                body: .updateSet(UpdateSetRequest(setId: 99, loadKg: 200)),
                createdAt: startDate.addingTimeInterval(1_000),
                deviceId: phoneId
            ),
            OfflineOperation(
                operationId: "op-remove-unknown",
                workoutId: "workout-1",
                body: .removeSet(RemoveSetRequest(setId: -9)),
                createdAt: startDate.addingTimeInterval(1_100),
                deviceId: phoneId
            ),
        ]

        let derived = try XCTUnwrap(offer(operations, localSetMappings: ["-1": 42]))

        XCTAssertEqual(derived.request.sets.count, 1)
        XCTAssertEqual(derived.request.sets[0].loadKg, 145)
        // Nil optional correction fields clear rather than preserve the old snapshot.
        XCTAssertNil(derived.request.sets[0].rir)
        XCTAssertNil(derived.request.sets[0].velocityMps)
        XCTAssertTrue(
            derived.summary.warnings.contains { $0.contains("2 correction(s)") }
        )
        XCTAssertTrue(
            derived.request.sourceOperationIds.contains("op-correct-unknown")
        )
        XCTAssertTrue(
            derived.request.sourceOperationIds.contains("op-remove-unknown")
        )
    }

    /// Without a finish the end is derived from the last captured activity, labelled as
    /// such, and the workout is saved as not recorded end to end.
    func testBuilderWithoutFinishDerivesEnd() throws {
        let operations: [OfflineOperation] = [
            startOperation(),
            addSetOperation(
                id: "op-add-1", localSetId: -1, deviceId: watchId,
                performedAt: "2026-11-07T16:45:00.000Z"
            ),
        ]

        let derived = try XCTUnwrap(offer(operations))

        XCTAssertTrue(derived.request.notRecorded)
        XCTAssertEqual(derived.request.endedAt, "2026-11-07T16:45:00.000Z")
        XCTAssertNil(derived.request.durationMin)
        XCTAssertNil(derived.request.sessionRpe)
        XCTAssertTrue(derived.summary.endIsDerived)
        XCTAssertEqual(derived.summary.durationMinutes, 45)
        XCTAssertTrue(
            derived.summary.warnings.contains { $0.contains("No finish was recorded") }
        )
        XCTAssertEqual(derived.summary.originLabels, ["iPhone", "Apple Watch"])
    }

    /// A group with no sets still offers, with the zero-sets warning.
    func testBuilderZeroSetsWarns() throws {
        let derived = try XCTUnwrap(offer([startOperation()]))

        XCTAssertTrue(derived.request.sets.isEmpty)
        XCTAssertEqual(derived.summary.setCount, 0)
        XCTAssertTrue(
            derived.summary.warnings.contains { $0.contains("no sets") }
        )
    }

    /// No offer for a group holding an abandon, a quarantined capture, a pending start,
    /// an ineligible code, or an unverified consumed start; a verified consumed start
    /// offers.
    func testOfferSuppression() {
        let abandon = OfflineOperation(
            operationId: "op-abandon",
            workoutId: "workout-1",
            body: .abandon,
            createdAt: startDate.addingTimeInterval(600),
            deviceId: phoneId
        )
        XCTAssertNil(offer([startOperation(), abandon]))
        XCTAssertNil(offer([startOperation()], quarantined: true))
        XCTAssertNil(offer([startOperation(state: .pending)]))
        XCTAssertNil(offer([startOperation(code: "workout_active", status: 409)]))
        XCTAssertNil(offer([startOperation(code: nil, status: 409)]))
        XCTAssertNil(offer([startOperation(code: "plan_consumed", status: 410)]))
        XCTAssertNotNil(
            offer([startOperation(code: "plan_consumed", status: 410, verified: true)])
        )
        for code in ManualRecoveryPolicy.eligibleCodes {
            XCTAssertNotNil(offer([startOperation(code: code)]), code)
        }
    }

    /// The gate covers eligible and unverified-consumed groups, but not a group holding
    /// an abandon, whose discard must drain as usual.
    func testGatedWorkoutIds() {
        let add = addSetOperation(id: "op-add-1", localSetId: -1, deviceId: phoneId)
        XCTAssertEqual(
            ManualRecoveryPolicy.gatedWorkoutIds(in: [startOperation(), add]),
            ["workout-1"]
        )
        XCTAssertEqual(
            ManualRecoveryPolicy.gatedWorkoutIds(
                in: [startOperation(code: "plan_consumed"), add]
            ),
            ["workout-1"]
        )
        let abandon = OfflineOperation(
            operationId: "op-abandon",
            workoutId: "workout-1",
            body: .abandon,
            createdAt: startDate,
            deviceId: phoneId
        )
        XCTAssertTrue(
            ManualRecoveryPolicy.gatedWorkoutIds(in: [startOperation(), abandon]).isEmpty
        )
        XCTAssertTrue(
            ManualRecoveryPolicy.gatedWorkoutIds(
                in: [startOperation(code: "workout_active", status: 409), add]
            ).isEmpty
        )
    }

    /// Only definitive plan refusals offer; auth, permission, transport, decoding, 5xx,
    /// 408/429, codeless and other codes never do. `plan_consumed` splits three ways on
    /// `details.workout_id`.
    func testRefusalClassification() {
        func disposition(_ error: APIError) -> ManualRecoveryStartDisposition {
            ManualRecoveryPolicy.disposition(for: error, executionId: "workout-1")
        }
        for code in ManualRecoveryPolicy.eligibleCodes {
            XCTAssertEqual(
                disposition(.server(
                    status: 410, code: code, message: "refused", fields: [:], details: [:]
                )),
                .offer,
                code
            )
        }
        XCTAssertEqual(
            disposition(.server(
                status: 410, code: "plan_consumed", message: "used", fields: [:],
                details: ["workout_id": .string("workout-1")]
            )),
            .consumedByThisExecution
        )
        XCTAssertEqual(
            disposition(.server(
                status: 410, code: "plan_consumed", message: "used", fields: [:],
                details: ["workout_id": .string("workout-2")]
            )),
            .consumedByOtherWorkout
        )
        XCTAssertEqual(
            disposition(.server(
                status: 410, code: "plan_consumed", message: "used", fields: [:],
                details: [:]
            )),
            .consumedUnverified
        )
        XCTAssertEqual(disposition(.unauthorized), .authentication)
        XCTAssertEqual(
            disposition(.server(
                status: 403, code: "device_revoked", message: "revoked",
                fields: [:], details: [:]
            )),
            .authentication
        )
        XCTAssertEqual(disposition(.forbidden), .conflictNoOffer)
        XCTAssertEqual(
            disposition(.server(
                status: 403, code: "not_phone", message: "no", fields: [:], details: [:]
            )),
            .conflictNoOffer
        )
        XCTAssertEqual(
            disposition(.http(status: 408, message: "timeout", fields: [:])),
            .keepPending
        )
        XCTAssertEqual(
            disposition(.server(
                status: 429, code: "rate_limited", message: "slow down",
                fields: [:], details: [:]
            )),
            .keepPending
        )
        XCTAssertEqual(disposition(.transport("offline")), .notDefinitive)
        XCTAssertEqual(disposition(.decoding), .notDefinitive)
        XCTAssertEqual(
            disposition(.server(
                status: 500, code: "plan_expired", message: "boom",
                fields: [:], details: [:]
            )),
            .notDefinitive
        )
        XCTAssertEqual(
            disposition(.http(status: 409, message: "conflict", fields: [:])),
            .conflictNoOffer
        )
        XCTAssertEqual(
            disposition(.server(
                status: 409, code: "workout_active", message: "active",
                fields: [:], details: [:]
            )),
            .conflictNoOffer
        )
        XCTAssertEqual(
            disposition(.server(
                status: 403, code: "plan_expired", message: "no",
                fields: [:], details: [:]
            )),
            .conflictNoOffer
        )
    }

    /// The manual operation id is a deterministic UUID derived from the start operation.
    func testManualOperationIdIsDeterministic() {
        let first = ManualRecoveryPolicy.manualOperationId(forStartOperationId: "op-start")
        let second = ManualRecoveryPolicy.manualOperationId(forStartOperationId: "op-start")
        let other = ManualRecoveryPolicy.manualOperationId(forStartOperationId: "op-other")
        XCTAssertEqual(first, second)
        XCTAssertNotEqual(first, other)
        XCTAssertNotNil(UUID(uuidString: first))
        XCTAssertEqual(first, first.lowercased())
    }
}
