import XCTest

@testable import StrengthApp
@testable import StrengthCore

@MainActor
final class WorkoutAutomationTests: XCTestCase {
    private var defaults: UserDefaults!
    private var opener: StubShortcutOpener!
    private var automation: WorkoutAutomation!
    private var sceneRunner: StubSceneRunner!
    private var suite = ""

    override func setUp() async throws {
        try await super.setUp()
        // A per-test suite: XCTest can run test methods concurrently, and a shared domain would let
        // one test clear another's shortcuts mid-flight.
        suite = "com.georgesdibpersonalteam.StrengthApp.tests.automation.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
        defaults.removePersistentDomain(forName: suite)
        opener = StubShortcutOpener()
        sceneRunner = StubSceneRunner()
        automation = WorkoutAutomation(defaults: defaults, opener: opener, sceneRunner: sceneRunner)
        // The historical tests exercise the direct-run path; the confirmation tests set this
        // back on explicitly.
        automation.confirmScenes = false
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
        try await super.tearDown()
    }

    func testFiresOncePerSessionAndEvent() async {
        automation.startShortcut = "Gym lights"

        let first = await automation.handle(.started, sessionID: "w1")
        let second = await automation.handle(.started, sessionID: "w1")
        XCTAssertTrue(first)
        XCTAssertFalse(second)

        XCTAssertEqual(opener.urls.count, 1)
        XCTAssertEqual(opener.urls.first?.query, "name=Gym%20lights")
    }

    func testStartAndEndAreSeparateChannels() async {
        automation.startShortcut = "Lights on"
        automation.endShortcut = "Lights off"

        let start = await automation.handle(.started, sessionID: "w1")
        let end = await automation.handle(.ended, sessionID: "w1")
        XCTAssertTrue(start)
        XCTAssertTrue(end)

        XCTAssertEqual(opener.urls.count, 2)
        XCTAssertEqual(opener.urls.map(\.query), ["name=Lights%20on", "name=Lights%20off"])
    }

    func testEmptyNameIsOff() async {
        automation.startShortcut = "   "

        let fired = await automation.handle(.started, sessionID: "w1")
        XCTAssertFalse(fired)
        XCTAssertTrue(opener.urls.isEmpty)
    }

    func testDifferentSessionsBothFire() async {
        automation.startShortcut = "Gym lights"

        let first = await automation.handle(.started, sessionID: "w1")
        let second = await automation.handle(.started, sessionID: "w2")
        XCTAssertTrue(first)
        XCTAssertTrue(second)

        XCTAssertEqual(opener.urls.count, 2)
    }

    func testRefusedOpenKeepsTheWorkoutUnaffectedAndAllowsRetry() async {
        automation.startShortcut = "Gym lights"
        opener.result = false

        let refused = await automation.handle(.started, sessionID: "w1")
        XCTAssertFalse(refused)
        // A refused URL is not remembered, so a later transition can try again.
        opener.result = true
        let retried = await automation.handle(.started, sessionID: "w1")
        XCTAssertTrue(retried)
        XCTAssertEqual(opener.urls.count, 2)
    }

    func testSceneRunsBeforeTheShortcut() async {
        let scene = SceneSelection(homeID: "h1", sceneID: "s1", label: "Home — Gym")
        automation.startScene = scene
        automation.startShortcut = "Gym lights"

        let ran = await automation.handle(.started, sessionID: "w1")

        XCTAssertTrue(ran)
        XCTAssertEqual(sceneRunner.ran.map(\.sceneID), ["s1"])
        XCTAssertEqual(opener.urls.count, 1)
        XCTAssertEqual(automation.startScene?.label, "Home — Gym")
    }

    func testSceneFiresOncePerEvent() async {
        automation.startScene = SceneSelection(homeID: "h1", sceneID: "s1", label: "Home — Gym")

        let first = await automation.handle(.started, sessionID: "w1")
        let second = await automation.handle(.started, sessionID: "w1")

        XCTAssertTrue(first)
        XCTAssertFalse(second)
        XCTAssertEqual(sceneRunner.ran.count, 1)
    }

    func testRefusedSceneIsRetried() async {
        automation.startScene = SceneSelection(homeID: "h1", sceneID: "s1", label: "Home — Gym")
        sceneRunner.result = false

        let refused = await automation.handle(.started, sessionID: "w1")
        XCTAssertFalse(refused)
        sceneRunner.result = true
        let retried = await automation.handle(.started, sessionID: "w1")
        XCTAssertTrue(retried)
        XCTAssertEqual(sceneRunner.ran.count, 2)
    }

    func testSceneAsksBeforeRunningAndHoldsTheShortcut() async throws {
        automation.confirmScenes = true
        automation.startScene = SceneSelection(homeID: "h1", sceneID: "s1", label: "Home — Gym")
        automation.startShortcut = "Gym lights"

        let ran = await automation.handle(.started, sessionID: "w1")
        XCTAssertFalse(ran)
        XCTAssertTrue(sceneRunner.ran.isEmpty, "the scene waits for confirmation")
        XCTAssertTrue(opener.urls.isEmpty, "the Shortcut keeps its place behind the scene")
        let request = try XCTUnwrap(automation.pendingConfirmations.first)

        await automation.confirm(request)

        XCTAssertEqual(sceneRunner.ran.map(\.sceneID), ["s1"])
        XCTAssertEqual(opener.urls.count, 1)
        XCTAssertTrue(automation.pendingConfirmations.isEmpty)

        // The scene and the Shortcut each fired once for this session and event.
        let again = await automation.handle(.started, sessionID: "w1")
        XCTAssertFalse(again)
        XCTAssertEqual(sceneRunner.ran.count, 1)
        XCTAssertEqual(opener.urls.count, 1)
    }

    func testSkippingASceneStillRunsTheShortcutAndStopsAsking() async throws {
        automation.confirmScenes = true
        automation.startScene = SceneSelection(homeID: "h1", sceneID: "s1", label: "Home — Gym")
        automation.startShortcut = "Gym lights"

        _ = await automation.handle(.started, sessionID: "w1")
        let request = try XCTUnwrap(automation.pendingConfirmations.first)
        await automation.skip(request)

        XCTAssertTrue(sceneRunner.ran.isEmpty)
        XCTAssertEqual(opener.urls.count, 1)
        XCTAssertTrue(automation.pendingConfirmations.isEmpty)

        let again = await automation.handle(.started, sessionID: "w1")
        XCTAssertFalse(again)
        XCTAssertTrue(automation.pendingConfirmations.isEmpty)
        XCTAssertEqual(opener.urls.count, 1)
    }

    func testSceneSelectionRoundTripsThroughJSON() {
        let scene = SceneSelection(homeID: "h1", sceneID: "s1", label: "Home — Gym")
        XCTAssertEqual(SceneSelection.decode(scene.jsonString), scene)
        XCTAssertNil(SceneSelection.decode(nil))
        XCTAssertNil(SceneSelection.decode("not json"))
    }

    func testSceneSelectionDerivesNamesFromTheLabel() {
        let scene = SceneSelection(homeID: "h1", sceneID: "s1", label: "Home — Gym")
        XCTAssertEqual(scene.homeName, "Home")
        XCTAssertEqual(scene.sceneName, "Gym")

        let plain = SceneSelection(homeID: "h1", sceneID: "s1", label: "Gym")
        XCTAssertEqual(plain.homeName, "Gym")
        XCTAssertEqual(plain.sceneName, "Gym")

        let nested = SceneSelection(homeID: "h1", sceneID: "s1", label: "Home — Gym — Evening")
        XCTAssertEqual(nested.homeName, "Home")
        XCTAssertEqual(nested.sceneName, "Gym — Evening")
    }

    func testRunnerReportsWhyASceneDidNotRun() async {
        sceneRunner.result = false
        let outcome = await sceneRunner.runDetailed(
            SceneSelection(homeID: "h1", sceneID: "s1", label: "Home — Gym")
        )
        XCTAssertEqual(outcome.kind, .failed)
        XCTAssertFalse(outcome.succeeded)

        sceneRunner.result = true
        let ran = await sceneRunner.runDetailed(
            SceneSelection(homeID: "h1", sceneID: "s1", label: "Home — Gym")
        )
        XCTAssertEqual(ran.kind, .ran)
        XCTAssertTrue(ran.succeeded)
    }

    func testSceneMappingMessageTreatsEmptyAsNone() throws {
        let start = "{\"homeID\":\"h1\",\"label\":\"Home — Gym\"}"
        let message = WatchSceneMapping.message(start: start, end: nil)
        let decoded = try XCTUnwrap(WatchSceneMapping.decode(message))
        XCTAssertEqual(decoded.start, start)
        XCTAssertNil(decoded.end)

        XCTAssertNotNil(WatchSceneMapping.decode(WatchSceneMapping.message(start: nil, end: start)))
        XCTAssertNil(WatchSceneMapping.decode(["kind": "relay"]))
        XCTAssertNil(WatchSceneMapping.decode(["kind": WatchSceneMapping.kind, "start": "x"]))
    }

    func testSceneMappingCarriesTheConfirmationChoice() throws {
        let message = WatchSceneMapping.message(start: "x", end: nil, confirm: true)
        let decoded = try XCTUnwrap(WatchSceneMapping.decode(message))
        XCTAssertEqual(decoded.confirm, true)
        XCTAssertNil(WatchSceneMapping.decode(
            WatchSceneMapping.message(start: "x", end: nil)
        )?.confirm)
    }

    func testURLShape() {
        let url = WorkoutAutomation.url(forShortcutNamed: "Lights & fan")
        XCTAssertEqual(url?.scheme, "shortcuts")
        XCTAssertEqual(url?.host, "run-shortcut")
        XCTAssertEqual(url?.query, "name=Lights%20%26%20fan")
    }


    @MainActor
    func testHomesWaitersWakeEveryCallerAndAllowEarlyLoad() async {
        let waiters = HomesWaiters()
        async let first: Void = waiters.wait(timeout: 5)
        async let second: Void = waiters.wait(timeout: 5)
        await Task.yield()
        waiters.markLoaded()
        _ = await (first, second)
        XCTAssertTrue(waiters.loaded)

        let alreadyLoaded = HomesWaiters()
        alreadyLoaded.markLoaded()
        await alreadyLoaded.wait(timeout: 5)
        XCTAssertTrue(alreadyLoaded.loaded)
    }
}

@MainActor
private final class StubSceneRunner: SceneRunning {
    var ran: [SceneSelection] = []
    var result = true

    func scenes() async -> [SceneSelection] { [] }

    func run(_ selection: SceneSelection) async -> Bool {
        ran.append(selection)
        return result
    }
}

private final class StubShortcutOpener: ShortcutURLOpening {
    var urls: [URL] = []
    var result = true

    func open(_ url: URL) async -> Bool {
        urls.append(url)
        return result
    }
}
