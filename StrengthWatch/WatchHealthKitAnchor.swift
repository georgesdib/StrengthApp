import Foundation
import HealthKit
import StrengthCore

/// Owns the workout session and its live builder: liveness, heart rate, and the exactly-once save.
/// The save *rules* live in StrengthCore; this type only talks to HealthKit and maps its errors.
@MainActor
final class WatchHealthKitRecorder: NSObject, WatchLivenessAnchor, HealthKitSaving,
    HKWorkoutSessionDelegate, HKLiveWorkoutBuilderDelegate {

    static let startTimeout: TimeInterval = 8

    private let healthStore = HKHealthStore()
    private let authorization: any WatchHealthKitAuthorizationCoordinating
    private var session: HKWorkoutSession?
    private var builder: HKLiveWorkoutBuilder?
    private var startContinuation: CheckedContinuation<Void, Error>?
    private var startGate: HealthKitStartGate?
    private var timeoutTask: Task<Void, Never>?
    private var heartRateQuery: HKAnchoredObjectQuery?
    private var heartRateSince: Date?

    /// Called with the current heart rate, or nil when it is unavailable.
    var onHeartRate: ((Int?) -> Void)?
    /// Called when an already-running workout session stops unexpectedly, with a reason for the
    /// foreground-only banner. A start failure still surfaces through `begin(at:)` instead.
    var onSessionEnded: ((String?) -> Void)?
    /// Set while this object itself ends the session, so the delegate callback is not misread as
    /// an unexpected HealthKit failure.
    private var isEndingIntentionally = false

    init(authorization: (any WatchHealthKitAuthorizationCoordinating)? = nil) {
        self.authorization = authorization ?? WatchHealthKitAuthorizationCoordinator()
        super.init()
    }

    // MARK: - Liveness

    /// Workout write is the required grant. Effort write is optional and never gates a session.
    var authorizationDetail: WatchHealthKitAuthorizationStatus {
        authorization.status
    }

    func authorizationStatus() async -> LivenessAuthorization {
        liveness(authorization.status.workout)
    }

    /// Delegates to the watch's one authorisation specification: heart rate and active energy
    /// read, workout and effort write. The effort grant is reported but does not block a start.
    func requestAuthorization() async -> LivenessAuthorization {
        let status = await authorization.requestFullAuthorization()
        return liveness(status.workout)
    }

    private func liveness(
        _ access: WatchHealthKitAuthorizationStatus.Access
    ) -> LivenessAuthorization {
        switch access {
        case .authorized: return .authorized
        case .denied: return .denied
        case .notDetermined: return .notDetermined
        case .unavailable: return .unavailable
        }
    }

    func begin(at date: Date) async throws {
        guard HKHealthStore.isHealthDataAvailable() else { throw LivenessError.unavailable }
        guard session == nil else { return }
        isEndingIntentionally = false
        let configuration = HKWorkoutConfiguration()
        configuration.activityType = .traditionalStrengthTraining
        configuration.locationType = .indoor
        let session = try HKWorkoutSession(healthStore: healthStore, configuration: configuration)
        session.delegate = self
        let builder = session.associatedWorkoutBuilder()
        builder.delegate = self
        builder.dataSource = HKLiveWorkoutDataSource(
            healthStore: healthStore, workoutConfiguration: configuration
        )
        self.session = session
        self.builder = builder
        self.heartRateSince = date
        self.startGate = HealthKitStartGate()
        try await withCheckedThrowingContinuation { continuation in
            startContinuation = continuation
            timeoutTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(Self.startTimeout * 1_000_000_000))
                guard !Task.isCancelled else { return }
                await self?.failStart(LivenessError.notRunning)
            }
            session.startActivity(with: date)
            Task { [weak self] in
                do {
                    try await builder.beginCollection(at: date)
                    self?.collectionBegan()
                } catch {
                    await self?.failStart(error)
                }
            }
        }
    }

    func end(at date: Date) async {
        finishStart(.failure(LivenessError.notRunning))
        isEndingIntentionally = true
        session?.end()
        clearSession()
    }

    /// Pauses the live HealthKit workout session for a watch-owned pause (#57), so the saved
    /// workout's duration excludes the paused time. A no-op without a running session; the
    /// delegate's `.paused` transition is expected and never read as a failure.
    func pauseSession() {
        guard session?.state == .running else { return }
        session?.pause()
    }

    /// Resumes a paused HealthKit workout session. A no-op unless it is paused.
    func resumeSession() {
        guard session?.state == .paused else { return }
        session?.resume()
    }

    var isSessionPaused: Bool { session?.state == .paused }

    // MARK: - Saving

    /// Only true while a builder created for this session in this process can still finish.
    var hasLiveBuilder: Bool {
        builder != nil && session != nil
    }

    func hasWorkout(externalUUID: String) async throws -> Bool {
        try await withCheckedThrowingContinuation { continuation in
            let predicate = HKQuery.predicateForObjects(
                withMetadataKey: HKMetadataKeyExternalUUID,
                operatorType: .equalTo,
                value: externalUUID
            )
            let query = HKSampleQuery(
                sampleType: HKObjectType.workoutType(),
                predicate: predicate,
                limit: 1,
                sortDescriptors: nil
            ) { _, samples, error in
                if let error {
                    continuation.resume(throwing: Self.classify(error))
                } else {
                    continuation.resume(returning: !(samples ?? []).isEmpty)
                }
            }
            healthStore.execute(query)
        }
    }

    func finishLiveWorkout(externalUUID: String, endedAt: Date) async throws {
        guard let builder else {
            throw HealthKitSaveFailure.definitive("The live workout builder is gone.")
        }
        do {
            try await builder.addMetadata([HKMetadataKeyExternalUUID: externalUUID])
            try await builder.endCollection(at: endedAt)
            guard let _ = try await builder.finishWorkout() else {
                throw HealthKitSaveFailure.transient("Health did not return a saved workout.")
            }
            session?.end()
            clearSession()
        } catch {
            // A finished builder cannot be reused; end the session so the next attempt takes the
            // minimal backdated path instead of retrying a dead builder.
            session?.end()
            clearSession()
            throw Self.classify(error)
        }
    }

    /// One backdated workout with the original dates and no samples (§12.3).
    func saveMinimalWorkout(
        externalUUID: String,
        startedAt: Date,
        endedAt: Date,
        pauseIntervals: [PauseInterval] = []
    ) async throws {
        let configuration = HKWorkoutConfiguration()
        configuration.activityType = .traditionalStrengthTraining
        configuration.locationType = .indoor
        let builder = HKWorkoutBuilder(
            healthStore: healthStore, configuration: configuration, device: .local()
        )
        do {
            try await builder.beginCollection(at: startedAt)
            try await builder.addMetadata([HKMetadataKeyExternalUUID: externalUUID])
            // The live session that would have recorded the pause segments is gone, so the
            // minimal save carries them as workout events instead (#57).
            let pauseEvents = HealthKitPauseEventPlan.events(
                intervals: pauseIntervals, startedAt: startedAt, endedAt: endedAt
            ).map { event in
                HKWorkoutEvent(
                    type: event.kind == .pause ? .pause : .resume,
                    dateInterval: DateInterval(start: event.date, end: event.date),
                    metadata: nil
                )
            }
            if !pauseEvents.isEmpty {
                try await builder.addWorkoutEvents(pauseEvents)
            }
            try await builder.endCollection(at: endedAt)
            guard let _ = try await builder.finishWorkout() else {
                throw HealthKitSaveFailure.transient("Health did not return a saved workout.")
            }
        } catch {
            throw Self.classify(error)
        }
    }

    /// Saves the effort sample against the workout found by UUID. Never creates a workout.
    func saveEffort(externalUUID: String, effort: Double) async throws {
        guard let workout = try await workout(externalUUID: externalUUID) else {
            throw HealthKitSaveFailure.transient("The workout is not available yet.")
        }
        guard let type = HKQuantityType.quantityType(forIdentifier: .workoutEffortScore) else {
            throw HealthKitSaveFailure.definitive("Workout effort is not supported here.")
        }
        let sample = HKQuantitySample(
            type: type,
            quantity: HKQuantity(unit: .appleEffortScore(), doubleValue: effort),
            start: workout.startDate,
            end: workout.endDate
        )
        do {
            try await healthStore.save(sample)
            // Saving the score is not enough: Health only associates it with the workout
            // through the explicit effort relationship.
            try await withCheckedThrowingContinuation { continuation in
                healthStore.relateWorkoutEffortSample(
                    sample, with: workout, activity: nil
                ) { success, error in
                    if success {
                        continuation.resume()
                    } else {
                        continuation.resume(
                            throwing: error ?? HealthKitSaveFailure.transient(
                                "The effort score could not be related to the workout."
                            )
                        )
                    }
                }
            }
        } catch {
            // Do not leave an orphan score that a retry would duplicate.
            try? await healthStore.delete(sample)
            throw Self.classify(error)
        }
    }

    func endWithoutSaving() async {
        isEndingIntentionally = true
        session?.end()
        clearSession()
    }

    // MARK: - Private

    private func workout(externalUUID: String) async throws -> HKWorkout? {
        try await withCheckedThrowingContinuation { continuation in
            let predicate = HKQuery.predicateForObjects(
                withMetadataKey: HKMetadataKeyExternalUUID,
                operatorType: .equalTo,
                value: externalUUID
            )
            let query = HKSampleQuery(
                sampleType: HKObjectType.workoutType(),
                predicate: predicate,
                limit: 1,
                sortDescriptors: nil
            ) { _, samples, error in
                if let error {
                    continuation.resume(throwing: Self.classify(error))
                } else {
                    continuation.resume(returning: samples?.first as? HKWorkout)
                }
            }
            healthStore.execute(query)
        }
    }

    private nonisolated static func classify(_ error: Error) -> HealthKitSaveFailure {
        if let failure = error as? HealthKitSaveFailure { return failure }
        let nsError = error as NSError
        guard nsError.domain == HKErrorDomain else {
            return .transient(nsError.localizedDescription)
        }
        guard let code = HKError.Code(rawValue: nsError.code) else {
            return .transient(nsError.localizedDescription)
        }
        switch code {
        case .errorAuthorizationDenied, .errorAuthorizationNotDetermined,
             .errorHealthDataUnavailable, .errorHealthDataRestricted,
             .errorInvalidArgument, .errorUserCanceled,
             .errorAnotherWorkoutSessionStarted, .errorUserExitedWorkoutSession,
             .errorRequiredAuthorizationDenied, .errorWorkoutActivityNotAllowed:
            return .definitive(nsError.localizedDescription)
        default:
            return .transient(nsError.localizedDescription)
        }
    }

    private func clearSession() {
        stopHeartRateQuery()
        session = nil
        builder = nil
        heartRateSince = nil
        onHeartRate?(nil)
    }

    // MARK: - Heart rate

    /// The live builder's statistics are the fallback; an anchored query surfaces each new
    /// heart-rate sample as soon as HealthKit stores it, without changing the sensor cadence.
    private func startHeartRateQuery(from date: Date) {
        stopHeartRateQuery()
        guard let type = HKQuantityType.quantityType(forIdentifier: .heartRate) else {
            return
        }
        let predicate = HKQuery.predicateForSamples(
            withStart: date, end: nil, options: .strictStartDate
        )
        let query = HKAnchoredObjectQuery(
            type: type,
            predicate: predicate,
            anchor: nil,
            limit: HKObjectQueryNoLimit
        ) { [weak self] _, samples, _, _, _ in
            Task { @MainActor in self?.consumeHeartRate(samples) }
        }
        query.updateHandler = { [weak self] _, samples, _, _, _ in
            Task { @MainActor in self?.consumeHeartRate(samples) }
        }
        heartRateQuery = query
        healthStore.execute(query)
    }

    private func stopHeartRateQuery() {
        if let query = heartRateQuery {
            healthStore.stop(query)
        }
        heartRateQuery = nil
    }

    private func consumeHeartRate(_ samples: [HKSample]?) {
        let unit = HKUnit.count().unitDivided(by: .minute())
        let latest = samples?
            .compactMap { $0 as? HKQuantitySample }
            .filter { $0.quantityType == HKQuantityType.quantityType(forIdentifier: .heartRate) }
            .max { $0.endDate < $1.endDate }
        guard let value = latest?.quantity.doubleValue(for: unit) else { return }
        onHeartRate?(Int(value.rounded()))
    }

    private func collectionBegan() {
        guard var gate = startGate else { return }
        let outcome = gate.collectionStarted()
        startGate = gate
        applyStartOutcome(outcome)
    }

    private func sessionStarted() {
        guard var gate = startGate else { return }
        let outcome = gate.sessionStarted()
        startGate = gate
        applyStartOutcome(outcome)
    }

    private func applyStartOutcome(_ outcome: HealthKitStartGate.Outcome) {
        switch outcome {
        case .ready:
            if heartRateQuery == nil, let since = heartRateSince {
                startHeartRateQuery(from: since)
            }
            finishStart(.success(()))
        case .failed:
            finishStart(.failure(LivenessError.notRunning))
            session?.end()
            clearSession()
        case .waiting:
            break
        }
    }

    private func failStart(_ error: Error) async {
        if var gate = startGate {
            _ = gate.failed(error.localizedDescription)
            startGate = gate
        }
        isEndingIntentionally = true
        session?.end()
        clearSession()
        finishStart(.failure(error))
    }

    /// The running session died without this object ending it. Drop the dead builder, report the
    /// loss to the controller so the policy becomes foreground-only and the banner appears.
    private func unexpectedSessionEnd(reason: String?) {
        isEndingIntentionally = true
        session?.end()
        clearSession()
        onSessionEnded?(reason ?? "The Health workout session ended unexpectedly.")
    }

    private func finishStart(_ result: Result<Void, Error>) {
        guard let continuation = startContinuation else { return }
        startContinuation = nil
        timeoutTask?.cancel()
        timeoutTask = nil
        continuation.resume(with: result)
    }

    // MARK: - Delegates

    nonisolated func workoutSession(
        _ workoutSession: HKWorkoutSession,
        didChangeTo toState: HKWorkoutSessionState,
        from fromState: HKWorkoutSessionState,
        date: Date
    ) {
        Task { @MainActor [weak self] in
            guard let self, self.session === workoutSession,
                  !self.isEndingIntentionally else { return }
            switch toState {
            case .running:
                self.sessionStarted()
            case .ended:
                if self.startContinuation != nil {
                    await self.failStart(LivenessError.notRunning)
                } else {
                    self.unexpectedSessionEnd(
                        reason: "The Health workout session ended unexpectedly."
                    )
                }
            default:
                break
            }
        }
    }

    nonisolated func workoutSession(
        _ workoutSession: HKWorkoutSession,
        didFailWithError error: Error
    ) {
        Task { @MainActor [weak self] in
            guard let self, self.session === workoutSession,
                  !self.isEndingIntentionally else { return }
            if self.startContinuation != nil {
                await self.failStart(error)
            } else {
                self.unexpectedSessionEnd(reason: error.localizedDescription)
            }
        }
    }

    nonisolated func workoutBuilder(
        _ workoutBuilder: HKLiveWorkoutBuilder,
        didCollectDataOf collectedTypes: Set<HKSampleType>
    ) {
        Task { @MainActor [weak self] in
            guard let self, let builder = self.builder else { return }
            guard let type = HKQuantityType.quantityType(forIdentifier: .heartRate),
                  collectedTypes.contains(type) else { return }
            let unit = HKUnit.count().unitDivided(by: .minute())
            let bpm = builder.statistics(for: type)?
                .mostRecentQuantity()?
                .doubleValue(for: unit)
            self.onHeartRate?(bpm.map { Int($0.rounded()) })
        }
    }

    nonisolated func workoutBuilderDidCollectEvent(_ workoutBuilder: HKLiveWorkoutBuilder) {}
}
