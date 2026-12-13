import XCTest
import StrengthCore

/// The offline hint decides whether an action tries the network first. It must be short-lived and
/// easy to clear, or a stale hint would delay syncs the athlete is waiting for.
final class OfflineHintTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    func testWithoutAFailureTheHintIsNotRecent() {
        XCTAssertFalse(OfflineHint().isRecent(now: now))
    }

    func testAFailureIsRecentInsideTheWindow() {
        var hint = OfflineHint()
        hint.noteTransportFailure(at: now.addingTimeInterval(-59))
        XCTAssertTrue(hint.isRecent(now: now))
    }

    func testTheHintExpiresAtTheWindowBoundary() {
        var hint = OfflineHint()
        hint.noteTransportFailure(at: now.addingTimeInterval(-OfflineHint.window))
        XCTAssertFalse(
            hint.isRecent(now: now),
            "the window is a strict bound, so a request may be attempted again at exactly 60 s"
        )
        hint.noteTransportFailure(at: now.addingTimeInterval(-(OfflineHint.window + 1)))
        XCTAssertFalse(hint.isRecent(now: now))
    }

    func testASuccessClearsTheHint() {
        var hint = OfflineHint()
        hint.noteTransportFailure(at: now)
        XCTAssertTrue(hint.isRecent(now: now))
        hint.noteSuccess()
        XCTAssertFalse(hint.isRecent(now: now))
    }
}
