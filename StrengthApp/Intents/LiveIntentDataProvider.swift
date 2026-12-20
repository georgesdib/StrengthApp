import Foundation
import StrengthCore
import StrengthIntelligence
import StrengthIntents

/// Live read-only facts for App Intents. It reuses the paired session stored by the app and the
/// same REST client, so an intent never computes a training value or talks to anything else.
final class LiveIntentDataProvider: IntentDataProviding {
    private let client: IOSAPIClient
    private let tokens: TokenStoring
    private let store: PairedStore

    init(
        client: IOSAPIClient? = nil,
        tokens: TokenStoring? = nil,
        store: PairedStore? = nil
    ) {
        self.client = client ?? IOSAPIClient(journal: MutationJournal())
        self.tokens = tokens ?? KeychainTokenStore()
        self.store = store ?? PairedStore()
    }

    private func session() throws -> IOSSession {
        let urlString = store.serverURL ?? store.homeServerURL
        guard let urlString, let baseURL = try? IOSAPIClient.validatedBaseURL(urlString),
              let token = tokens.load(), let device = store.device else {
            throw IntentServiceError.notPaired
        }
        return IOSSession(baseURL: baseURL, token: token, deviceID: device.deviceID)
    }

    func overview(windowWeeks: Int) async throws -> IntelligenceEnvelope {
        try await client.overview(session: session(), windowWeeks: windowWeeks)
    }

    func weeklyReview() async throws -> IntelligenceEnvelope {
        try await client.weeklyReview(session: session())
    }

    func progression(exerciseID: String) async throws -> IntelligenceEnvelope {
        try await client.progression(session: session(), exerciseID: exerciseID)
    }

    func exerciseCatalogue() async throws -> [ExerciseEntity] {
        let activeSession = try session()
        do {
            let response = try await client.exerciseCatalogue(session: activeSession)
            return response.exercises.map { ExerciseEntity(id: $0.id, name: $0.display) }
        } catch let error as APIError
            where error.isAuthenticationFailure || error.isPermissionFailure {
            // A cached catalogue must not bypass an authentication or permission failure.
            throw error
        } catch {
            // The catalogue is only a naming/selection aid, not training authority.
            guard let cached = ExerciseCatalogueCache().load(
                scope: activeSession.baseURL.absoluteString
            ) else {
                throw error
            }
            return cached.exercises.map { ExerciseEntity(id: $0.id, name: $0.display) }
        }
    }

    func lastWorkout() async throws -> LastWorkoutSummary? {
        let history = try await client.history(session: session(), limit: 1)
        guard let newest = history.sessions.first else { return nil }
        return LastWorkoutSummary(
            occurredOn: newest.occurredOn,
            sessionType: newest.sessionType,
            durationMin: newest.durationMin,
            workingSets: newest.workingSetCount,
            mainLifts: newest.mainLifts
        )
    }

    /// Builds the server-authoritative facts behind one Siri estimate request.
    ///
    /// The provider is resolved before the field is checked, so an unpaired session fails even for
    /// an unsupported field.
    ///
    /// - Parameters:
    ///   - field: The requested estimate field: `e1rm_kg` or `load_kg`.
    ///   - exerciseID: The exercise the estimate belongs to, or `nil` when not dictated.
    ///   - exerciseName: The dictated exercise name, reported in planned-load facts.
    ///   - targetDate: The dictated date, used for a historical e1RM lookup.
    /// - Returns: The facts, or `nil` when the server has no usable value for the field.
    /// - Throws: `IntentServiceError.notPaired` without a paired session, or the client error for a
    ///   failed request.
    func siriEstimateFacts(
        field: String,
        exerciseID: String?,
        exerciseName: String?,
        targetDate: String?
    ) async throws -> SiriEstimateFacts? {
        let activeSession = try session()
        switch field {
        case "e1rm_kg":
            return try await e1rmFacts(
                field: field,
                exerciseID: exerciseID,
                targetDate: targetDate,
                session: activeSession
            )
        case "load_kg":
            return try await plannedLoadFacts(
                field: field,
                exerciseID: exerciseID,
                exerciseName: exerciseName,
                session: activeSession
            )
        default:
            return nil
        }
    }

    /// Builds e1RM facts from the exercise's recorded points, using the dictated date when it is a
    /// historical point and the server's latest summary otherwise.
    ///
    /// - Parameters:
    ///   - field: The requested estimate field, echoed into the facts.
    ///   - exerciseID: The exercise whose e1RM is reported.
    ///   - targetDate: The dictated date, or `nil` for the latest value.
    ///   - session: The paired session to query.
    /// - Returns: The facts, or `nil` when e1RM does not apply or the value is missing or invalid.
    /// - Throws: The client error for a failed request.
    private func e1rmFacts(
        field: String,
        exerciseID: String?,
        targetDate: String?,
        session: IOSSession
    ) async throws -> SiriEstimateFacts? {
        guard let exerciseID else { return nil }
        let detail = try await client.exerciseDetail(
            exerciseId: exerciseID,
            session: session
        )
        guard detail.e1rmApplicable, let e1rm = detail.e1rm else { return nil }
        guard let authoritativeValue = authoritativePoint(for: e1rm, targetDate: targetDate) else {
            return nil
        }
        let sourceFacts = e1rmSourceFacts(
            detail: detail,
            e1rm: e1rm,
            targetDate: targetDate
        )
        return SiriEstimateFacts(
            field: field,
            fieldLabel: "e1RM",
            exerciseName: detail.exercise.display,
            targetDate: targetDate,
            authoritative: SiriAuthoritativeValue(
                value: authoritativeValue.kg,
                unit: "kg"
            ),
            authoritativeDate: authoritativeValue.date,
            factsJSON: try Self.jsonString(sourceFacts)
        )
    }

    /// Selects the server's authoritative e1RM point for the dictated date.
    ///
    /// A dictated date on or before the series' latest date selects that historical point; any
    /// other date uses the server's latest summary value. A missing, non-finite, or non-positive
    /// value means the server has no usable estimate.
    ///
    /// - Parameters:
    ///   - e1rm: The server's e1RM series.
    ///   - targetDate: The dictated date, or `nil` for the latest value.
    /// - Returns: The dated value, or `nil` when the series cannot supply one.
    private func authoritativePoint(
        for e1rm: ExerciseE1RMResponse,
        targetDate: String?
    ) -> (date: String, kg: Double)? {
        let historical = targetDate.map { $0 <= e1rm.to } ?? false
        let value: (date: String, kg: Double)?
        if let targetDate, historical {
            value = e1rm.points.first { $0.date == targetDate }.map {
                (date: $0.date, kg: $0.kg)
            }
        } else {
            value = e1rm.summary.latest.map {
                (date: $0.date, kg: $0.kg)
            }
        }
        guard let value, value.kg.isFinite, value.kg > 0 else { return nil }
        return value
    }

    /// Builds the JSON facts the narrative layer reads for one e1RM estimate.
    ///
    /// - Parameters:
    ///   - detail: The exercise detail the estimate belongs to.
    ///   - e1rm: The server's e1RM series.
    ///   - targetDate: The dictated date, or `nil`.
    /// - Returns: The source facts object, with an explicit `null` where the server had no value.
    private func e1rmSourceFacts(
        detail: ExerciseDetailResponse,
        e1rm: ExerciseE1RMResponse,
        targetDate: String?
    ) -> JSONValue {
        JSONValue.object([
            "exercise": .object([
                "id": .string(detail.exercise.id),
                "display": .string(detail.exercise.display),
            ]),
            "target_date": targetDate.map(JSONValue.string) ?? .null,
            "e1rm": .object([
                "basis": .string(e1rm.basis),
                "status": .string(e1rm.summary.status),
                "latest": e1rm.summary.latest.map {
                    .object([
                        "date": .string($0.date),
                        "kg": .number($0.kg),
                    ])
                } ?? .null,
                "recent_median_kg": e1rm.summary.recentMedianKg.map(JSONValue.number) ?? .null,
                "change_from_median_kg": e1rm.summary.changeFromMedianKg.map(JSONValue.number) ?? .null,
                "points": .array(pointFacts(for: e1rm.points)),
            ]),
        ])
    }

    /// Builds one JSON fact per recorded e1RM point.
    ///
    /// - Parameter points: The server's points, in the order it returned them.
    /// - Returns: The point facts, preserving that order.
    private func pointFacts(for points: [ExerciseE1RMPoint]) -> [JSONValue] {
        points.map { point in
            JSONValue.object([
                "date": .string(point.date),
                "kg": .number(point.kg),
                "rolling_median_kg": .number(point.rollingMedianKg),
                "n_window": .number(Double(point.nWindow)),
            ])
        }
    }

    /// Builds planned-load facts from today's ready plan, which stays authoritative for the load.
    ///
    /// - Parameters:
    ///   - field: The requested estimate field, echoed into the facts.
    ///   - exerciseID: The exercise whose planned load is reported.
    ///   - exerciseName: The dictated exercise name, falling back to the identifier.
    ///   - session: The paired session to query.
    /// - Returns: The facts, or `nil` when the plan is not ready for today, the exercise does not
    ///   match exactly one plan item, or the item has no usable load.
    /// - Throws: The client error for a failed request.
    private func plannedLoadFacts(
        field: String,
        exerciseID: String?,
        exerciseName: String?,
        session: IOSSession
    ) async throws -> SiriEstimateFacts? {
        guard let exerciseID else { return nil }
        let today = try await client.today(session: session).date
        let state = try await client.planState(session: session)
        guard state.status == "ready", let plan = state.plan,
              (state.forDate ?? plan.forDate) == today else {
            return nil
        }
        let matchingItems = plan.items.filter { $0.exerciseId == exerciseID }
        guard matchingItems.count == 1, let item = matchingItems.first,
              let loadKg = item.loadKg, loadKg.isFinite, loadKg > 0 else {
            return nil
        }
        let itemFacts = JSONValue.object([
            "exercise_id": .string(exerciseID),
            "sets": item.sets.map { .number(Double($0)) } ?? .null,
            "reps_low": item.repsLow.map { .number(Double($0)) } ?? .null,
            "reps_high": item.repsHigh.map { .number(Double($0)) } ?? .null,
            "load_kg": .number(loadKg),
            "load_basis": item.loadBasis.map(JSONValue.string) ?? .null,
            "rir_target": item.rirTarget.map { .number(Double($0)) } ?? .null,
        ])
        let sourceFacts = JSONValue.object([
            "for_date": .string(today),
            "session_type": state.sessionType.map(JSONValue.string) ?? .null,
            "exercise_name": .string(exerciseName ?? exerciseID),
            "plan_item": itemFacts,
        ])
        return SiriEstimateFacts(
            field: field,
            fieldLabel: "planned load",
            exerciseName: exerciseName,
            targetDate: today,
            authoritative: SiriAuthoritativeValue(value: loadKg, unit: "kg"),
            authoritativeDate: today,
            factsJSON: try Self.jsonString(sourceFacts)
        )
    }

    private static func jsonString(_ value: JSONValue) throws -> String {
        let data = try JSONSerialization.data(
            withJSONObject: foundationValue(value),
            options: [.sortedKeys, .fragmentsAllowed]
        )
        return String(decoding: data, as: UTF8.self)
    }

    private static func foundationValue(_ value: JSONValue) -> Any {
        switch value {
        case .string(let value): return value
        case .number(let value): return value
        case .bool(let value): return value
        case .object(let value): return value.mapValues(foundationValue)
        case .array(let value): return value.map(foundationValue)
        case .null: return NSNull()
        }
    }
}
