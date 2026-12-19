import Foundation
import HealthKit

/// One HealthKit failure means "not now" rather than "this request or its data is wrong": while
/// the iPhone is locked, the store's data is protected and it refuses to read it. Both iPhone
/// reads map that code here so neither reports it as a sync failure; each retries on the next
/// activation, after the unlock.
enum HealthKitStoreLock {
    /// True when HealthKit refused the query only because the device is locked.
    nonisolated static func isLocked(_ error: Error) -> Bool {
        let nsError = error as NSError
        return nsError.domain == HKErrorDomain
            && HKError.Code(rawValue: nsError.code) == .errorDatabaseInaccessible
    }
}
