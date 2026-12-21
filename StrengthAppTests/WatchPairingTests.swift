import XCTest
import WatchConnectivity
@testable import StrengthApp
import StrengthCore

@MainActor
private final class FakeWatchConnectivity: WatchConnectivitySession {
    weak var delegate: WatchConnectivitySessionDelegate?
    var isSupported = true
    var isPaired = true
    var isWatchAppInstalled = true
    var isReachable = true
    var activationState: WCSessionActivationState = .activated
    var receivedApplicationContext: [String: Any] = [:]
    private(set) var updates: [[String: Any]] = []
    private(set) var userInfos: [[String: Any]] = []
    private(set) var fileTransfers: [(URL, [String: Any])] = []

    func activate() {
        activationState = .activated
        delegate?.watchConnectivityDidChange()
    }

    func updateApplicationContext(_ context: [String: Any]) throws {
        updates.append(context)
    }

    func transferUserInfo(_ userInfo: [String: Any]) {
        userInfos.append(userInfo)
    }

    func transferFile(_ fileURL: URL, metadata: [String: Any]) {
        fileTransfers.append((fileURL, metadata))
    }

    func sendMessage(
        _ message: [String: Any],
        replyHandler: (([String: Any]) -> Void)?,
        errorHandler: ((Error) -> Void)?
    ) {
        replyHandler?([
            "kind": "spike_reply",
            "request_id": message["request_id"] as? String ?? "",
        ])
    }

    func receive(_ context: [String: Any]) {
        delegate?.watchConnectivityDidReceive(context)
    }
}

@MainActor
final class WatchPairingTests: XCTestCase {
    private func makeStore() -> (PairedStore, UserDefaults, String) {
        let suite = "WatchPairingTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let store = PairedStore(defaults: defaults)
        store.homeServerURL = "http://home.local:8000"
        return (store, defaults, suite)
    }

    private func mintBody(epoch: Int) -> Data {
        Data("""
        {
          "device": {
            "device_id": "watch-\(epoch)",
            "label": "Apple Watch",
            "kind": "watch",
            "parent_device_id": "phone-1",
            "credential_epoch": \(epoch)
          },
          "token": "watch-token-\(epoch)",
          "created_at": "2026-11-10T20:00:00+00:00",
          "replaced_device_id": null
        }
        """.utf8)
    }

    private func activeWatchBody(epoch: Int) -> Data {
        Data("""
        {
          "devices": [
            {
              "device_id": "watch-\(epoch)",
              "label": "Apple Watch",
              "kind": "watch",
              "parent_device_id": "phone-1",
              "credential_epoch": \(epoch),
              "created_at": "2026-11-10T20:00:00+00:00",
              "last_seen_at": null,
              "revoked_at": null
            }
          ]
        }
        """.utf8)
    }

    private func makeCoordinator(
        store: PairedStore,
        connectivity: FakeWatchConnectivity
    ) -> (WatchPairingCoordinator, StubTransport, () -> Int) {
        var mintCount = 0
        let transport = StubTransport { request in
            let path = request.url?.path ?? ""
            if request.httpMethod == "POST", path == "/api/ios/v1/devices/watch" {
                mintCount += 1
                return (201, self.mintBody(epoch: mintCount))
            }
            if request.httpMethod == "GET", path == "/api/ios/v1/devices" {
                return (200, self.activeWatchBody(epoch: max(1, mintCount)))
            }
            if request.httpMethod == "DELETE", path.hasPrefix("/api/ios/v1/devices/") {
                return (200, Data("""
                {
                  "device_id": "watch-1",
                  "revoked_at": "2026-11-10T20:01:00+00:00",
                  "already_revoked": false,
                  "revoked_watch_ids": ["watch-1"]
                }
                """.utf8))
            }
            return (404, Data())
        }
        let client = IOSAPIClient(transport: transport)
        let coordinator = WatchPairingCoordinator(
            client: client,
            store: store,
            connectivity: connectivity
        )
        return (coordinator, transport, { mintCount })
    }

    private var phoneSession: IOSSession {
        IOSSession(
            baseURL: URL(string: "http://home.local:8000")!,
            token: "phone-token",
            deviceID: "phone-1"
        )
    }

    private var awayPhoneSession: IOSSession {
        IOSSession(
            baseURL: URL(string: "http://away.local:8000")!,
            token: "phone-token",
            deviceID: "phone-1"
        )
    }

    func testWatchMintIdempotencyKeyRotatesAfterReceiptWindow() async {
        let (store, defaults, suite) = makeStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        store.watchMintIdempotencyKey = "expired-mint-key"
        store.watchMintIdempotencyKeyCreatedAt = Date().addingTimeInterval(-2 * 60 * 60)
        let connectivity = FakeWatchConnectivity()
        var persistedKeyAtSend: String?
        var persistedCreatedAtAtSend: Date?
        let transport = StubTransport { request in
            guard request.httpMethod == "POST",
                  request.url?.path == "/api/ios/v1/devices/watch" else {
                return (404, Data())
            }
            persistedKeyAtSend = store.watchMintIdempotencyKey
            persistedCreatedAtAtSend = store.watchMintIdempotencyKeyCreatedAt
            return (201, self.mintBody(epoch: 1))
        }
        let coordinator = WatchPairingCoordinator(
            client: IOSAPIClient(transport: transport),
            store: store,
            connectivity: connectivity
        )
        coordinator.start(session: phoneSession, homeBaseURL: store.homeServerURL)

        await coordinator.pair()

        let request = transport.requests.first {
            $0.url?.path == "/api/ios/v1/devices/watch"
        }
        let key = request?.value(forHTTPHeaderField: "Idempotency-Key")
        XCTAssertNotNil(key)
        XCTAssertNotEqual(key, "expired-mint-key")
        XCTAssertEqual(persistedKeyAtSend, key)
        XCTAssertEqual(
            persistedCreatedAtAtSend?.timeIntervalSinceNow ?? 0,
            0,
            accuracy: 5
        )
        // Adopting the minted credential clears the key for the next deliberate mint.
        XCTAssertNil(store.watchMintIdempotencyKey)
        XCTAssertNil(store.watchMintIdempotencyKeyCreatedAt)
    }

    func testPairSendsTokenThenAckMarksPaired() async {
        let (store, defaults, suite) = makeStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        let connectivity = FakeWatchConnectivity()
        let (coordinator, _, mintCount) = makeCoordinator(
            store: store, connectivity: connectivity
        )
        coordinator.start(session: phoneSession, homeBaseURL: store.homeServerURL)

        XCTAssertEqual(coordinator.phase, .notPaired)
        await coordinator.pair()

        XCTAssertEqual(mintCount(), 1)
        XCTAssertEqual(coordinator.phase, .waiting)
        XCTAssertEqual(coordinator.link?.epoch, 1)
        XCTAssertEqual(coordinator.link?.ackEpoch, 0)
        XCTAssertEqual(connectivity.updates.last?["epoch"] as? Int, 1)
        XCTAssertEqual(connectivity.updates.last?["token"] as? String, "watch-token-1")
        XCTAssertEqual(store.watchLink?.deviceID, "watch-1")

        let ack = WatchAcknowledgement(
            ackEpoch: 1, configVersion: 1, deviceID: "watch-1", status: .ready
        )
        connectivity.receive(ack.dictionary)

        XCTAssertEqual(coordinator.phase, .paired)
        XCTAssertEqual(coordinator.link?.ackEpoch, 1)
        XCTAssertEqual(store.watchLink?.ackEpoch, 1)
        XCTAssertEqual(connectivity.updates.last?["status"] as? String, "ready")
        XCTAssertNil(
            connectivity.updates.last?["token"],
            "the acknowledged token is overwritten out of the application-context slot"
        )

        let persisted = UserDefaults(suiteName: suite)!
            .data(forKey: "ios.watch.link")
            .flatMap { String(data: $0, encoding: .utf8) } ?? ""
        XCTAssertFalse(persisted.contains("watch-token"))

        let updatesBeforeProbe = connectivity.updates.count
        await coordinator.foreground(session: phoneSession, homeBaseURL: store.homeServerURL)
        XCTAssertEqual(connectivity.updates.count, updatesBeforeProbe + 1)
        XCTAssertNil(connectivity.updates.last?["token"])
        XCTAssertEqual(connectivity.updates.last?["epoch"] as? Int, 1)
    }

    func testDuplicateAcknowledgementDoesNotRepeatTheTokenlessContext() async {
        let (store, defaults, suite) = makeStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        let connectivity = FakeWatchConnectivity()
        let (coordinator, _, mintCount) = makeCoordinator(
            store: store, connectivity: connectivity
        )
        coordinator.start(session: phoneSession, homeBaseURL: store.homeServerURL)
        await coordinator.pair()

        let ack = WatchAcknowledgement(
            ackEpoch: 1, configVersion: 1, deviceID: "watch-1", status: .ready
        )
        connectivity.receive(ack.dictionary)
        let updatesAfterFirstAck = connectivity.updates.count
        XCTAssertNil(connectivity.updates.last?["token"])

        connectivity.receive(ack.dictionary)

        XCTAssertEqual(connectivity.updates.count, updatesAfterFirstAck)
        XCTAssertEqual(mintCount(), 1)
        XCTAssertEqual(coordinator.phase, .paired)
    }

    func testRevokedAcknowledgementClearsTheTokenBearingContext() async {
        let (store, defaults, suite) = makeStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        let connectivity = FakeWatchConnectivity()
        let (coordinator, _, _) = makeCoordinator(
            store: store, connectivity: connectivity
        )
        coordinator.start(session: phoneSession, homeBaseURL: store.homeServerURL)
        await coordinator.pair()
        XCTAssertEqual(connectivity.updates.last?["token"] as? String, "watch-token-1")

        connectivity.receive(WatchAcknowledgement(
            ackEpoch: 1, configVersion: 1, deviceID: "watch-1", status: .revoked
        ).dictionary)

        XCTAssertEqual(coordinator.phase, .revoked)
        XCTAssertEqual(coordinator.link?.revoked, true)
        XCTAssertEqual(connectivity.updates.last?["status"] as? String, "revoked")
        XCTAssertNil(connectivity.updates.last?["token"])
    }

    func testDelayedReadyAcknowledgementDoesNotResurrectARevokedLink() async {
        let (store, defaults, suite) = makeStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        let connectivity = FakeWatchConnectivity()
        let (coordinator, _, mintCount) = makeCoordinator(
            store: store, connectivity: connectivity
        )
        coordinator.start(session: phoneSession, homeBaseURL: store.homeServerURL)
        await coordinator.pair()
        let ready = WatchAcknowledgement(
            ackEpoch: 1, configVersion: 1, deviceID: "watch-1", status: .ready
        )
        connectivity.receive(ready.dictionary)
        await coordinator.revoke()
        let updatesAfterRevoke = connectivity.updates.count

        connectivity.receive(ready.dictionary)

        XCTAssertEqual(coordinator.phase, .revoked)
        XCTAssertEqual(coordinator.link?.revoked, true)
        XCTAssertEqual(connectivity.updates.count, updatesAfterRevoke)
        XCTAssertEqual(mintCount(), 1)
    }

    func testRevokeFailsClosedWhenTheServerDoesNotConfirm() async {
        let (store, defaults, suite) = makeStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        let connectivity = FakeWatchConnectivity()
        var deleteCount = 0
        var deleteFails = true
        let transport = StubTransport { request in
            let path = request.url?.path ?? ""
            if request.httpMethod == "POST", path == "/api/ios/v1/devices/watch" {
                return (201, self.mintBody(epoch: 1))
            }
            if request.httpMethod == "DELETE", path.hasPrefix("/api/ios/v1/devices/") {
                deleteCount += 1
                if deleteFails {
                    throw URLError(.timedOut)
                }
                return (200, Data(#"{"device_id":"watch-1","revoked_at":"2026-11-10T20:01:00+00:00","already_revoked":false}"#.utf8))
            }
            return (404, Data())
        }
        let coordinator = WatchPairingCoordinator(
            client: IOSAPIClient(transport: transport),
            store: store,
            connectivity: connectivity
        )
        coordinator.start(session: phoneSession, homeBaseURL: store.homeServerURL)
        await coordinator.pair()
        connectivity.receive(WatchAcknowledgement(
            ackEpoch: 1, configVersion: 1, deviceID: "watch-1", status: .ready
        ).dictionary)

        await coordinator.revoke()

        XCTAssertEqual(coordinator.phase, .revoked)
        XCTAssertEqual(coordinator.link?.revoked, true)
        XCTAssertEqual(connectivity.updates.last?["status"] as? String, "revoked")
        XCTAssertNil(connectivity.updates.last?["token"])
        XCTAssertTrue(coordinator.errorMessage?.contains("did not confirm") == true)
        XCTAssertEqual(deleteCount, 1)

        deleteFails = false
        await coordinator.foreground(session: phoneSession, homeBaseURL: store.homeServerURL)

        XCTAssertEqual(deleteCount, 2, "foreground retries the idempotent server revocation")
        XCTAssertNil(coordinator.errorMessage)
    }

    func testWatchAPICallsUseHomeWhenPhoneSessionIsAway() async throws {
        let (store, defaults, suite) = makeStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        let connectivity = FakeWatchConnectivity()
        let (coordinator, transport, _) = makeCoordinator(
            store: store, connectivity: connectivity
        )
        coordinator.start(session: awayPhoneSession, homeBaseURL: store.homeServerURL)
        await coordinator.pair()
        XCTAssertEqual(coordinator.phase, .waiting)

        connectivity.receive(WatchAcknowledgement(
            ackEpoch: 1, configVersion: 1, deviceID: "watch-1", status: .ready
        ).dictionary)
        await coordinator.foreground(
            session: awayPhoneSession,
            homeBaseURL: store.homeServerURL
        )
        await coordinator.revoke()

        XCTAssertFalse(transport.requests.isEmpty)
        XCTAssertTrue(transport.requests.allSatisfy { $0.url?.host == "home.local" })
        XCTAssertTrue(transport.requests.contains { $0.url?.path == "/api/ios/v1/devices/watch" })
        XCTAssertTrue(transport.requests.contains { $0.url?.path == "/api/ios/v1/devices" })
        XCTAssertTrue(transport.requests.contains {
            $0.httpMethod == "DELETE" && $0.url?.path == "/api/ios/v1/devices/watch-1"
        })
        XCTAssertEqual(coordinator.phase, .revoked)
    }

    func testHomeUnavailableDoesNotMintThroughAway() async {
        let (store, defaults, suite) = makeStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        let connectivity = FakeWatchConnectivity()
        var awayMintCount = 0
        let transport = StubTransport { request in
            if request.url?.host == "away.local" {
                awayMintCount += 1
                return (201, self.mintBody(epoch: 99))
            }
            throw URLError(.cannotConnectToHost)
        }
        let client = IOSAPIClient(transport: transport)
        let coordinator = WatchPairingCoordinator(
            client: client,
            store: store,
            connectivity: connectivity
        )
        coordinator.start(session: awayPhoneSession, homeBaseURL: store.homeServerURL)

        await coordinator.pair()

        XCTAssertEqual(awayMintCount, 0)
        XCTAssertEqual(coordinator.phase, .notPaired)
        XCTAssertTrue(coordinator.errorMessage?.contains("Home Server") == true)
        XCTAssertEqual(transport.requests.count, 1)
        XCTAssertEqual(transport.requests.first?.url?.host, "home.local")
    }

    func testHomeAuthenticationFailureDoesNotFallBackToAway() async {
        let (store, defaults, suite) = makeStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        let connectivity = FakeWatchConnectivity()
        var awayMintCount = 0
        let transport = StubTransport { request in
            if request.url?.host == "away.local" {
                awayMintCount += 1
                return (201, self.mintBody(epoch: 99))
            }
            return (401, Data("{}".utf8))
        }
        let client = IOSAPIClient(transport: transport)
        let coordinator = WatchPairingCoordinator(
            client: client,
            store: store,
            connectivity: connectivity
        )
        coordinator.start(session: awayPhoneSession, homeBaseURL: store.homeServerURL)

        await coordinator.pair()

        XCTAssertEqual(awayMintCount, 0)
        XCTAssertTrue(coordinator.errorMessage?.contains("Home Server rejected") == true)
        XCTAssertEqual(transport.requests.count, 1)
        XCTAssertEqual(transport.requests.first?.url?.host, "home.local")
    }

    func testConfigChangeSendsSameEpochWithoutToken() async {
        let (store, defaults, suite) = makeStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        let connectivity = FakeWatchConnectivity()
        let (coordinator, _, _) = makeCoordinator(store: store, connectivity: connectivity)
        coordinator.start(session: phoneSession, homeBaseURL: store.homeServerURL)
        await coordinator.pair()
        connectivity.receive(WatchAcknowledgement(
            ackEpoch: 1, configVersion: 1, deviceID: "watch-1", status: .ready
        ).dictionary)

        store.bumpWatchConfigVersion()
        await coordinator.configurationChanged(homeBaseURL: store.homeServerURL)

        let update = connectivity.updates.last
        XCTAssertEqual(update?["epoch"] as? Int, 1)
        XCTAssertEqual(update?["configVersion"] as? Int, 2)
        XCTAssertNil(update?["token"])
        XCTAssertEqual(update?["homeBaseURL"] as? String, "http://home.local:8000")
    }

    private func watchAck(
        epoch: Int = 1,
        config: Int,
        device: String = "watch-1",
        status: WatchCredentialStatus = .ready,
        home: String? = "http://home.local:8000"
    ) -> [String: Any] {
        WatchAcknowledgement(
            ackEpoch: epoch,
            configVersion: config,
            deviceID: device,
            status: status,
            homeBaseURL: home
        ).dictionary
    }

    func testWatchConfigAheadOfPhoneIsRebaselinedAndApplied() async {
        let (store, defaults, suite) = makeStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        let connectivity = FakeWatchConnectivity()
        let (coordinator, _, _) = makeCoordinator(store: store, connectivity: connectivity)
        coordinator.start(session: phoneSession, homeBaseURL: store.homeServerURL)
        await coordinator.pair()

        connectivity.receive(watchAck(config: 5))
        try? await Task.sleep(nanoseconds: 20_000_000)

        XCTAssertEqual(coordinator.phase, .configuring)
        XCTAssertEqual(store.watchConfigVersion, 6)
        XCTAssertEqual(connectivity.updates.last?["configVersion"] as? Int, 6)
        XCTAssertTrue(connectivity.updates.last?["token"] == nil)

        connectivity.receive(watchAck(config: 6))
        XCTAssertEqual(coordinator.phase, .paired)
    }

    func testPhoneConfigResetBelowWatchRebaselines() async {
        let (store, defaults, suite) = makeStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        store.watchConfigVersion = 1
        let connectivity = FakeWatchConnectivity()
        let (coordinator, _, _) = makeCoordinator(store: store, connectivity: connectivity)
        coordinator.start(session: phoneSession, homeBaseURL: store.homeServerURL)
        await coordinator.pair()

        connectivity.receive(watchAck(config: 9))
        try? await Task.sleep(nanoseconds: 20_000_000)

        XCTAssertEqual(store.watchConfigVersion, 10)
        XCTAssertNotEqual(coordinator.phase, .paired)
        connectivity.receive(watchAck(config: 10))
        XCTAssertEqual(coordinator.phase, .paired)
    }

    func testOldHomeURLIsRebaselinedAndEventuallyApplied() async {
        let (store, defaults, suite) = makeStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        let connectivity = FakeWatchConnectivity()
        let (coordinator, _, _) = makeCoordinator(store: store, connectivity: connectivity)
        coordinator.start(session: phoneSession, homeBaseURL: store.homeServerURL)
        await coordinator.pair()

        connectivity.receive(watchAck(config: 1, home: "http://old.local:8000"))
        try? await Task.sleep(nanoseconds: 20_000_000)

        XCTAssertNotEqual(coordinator.phase, .paired)
        XCTAssertEqual(store.watchConfigVersion, 2)
        XCTAssertEqual(connectivity.updates.last?["homeBaseURL"] as? String, "http://home.local:8000")
        XCTAssertEqual(connectivity.updates.last?["configVersion"] as? Int, 2)

        connectivity.receive(watchAck(config: 2))
        XCTAssertEqual(coordinator.phase, .paired)
    }

    func testDuplicateConfigurationAcknowledgementIsIdempotent() async {
        let (store, defaults, suite) = makeStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        let connectivity = FakeWatchConnectivity()
        let (coordinator, _, _) = makeCoordinator(store: store, connectivity: connectivity)
        coordinator.start(session: phoneSession, homeBaseURL: store.homeServerURL)
        await coordinator.pair()
        connectivity.receive(watchAck(config: 1))
        XCTAssertEqual(coordinator.phase, .paired)
        let updateCount = connectivity.updates.count

        connectivity.receive(watchAck(config: 1))
        XCTAssertEqual(coordinator.phase, .paired)
        XCTAssertEqual(connectivity.updates.count, updateCount)
    }

    func testConfigurationReconciliationIsBounded() async {
        let (store, defaults, suite) = makeStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        let connectivity = FakeWatchConnectivity()
        let (coordinator, _, _) = makeCoordinator(store: store, connectivity: connectivity)
        coordinator.start(session: phoneSession, homeBaseURL: store.homeServerURL)
        await coordinator.pair()

        connectivity.receive(watchAck(config: 9, home: "http://old.local:8000"))
        try? await Task.sleep(nanoseconds: 20_000_000)
        connectivity.receive(watchAck(config: 9, home: "http://old.local:8000"))
        try? await Task.sleep(nanoseconds: 20_000_000)
        let updateCount = connectivity.updates.count

        connectivity.receive(watchAck(config: 9, home: "http://old.local:8000"))
        XCTAssertEqual(connectivity.updates.count, updateCount)
        XCTAssertNotEqual(coordinator.phase, .paired)
        XCTAssertTrue(coordinator.errorMessage?.contains("configuration") == true)
    }

    func testMissingAckTriggersANewEpoch() async {
        let (store, defaults, suite) = makeStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        let connectivity = FakeWatchConnectivity()
        let (coordinator, _, mintCount) = makeCoordinator(
            store: store, connectivity: connectivity
        )
        coordinator.start(session: phoneSession, homeBaseURL: store.homeServerURL)
        await coordinator.pair()
        XCTAssertEqual(mintCount(), 1)

        connectivity.receive(WatchAcknowledgement(
            ackEpoch: 1, configVersion: 1, deviceID: "watch-1", status: .missing
        ).dictionary)

        for _ in 0..<50 where mintCount() < 2 {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(mintCount(), 2)
        XCTAssertEqual(coordinator.link?.epoch, 2)
        XCTAssertEqual(coordinator.phase, .waiting)
        XCTAssertEqual(connectivity.updates.last?["token"] as? String, "watch-token-2")
    }

    func testDifferentDeviceAckWithHigherEpochRequestsFreshMintAndConverges() async {
        let (store, defaults, suite) = makeStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        let connectivity = FakeWatchConnectivity()
        let (coordinator, _, mintCount) = makeCoordinator(
            store: store, connectivity: connectivity
        )
        coordinator.start(session: phoneSession, homeBaseURL: store.homeServerURL)
        await coordinator.pair()
        connectivity.receive(WatchAcknowledgement(
            ackEpoch: 1, configVersion: 1, deviceID: "watch-1", status: .ready
        ).dictionary)
        XCTAssertEqual(coordinator.phase, .paired)

        // The watch still holds a different device credential. A tokenless probe cannot
        // replace it, so the phone must mint a fresh epoch and send the token.
        connectivity.receive(WatchAcknowledgement(
            ackEpoch: 99, configVersion: 1, deviceID: "watch-stale", status: .ready
        ).dictionary)

        for _ in 0..<50 where mintCount() < 2 {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(mintCount(), 2)
        XCTAssertEqual(coordinator.link?.epoch, 2)
        XCTAssertNotEqual(coordinator.phase, .paired)
        XCTAssertEqual(connectivity.updates.last?["token"] as? String, "watch-token-2")

        connectivity.receive(WatchAcknowledgement(
            ackEpoch: 2, configVersion: 1, deviceID: "watch-2", status: .ready
        ).dictionary)
        XCTAssertEqual(coordinator.phase, .paired)
        XCTAssertEqual(coordinator.link?.ackEpoch, 2)
    }

    func testDifferentDeviceAckWithLowerEpochRequestsFreshMint() async {
        let (store, defaults, suite) = makeStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        let connectivity = FakeWatchConnectivity()
        let (coordinator, _, mintCount) = makeCoordinator(
            store: store, connectivity: connectivity
        )
        coordinator.start(session: phoneSession, homeBaseURL: store.homeServerURL)
        await coordinator.pair()
        connectivity.receive(watchAck(config: 1))

        connectivity.receive(WatchAcknowledgement(
            ackEpoch: 0, configVersion: 1, deviceID: "watch-stale", status: .ready
        ).dictionary)
        for _ in 0..<50 where mintCount() < 2 {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(mintCount(), 2)
        XCTAssertNotEqual(coordinator.phase, .paired)
        XCTAssertEqual(connectivity.updates.last?["token"] as? String, "watch-token-2")
    }

    func testSameDeviceStaleReadyAckRequestsFreshMint() async {
        let (store, defaults, suite) = makeStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        let connectivity = FakeWatchConnectivity()
        let (coordinator, _, mintCount) = makeCoordinator(
            store: store, connectivity: connectivity
        )
        coordinator.start(session: phoneSession, homeBaseURL: store.homeServerURL)
        await coordinator.pair()
        XCTAssertEqual(coordinator.link?.ackEpoch, 0)

        // Simulate app termination after minting but before the acknowledgement: the phone
        // has lost the in-memory token, so a stale watch ack must trigger a fresh mint.
        coordinator.stop()
        coordinator.start(session: phoneSession, homeBaseURL: store.homeServerURL)

        connectivity.receive(WatchAcknowledgement(
            ackEpoch: 0, configVersion: 1, deviceID: "watch-1", status: .ready
        ).dictionary)
        for _ in 0..<50 where mintCount() < 2 {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(mintCount(), 2)
        XCTAssertEqual(coordinator.link?.epoch, 2)
        XCTAssertNotEqual(coordinator.phase, .paired)
    }

    func testDelayedSameDeviceStaleAckAfterPairedDoesNotMint() async {
        let (store, defaults, suite) = makeStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        let connectivity = FakeWatchConnectivity()
        let (coordinator, _, mintCount) = makeCoordinator(
            store: store, connectivity: connectivity
        )
        coordinator.start(session: phoneSession, homeBaseURL: store.homeServerURL)
        await coordinator.pair()
        connectivity.receive(watchAck(config: 1))
        XCTAssertEqual(coordinator.phase, .paired)

        connectivity.receive(WatchAcknowledgement(
            ackEpoch: 0, configVersion: 1, deviceID: "watch-1", status: .ready
        ).dictionary)

        XCTAssertEqual(mintCount(), 1)
        XCTAssertEqual(coordinator.phase, .paired)
    }

    func testMissingAckForDifferentDeviceRequestsFreshMint() async {
        let (store, defaults, suite) = makeStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        let connectivity = FakeWatchConnectivity()
        let (coordinator, _, mintCount) = makeCoordinator(
            store: store, connectivity: connectivity
        )
        coordinator.start(session: phoneSession, homeBaseURL: store.homeServerURL)
        await coordinator.pair()
        connectivity.receive(watchAck(config: 1))

        connectivity.receive(WatchAcknowledgement(
            ackEpoch: 1, configVersion: 1, deviceID: "watch-stale", status: .missing
        ).dictionary)
        for _ in 0..<50 where mintCount() < 2 {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(mintCount(), 2)
        XCTAssertEqual(connectivity.updates.last?["token"] as? String, "watch-token-2")
    }

    func testRepeatedStaleAcknowledgementsDoNotDuplicateMintInFlight() async {
        let (store, defaults, suite) = makeStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        let connectivity = FakeWatchConnectivity()
        let (coordinator, _, mintCount) = makeCoordinator(
            store: store, connectivity: connectivity
        )
        coordinator.start(session: phoneSession, homeBaseURL: store.homeServerURL)
        await coordinator.pair()
        connectivity.receive(watchAck(config: 1))

        let stale = WatchAcknowledgement(
            ackEpoch: 99, configVersion: 1, deviceID: "watch-stale", status: .ready
        ).dictionary
        connectivity.receive(stale)
        connectivity.receive(stale)
        connectivity.receive(stale)

        for _ in 0..<50 where mintCount() < 2 {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(mintCount(), 2)
        XCTAssertEqual(coordinator.link?.epoch, 2)
    }

    func testForeignAckRecoveryStopsAfterBoundedAutomaticMints() async {
        let (store, defaults, suite) = makeStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        let connectivity = FakeWatchConnectivity()
        let (coordinator, _, mintCount) = makeCoordinator(
            store: store, connectivity: connectivity
        )
        coordinator.start(session: phoneSession, homeBaseURL: store.homeServerURL)
        await coordinator.pair()
        connectivity.receive(watchAck(config: 1))

        let foreign = WatchAcknowledgement(
            ackEpoch: 99, configVersion: 1, deviceID: "watch-stale", status: .ready
        ).dictionary
        connectivity.receive(foreign)
        for _ in 0..<50 where mintCount() < 2 {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(mintCount(), 2)
        connectivity.receive(watchAck(epoch: 2, config: 1, device: "watch-2"))

        connectivity.receive(foreign)
        for _ in 0..<50 where mintCount() < 3 {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(mintCount(), 3)
        connectivity.receive(watchAck(epoch: 3, config: 1, device: "watch-3"))

        connectivity.receive(foreign)
        try? await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(mintCount(), 3)
        XCTAssertTrue(coordinator.errorMessage?.contains("Pair Apple Watch") == true)
    }

    func testRevokedAckFromUnrelatedDeviceDoesNotRevokeCurrentLink() async {
        let (store, defaults, suite) = makeStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        let connectivity = FakeWatchConnectivity()
        let (coordinator, _, _) = makeCoordinator(store: store, connectivity: connectivity)
        coordinator.start(session: phoneSession, homeBaseURL: store.homeServerURL)
        await coordinator.pair()
        connectivity.receive(watchAck(config: 1))
        XCTAssertEqual(coordinator.phase, .paired)

        connectivity.receive(watchAck(
            epoch: 99,
            config: 1,
            device: "other-watch",
            status: .revoked
        ))

        XCTAssertEqual(coordinator.phase, .paired)
        XCTAssertEqual(coordinator.link?.revoked, false)
        XCTAssertEqual(store.watchLink?.revoked, false)
    }

    func testRevokeSuppressesAutoMintAndSendsRevokedContext() async {
        let (store, defaults, suite) = makeStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        let connectivity = FakeWatchConnectivity()
        let (coordinator, _, mintCount) = makeCoordinator(
            store: store, connectivity: connectivity
        )
        coordinator.start(session: phoneSession, homeBaseURL: store.homeServerURL)
        await coordinator.pair()
        connectivity.receive(WatchAcknowledgement(
            ackEpoch: 1, configVersion: 1, deviceID: "watch-1", status: .ready
        ).dictionary)

        await coordinator.revoke()

        XCTAssertEqual(coordinator.phase, .revoked)
        XCTAssertEqual(coordinator.link?.revoked, true)
        XCTAssertEqual(connectivity.updates.last?["status"] as? String, "revoked")
        XCTAssertNil(connectivity.updates.last?["token"])
        XCTAssertFalse(coordinator.canRevoke)

        await coordinator.foreground(session: phoneSession, homeBaseURL: store.homeServerURL)
        XCTAssertEqual(mintCount(), 1)
        XCTAssertEqual(store.watchLink?.revoked, true)
    }

    func testStartWithRevokedLinkSendsRevokedContext() async {
        let (store, defaults, suite) = makeStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        store.watchLink = PairedWatch(
            deviceID: "watch-1",
            label: "Apple Watch",
            epoch: 1,
            ackEpoch: 0,
            configVersion: 1,
            revoked: true,
            lastAckAt: nil
        )
        let connectivity = FakeWatchConnectivity()
        let (coordinator, _, _) = makeCoordinator(store: store, connectivity: connectivity)
        coordinator.start(session: phoneSession, homeBaseURL: store.homeServerURL)
        try? await Task.sleep(nanoseconds: 20_000_000)

        XCTAssertEqual(coordinator.phase, .revoked)
        XCTAssertEqual(connectivity.updates.last?["status"] as? String, "revoked")
    }

    func testForegroundWithoutAPairedWatchDoesNotMint() async {
        let (store, defaults, suite) = makeStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        let connectivity = FakeWatchConnectivity()
        let (coordinator, _, mintCount) = makeCoordinator(
            store: store, connectivity: connectivity
        )
        coordinator.start(session: phoneSession, homeBaseURL: store.homeServerURL)

        await coordinator.foreground(session: phoneSession, homeBaseURL: store.homeServerURL)

        XCTAssertEqual(mintCount(), 0)
        XCTAssertEqual(coordinator.phase, .notPaired)
    }

    func testPairRequiresAValidHomeServer() async {
        let (store, defaults, suite) = makeStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        store.homeServerURL = ""
        let connectivity = FakeWatchConnectivity()
        let (coordinator, _, mintCount) = makeCoordinator(
            store: store, connectivity: connectivity
        )
        coordinator.start(session: phoneSession, homeBaseURL: "")

        XCTAssertFalse(coordinator.canPair)
        await coordinator.pair()
        XCTAssertEqual(mintCount(), 0)
        XCTAssertNotNil(coordinator.errorMessage)
    }

    func testMintRetryReusesTheIdempotencyKeyUntilTheCredentialIsAdopted() async {
        let (store, defaults, suite) = makeStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        let connectivity = FakeWatchConnectivity()
        var keys: [String] = []
        var attempts = 0
        let transport = StubTransport { request in
            guard request.httpMethod == "POST",
                  request.url?.path == "/api/ios/v1/devices/watch" else {
                return (404, Data())
            }
            keys.append(request.value(forHTTPHeaderField: "Idempotency-Key") ?? "")
            attempts += 1
            if attempts == 1 { throw URLError(.timedOut) }
            return (201, self.mintBody(epoch: 1))
        }
        let client = IOSAPIClient(transport: transport)
        let coordinator = WatchPairingCoordinator(
            client: client,
            store: store,
            connectivity: connectivity
        )
        coordinator.start(session: phoneSession, homeBaseURL: store.homeServerURL)

        // The first 201 is lost: the phone does not know whether the server minted a watch.
        await coordinator.pair()
        XCTAssertEqual(keys.count, 1)
        XCTAssertNotNil(coordinator.errorMessage)
        XCTAssertEqual(store.watchMintIdempotencyKey, keys[0])

        // The retry names the same operation so the server can replay the original token
        // instead of revoking the watch it just minted.
        await coordinator.pair()
        XCTAssertEqual(keys.count, 2)
        XCTAssertEqual(keys[0], keys[1])
        XCTAssertNil(store.watchMintIdempotencyKey)
        XCTAssertEqual(coordinator.link?.epoch, 1)

        // Once adopted, a deliberate new mint is a new operation with a new key.
        await coordinator.pair()
        XCTAssertEqual(keys.count, 3)
        XCTAssertNotEqual(keys[2], keys[1])
    }

    func testTheReportedWatchBuildSurvivesAPhoneRelaunch() {
        let suite = "WatchBuildTests-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else {
            return XCTFail("no defaults suite")
        }
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = PairedStore(defaults: defaults)
        let client = IOSAPIClient(transport: StubTransport { _ in (404, Data()) })

        let first = WatchPairingCoordinator(
            client: client,
            store: store,
            connectivity: FakeWatchConnectivity(),
            defaults: defaults
        )
        let status = WatchWorkoutStatus(
            workoutId: "w1",
            sessionId: "s1",
            pendingCount: 0,
            phase: "active",
            finishAcknowledged: false,
            build: "c79a86f"
        )
        guard let message = status.message else { return XCTFail("no relay payload") }
        first.watchConnectivityDidReceiveUserInfo(message)
        XCTAssertEqual(first.watchBuild, "c79a86f")

        // A relaunched phone holds no status, so the row has to come from what was recorded.
        let second = WatchPairingCoordinator(
            client: client,
            store: store,
            connectivity: FakeWatchConnectivity(),
            defaults: defaults
        )
        XCTAssertEqual(second.watchBuild, "c79a86f")

        // A watch bundle without a stamp is authoritative: the old value must not linger.
        let unstamped = WatchWorkoutStatus(
            workoutId: "w1",
            sessionId: "s1",
            pendingCount: 0,
            phase: "active",
            finishAcknowledged: false,
            build: nil
        )
        guard let unstampedMessage = unstamped.message else {
            return XCTFail("no relay payload")
        }
        second.watchConnectivityDidReceiveUserInfo(unstampedMessage)
        XCTAssertNil(second.watchBuild)
        XCTAssertNil(defaults.string(forKey: "watch.build.last.v1"))
    }

    func testAnOlderStatusHeartbeatDoesNotOverwriteANewerOne() {
        let (store, defaults, suite) = makeStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        let connectivity = FakeWatchConnectivity()
        let (coordinator, _, _) = makeCoordinator(
            store: store, connectivity: connectivity
        )
        var received: [WatchWorkoutStatus] = []
        coordinator.onWatchStatus = { received.append($0) }
        let newer = WatchWorkoutStatus(
            workoutId: "w1",
            sessionId: "s1",
            pendingCount: 2,
            phase: "active",
            finishAcknowledged: false,
            updatedAt: "2026-12-19T12:00:00.000Z"
        )
        let older = WatchWorkoutStatus(
            workoutId: "w1",
            sessionId: "s1",
            pendingCount: 0,
            phase: "finished",
            finishAcknowledged: true,
            updatedAt: "2026-12-19T11:00:00.000Z"
        )
        guard let newerMessage = newer.message, let olderMessage = older.message else {
            return XCTFail("status did not encode")
        }

        coordinator.watchConnectivityDidReceiveUserInfo(newerMessage)
        coordinator.watchConnectivityDidReceiveUserInfo(olderMessage)

        XCTAssertEqual(coordinator.watchStatus, newer)
        XCTAssertEqual(received, [newer], "a delayed older heartbeat must not settle anything")
    }

    /// Equal timestamps with different content are ambiguous; the held heartbeat wins so a
    /// same-tick replay cannot settle the reconciliation window.
    func testEqualTimestampConflictingHeartbeatIsIgnored() {
        let (store, defaults, suite) = makeStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        let connectivity = FakeWatchConnectivity()
        let (coordinator, _, _) = makeCoordinator(
            store: store, connectivity: connectivity
        )
        var received: [WatchWorkoutStatus] = []
        coordinator.onWatchStatus = { received.append($0) }
        let held = WatchWorkoutStatus(
            workoutId: "w1",
            sessionId: "s1",
            pendingCount: 2,
            phase: "active",
            finishAcknowledged: false,
            updatedAt: "2026-12-19T12:00:00.000Z"
        )
        let conflicting = WatchWorkoutStatus(
            workoutId: "w1",
            sessionId: "s1",
            pendingCount: 0,
            phase: "finished",
            finishAcknowledged: true,
            updatedAt: "2026-12-19T12:00:00.000Z"
        )
        guard let heldMessage = held.message,
              let conflictingMessage = conflicting.message else {
            return XCTFail("status did not encode")
        }

        coordinator.watchConnectivityDidReceiveUserInfo(heldMessage)
        coordinator.watchConnectivityDidReceiveUserInfo(conflictingMessage)

        XCTAssertEqual(coordinator.watchStatus, held)
        XCTAssertEqual(received, [held])
    }
}
