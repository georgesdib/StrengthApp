import XCTest
import StrengthCore
@testable import StrengthApp

/// Pause/resume (#57): state transitions on both devices, duplicate taps, relaunch while
/// paused, rest freeze/resume-remaining, mirror rules, replay idempotency and the HealthKit
/// pause-segment plan. Folder-synced into `StrengthAppTests`, the target `scripts/ci.sh` runs.
@MainActor
final class WorkoutPauseTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    private func at(_ seconds: TimeInterval) -> Date { t0.addingTimeInterval(seconds) }

    // MARK: - Core state

    func testDuplicatePauseAndResumeAreNoOps() {
        var state = WorkoutPauseState(workoutId: "w1", owner: .phone, updatedAt: t0)
        XCTAssertTrue(state.pause(at: at(60)))
        XCTAssertFalse(state.pause(at: at(120)), "a duplicate pause tap changes nothing")
        XCTAssertEqual(state.intervals.count, 1)
        XCTAssertEqual(state.pausedAt, at(60))
        XCTAssertTrue(state.resume(at: at(180)))
        XCTAssertFalse(state.resume(at: at(240)), "a duplicate resume tap changes nothing")
        XCTAssertEqual(state.intervals.first?.endedAt, at(180))
    }

    func testElapsedFreezesWhilePausedAndExcludesEveryPause() {
        var state = WorkoutPauseState(workoutId: "w1", owner: .watch, updatedAt: t0)
        state.pause(at: at(600))
        XCTAssertEqual(state.activeElapsedSeconds(startedAt: t0, at: at(900)), 600)
        XCTAssertEqual(
            state.activeElapsedSeconds(startedAt: t0, at: at(3600)), 600,
            "the clock holds still however long the pause runs"
        )
        state.resume(at: at(3600))
        state.pause(at: at(3900))
        state.resume(at: at(4200))
        XCTAssertEqual(state.activeElapsedSeconds(startedAt: t0, at: at(4500)), 1200)
    }

    func testPausedSecondsOnlyChargesTheOverlap() {
        var state = WorkoutPauseState(workoutId: "w1", owner: .phone, updatedAt: t0)
        state.pause(at: at(100))
        state.resume(at: at(400))
        XCTAssertEqual(state.pausedSeconds(from: at(500), to: at(900), at: at(900)), 0)
        XCTAssertEqual(state.pausedSeconds(from: at(300), to: at(900), at: at(900)), 100)
    }

    func testMirrorAcceptsOnlyNewerOtherOwnerSameWorkout() {
        let mine = WorkoutPauseState(workoutId: "w1", owner: .watch, updatedAt: at(100))
        var paused = WorkoutPauseState(workoutId: "w1", owner: .phone, updatedAt: at(50))
        paused.pause(at: at(200))
        XCTAssertTrue(mine.shouldMirror(paused, as: .watch))
        XCTAssertFalse(mine.shouldMirror(paused, as: .phone), "the owner never mirrors itself")
        var stale = WorkoutPauseState(workoutId: "w1", owner: .phone, updatedAt: at(50))
        stale.pause(at: at(80))
        XCTAssertFalse(mine.shouldMirror(stale, as: .watch), "a stale delivery is ignored")
        var other = WorkoutPauseState(workoutId: "w2", owner: .phone, updatedAt: at(50))
        other.pause(at: at(200))
        XCTAssertFalse(mine.shouldMirror(other, as: .watch))
    }

    func testPauseStateCodableRoundTrip() throws {
        var state = WorkoutPauseState(workoutId: "w1", owner: .watch, updatedAt: t0)
        state.pause(at: at(60))
        let data = try JSONEncoder().encode(state)
        XCTAssertEqual(try JSONDecoder().decode(WorkoutPauseState.self, from: data), state)
    }

    // MARK: - HealthKit pause segments

    func testHealthKitPlanWithNoPausesIsTheLegacySave() {
        XCTAssertTrue(
            HealthKitPauseEventPlan.events(intervals: [], startedAt: t0, endedAt: at(3600))
                .isEmpty
        )
        XCTAssertEqual(
            HealthKitPauseEventPlan.activeSeconds(intervals: [], startedAt: t0, endedAt: at(3600)),
            3600
        )
    }

    func testHealthKitPlanMapsIntervalsToPauseResumeEvents() {
        let intervals = [
            PauseInterval(startedAt: at(600), endedAt: at(900)),
            PauseInterval(startedAt: at(1800), endedAt: at(2100)),
        ]
        let events = HealthKitPauseEventPlan.events(
            intervals: intervals, startedAt: t0, endedAt: at(3600)
        )
        XCTAssertEqual(events.map(\.kind), [.pause, .resume, .pause, .resume])
        XCTAssertEqual(events.map(\.date), [at(600), at(900), at(1800), at(2100)])
        XCTAssertEqual(
            HealthKitPauseEventPlan.activeSeconds(
                intervals: intervals, startedAt: t0, endedAt: at(3600)
            ),
            3000,
            "the saved duration excludes both pauses"
        )
    }

    func testHealthKitPlanMergesOverlapsAndClipsToTheWorkout() {
        let intervals = [
            PauseInterval(startedAt: at(-300), endedAt: at(300)),
            PauseInterval(startedAt: at(200), endedAt: at(500)),
            PauseInterval(startedAt: at(3300), endedAt: at(7200)),
        ]
        let merged = HealthKitPauseEventPlan.mergedIntervals(
            intervals, startedAt: t0, endedAt: at(3600)
        )
        XCTAssertEqual(merged.count, 2)
        XCTAssertEqual(merged.first?.startedAt, t0)
        XCTAssertEqual(merged.first?.endedAt, at(500))
        XCTAssertEqual(merged.last?.endedAt, at(3600))
    }

    func testHealthKitPlanTrailingPauseRunsToTheWorkoutEnd() {
        let intervals = [PauseInterval(startedAt: at(3000))]
        let events = HealthKitPauseEventPlan.events(
            intervals: intervals, startedAt: t0, endedAt: at(3600)
        )
        XCTAssertEqual(events.map(\.kind), [.pause], "no resume marker at the end instant")
        XCTAssertEqual(events.first?.date, at(3000))
        XCTAssertEqual(
            HealthKitPauseEventPlan.activeSeconds(
                intervals: intervals, startedAt: t0, endedAt: at(3600)
            ),
            3000
        )
    }

    // MARK: - Phone coordinator

    private final class EventRecorder {
        var events: [ExecutionEvent] = []
    }

    private func makeCoordinator(
        defaults: UserDefaults,
        recorder: EventRecorder
    ) -> PauseCoordinator {
        let coordinator = PauseCoordinator(defaults: defaults)
        coordinator.recordEvent = { event in
            recorder.events.append(event)
            return true
        }
        return coordinator
    }

    func testPhoneOwnedPauseResumeEmitsOneEventPerTransition() {
        let defaults = UserDefaults(suiteName: "pause-\(UUID().uuidString)")!
        let recorder = EventRecorder()
        let coordinator = makeCoordinator(defaults: defaults, recorder: recorder)
        coordinator.bind(workoutId: "w1", ownerDeviceId: "phone-1", watchDeviceId: "watch-1")
        XCTAssertTrue(coordinator.canControl)
        XCTAssertTrue(coordinator.pause(at: at(60)))
        XCTAssertFalse(coordinator.pause(at: at(120)), "duplicate tap is a no-op")
        XCTAssertTrue(coordinator.isPaused)
        XCTAssertTrue(coordinator.resume(at: at(360)))
        XCTAssertFalse(coordinator.resume(at: at(420)), "duplicate tap is a no-op")
        XCTAssertEqual(recorder.events.map(\.eventType), [.workoutPaused, .workoutResumed])
        XCTAssertEqual(
            coordinator.activeElapsedSeconds(startedAt: t0, at: at(660)), 360,
            "the five paused minutes never count"
        )
    }

    func testPhonePauseDoesNotCommitWhenTheEventCannotBeRecorded() {
        let defaults = UserDefaults(suiteName: "pause-\(UUID().uuidString)")!
        let coordinator = PauseCoordinator(defaults: defaults)
        coordinator.recordEvent = { _ in false }
        coordinator.bind(workoutId: "w1", ownerDeviceId: nil, watchDeviceId: "watch-1")
        XCTAssertFalse(coordinator.pause(at: at(60)))
        XCTAssertFalse(coordinator.isPaused, "durable-first: no event, no pause")
    }

    func testPhoneRelaunchWhilePausedRestoresThePause() {
        let defaults = UserDefaults(suiteName: "pause-\(UUID().uuidString)")!
        let recorder = EventRecorder()
        let first = makeCoordinator(defaults: defaults, recorder: recorder)
        first.bind(workoutId: "w1", ownerDeviceId: nil, watchDeviceId: "watch-1")
        XCTAssertTrue(first.pause(at: at(60)))

        let relaunched = PauseCoordinator(defaults: defaults)
        relaunched.bind(workoutId: "w1", ownerDeviceId: nil, watchDeviceId: "watch-1")
        XCTAssertTrue(relaunched.isPaused)
        XCTAssertEqual(relaunched.state?.pausedAt, at(60))
        XCTAssertEqual(relaunched.activeElapsedSeconds(startedAt: t0, at: at(3600)), 60)
    }

    func testWatchOwnedSessionRequestsWatchAndMirrorsWithoutEvents() {
        let defaults = UserDefaults(suiteName: "pause-\(UUID().uuidString)")!
        let recorder = EventRecorder()
        let coordinator = makeCoordinator(defaults: defaults, recorder: recorder)
        var requests: [PauseControlRequest] = []
        coordinator.requestRemoteControl = { request in
            requests.append(request)
            return true
        }
        coordinator.bind(workoutId: "w1", ownerDeviceId: "watch-1", watchDeviceId: "watch-1")
        XCTAssertTrue(coordinator.canControl)
        XCTAssertTrue(coordinator.pause(at: at(60)))
        XCTAssertEqual(requests.last?.action, .pause)
        XCTAssertEqual(requests.last?.workoutId, "w1")
        XCTAssertFalse(coordinator.isPaused, "the phone waits for the watch's authoritative mirror")

        var mirrored = WorkoutPauseState(workoutId: "w1", owner: .watch, updatedAt: t0)
        mirrored.pause(at: at(120))
        XCTAssertTrue(coordinator.applyMirror(mirrored))
        XCTAssertTrue(coordinator.isPaused)
        XCTAssertTrue(coordinator.resume(at: at(180)))
        XCTAssertEqual(requests.last?.action, .resume)
        XCTAssertTrue(coordinator.isPaused, "resume waits for the watch's mirror too")
        XCTAssertFalse(coordinator.applyMirror(mirrored), "a duplicate delivery is a no-op")

        mirrored.resume(at: at(600))
        XCTAssertTrue(coordinator.applyMirror(mirrored))
        XCTAssertFalse(coordinator.isPaused)
        XCTAssertTrue(recorder.events.isEmpty, "mirroring emits no event; the watch recorded it")
        XCTAssertEqual(coordinator.pauseIntervals(forWorkoutId: "w1").count, 1)
    }

    func testWatchRequestAppliesOnPhoneOwnerAndEmitsEvent() {
        let defaults = UserDefaults(suiteName: "pause-\(UUID().uuidString)")!
        let recorder = EventRecorder()
        let coordinator = makeCoordinator(defaults: defaults, recorder: recorder)
        coordinator.bind(workoutId: "w1", ownerDeviceId: "phone-1", watchDeviceId: "watch-1")

        let pauseRequest = PauseControlRequest(workoutId: "w1", action: .pause)
        XCTAssertTrue(coordinator.handleControlRequest(pauseRequest))
        XCTAssertTrue(coordinator.isPaused)
        XCTAssertFalse(coordinator.handleControlRequest(pauseRequest), "duplicate request is a no-op")
        let resumeRequest = PauseControlRequest(workoutId: "w1", action: .resume)
        XCTAssertTrue(coordinator.handleControlRequest(resumeRequest))
        XCTAssertFalse(coordinator.isPaused)
        XCTAssertEqual(recorder.events.map(\.eventType), [.workoutPaused, .workoutResumed])

        XCTAssertFalse(coordinator.handleControlRequest(
            PauseControlRequest(workoutId: "other", action: .pause)
        ))
        XCTAssertEqual(recorder.events.count, 2)
    }

    func testPauseControlRequestMessageRoundTrip() {
        let request = PauseControlRequest(workoutId: "w1", action: .resume)
        let decoded = PauseControlRequest.decode(request.message)
        XCTAssertEqual(decoded, request)
        XCTAssertEqual(decoded?.requestId, request.requestId)
        XCTAssertNil(PauseControlRequest.decode(["kind": "other"]))
        XCTAssertNil(PauseControlRequest.decode([
            "kind": PauseControlRequest.messageKind,
            "request_id": "r1",
            "workout_id": "",
            "action": "pause",
        ]))
    }

    // MARK: - Phone rest freeze

    func testPhoneRestFreezesAndResumesWithItsRemainingTime() {
        let defaults = UserDefaults(suiteName: "pause-rest-\(UUID().uuidString)")!
        let timer = RestTimerModel(defaults: defaults)
        let anchor = Date().addingTimeInterval(-30)
        timer.start(seconds: 120, startedAt: anchor, workoutId: "w1")
        timer.pause(at: anchor.addingTimeInterval(30))
        XCTAssertTrue(timer.isPaused)
        XCTAssertEqual(timer.remainingSeconds, 90)
        timer.pause(at: anchor.addingTimeInterval(60))
        XCTAssertEqual(timer.remainingSeconds, 90, "a duplicate pause moves nothing")
        timer.extend(by: 15)
        XCTAssertEqual(timer.remainingSeconds, 90, "extend is refused while paused")
        XCTAssertNil(
            RestActivityStore.extend(by: 15, in: defaults),
            "the Lock Screen cannot extend a frozen rest"
        )
        XCTAssertNil(
            RestActivityStore.skip(in: defaults),
            "the Lock Screen cannot skip a frozen rest"
        )
        XCTAssertNil(timer.finish(), "a frozen rest cannot be finished")

        timer.resume(at: anchor.addingTimeInterval(630))
        XCTAssertFalse(timer.isPaused)
        XCTAssertEqual(timer.endDate, anchor.addingTimeInterval(720))
        let result = timer.finish(
            outcome: "completed", endedAt: anchor.addingTimeInterval(720)
        )
        XCTAssertEqual(result?.actualSeconds, 120, "the ten paused minutes are not rest")
    }

    func testPhoneRelaunchWhilePausedRestoresTheFrozenRest() {
        let defaults = UserDefaults(suiteName: "pause-rest-\(UUID().uuidString)")!
        let anchor = Date().addingTimeInterval(-30)
        let first = RestTimerModel(defaults: defaults)
        first.start(seconds: 120, startedAt: anchor, workoutId: "w1")
        first.pause(at: anchor.addingTimeInterval(30))

        let relaunched = RestTimerModel(defaults: defaults)
        XCTAssertNil(
            relaunched.restore(workoutId: "w1"),
            "a frozen rest never completes while the app is gone"
        )
        XCTAssertTrue(relaunched.isPaused)
        XCTAssertEqual(relaunched.remainingSeconds, 90)
    }

    // MARK: - Watch engine

    private var fileURL: URL!
    private var clock: Date!
    private var store: OfflineCaptureStore!

    override func setUp() async throws {
        try await super.setUp()
        fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("pause-engine-\(UUID().uuidString).json")
        clock = ServerClock.parse("2026-11-07T16:00:00+00:00")!
        store = OfflineCaptureStore(fileURL: fileURL, now: { [unowned self] in self.clock })
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: fileURL)
        try await super.tearDown()
    }

    private static func workoutJSON(owner: String) -> String {
        """
        {"workout_id":"workout-1","for_date":"2026-11-07","session_type":"squat",
         "status":"in_progress",
         "plan":{"for_date":"2026-11-07","session_type":"squat",
           "items":[{"order_index":0,"exercise_id":"competition_squat","sets":3,
             "reps_low":5,"load_kg":140.0,"rir_target":2,"rest_s":120}]},
         "sets":[],"forms":[],"elapsed_seconds":0,"owner_device_id":"\(owner)",
         "plan_revision":0,"started_at":"2026-11-07T16:00:00+00:00"}
        """
    }

    private func makeEngine(owner: String) throws -> WatchExecutionEngine {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let workout = try decoder.decode(
            WorkoutDetail.self, from: Data(Self.workoutJSON(owner: owner).utf8)
        )
        _ = try store.setActiveWorkout(workout)
        _ = try store.setSession(WatchSessionRecord(
            sessionUUID: "session-1",
            deviceId: "watch-1",
            startedAt: clock,
            planRevision: 0,
            clockOffsetSeconds: 0
        ))
        let engine = WatchExecutionEngine(
            client: IOSAPIClient(transport: AsyncStubTransport { _ in (200, Data()) }),
            store: store,
            now: { [unowned self] in self.clock }
        )
        try engine.restore()
        return engine
    }

    private func queuedEvents() throws -> [ExecutionEvent] {
        try store.load().operations.flatMap { operation -> [ExecutionEvent] in
            guard case .executionEvents(let events) = operation.body else { return [] }
            return events
        }
    }

    func testWatchOwnedPauseResumeTransitionsAndDuplicateTaps() throws {
        let engine = try makeEngine(owner: "watch-1")
        XCTAssertTrue(engine.canControlPause)
        clock = clock.addingTimeInterval(600)
        XCTAssertTrue(try engine.pauseWorkout())
        XCTAssertFalse(try engine.pauseWorkout(), "duplicate tap is a no-op")
        XCTAssertTrue(engine.isPaused)
        clock = clock.addingTimeInterval(3600)
        XCTAssertEqual(
            engine.sessionRecord?.elapsedSeconds(at: clock) ?? -1, 600, accuracy: 1,
            "the elapsed clock is frozen"
        )
        XCTAssertTrue(try engine.resumeWorkout())
        XCTAssertFalse(try engine.resumeWorkout(), "duplicate tap is a no-op")
        XCTAssertEqual(
            try queuedEvents().map(\.eventType), [.workoutPaused, .workoutResumed]
        )
    }

    func testWatchBlocksLoggingCorrectionsAndFinishWhilePaused() async throws {
        let engine = try makeEngine(owner: "watch-1")
        XCTAssertTrue(try engine.pauseWorkout())
        let capture = engine.recordSet(WatchExecutionEngine.SetEntry(
            exerciseId: "competition_squat", planItemIndex: 0,
            setIndex: 1, loadKg: 140, reps: 5, rir: 2
        ))
        XCTAssertFalse(capture.persisted)
        let finish = await engine.finish(sessionRpe: 7, session: nil)
        guard case .conflict(let code, _) = finish else {
            return XCTFail("finish must be refused while paused, got \(finish)")
        }
        XCTAssertEqual(code, "paused")
        XCTAssertTrue(try engine.resumeWorkout())
        let after = engine.recordSet(WatchExecutionEngine.SetEntry(
            exerciseId: "competition_squat", planItemIndex: 0,
            setIndex: 1, loadKg: 140, reps: 5, rir: 2
        ))
        XCTAssertTrue(after.persisted, "logging works again after resume")
    }

    func testWatchRestFreezesAndResumesWithItsRemainingTime() throws {
        let engine = try makeEngine(owner: "watch-1")
        try engine.startRest(seconds: 120, planItemIndex: 0)
        clock = clock.addingTimeInterval(30)
        XCTAssertTrue(try engine.pauseWorkout())
        clock = clock.addingTimeInterval(3600)
        XCTAssertEqual(engine.restRemaining(at: clock) ?? -1, 90, accuracy: 1)
        XCTAssertFalse(engine.restIsComplete(at: clock))
        try engine.extendRest(by: 15)
        XCTAssertEqual(
            engine.restRemaining(at: clock) ?? -1, 90, accuracy: 1,
            "extend is refused while paused"
        )
        XCTAssertTrue(try engine.resumeWorkout())
        clock = clock.addingTimeInterval(90)
        XCTAssertTrue(engine.restIsComplete(at: clock), "the remaining 90 s run after resume")
    }

    func testWatchRelaunchWhilePausedRestoresThePause() throws {
        let engine = try makeEngine(owner: "watch-1")
        try engine.startRest(seconds: 120, planItemIndex: 0)
        clock = clock.addingTimeInterval(30)
        XCTAssertTrue(try engine.pauseWorkout())

        let relaunched = WatchExecutionEngine(
            client: IOSAPIClient(transport: AsyncStubTransport { _ in (200, Data()) }),
            store: store,
            now: { [unowned self] in self.clock }
        )
        try relaunched.restore()
        XCTAssertTrue(relaunched.isPaused)
        clock = clock.addingTimeInterval(3600)
        XCTAssertEqual(relaunched.restRemaining(at: clock) ?? -1, 90, accuracy: 1)
        XCTAssertEqual(
            relaunched.sessionRecord?.elapsedSeconds(at: clock) ?? -1, 30, accuracy: 1
        )
    }

    func testPhoneOwnedSessionCannotPauseOnTheWatchButMirrors() throws {
        let engine = try makeEngine(owner: "phone-1")
        XCTAssertFalse(engine.canControlPause, "the engine itself only applies watch-owned transitions")
        XCTAssertFalse(try engine.pauseWorkout())

        try engine.startRest(seconds: 120, planItemIndex: 0)
        var mirrored = WorkoutPauseState(
            workoutId: "workout-1", owner: .phone, updatedAt: clock
        )
        clock = clock.addingTimeInterval(30)
        mirrored.pause(at: clock)
        let payload = try XCTUnwrap(RemoteExecutionPayload(
            workout: try XCTUnwrap(engine.workout),
            revision: 1,
            pause: mirrored
        ))
        XCTAssertTrue(engine.applyRemote(payload, deviceID: "watch-1"))
        XCTAssertTrue(engine.isPaused, "the phone's pause mirrors to the watch")
        clock = clock.addingTimeInterval(3600)
        XCTAssertEqual(engine.restRemaining(at: clock) ?? -1, 90, accuracy: 1)
        XCTAssertFalse(
            try queuedEvents().contains { $0.eventType == .workoutPaused },
            "mirroring emits no event; the phone recorded it"
        )

        mirrored.resume(at: clock)
        let resumed = try XCTUnwrap(RemoteExecutionPayload(
            workout: try XCTUnwrap(engine.workout),
            revision: 2,
            pause: mirrored
        ))
        XCTAssertTrue(engine.applyRemote(resumed, deviceID: "watch-1"))
        XCTAssertFalse(engine.isPaused)
        clock = clock.addingTimeInterval(90)
        XCTAssertTrue(engine.restIsComplete(at: clock))
    }

    // MARK: - Replay idempotency

    func testPauseEventReplayKeepsOneQueuedCopyWithItsOriginalID() throws {
        let engine = try makeEngine(owner: "watch-1")
        XCTAssertTrue(try engine.pauseWorkout())
        let queued = try queuedEvents().filter { $0.eventType == .workoutPaused }
        XCTAssertEqual(queued.count, 1)
        let event = try XCTUnwrap(queued.first)

        // Re-appending the same event (a replay after a lost acknowledgement) must not queue a
        // second copy: the batch carries the id once and the server deduplicates by it.
        var capture = try store.load()
        try OfflineCaptureStore.appendExecutionEvents(
            [event],
            workoutId: "workout-1",
            activeWorkout: engine.workout,
            to: &capture,
            now: clock
        )
        let replayed = capture.operations.flatMap { operation -> [ExecutionEvent] in
            guard case .executionEvents(let events) = operation.body else { return [] }
            return events
        }.filter { $0.eventType == .workoutPaused }
        XCTAssertEqual(replayed.map(\.eventId), [event.eventId])
    }

    func testPauseEventEncodingRoundTripsThroughTheRelayShape() throws {
        var state = WorkoutPauseState(workoutId: "workout-1", owner: .watch, updatedAt: t0)
        state.pause(at: at(60))
        let event = state.event(paused: true, at: at(60))
        let data = try JSONEncoder().encode(event)
        let decoded = try JSONDecoder().decode(ExecutionEvent.self, from: data)
        XCTAssertEqual(decoded.eventId, event.eventId)
        XCTAssertEqual(decoded.eventType, .workoutPaused)
        XCTAssertEqual(decoded.occurredAt, event.occurredAt)
    }
}
