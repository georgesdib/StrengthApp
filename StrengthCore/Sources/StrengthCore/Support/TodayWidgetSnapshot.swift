import Foundation

/// The last Today state the app published for the Home Screen widget (#55).
///
/// The widget is read-only: it renders this snapshot and never calls the server, a model or a
/// training rule. The snapshot is deliberately small and free of sensitive detail — no illness,
/// injury, health, readiness or credential data is ever written to the shared App Group store,
/// only the display state, the session label/count, the server's coaching cue copy and, while a
/// workout runs, its label and start time. `updatedAt` is shown on the widget so stale data is
/// honest rather than pretending to be live.
public struct TodayWidgetSnapshot: Codable, Equatable, Sendable {
    /// The schema this build writes and the only one it reads back. A snapshot stamped with any
    /// other version is treated as absent, so a future schema can never be misread by this build
    /// (and this schema is never misread after a downgrade).
    public static let currentSchemaVersion = 1

    /// The WidgetKit kind, shared by the widget configuration and the app's timeline reloads.
    public static let widgetKind = "com.georgesdibpersonalteam.StrengthApp.today"

    /// What Today last said, reduced to the five states the widget can show.
    public enum State: String, Codable, Equatable, Sendable {
        /// Today was fetched and no session is issued, running or trained yet.
        case noSession
        /// A plan is issued for the server date and ready to start.
        case ready
        /// A workout is running.
        case inProgress
        /// A session was already trained on the server date.
        case trained
        /// The app has no Today data to publish (never refreshed, or unpaired).
        case unavailable
    }

    public let schemaVersion: Int
    /// When the app last wrote this snapshot. Rendered on the widget as the updated-at line.
    public let updatedAt: Date
    /// The server's date (`yyyy-MM-dd`) the state belongs to, when Today was fetched.
    public let serverDate: String?
    public let state: State
    /// The planned or trained session's label, when one is known.
    public let sessionLabel: String?
    /// The planned session's exercise count, when a plan is issued.
    public let exerciseCount: Int?
    /// The server coaching cue's title, when present. Deterministic server copy, never model text.
    public let coachingTitle: String?
    /// The server coaching cue's body, when present.
    public let coachingBody: String?
    /// The running workout's label, while `state` is `inProgress`.
    public let activeWorkoutLabel: String?
    /// When the running workout started, while `state` is `inProgress`.
    public let activeWorkoutStartedAt: Date?
    /// True while the running workout is paused (#57). Nil/absent on snapshots written before
    /// pause existed; the widget treats that as not paused.
    public let isPaused: Bool?

    public init(
        schemaVersion: Int = TodayWidgetSnapshot.currentSchemaVersion,
        updatedAt: Date,
        serverDate: String?,
        state: State,
        sessionLabel: String?,
        exerciseCount: Int?,
        coachingTitle: String?,
        coachingBody: String?,
        activeWorkoutLabel: String?,
        activeWorkoutStartedAt: Date?,
        isPaused: Bool? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.updatedAt = updatedAt
        self.serverDate = serverDate
        self.state = state
        self.sessionLabel = sessionLabel
        self.exerciseCount = exerciseCount
        self.coachingTitle = coachingTitle
        self.coachingBody = coachingBody
        self.activeWorkoutLabel = activeWorkoutLabel
        self.activeWorkoutStartedAt = activeWorkoutStartedAt
        self.isPaused = isPaused
    }

    /// The same snapshot stamped at a different write time. The coordinator compares content with
    /// the previous stamp so an unchanged republish can be skipped without hiding a real change.
    public func withUpdatedAt(_ date: Date) -> TodayWidgetSnapshot {
        TodayWidgetSnapshot(
            schemaVersion: schemaVersion,
            updatedAt: date,
            serverDate: serverDate,
            state: state,
            sessionLabel: sessionLabel,
            exerciseCount: exerciseCount,
            coachingTitle: coachingTitle,
            coachingBody: coachingBody,
            activeWorkoutLabel: activeWorkoutLabel,
            activeWorkoutStartedAt: activeWorkoutStartedAt,
            isPaused: isPaused
        )
    }
}

/// The plain facts the app hands the snapshot builder. Everything sensitive has already been left
/// out by the caller: there is no illness, injury, health or credential field to pass.
public struct TodayWidgetSnapshotInputs: Equatable, Sendable {
    /// The server date from the last Today fetch; nil when Today was never fetched.
    public var serverDate: String?
    /// The server coaching cue from the last Today fetch, when it sent one.
    public var coaching: CoachingCue?
    /// The issued plan's label, when a plan is issued for the server date.
    public var plannedLabel: String?
    /// The issued plan's exercise count, when a plan is issued for the server date.
    public var plannedExerciseCount: Int?
    /// The running workout's label, when one is running.
    public var activeWorkoutLabel: String?
    /// When the running workout started, when one is running.
    public var activeWorkoutStartedAt: Date?
    /// Whether a workout is running. Kept separate from the label so an unlabelled workout still
    /// reads as in progress rather than as no session.
    public var hasActiveWorkout: Bool
    /// The label of a session already trained on the server date, when one is known.
    public var trainedLabel: String?
    /// Whether a session was already trained on the server date, label or not.
    public var hasTrainedToday: Bool
    /// Whether the running workout is paused (#57). Only meaningful while a workout is active.
    public var isPaused: Bool

    public init(
        serverDate: String? = nil,
        coaching: CoachingCue? = nil,
        plannedLabel: String? = nil,
        plannedExerciseCount: Int? = nil,
        activeWorkoutLabel: String? = nil,
        activeWorkoutStartedAt: Date? = nil,
        hasActiveWorkout: Bool = false,
        trainedLabel: String? = nil,
        hasTrainedToday: Bool = false,
        isPaused: Bool = false
    ) {
        self.serverDate = serverDate
        self.coaching = coaching
        self.plannedLabel = plannedLabel
        self.plannedExerciseCount = plannedExerciseCount
        self.activeWorkoutLabel = activeWorkoutLabel
        self.activeWorkoutStartedAt = activeWorkoutStartedAt
        self.hasActiveWorkout = hasActiveWorkout
        self.trainedLabel = trainedLabel
        self.hasTrainedToday = hasTrainedToday
        self.isPaused = isPaused
    }
}

extension TodayWidgetSnapshot {
    /// Build the snapshot for one publish.
    ///
    /// Precedence: a running workout wins, then an issued plan (a fresh plan after training is
    /// the actionable state), then trained today, then no session yet. With no server date and
    /// nothing running, planned or trained there is nothing honest to show but `unavailable`.
    /// Labels and cue copy are trimmed, and blank copy is dropped rather than rendered.
    public static func make(
        inputs: TodayWidgetSnapshotInputs,
        updatedAt: Date
    ) -> TodayWidgetSnapshot {
        let plannedLabel = cleaned(inputs.plannedLabel)
        let plannedCount = inputs.plannedExerciseCount.flatMap { $0 > 0 ? $0 : nil }
        let hasPlan = plannedLabel != nil || plannedCount != nil
        let state: State
        if inputs.hasActiveWorkout {
            state = .inProgress
        } else if hasPlan {
            state = .ready
        } else if inputs.hasTrainedToday {
            state = .trained
        } else if inputs.serverDate != nil {
            state = .noSession
        } else {
            state = .unavailable
        }
        let sessionLabel: String?
        switch state {
        case .ready:
            sessionLabel = plannedLabel
        case .trained:
            sessionLabel = cleaned(inputs.trainedLabel)
        case .noSession, .inProgress, .unavailable:
            sessionLabel = nil
        }
        return TodayWidgetSnapshot(
            updatedAt: updatedAt,
            serverDate: cleaned(inputs.serverDate),
            state: state,
            sessionLabel: sessionLabel,
            exerciseCount: state == .ready ? plannedCount : nil,
            coachingTitle: cleaned(inputs.coaching?.title),
            coachingBody: cleaned(inputs.coaching?.body),
            activeWorkoutLabel: state == .inProgress ? cleaned(inputs.activeWorkoutLabel) : nil,
            activeWorkoutStartedAt: state == .inProgress ? inputs.activeWorkoutStartedAt : nil,
            isPaused: state == .inProgress && inputs.isPaused ? true : nil
        )
    }

    private static func cleaned(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

/// Reads and writes the Today widget snapshot in the shared App Group defaults.
///
/// The app is the only writer; the widget only reads. A missing App Group entitlement makes
/// `appGroupDefaults` nil, in which case publishing is a no-op and the widget shows its
/// unavailable state instead of crashing or inventing data.
public enum TodayWidgetSnapshotStore {
    /// The App Group defaults shared by the app and the widget extension, when the entitlement
    /// is provisioned for both bundle ids.
    public static var appGroupDefaults: UserDefaults? {
        UserDefaults(suiteName: SharedDefaultsKeys.appGroup)
    }

    /// The last published snapshot, or nil when none was written, it cannot be decoded, or it
    /// carries a schema version this build does not read.
    public static func load(from defaults: UserDefaults) -> TodayWidgetSnapshot? {
        guard let data = defaults.data(forKey: SharedDefaultsKeys.todayWidgetSnapshot) else {
            return nil
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let snapshot = try? decoder.decode(TodayWidgetSnapshot.self, from: data),
              snapshot.schemaVersion == TodayWidgetSnapshot.currentSchemaVersion
        else { return nil }
        return snapshot
    }

    public static func save(_ snapshot: TodayWidgetSnapshot, to defaults: UserDefaults) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(snapshot) else { return }
        defaults.set(data, forKey: SharedDefaultsKeys.todayWidgetSnapshot)
    }

    public static func clear(from defaults: UserDefaults) {
        defaults.removeObject(forKey: SharedDefaultsKeys.todayWidgetSnapshot)
    }
}
