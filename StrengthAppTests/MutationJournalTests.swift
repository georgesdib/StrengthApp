import XCTest

@testable import StrengthApp
@testable import StrengthCore

final class MutationJournalTests: XCTestCase {
    private func tempURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("journal-\(UUID().uuidString).json")
    }

    private func entry(
        operation: String = "operation-1",
        device: String? = "device-1",
        server: String = "http://127.0.0.1:8000",
        kind: MutationKind = .addSet,
        target: String? = "workout-1",
        path: String = "api/ios/v1/workouts/workout-1/sets",
        body: Data = Data("{\"reps\":3}".utf8),
        age: TimeInterval = 0
    ) -> PendingMutation {
        PendingMutation(
            operationId: operation,
            deviceId: device,
            serverURL: server,
            kind: kind,
            targetId: target,
            path: path,
            bodyData: body,
            createdAt: Date().addingTimeInterval(-age),
            state: .pending
        )
    }

    func testJournalPersistsTheExactBodyAcrossInstances() throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let body = Data([0x7b, 0x22, 0x72, 0x65, 0x70, 0x73, 0x22, 0x3a, 0x33, 0x7d])
        try MutationJournal(fileURL: url).record(entry(body: body))

        let reloaded = MutationJournal(fileURL: url)
        let entries = reloaded.all(
            for: "device-1", serverURL: "http://127.0.0.1:8000"
        )
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries[0].bodyData, body)
        XCTAssertEqual(entries[0].kind, .addSet)
        XCTAssertEqual(entries[0].state, .pending)

        try reloaded.acknowledge(entries[0])
        XCTAssertTrue(
            MutationJournal(fileURL: url).all(
                for: "device-1", serverURL: "http://127.0.0.1:8000"
            ).isEmpty
        )
    }

    func testJournalScopesEntriesByDeviceAndServer() throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let journal = MutationJournal(fileURL: url)
        try journal.record(entry(operation: "one", device: "device-1"))
        try journal.record(entry(operation: "two", device: "device-2"))

        XCTAssertEqual(
            journal.all(for: "device-1", serverURL: "http://127.0.0.1:8000").count,
            1
        )
        XCTAssertEqual(
            journal.all(for: "device-2", serverURL: "http://127.0.0.1:8000").count,
            1
        )
        XCTAssertEqual(
            journal.all(for: "device-1", serverURL: "http://other:8000").count,
            0
        )

        try journal.removeAll(for: "device-1", serverURL: "http://127.0.0.1:8000")
        XCTAssertTrue(
            journal.all(for: "device-1", serverURL: "http://127.0.0.1:8000").isEmpty
        )
        XCTAssertEqual(
            journal.all(for: "device-2", serverURL: "http://127.0.0.1:8000").count,
            1
        )
    }

    func testJournalRejectsAChangedBodyForTheSameOperation() throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let journal = MutationJournal(fileURL: url)
        try journal.record(entry(body: Data("{\"reps\":3}".utf8)))
        XCTAssertThrowsError(
            try journal.record(entry(body: Data("{\"reps\":4}".utf8)))
        ) { error in
            XCTAssertEqual(error as? MutationJournalError, .operationConflict)
        }
    }

    func testJournalCapsTheNumberOfPendingEntries() throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let journal = MutationJournal(fileURL: url)
        for index in 0..<MutationJournal.maxEntries {
            try journal.record(entry(operation: "operation-\(index)"))
        }
        XCTAssertThrowsError(
            try journal.record(entry(operation: "overflow"))
        ) { error in
            XCTAssertEqual(error as? MutationJournalError, .full)
        }
    }

    func testJournalMarksConflictsAndPrunesOldEntries() throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let journal = MutationJournal(fileURL: url)
        let old = entry(operation: "old", age: MutationJournal.retention + 60)
        try journal.record(old)
        let current = entry(operation: "current")
        try journal.record(current)

        let entries = journal.all(
            for: "device-1", serverURL: "http://127.0.0.1:8000"
        )
        XCTAssertEqual(entries.map(\.operationId), ["current"])

        try journal.markConflict(current)
        let conflicted = journal.all(
            for: "device-1", serverURL: "http://127.0.0.1:8000"
        )
        XCTAssertEqual(conflicted.first?.state, .conflict)
    }

    func testServerCapabilitiesBoundEventReplayMoreTightlyThanOrdinaryMutations() throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let journal = MutationJournal(fileURL: url)
        try journal.record(entry(
            operation: "old-set", kind: .addSet, age: 10 * 24 * 60 * 60
        ))
        try journal.record(entry(
            operation: "old-events", kind: .executionEvents, age: 10 * 24 * 60 * 60
        ))
        journal.configure(capabilities: Capabilities(
            prescription: true,
            workoutWrite: true,
            healthkit: false,
            offline: true,
            receiptRetentionDays: 30,
            reconciliationWindowDays: 7
        ))

        let entries = journal.all(
            for: "device-1", serverURL: "http://127.0.0.1:8000"
        )
        XCTAssertEqual(entries.first(where: { $0.operationId == "old-set" })?.isReplayable, true)
        XCTAssertEqual(entries.first(where: { $0.operationId == "old-set" })?.replayWindowDays, 30)
        XCTAssertEqual(entries.first(where: { $0.operationId == "old-events" })?.isReplayable, false)
        XCTAssertEqual(entries.first(where: { $0.operationId == "old-events" })?.replayWindowDays, 7)
    }

    /// D4: preserved work does not age out. The advertised receipt/reconciliation windows
    /// bound non-preserved entries only, so a preserved entry stays replayable (and stored)
    /// however old it is; only acknowledgement, conflict or explicit discard ends it.
    func testPreservedJournalEntriesStayReplayablePastAdvertisedWindows() throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let journal = MutationJournal(fileURL: url)
        let old = entry(
            operation: "preserved-events",
            kind: .executionEvents,
            age: 10 * 24 * 60 * 60
        )
        try journal.record(old)
        try journal.record(entry(
            operation: "unpreserved-events",
            device: "device-2",
            kind: .executionEvents,
            age: 10 * 24 * 60 * 60
        ))
        try journal.markPreserved(
            for: "device-1",
            serverURL: "http://127.0.0.1:8000",
            serverId: "server-1",
            pairingDeviceId: "phone-1"
        )
        journal.configure(capabilities: Capabilities(
            prescription: true,
            workoutWrite: true,
            healthkit: false,
            offline: true,
            receiptRetentionDays: 30,
            reconciliationWindowDays: 7
        ))

        let preserved = try XCTUnwrap(journal.all(
            for: "new-device",
            serverURL: "http://other.local:8000",
            preservedServerId: "server-1"
        ).first)
        XCTAssertTrue(preserved.isPreserved)
        // Ten days old against a seven-day reconciliation window, yet still replayable:
        // preserved entries are exempt from the advertised windows.
        XCTAssertTrue(preserved.isReplayable)
        XCTAssertEqual(journal.preservedCount(serverId: "server-1"), 1)

        // Recording new work prunes by age, but never a preserved entry: even a far older
        // preserved entry survives a one-day advertised retention, while its non-preserved
        // twin is pruned.
        journal.configure(capabilities: Capabilities(
            prescription: true,
            workoutWrite: true,
            healthkit: false,
            offline: true,
            receiptRetentionDays: 1,
            reconciliationWindowDays: 1
        ))
        try journal.record(entry(operation: "new"))
        XCTAssertEqual(journal.preservedCount(serverId: "server-1"), 1)
        XCTAssertTrue(journal.all(
            for: "device-2", serverURL: "http://127.0.0.1:8000"
        ).isEmpty)
        let afterPrune = try XCTUnwrap(journal.all(
            for: "new-device",
            serverURL: "http://other.local:8000",
            preservedServerId: "server-1"
        ).first)
        XCTAssertTrue(afterPrune.isReplayable)
    }

    func testPreservedEntryIsReplayableAtAnyAgeUnlessConflicted() {
        let ancient = PendingMutation(
            operationId: "ancient-preserved",
            deviceId: "device-1",
            serverURL: "http://127.0.0.1:8000",
            kind: .executionEvents,
            targetId: "workout-1",
            path: "api/ios/v1/workouts/workout-1/execution-events",
            bodyData: Data("{}".utf8),
            createdAt: Date().addingTimeInterval(-365 * 24 * 60 * 60),
            preserved: true,
            preservedPairingDeviceId: "device-1",
            replayWindowDays: 7,
            retentionDays: 7
        )
        XCTAssertTrue(ancient.isReplayable)

        var conflicted = ancient
        conflicted.state = .conflict
        XCTAssertFalse(conflicted.isReplayable)
    }

    func testServerReceiptRetentionControlsJournalPruning() throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let journal = MutationJournal(fileURL: url)
        try journal.record(entry(operation: "forty-day-old", age: 40 * 24 * 60 * 60))
        journal.configure(capabilities: Capabilities(
            prescription: true,
            workoutWrite: true,
            healthkit: false,
            offline: true,
            receiptRetentionDays: 60,
            reconciliationWindowDays: 14
        ))
        try journal.record(entry(operation: "new"))
        XCTAssertEqual(
            journal.all(for: "device-1", serverURL: "http://127.0.0.1:8000")
                .map(\\.operationId),
            ["forty-day-old", "new"]
        )
    }

    func testPreservedPairingCoversEveryPreservedWorkMutationKind() {
        let exempt: [MutationKind] = [.explain]
        for kind in MutationKind.allCases {
            XCTAssertEqual(
                kind.honoursPreservedPairing,
                !exempt.contains(kind),
                "\(kind.rawValue) preserved-header scope"
            )
        }
    }

    func testJournalUsesTheBackgroundAccessibleProtectionClass() throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url) }
        try MutationJournal(fileURL: url).record(entry())

        guard let reported = DurableFileProtection.currentType(at: url) else {
            throw XCTSkip("this platform does not report a file protection class")
        }
        XCTAssertEqual(reported, .completeUntilFirstUserAuthentication)
    }

    func testALockedJournalReportsATemporaryErrorWithoutLosingEntries() throws {
        let url = tempURL()
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o600], ofItemAtPath: url.path
            )
            try? FileManager.default.removeItem(at: url)
        }
        let journal = MutationJournal(fileURL: url)
        try journal.record(entry())
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o000], ofItemAtPath: url.path
        )

        XCTAssertThrowsError(try journal.record(entry(operation: "second"))) { error in
            XCTAssertEqual(error as? MutationJournalError, .deviceLocked)
        }

        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600], ofItemAtPath: url.path
        )
        XCTAssertEqual(
            journal.all(for: "device-1", serverURL: "http://127.0.0.1:8000")
                .map(\.operationId),
            ["operation-1"]
        )
    }
}
