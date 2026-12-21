/// The watch's set-capture gate. A live server credential is deliberately not a
/// prerequisite: the offline ledger is the durable owner until the phone/server can sync it.
public enum WatchSetCapturePolicy {
    public enum Decision: Equatable, Sendable {
        case captureLocally
        case noSelectedExercise
    }

    public static func decision(
        hasSelectedExercise: Bool,
        hasCredential: Bool
    ) -> Decision {
        // Keep the credential in the signature so controller call sites and tests make the
        // sessionless case explicit. Authentication affects flushing, never local capture.
        _ = hasCredential
        return hasSelectedExercise ? .captureLocally : .noSelectedExercise
    }
}
