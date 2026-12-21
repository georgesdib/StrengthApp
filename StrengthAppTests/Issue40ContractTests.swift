import XCTest

@testable import StrengthApp
import StrengthCore

/// A decode-only acknowledgement for journal replay tests.
private struct EmptyAck: Decodable {}

/// Contract edge cases from StrengthApp issue #40, driven by the shared fixture pinned in
/// `docs/contracts/fixtures/ios-edge-contract-fixtures.json` (byte-identical component copy).
@MainActor
final class Issue40ContractTests: XCTestCase {
    private let baseURL = URL(string: "http://127.0.0.1:8000")!
    private var session: IOSSession {
        IOSSession(baseURL: baseURL, token: "token-abc", deviceID: "device-1")
    }

    private func fixture() throws -> [String: Any] {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/ios-edge-contract-fixtures.json")
        let object = try JSONSerialization.jsonObject(with: Data(contentsOf: url))
        return try XCTUnwrap(object as? [String: Any])
    }

    private func fixtureCase(
        _ name: String
    ) throws -> (status: Int, body: Data, payload: [String: Any]) {
        let cases = try XCTUnwrap(try fixture()["cases"] as? [String: Any])
        let payload = try XCTUnwrap(cases[name] as? [String: Any])
        let status = try XCTUnwrap(payload["status"] as? Int)
        let body = try JSONSerialization.data(withJSONObject: try XCTUnwrap(payload["body"]))
        return (status, body, payload)
    }

    private func journalEntry(
        operationId: String,
        kind: MutationKind,
        path: String
    ) -> PendingMutation {
        PendingMutation(
            operationId: operationId,
            deviceId: "device-1",
            serverURL: baseURL.absoluteString,
            kind: kind,
            targetId: "workout-1",
            path: path,
            bodyData: Data("{}".utf8),
            createdAt: Date(),
            state: .pending
        )
    }

    func testDeviceRevokedFixtureMatchesClientClassification() async throws {
        let fixture = try fixtureCase("device_revoked")
        let transport = StubTransport { _ in (fixture.status, fixture.body) }
        let client = IOSAPIClient(transport: transport)
        do {
            _ = try await client.bootstrap(session: session)
            XCTFail("expected credential death")
        } catch let error as APIError {
            let expectations = try XCTUnwrap(fixture.payload["client"] as? [String: Any])
            XCTAssertEqual(
                error.isAuthenticationFailure,
                expectations["authenticationFailure"] as? Bool
            )
            XCTAssertEqual(
                error.isPermissionFailure,
                expectations["permissionFailure"] as? Bool
            )
            XCTAssertEqual(
                error.errorDescription,
                "This device is no longer paired. Pair it again."
            )
        } catch {
            XCTFail("unexpected error: \(error)")
        }
    }

    func testLegacyBareDeviceRevoked403IsCredentialDeath() async {
        let transport = StubTransport { _ in
            (403, Data(#"{"error":"device revoked"}"#.utf8))
        }
        let client = IOSAPIClient(transport: transport)
        do {
            _ = try await client.bootstrap(session: session)
            XCTFail("expected credential death")
        } catch let error as APIError {
            XCTAssertTrue(error.isAuthenticationFailure)
            XCTAssertTrue(error.isDeviceRevoked)
            XCTAssertFalse(error.isPermissionFailure)
        } catch {
            XCTFail("unexpected error: \(error)")
        }
    }

    func testJournalReplayKeepsFixtureRefusalCodesAsVisibleConflicts() async throws {
        let cases: [(operationId: String, fixture: String, kind: MutationKind, path: String)] = [
            (
                "op-preserved-unknown-set", "preserved_pairing_unknown",
                .addSet, "api/ios/v1/workouts/workout-1/sets"
            ),
            (
                "op-preserved-unknown-prescription", "preserved_pairing_unknown",
                .prescription, "api/ios/v1/prescriptions"
            ),
            (
                "op-preserved-unknown-healthkit-bodyweight", "preserved_pairing_unknown",
                .healthkitBodyweight, "api/ios/v1/healthkit/readiness"
            ),
            (
                "op-preserved-unknown-healthkit-activity", "preserved_pairing_unknown",
                .healthkitActivity, "api/ios/v1/healthkit/samples"
            ),
            (
                "op-preserved-unknown-illness", "preserved_pairing_unknown",
                .illness, "api/ios/v1/illness"
            ),
            (
                "op-key-invalid", "idempotency_key_invalid",
                .addSet, "api/ios/v1/workouts/workout-1/sets"
            ),
        ]
        for testCase in cases {
            let fixture = try fixtureCase(testCase.fixture)
            let expectedState = try XCTUnwrap(
                (fixture.payload["client"] as? [String: Any])?["journalState"] as? String
            )
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("issue40-journal-\(UUID().uuidString).json")
            defer { try? FileManager.default.removeItem(at: url) }
            let journal = MutationJournal(fileURL: url)
            let entry = journalEntry(
                operationId: testCase.operationId,
                kind: testCase.kind,
                path: testCase.path
            )
            try journal.record(entry)
            try journal.markPreserved(
                for: "device-1",
                serverURL: baseURL.absoluteString,
                serverId: "server-1",
                pairingDeviceId: "old-phone"
            )
            let replayEntry = try XCTUnwrap(
                journal.all(
                    for: "device-1",
                    serverURL: baseURL.absoluteString,
                    preservedServerId: "server-1"
                ).first
            )
            let transport = StubTransport { request in
                if testCase.fixture == "preserved_pairing_unknown" {
                    XCTAssertEqual(
                        request.value(
                            forHTTPHeaderField: IOSAPIClient.preservedPairingHeader
                        ),
                        "old-phone",
                        "\(testCase.kind.rawValue) preserved-header fixture coverage"
                    )
                }
                return (fixture.status, fixture.body)
            }
            let client = IOSAPIClient(transport: transport, journal: journal)
            do {
                let _: EmptyAck = try await client.replay(
                    replayEntry, session: session, preservedServerId: "server-1"
                )
                XCTFail("expected \(testCase.fixture) to be refused")
            } catch {
                // Expected.
            }
            let entries = journal.all(
                for: "device-1",
                serverURL: baseURL.absoluteString,
                preservedServerId: "server-1"
            )
            XCTAssertEqual(
                entries.count, 1,
                "\(testCase.fixture) must not delete captured work"
            )
            XCTAssertEqual(entries.first?.operationId, testCase.operationId)
            XCTAssertEqual(entries.first?.state.rawValue, expectedState)
        }
    }

    func testJournalReplayAttachesPreservedHeaderOnPreservedWorkRoutes() async throws {
        let cases: [(MutationKind, String, Bool)] = [
            (.healthkitBodyweight, "api/ios/v1/healthkit/readiness", true),
            (.healthkitActivity, "api/ios/v1/healthkit/workouts", true),
            (.prescription, "api/ios/v1/prescriptions", true),
            (.prescription, "api/ios/v1/deload/decision", true),
            (.illness, "api/ios/v1/illness", true),
            (.addSet, "api/ios/v1/workouts/workout-1/sets", true),
            (.explain, "api/intelligence/explain", false),
        ]
        for (kind, path, honoursPreserved) in cases {
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("issue40-header-\(UUID().uuidString).json")
            defer { try? FileManager.default.removeItem(at: url) }
            let journal = MutationJournal(fileURL: url)
            let entry = journalEntry(
                operationId: "op-\(UUID().uuidString)", kind: kind, path: path
            )
            try journal.record(entry)
            try journal.markPreserved(
                for: "device-1",
                serverURL: baseURL.absoluteString,
                serverId: "server-1",
                pairingDeviceId: "old-phone"
            )
            let replayEntry = try XCTUnwrap(
                journal.all(
                    for: "device-1",
                    serverURL: baseURL.absoluteString,
                    preservedServerId: "server-1"
                ).first
            )
            let transport = StubTransport { request in
                XCTAssertEqual(
                    request.value(forHTTPHeaderField: IOSAPIClient.preservedPairingHeader),
                    honoursPreserved ? "old-phone" : nil,
                    "\(kind.rawValue) preserved-header scope"
                )
                return (200, Data("{}".utf8))
            }
            let client = IOSAPIClient(transport: transport, journal: journal)
            let _: EmptyAck = try await client.replay(
                replayEntry, session: session, preservedServerId: "server-1"
            )
        }
    }

    func testWorkoutDetailDecodesAttributionDrop() throws {
        let json = #"{"workout_id":"workout-1","status":"completed","sets":[],"attribution_dropped":{"exercise_id":"bench_press","plan_item_index":5,"set_index":2}}"#
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let workout = try decoder.decode(WorkoutDetail.self, from: Data(json.utf8))
        XCTAssertEqual(workout.attributionDropped?.exerciseId, "bench_press")
        XCTAssertEqual(workout.attributionDropped?.planItemIndex, 5)
        XCTAssertEqual(workout.attributionDropped?.setIndex, 2)
    }

    func testCapabilitiesDecodeRetentionAndReconciliationWindow() throws {
        let json = #"{"prescription":true,"workout_write":true,"healthkit":false,"offline":false,"receipt_retention_days":30,"reconciliation_window_days":7,"watch_mint_receipt_retention_seconds":3600}"#
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let capabilities = try decoder.decode(Capabilities.self, from: Data(json.utf8))
        XCTAssertEqual(capabilities.receiptRetentionDays, 30)
        XCTAssertEqual(capabilities.reconciliationWindowDays, 7)
        XCTAssertEqual(capabilities.watchMintReceiptRetentionSeconds, 3600)
    }

    func testSharedFixtureContainsPlanConsumedAndDoubleFinishCases() throws {
        let cases = try XCTUnwrap(try fixture()["cases"] as? [String: Any])
        let plan = try XCTUnwrap(cases["plan_consumed"] as? [String: Any])
        XCTAssertEqual(plan["code"] as? String, "plan_consumed")
        let finish = try XCTUnwrap(
            cases["finish_double_completion"] as? [String: Any]
        )
        let expected = try XCTUnwrap(finish["expected"] as? [String: Any])
        XCTAssertEqual(expected["reconciliation_state"] as? String, "open")
        XCTAssertEqual(
            expected["reconciliation_pending_devices"] as? [String],
            ["watch-1"]
        )
    }

    func testRememberedHandoffIndexCacheHasABoundedRecentTail() {
        let suite = "Issue40ContractTests-handoff-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else {
            return XCTFail("no defaults suite")
        }
        defer { defaults.removePersistentDomain(forName: suite) }
        for index in 0..<700 {
            HandoffAddSetIndexMemory.remember(
                index,
                operationId: "op-\(index)",
                workoutId: "workout-1",
                in: defaults
            )
        }
        XCTAssertLessThanOrEqual(
            HandoffAddSetIndexMemory.entries(in: defaults).count,
            HandoffAddSetIndexMemory.maxEntries
        )
        XCTAssertNil(HandoffAddSetIndexMemory.remembered(
            operationId: "op-0", workoutId: "workout-1", in: defaults
        ))
        XCTAssertEqual(
            HandoffAddSetIndexMemory.remembered(
                operationId: "op-699", workoutId: "workout-1", in: defaults
            ),
            699
        )
    }
}
