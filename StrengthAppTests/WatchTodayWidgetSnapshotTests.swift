import XCTest
import StrengthCore

/// The watch Today complication snapshot (#56): state mapping, the no-sensitive-fields
/// guarantee, encoding/versioning, the shared-store round trip and day-rollover staleness.
/// The complication view itself is verified on a physical Apple Watch.
final class WatchTodayWidgetSnapshotTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!
    private let updatedAt = Date(timeIntervalSince1970: 1_767_225_600) // 2026-01-01T08:00:00Z

    override func setUp() async throws {
        try await super.setUp()
        suiteName = "watch-today-widget.tests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
        try await super.tearDown()
    }

    // MARK: - State mapping

    func testLoadingPublishesNothing() {
        XCTAssertNil(make(WatchTodayWidgetSnapshotInputs(todayState: .loading)))
        XCTAssertNil(make(WatchTodayWidgetSnapshotInputs(
            todayState: .loading,
            phase: .abandoned
        )))
    }

    func testMissingCredentialsIsUnpaired() {
        let snapshot = make(WatchTodayWidgetSnapshotInputs(
            todayState: .missingCredentials,
            serverDate: "2026-12-22"
        ))
        XCTAssertEqual(snapshot?.state, .unpaired)
        XCTAssertNil(snapshot?.sessionLabel)
        XCTAssertNil(snapshot?.exerciseCount)
    }

    func testNoPlanAndGeneratingAreNoPlan() {
        XCTAssertEqual(
            make(WatchTodayWidgetSnapshotInputs(
                todayState: .noPlan,
                serverDate: "2026-12-22"
            ))?.state,
            .noPlan
        )
        XCTAssertEqual(
            make(WatchTodayWidgetSnapshotInputs(
                todayState: .generating(elapsedSeconds: 12),
                serverDate: "2026-12-22"
            ))?.state,
            .noPlan
        )
    }

    func testReadyPlanCarriesLabelCountAndPlanDate() {
        let snapshot = make(WatchTodayWidgetSnapshotInputs(
            todayState: .ready(plan()),
            serverDate: "2026-12-23"
        ))
        XCTAssertEqual(snapshot?.state, .ready)
        XCTAssertEqual(snapshot?.sessionLabel, "Squat")
        XCTAssertEqual(snapshot?.exerciseCount, 2)
        // The plan's own date wins over the fetch date.
        XCTAssertEqual(snapshot?.serverDate, "2026-12-22")
        XCTAssertEqual(snapshot?.updatedAt, updatedAt)
    }

    func testOfflineWithSavedPlanStaysOfflineWithLabelAndCount() {
        let snapshot = make(WatchTodayWidgetSnapshotInputs(
            todayState: .offline(plan(), detail: "odroid-1.local — No response"),
            serverDate: "2026-12-22"
        ))
        XCTAssertEqual(snapshot?.state, .offline)
        XCTAssertEqual(snapshot?.sessionLabel, "Squat")
        XCTAssertEqual(snapshot?.exerciseCount, 2)
    }

    func testOfflineWithoutPlanAndUnavailableAreOffline() {
        XCTAssertEqual(
            make(WatchTodayWidgetSnapshotInputs(
                todayState: .offline(nil, detail: "odroid-1.local — timed out")
            ))?.state,
            .offline
        )
        XCTAssertEqual(
            make(WatchTodayWidgetSnapshotInputs(
                todayState: .unavailable("The plan could not be loaded.")
            ))?.state,
            .offline
        )
    }

    func testRunningPhasesWinOverToday() {
        for phase in [WatchExecutionPhase.starting, .active, .finishing, .readOnly] {
            let snapshot = make(WatchTodayWidgetSnapshotInputs(
                todayState: .ready(plan()),
                phase: phase,
                serverDate: "2026-12-22",
                workoutLabel: "  Bench  "
            ))
            XCTAssertEqual(snapshot?.state, .inProgress, "\(phase)")
            XCTAssertEqual(snapshot?.sessionLabel, "Bench")
            XCTAssertNil(snapshot?.exerciseCount)
        }
    }

    func testPausedRunningWorkoutCarriesPausedFlag() {
        let snapshot = make(WatchTodayWidgetSnapshotInputs(
            todayState: .noPlan,
            phase: .active,
            serverDate: "2026-12-22",
            workoutLabel: "Squat",
            isPaused: true
        ))
        XCTAssertEqual(snapshot?.state, .inProgress)
        XCTAssertEqual(snapshot?.isPaused, true)
        XCTAssertEqual(snapshot?.sessionLabel, "Squat")
    }

    func testFinishedAndCompletedElsewhereAreTrained() {
        for phase in [WatchExecutionPhase.finished, .ended(.completed)] {
            let snapshot = make(WatchTodayWidgetSnapshotInputs(
                todayState: .noPlan,
                phase: phase,
                serverDate: "2026-12-22",
                workoutLabel: "Squat"
            ))
            XCTAssertEqual(snapshot?.state, .trained, "\(phase)")
            XCTAssertEqual(snapshot?.sessionLabel, "Squat")
        }
    }

    func testAbandonedFallsThroughToToday() {
        for phase in [WatchExecutionPhase.abandoned, .ended(.abandoned), .ended(.unavailable)] {
            let snapshot = make(WatchTodayWidgetSnapshotInputs(
                todayState: .ready(plan()),
                phase: phase,
                serverDate: "2026-12-22",
                workoutLabel: "Squat"
            ))
            XCTAssertEqual(snapshot?.state, .ready, "\(phase)")
        }
    }

    func testTrainedSurvivesNoPlanRefreshForSameServerDateOnly() {
        let kept = make(WatchTodayWidgetSnapshotInputs(
            todayState: .noPlan,
            serverDate: "2026-12-22",
            previousTrainedLabel: "Squat",
            previousTrainedServerDate: "2026-12-22"
        ))
        XCTAssertEqual(kept?.state, .trained)
        XCTAssertEqual(kept?.sessionLabel, "Squat")

        let nextDay = make(WatchTodayWidgetSnapshotInputs(
            todayState: .noPlan,
            serverDate: "2026-12-23",
            previousTrainedLabel: "Squat",
            previousTrainedServerDate: "2026-12-22"
        ))
        XCTAssertEqual(nextDay?.state, .noPlan)
        XCTAssertNil(nextDay?.sessionLabel)
    }

    func testBlankLabelsAndEmptyPlansDropDetail() {
        let snapshot = make(WatchTodayWidgetSnapshotInputs(
            todayState: .ready(plan(sessionType: "  ", items: [])),
            serverDate: "2026-12-22"
        ))
        XCTAssertEqual(snapshot?.state, .ready)
        XCTAssertNil(snapshot?.sessionLabel)
        XCTAssertNil(snapshot?.exerciseCount)
    }

    // MARK: - Staleness

    func testReadyAndTrainedGoStaleAfterTheirDay() {
        let ready = WatchTodayWidgetSnapshot(
            updatedAt: updatedAt,
            serverDate: "2026-12-22",
            state: .ready,
            sessionLabel: "Squat",
            exerciseCount: 5
        )
        XCTAssertFalse(ready.isStale(onDeviceDate: "2026-12-22"))
        XCTAssertTrue(ready.isStale(onDeviceDate: "2026-12-23"))

        let trained = ready.withUpdatedAt(updatedAt)
        let trainedSnapshot = WatchTodayWidgetSnapshot(
            updatedAt: trained.updatedAt,
            serverDate: "2026-12-22",
            state: .trained,
            sessionLabel: "Squat",
            exerciseCount: nil
        )
        XCTAssertTrue(trainedSnapshot.isStale(onDeviceDate: "2026-12-23"))
    }

    func testRunningAndDatelessSnapshotsDoNotGoStale() {
        let running = WatchTodayWidgetSnapshot(
            updatedAt: updatedAt,
            serverDate: "2026-12-22",
            state: .inProgress,
            sessionLabel: "Squat",
            exerciseCount: nil
        )
        // A workout may legitimately cross midnight.
        XCTAssertFalse(running.isStale(onDeviceDate: "2026-12-23"))

        let dateless = WatchTodayWidgetSnapshot(
            updatedAt: updatedAt,
            serverDate: nil,
            state: .ready,
            sessionLabel: "Squat",
            exerciseCount: 5
        )
        XCTAssertFalse(dateless.isStale(onDeviceDate: "2026-12-23"))
    }

    // MARK: - Encoding, versioning and the shared store

    func testStoreRoundTrip() throws {
        let snapshot = try XCTUnwrap(make(WatchTodayWidgetSnapshotInputs(
            todayState: .ready(plan()),
            serverDate: "2026-12-22"
        )))
        WatchTodayWidgetSnapshotStore.save(snapshot, to: defaults)
        XCTAssertEqual(WatchTodayWidgetSnapshotStore.load(from: defaults), snapshot)
        WatchTodayWidgetSnapshotStore.clear(from: defaults)
        XCTAssertNil(WatchTodayWidgetSnapshotStore.load(from: defaults))
    }

    func testMissingAndCorruptPayloadsAreAbsent() {
        XCTAssertNil(WatchTodayWidgetSnapshotStore.load(from: defaults))
        defaults.set(
            Data("not json".utf8),
            forKey: SharedDefaultsKeys.watchTodayWidgetSnapshot
        )
        XCTAssertNil(WatchTodayWidgetSnapshotStore.load(from: defaults))
    }

    func testOtherSchemaVersionsAreAbsent() {
        let future = WatchTodayWidgetSnapshot(
            schemaVersion: WatchTodayWidgetSnapshot.currentSchemaVersion + 1,
            updatedAt: updatedAt,
            serverDate: "2026-12-22",
            state: .ready,
            sessionLabel: "Squat",
            exerciseCount: 5
        )
        WatchTodayWidgetSnapshotStore.save(future, to: defaults)
        XCTAssertNil(WatchTodayWidgetSnapshotStore.load(from: defaults))
    }

    func testVersionOneFixtureDecodes() throws {
        let json = """
        {"schemaVersion":1,"updatedAt":"2026-12-22T08:00:00Z","serverDate":"2026-12-22",\
        "state":"ready","sessionLabel":"Squat","exerciseCount":5}
        """
        defaults.set(
            Data(json.utf8),
            forKey: SharedDefaultsKeys.watchTodayWidgetSnapshot
        )
        let snapshot = try XCTUnwrap(WatchTodayWidgetSnapshotStore.load(from: defaults))
        XCTAssertEqual(snapshot.state, .ready)
        XCTAssertEqual(snapshot.sessionLabel, "Squat")
        XCTAssertEqual(snapshot.exerciseCount, 5)
    }

    func testEncodedSnapshotCarriesNoSensitiveFields() throws {
        // Even an offline detail naming the host, and a plan full of loads, reduce to the
        // display fields only: no host, load, heart-rate, health, credential or coaching key
        // or value reaches the shared store.
        let snapshot = try XCTUnwrap(make(WatchTodayWidgetSnapshotInputs(
            todayState: .offline(plan(), detail: "odroid-1.local — token refused"),
            serverDate: "2026-12-22",
            workoutLabel: "Squat"
        )))
        WatchTodayWidgetSnapshotStore.save(snapshot, to: defaults)
        let data = try XCTUnwrap(
            defaults.data(forKey: SharedDefaultsKeys.watchTodayWidgetSnapshot)
        )
        let text = try XCTUnwrap(String(data: data, encoding: .utf8))
        for forbidden in [
            "odroid", "token", "heart", "health", "credential", "coaching",
            "load", "100 kg", "issuedPlanID", "plan-1", "execution",
        ] {
            XCTAssertFalse(
                text.localizedCaseInsensitiveContains(forbidden),
                "snapshot leaked \(forbidden): \(text)"
            )
        }
        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: data) as? [String: Any]
        )
        XCTAssertEqual(
            Set(object.keys),
            ["schemaVersion", "updatedAt", "serverDate", "state", "sessionLabel", "exerciseCount"]
        )
    }

    // MARK: - Helpers

    private func make(
        _ inputs: WatchTodayWidgetSnapshotInputs
    ) -> WatchTodayWidgetSnapshot? {
        WatchTodayWidgetSnapshot.make(inputs: inputs, updatedAt: updatedAt)
    }

    private func plan(
        sessionType: String = "Squat",
        items: [WatchPlanItemSummary]? = nil
    ) -> WatchPlanSummary {
        WatchPlanSummary(
            issuedPlanID: "plan-1",
            forDate: "2026-12-22",
            sessionType: sessionType,
            items: items ?? [
                WatchPlanItemSummary(
                    id: "item-1",
                    exerciseLabel: "Squat",
                    setsLabel: "3",
                    repsLabel: "5",
                    loadLabel: "100 kg",
                    effortLabel: "RIR 2",
                    restLabel: "180s rest"
                ),
                WatchPlanItemSummary(
                    id: "item-2",
                    exerciseLabel: "Bench Press",
                    setsLabel: "3",
                    repsLabel: "8",
                    loadLabel: "60 kg",
                    effortLabel: "RIR 2",
                    restLabel: "120s rest"
                ),
            ],
            warnings: [],
            expiresAt: "2026-12-23T00:00:00Z",
            executionID: "execution-1"
        )
    }
}
