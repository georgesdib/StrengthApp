import Foundation

/// Resolves which server set one acknowledged add-set created.
///
/// An add-set response is the whole workout, not the created row, so the client must identify
/// the row by its payload. The resolver never falls back to the highest set id or to matching
/// only by exercise and index: those guesses can address the wrong set when identical work
/// already exists. A candidate must be new to this phone, carry the same performed values and
/// exercise, and (when both sides know it) the same origin device. If more than one candidate
/// remains the result is nil and the caller keeps the local target unresolved rather than
/// guessing.
public enum AddSetTargetResolver {
    /// The server set id created by `request`, when exactly one set in `detail` can be it.
    ///
    /// - Parameters:
    ///   - request: The add-set body that was committed.
    ///   - originDeviceId: The capturing device, from the operation or its request.
    ///   - detail: The authoritative workout snapshot returned by the server.
    ///   - knownServerSetIDs: Positive set ids this phone already knew before the commit.
    ///   - mappedSetIDs: Server set ids already tied to another local operation.
    /// - Returns: The new server set id, or nil when it cannot be resolved uniquely.
    public static func serverSetID(
        for request: AddSetRequest,
        originDeviceId: String?,
        in detail: WorkoutDetail,
        knownServerSetIDs: Set<Int>,
        mappedSetIDs: Set<Int> = []
    ) -> Int? {
        // A value the request did not supply may still be present in the server row, so only
        // constrain the fields the request actually carried.
        let candidates = (detail.sets ?? []).filter { set in
            guard let setId = set.setId, setId > 0,
                  !mappedSetIDs.contains(setId) else { return false }
            guard set.exerciseId == request.exerciseId,
                  set.reps == request.reps else { return false }
            if let loadKg = request.loadKg, set.loadKg != loadKg { return false }
            if let rir = request.rir, set.rir != rir { return false }
            if let velocity = request.velocityMps, set.velocity != velocity { return false }
            if let originDeviceId,
               let setOrigin = set.originDeviceId,
               originDeviceId != setOrigin { return false }
            return true
        }
        // Prefer a set this phone did not already know, then tie-break by plan and index. A
        // receipt replayed after another operation's snapshot may name a set already known here,
        // so known ids are a preference rather than an exclusion.
        let fresh = candidates.filter { set in
            guard let setId = set.setId else { return false }
            return !knownServerSetIDs.contains(setId)
        }
        let pool = fresh.isEmpty ? candidates : fresh
        if pool.count == 1 { return pool[0].setId }
        let samePlanItem = pool.filter {
            ($0.planItemIndex ?? -2) == (request.planItemIndex ?? -2)
        }
        let planPool = samePlanItem.isEmpty ? pool : samePlanItem
        if planPool.count == 1 { return planPool[0].setId }
        let exact = planPool.filter {
            request.setIndex == nil || $0.setIndex == request.setIndex
        }
        return exact.count == 1 ? exact[0].setId : nil
    }
}
