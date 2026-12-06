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
        } catch let error as APIError where error.isAuthenticationFailure {
            // A cached catalogue must not bypass an authentication failure.
            throw error
        } catch {
            // The catalogue is only a naming/selection aid, not training authority.
            guard let cached = ExerciseCatalogueCache().load(
                serverURL: activeSession.baseURL.absoluteString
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

    func siriEstimateFacts(
        field: String,
        exerciseID: String?,
        exerciseName: String?,
        targetDate: String?
    ) async throws -> SiriEstimateFacts? {
        let activeSession = try session()
        switch field {
        case "e1rm_kg":
            guard let exerciseID else { return nil }
            let detail = try await client.exerciseDetail(
                exerciseId: exerciseID,
                session: activeSession
            )
            guard detail.e1rmApplicable, let e1rm = detail.e1rm else { return nil }
            let historical = targetDate.map { $0 <= e1rm.to } ?? false
            let authoritativeValue: (date: String, kg: Double)?
            if let targetDate, historical {
                authoritativeValue = e1rm.points.first { $0.date == targetDate }.map {
                    (date: $0.date, kg: $0.kg)
                }
            } else {
                authoritativeValue = e1rm.summary.latest.map {
                    (date: $0.date, kg: $0.kg)
                }
            }
            guard let authoritativeValue,
                  authoritativeValue.kg.isFinite, authoritativeValue.kg > 0 else {
                return nil
            }
            let pointValues = e1rm.points.map { point in
                JSONValue.object([
                    "date": .string(point.date),
                    "kg": .number(point.kg),
                    "rolling_median_kg": .number(point.rollingMedianKg),
                    "n_window": .number(Double(point.nWindow)),
                ])
            }
            let sourceFacts = JSONValue.object([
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
                    "points": .array(pointValues),
                ]),
            ])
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

        case "load_kg":
            guard let exerciseID else { return nil }
            let today = try await client.today(session: activeSession).date
            let state = try await client.planState(session: activeSession)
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

        default:
            return nil
        }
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
