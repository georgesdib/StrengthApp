import Foundation

/// The server-built load catalogue shipped with an issued plan (unified offline execution D9).
///
/// The catalogue is the training decision: each entry is already the resolver's own output.
///
/// `load-catalogue/v2` (issue #137, flag-on issuance) is the exact precomputed table the Rust
/// resolver returns in the same call as the plan: load and effective RIR per exercise x
/// essential/accessory x reps x RIR, plus set cap/delta, dose, availability and VBT targets by
/// rep count. The client is lookup only for v2 — no modifier tail arithmetic, no extrapolation
/// outside the stated grid, and an unavailable exercise is never offered a load.
///
/// `load-catalogue/v1` (flag-off issuance and plans issued before v2) keeps the deterministic
/// tail documented in the plan:
///
///     power or bodyweight -> 0 / nil with a reason
///     essential slot      -> round_down(base / (1 + (reps + rir) / 30), increment)
///     accessory slot      -> round_down(accessory, increment)
///
/// Rounding is decimal arithmetic from the shipped number, never a binary floating-point
/// intermediate, so a value that lands exactly on an increment is not rounded to the step below.
public struct LoadCatalogue: Codable, Equatable, Sendable {
    public let catalogueVersion: String?
    public let asOf: String?
    /// The exact-table grid bounds (v2 only; nil on v1).
    public let grid: CatalogueGrid?
    public let exercises: [String: LoadCatalogueEntry]

    public init(
        catalogueVersion: String? = nil,
        asOf: String? = nil,
        grid: CatalogueGrid? = nil,
        exercises: [String: LoadCatalogueEntry] = [:]
    ) {
        self.catalogueVersion = catalogueVersion
        self.asOf = asOf
        self.grid = grid
        self.exercises = exercises
    }

    /// Whether this is the exact-table contract (lookup only).
    public var isExactTable: Bool { catalogueVersion == "load-catalogue/v2" }

    public var version: String { catalogueVersion ?? "" }

    public func entry(for exerciseId: String) -> LoadCatalogueEntry? {
        exercises[exerciseId]
    }

    /// The client tail. A missing entry or base returns nil and the reason, never a made-up number.
    public func prefill(
        exerciseId: String,
        essential: Bool,
        reps: Int,
        rir: Int?
    ) -> LoadPrefill {
        let prescription = prescription(
            exerciseId: exerciseId,
            essential: essential,
            reps: reps,
            rir: rir,
            sets: 0,
            groups: []
        )
        return LoadPrefill(
            loadKg: prescription.loadKg,
            reason: prescription.reason ?? "none",
            effectiveRir: prescription.effectiveRir
        )
    }

    /// The full replacement prescription, matching `prescription_from_catalogue` on the server:
    /// a live erector dose overrides every other load and caps sets; the slot's group shape
    /// survives a normal substitution; a substituted slot never keeps top-set eligibility.
    ///
    /// Lookup is by `exerciseId` alone. A catalogue *miss* (no entry for the lift) is different
    /// from having *no catalogue*: a miss returns the slot's set count, no load and the reason
    /// `no_catalogue_entry`, while no catalogue means the caller never reaches this method and
    /// lets the server solve the replacement. An entry that exists but cannot yield a defensible
    /// number also returns no load plus the rule that declined (`no_increment`,
    /// `no_catalogue_base`, ...); it never guesses.
    ///
    /// The checks run in a fixed order, and the first one that applies returns: dose, bodyweight,
    /// power, increment sanity, then the essential or accessory load rule.
    ///
    /// - Parameters:
    ///   - exerciseId: The replacement lift the server selected for the slot.
    ///   - essential: Whether this is a main-lift slot, which uses the base-load formula instead
    ///     of the held accessory load.
    ///   - reps: Target reps for the base-load formula; ignored by the other rules.
    ///   - rir: Target RIR; nil counts as zero in the formula.
    ///   - sets: The slot's set count before any dose cap.
    ///   - groups: The slot's group shape before any reshaping.
    /// - Returns: The derived load, sets, groups, frozen top-set status and the rule that
    ///   produced them.
    public func prescription(
        exerciseId: String,
        essential: Bool,
        reps: Int,
        rir: Int?,
        sets: Int,
        groups: [SetGroup]
    ) -> CataloguePrescription {
        if isExactTable {
            return prescriptionV2(
                exerciseId: exerciseId, essential: essential, reps: reps,
                rir: rir, sets: sets, groups: groups
            )
        }
        // A miss keeps the slot's set count and states why there is no load. `resolvedBy` stays
        // nil: the catalogue did not answer, the server still must.
        guard let entry = exercises[exerciseId] else {
            return CataloguePrescription(sets: sets, reason: "no_catalogue_entry")
        }
        var result = CataloguePrescription(
            sets: sets,
            // A substitute never inherits the planned lift's top-set eligibility.
            topSet: TopSetStatus(status: "not_applicable", reasonCode: "substituted"),
            vbtTarget: entry.vbtTarget,
            // The v1 tail never moves the slot RIR.
            effectiveRir: rir
        )
        // A live dose is the server's flare answer, so it is checked before every other rule and
        // also caps the sets.
        if let dose = entry.doseLoadKg {
            let cap = entry.doseSetsCap
            result.loadKg = NSDecimalNumber(decimal: dose).doubleValue
            result.sets = cap.map { min(sets, $0) } ?? sets
            result.reason = "flare_dose"
            result.resolvedBy = "catalogue"
            return result
        }
        let increment = entry.incrementKg ?? 0
        if entry.bodyweight == true {
            // Bodyweight work carries no external load, but the group shape is still rebuilt so
            // every group stays consistent with the zero load.
            result.loadKg = 0
            result.reason = "bodyweight"
            result.resolvedBy = "catalogue"
            result.groups = Self.shape(
                groups, e1rm: nil, load: 0, increment: increment
            )
            return result
        }
        if entry.power == true {
            // Power work has no prescribed load and no rounding to apply.
            result.reason = "power_work"
            return result
        }
        guard increment > 0 else {
            // Without an increment neither load rule can round to a real plate, so decline
            // rather than ship an unrounded number.
            result.reason = "no_increment"
            return result
        }
        if essential {
            guard let base = entry.baseLoadKg else {
                result.reason = "no_catalogue_base"
                return result
            }
            // Epley/RIR-style working load from the catalogue's base: decimal division, then
            // round down to the increment. Nil RIR means a zero-RIR estimate.
            let divisor = Decimal(1) + (Decimal(reps) + Decimal(rir ?? 0)) / Decimal(30)
            let rounded = LoadRounding.roundDown(base / divisor, increment: increment)
            result.loadKg = rounded
            result.reason = "catalogue_e1rm"
            result.resolvedBy = "catalogue"
            result.groups = Self.shape(
                groups, e1rm: base, load: Decimal(rounded), increment: increment
            )
            return result
        }
        guard let held = entry.accessoryLoadKg else {
            result.reason = "no_catalogue_working_load"
            return result
        }
        // Accessory work uses the catalogue's held working load unchanged except for rounding.
        let rounded = LoadRounding.roundDown(held, increment: increment)
        result.loadKg = rounded
        result.reason = "catalogue_double_progression"
        result.resolvedBy = "catalogue"
        result.groups = Self.shape(
            groups, e1rm: nil, load: Decimal(rounded), increment: increment
        )
        return result
    }

    /// The v2 exact-table lookup, mirroring `prescription_from_catalogue` on the server cell for
    /// cell: availability first, grid bounds with no clamping or extrapolation, scalar broadcast,
    /// accessory identical to essential when omitted, set delta then cap, dose as straight sets,
    /// effective RIR from the table, and the VBT target at the exact rep count.
    private func prescriptionV2(
        exerciseId: String,
        essential: Bool,
        reps: Int,
        rir: Int?,
        sets: Int,
        groups: [SetGroup]
    ) -> CataloguePrescription {
        guard let entry = exercises[exerciseId] else {
            return CataloguePrescription(sets: sets, reason: "no_catalogue_entry")
        }
        var result = CataloguePrescription(
            sets: sets,
            topSet: TopSetStatus(status: "not_applicable", reasonCode: "substituted"),
            vbtTarget: entry.vbtTargets?[String(reps)]
        )
        if entry.available == false {
            // The catalogue definitively refuses this exercise; never offer it a load.
            result.reason = entry.unavailableReason ?? "catalogue_unavailable"
            result.resolvedBy = "catalogue"
            return result
        }
        guard let grid else {
            result.reason = "outside_catalogue_grid"
            return result
        }
        // Power work carries no RIR target; its cells are constant across the RIR axis, read at
        // the grid floor. Any other shape without an RIR is not a grid coordinate.
        let coordinateRir = rir ?? (entry.power == true ? grid.rirMin : nil)
        guard let coordinateRir else {
            result.reason = "outside_catalogue_grid"
            return result
        }
        guard let shape = essential ? entry.essential : (entry.accessory ?? entry.essential) else {
            result.reason = "no_catalogue_entry"
            return result
        }
        let load = Self.cell(shape.loadKg, reps: reps, rir: coordinateRir, grid: grid)
        guard load.inGrid else {
            result.reason = "outside_catalogue_grid"
            return result
        }
        result.effectiveRir = Self.cell(
            shape.effectiveRir, reps: reps, rir: coordinateRir, grid: grid
        ).value
        result.sets = max(1, sets + (entry.setsDelta ?? 0))
        if let cap = entry.setsCap {
            result.sets = min(result.sets, cap)
        }
        guard let loadKg = load.value else {
            result.reason = entry.loadUnknownReason ?? "no_catalogue_load"
            result.resolvedBy = "catalogue"
            return result
        }
        result.loadKg = loadKg
        result.resolvedBy = "catalogue"
        if entry.doseLoadKg != nil {
            // The dose ceiling is the load (already the table cell); straight sets only.
            result.reason = "flare_dose"
            return result
        }
        if entry.bodyweight == true {
            result.reason = "bodyweight"
        } else if entry.power == true {
            result.reason = "power"
        } else {
            result.reason = "catalogue_table"
        }
        result.groups = Self.shapeV2(groups, shape: shape, entry: entry, grid: grid)
        return result
    }

    /// One exact-table cell: whether the coordinate is inside the stated grid, and its value
    /// (nil value inside the grid means the table states no load/RIR there).
    private static func cell<Value>(
        _ cells: CatalogueCells<Value>?,
        reps: Int,
        rir: Int,
        grid: CatalogueGrid
    ) -> (inGrid: Bool, value: Value?) {
        guard (grid.repsMin...grid.repsMax).contains(reps),
              (grid.rirMin...grid.rirMax).contains(rir) else {
            return (false, nil)
        }
        switch cells {
        case .scalar(let value):
            return (true, value)
        case .table(let values):
            let index = (reps - grid.repsMin) * (grid.rirMax - grid.rirMin + 1)
                + (rir - grid.rirMin)
            guard values.indices.contains(index) else { return (false, nil) }
            return (true, values[index])
        case nil:
            // A null cell value broadcasts as no load/RIR.
            return (true, nil)
        }
    }

    /// Group loads from the same table at each group's reps/RIR; any group outside the grid or
    /// without a load drops the group shape rather than guessing (straight sets stand).
    private static func shapeV2(
        _ groups: [SetGroup],
        shape: CatalogueShape,
        entry: LoadCatalogueEntry,
        grid: CatalogueGrid
    ) -> [SetGroup] {
        var shaped: [SetGroup] = []
        for group in groups {
            let groupRir = group.rirTarget ?? (entry.power == true ? grid.rirMin : nil)
            guard let groupRir else { return [] }
            let load = cell(
                shape.loadKg, reps: group.repsLow ?? 1, rir: groupRir, grid: grid
            )
            guard load.inGrid, let loadKg = load.value else { return [] }
            shaped.append(SetGroup(
                groupIndex: group.groupIndex,
                sets: group.sets,
                loadKg: loadKg,
                repsLow: group.repsLow,
                repsHigh: group.repsHigh,
                rirTarget: group.rirTarget
            ))
        }
        return shaped
    }

    private static func shape(
        _ groups: [SetGroup],
        e1rm: Decimal?,
        load: Decimal,
        increment: Decimal
    ) -> [SetGroup] {
        groups.map { group in
            let reps = group.repsLow ?? 1
            let rir = group.rirTarget ?? 0
            let groupLoad: Double
            if let e1rm, increment > 0 {
                let divisor = Decimal(1) + (Decimal(reps) + Decimal(rir)) / Decimal(30)
                groupLoad = LoadRounding.roundDown(e1rm / divisor, increment: increment)
            } else {
                groupLoad = NSDecimalNumber(decimal: load).doubleValue
            }
            return SetGroup(
                groupIndex: group.groupIndex,
                sets: group.sets,
                loadKg: groupLoad,
                repsLow: group.repsLow,
                repsHigh: group.repsHigh,
                rirTarget: group.rirTarget
            )
        }
    }
}

/// The catalogue's replacement prescription for one slot: the load and group shape it derived, the
/// frozen top-set status, and the `reason` naming which rule produced the result.
public struct CataloguePrescription: Equatable, Sendable {
    public var loadKg: Double?
    public var sets: Int
    public var groups: [SetGroup] = []
    public var topSet: TopSetStatus?
    public var vbtTarget: ExecutionVBT?
    public var reason: String?
    public var resolvedBy: String?
    /// The effective RIR the catalogue states for this shape (v2 table cell; the slot RIR
    /// unchanged on v1). Nil for power work and catalogue misses.
    public var effectiveRir: Int?

    public init(
        loadKg: Double? = nil,
        sets: Int,
        groups: [SetGroup] = [],
        topSet: TopSetStatus? = nil,
        vbtTarget: ExecutionVBT? = nil,
        reason: String? = nil,
        resolvedBy: String? = nil,
        effectiveRir: Int? = nil
    ) {
        self.loadKg = loadKg
        self.sets = sets
        self.groups = groups
        self.topSet = topSet
        self.vbtTarget = vbtTarget
        self.reason = reason
        self.resolvedBy = resolvedBy
        self.effectiveRir = effectiveRir
    }
}

/// One exercise's catalogue row. `bodyweight` and `power` short-circuit the load, and `doseLoadKg`
/// overrides every other load while a live erector dose is in force.
public struct LoadCatalogueEntry: Codable, Equatable, Sendable {
    public let loadSource: String?
    public let baseLoadKg: Decimal?
    public let accessoryLoadKg: Decimal?
    public let incrementKg: Decimal?
    public let bodyweight: Bool?
    public let power: Bool?
    /// A live erector dose overrides every other load and caps the working sets.
    public let doseLoadKg: Decimal?
    public let doseSetsCap: Int?
    public let vbtTarget: ExecutionVBT?
    // Exact-table fields (v2 only; nil on v1 entries).
    public let available: Bool?
    public let unavailableReason: String?
    public let unavailableDetail: String?
    public let timeBased: Bool?
    public let loadUnknownReason: String?
    public let setsCap: Int?
    public let setsDelta: Int?
    public let essential: CatalogueShape?
    /// Nil when identical to `essential` (available) or when unavailable.
    public let accessory: CatalogueShape?
    /// VBT target by rep count (sparse; absent rep count = no target).
    public let vbtTargets: [String: ExecutionVBT]?

    public init(
        loadSource: String? = nil,
        baseLoadKg: Decimal? = nil,
        accessoryLoadKg: Decimal? = nil,
        incrementKg: Decimal? = nil,
        bodyweight: Bool? = nil,
        power: Bool? = nil,
        doseLoadKg: Decimal? = nil,
        doseSetsCap: Int? = nil,
        vbtTarget: ExecutionVBT? = nil,
        available: Bool? = nil,
        unavailableReason: String? = nil,
        unavailableDetail: String? = nil,
        timeBased: Bool? = nil,
        loadUnknownReason: String? = nil,
        setsCap: Int? = nil,
        setsDelta: Int? = nil,
        essential: CatalogueShape? = nil,
        accessory: CatalogueShape? = nil,
        vbtTargets: [String: ExecutionVBT]? = nil
    ) {
        self.loadSource = loadSource
        self.baseLoadKg = baseLoadKg
        self.accessoryLoadKg = accessoryLoadKg
        self.incrementKg = incrementKg
        self.bodyweight = bodyweight
        self.power = power
        self.doseLoadKg = doseLoadKg
        self.doseSetsCap = doseSetsCap
        self.vbtTarget = vbtTarget
        self.available = available
        self.unavailableReason = unavailableReason
        self.unavailableDetail = unavailableDetail
        self.timeBased = timeBased
        self.loadUnknownReason = loadUnknownReason
        self.setsCap = setsCap
        self.setsDelta = setsDelta
        self.essential = essential
        self.accessory = accessory
        self.vbtTargets = vbtTargets
    }

    private enum CodingKeys: String, CodingKey {
        case loadSource
        case baseLoadKg
        case accessoryLoadKg
        case incrementKg
        case bodyweight
        case power
        case doseLoadKg
        case doseSetsCap
        case vbtTarget
        case available
        case unavailableReason
        case unavailableDetail
        case timeBased
        case loadUnknownReason
        case setsCap
        case setsDelta
        case essential
        case accessory
        case vbtTargets
    }

    /// Decode through the shortest decimal string, matching `Decimal(str(load))` on the server.
    /// Decoding straight into `Decimal` can carry a binary artifact (82.5 became 82.499…), which
    /// would round a value that lands exactly on an increment down by one step.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        loadSource = try container.decodeIfPresent(String.self, forKey: .loadSource)
        baseLoadKg = Self.decimal(try container.decodeIfPresent(Double.self, forKey: .baseLoadKg))
        accessoryLoadKg = Self.decimal(
            try container.decodeIfPresent(Double.self, forKey: .accessoryLoadKg)
        )
        incrementKg = Self.decimal(
            try container.decodeIfPresent(Double.self, forKey: .incrementKg)
        )
        bodyweight = try container.decodeIfPresent(Bool.self, forKey: .bodyweight)
        power = try container.decodeIfPresent(Bool.self, forKey: .power)
        doseLoadKg = Self.decimal(
            try container.decodeIfPresent(Double.self, forKey: .doseLoadKg)
        )
        doseSetsCap = try container.decodeIfPresent(Int.self, forKey: .doseSetsCap)
        vbtTarget = try container.decodeIfPresent(ExecutionVBT.self, forKey: .vbtTarget)
        available = try container.decodeIfPresent(Bool.self, forKey: .available)
        unavailableReason = try container.decodeIfPresent(
            String.self, forKey: .unavailableReason
        )
        unavailableDetail = try container.decodeIfPresent(
            String.self, forKey: .unavailableDetail
        )
        timeBased = try container.decodeIfPresent(Bool.self, forKey: .timeBased)
        loadUnknownReason = try container.decodeIfPresent(
            String.self, forKey: .loadUnknownReason
        )
        setsCap = try container.decodeIfPresent(Int.self, forKey: .setsCap)
        setsDelta = try container.decodeIfPresent(Int.self, forKey: .setsDelta)
        essential = try container.decodeIfPresent(CatalogueShape.self, forKey: .essential)
        accessory = try container.decodeIfPresent(CatalogueShape.self, forKey: .accessory)
        vbtTargets = try container.decodeIfPresent(
            [String: ExecutionVBT].self, forKey: .vbtTargets
        )
    }

    private static func decimal(_ value: Double?) -> Decimal? {
        guard let value else { return nil }
        return Decimal(string: String(value))
    }
}


/// The exact-table grid bounds stated in a v2 catalogue, so the client never guesses them.
public struct CatalogueGrid: Codable, Equatable, Sendable {
    public let repsMin: Int
    public let repsMax: Int
    public let rirMin: Int
    public let rirMax: Int

    public init(repsMin: Int, repsMax: Int, rirMin: Int, rirMax: Int) {
        self.repsMin = repsMin
        self.repsMax = repsMax
        self.rirMin = rirMin
        self.rirMax = rirMax
    }
}

/// Exact-table cells over the grid, row-major by reps then RIR. A scalar broadcasts to every
/// cell: the encoding states a constant decision once instead of 120 times, and lookup is
/// identical either way. A JSON null decodes as an absent value at the shape level, which
/// lookup reads as a broadcast nil.
public enum CatalogueCells<Value: Codable & Equatable & Sendable>: Codable, Equatable, Sendable {
    case scalar(Value?)
    case table([Value?])

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .scalar(nil)
        } else if let table = try? container.decode([Value?].self) {
            self = .table(table)
        } else {
            self = .scalar(try container.decode(Value.self))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .scalar(let value):
            if let value {
                try container.encode(value)
            } else {
                try container.encodeNil()
            }
        case .table(let values):
            try container.encode(values)
        }
    }
}

/// One substitution shape's exact cells (essential or accessory).
public struct CatalogueShape: Codable, Equatable, Sendable {
    public let loadKg: CatalogueCells<Double>?
    public let effectiveRir: CatalogueCells<Int>?

    public init(
        loadKg: CatalogueCells<Double>? = nil,
        effectiveRir: CatalogueCells<Int>? = nil
    ) {
        self.loadKg = loadKg
        self.effectiveRir = effectiveRir
    }
}

/// A single prefilled load with its reason. A nil `loadKg` means the catalogue has no defensible
/// number, which is a different answer from zero.
public struct LoadPrefill: Equatable, Sendable {
    public let loadKg: Double?
    public let reason: String
    public let effectiveRir: Int?

    public init(loadKg: Double?, reason: String, effectiveRir: Int? = nil) {
        self.loadKg = loadKg
        self.reason = reason
        self.effectiveRir = effectiveRir
    }

    public var hasValue: Bool { loadKg != nil }
}

/// The decimal rounding the catalogue tail uses, mirroring `strength_coach.prescribe.loads`.
public enum LoadRounding {
    /// The largest multiple of `increment` not greater than `value`, in decimal arithmetic.
    /// Mirrors `strength_coach.prescribe.loads.round_down`.
    public static func roundDown(_ value: Decimal, increment: Decimal) -> Double {
        guard increment > 0 else { return NSDecimalNumber(decimal: value).doubleValue }
        var quotient: Decimal = value / increment
        var steps = Decimal()
        NSDecimalRound(&steps, &quotient, 0, .down)
        let product: Decimal = steps * increment
        return NSDecimalNumber(decimal: product).doubleValue
    }

    public static func roundDown(_ value: Double, increment: Double) -> Double {
        guard increment > 0 else { return value }
        return roundDown(Decimal(string: String(value)) ?? Decimal(value),
                         increment: Decimal(string: String(increment)) ?? Decimal(increment))
    }
}

/// The plan-side cache of everything a start needs while the server is unreachable. The watch
/// receives it by `transferFile`; the phone keeps the same shape on disk so a relaunch does not
/// lose an issued plan before it is started.
public struct CachedIssuedPlan: Codable, Sendable {
    public let issuedPlanId: String
    public let executionId: String
    public let forDate: String
    public let sessionType: String
    public let expiresAt: String
    public let plan: PrescriptionPlan
    public let warnings: [String]
    public let loadCatalogue: LoadCatalogue?
    public let cachedAt: String

    public init(
        issuedPlanId: String,
        executionId: String,
        forDate: String,
        sessionType: String,
        expiresAt: String,
        plan: PrescriptionPlan,
        warnings: [String] = [],
        loadCatalogue: LoadCatalogue? = nil,
        cachedAt: String = ExecutionEvent.nowISO()
    ) {
        self.issuedPlanId = issuedPlanId
        self.executionId = executionId
        self.forDate = forDate
        self.sessionType = sessionType
        self.expiresAt = expiresAt
        self.plan = plan
        self.warnings = warnings
        self.loadCatalogue = loadCatalogue
        self.cachedAt = cachedAt
    }

    public var issued: IssuedPlanResponse {
        IssuedPlanResponse(
            issuedPlanId: issuedPlanId,
            forDate: forDate,
            sessionType: sessionType,
            expiresAt: expiresAt,
            plan: plan,
            illness: nil,
            warnings: warnings,
            executionID: executionId,
            loadCatalogue: loadCatalogue
        )
    }

    /// Expiry is the server's `plan_expires_at` exactly as stamped — no local TTL is
    /// added, and the stamp may fall past midnight for a late-evening plan. Parsed with
    /// the fractional-second-tolerant server parser so the cache, the countdown and the
    /// watch start gate all read the same instant.
    public var isExpired: Bool {
        guard let date = PlanExpiry.date(from: expiresAt) else { return false }
        return date < Date()
    }
}

/// The file the phone sends to the watch. One decoded value is both the offline start input and
/// the catalogue a watch-side substitution would need (watch-authored changes stay out of scope).
public struct WatchPlanCache: Codable, Sendable {
    public static let envelopeVersion = 1

    public let version: Int
    public let issuedPlanId: String
    public let executionId: String
    public let forDate: String
    public let sessionType: String
    public let expiresAt: String
    public let plan: PrescriptionPlan
    public let loadCatalogue: LoadCatalogue?
    public let warnings: [String]
    public let deliveredAt: String

    public init(
        issuedPlanId: String,
        executionId: String,
        forDate: String,
        sessionType: String,
        expiresAt: String,
        plan: PrescriptionPlan,
        loadCatalogue: LoadCatalogue? = nil,
        warnings: [String] = [],
        deliveredAt: String = ExecutionEvent.nowISO()
    ) {
        self.version = Self.envelopeVersion
        self.issuedPlanId = issuedPlanId
        self.executionId = executionId
        self.forDate = forDate
        self.sessionType = sessionType
        self.expiresAt = expiresAt
        self.plan = plan
        self.loadCatalogue = loadCatalogue
        self.warnings = warnings
        self.deliveredAt = deliveredAt
    }

    public init(cached: CachedIssuedPlan) {
        self.init(
            issuedPlanId: cached.issuedPlanId,
            executionId: cached.executionId,
            forDate: cached.forDate,
            sessionType: cached.sessionType,
            expiresAt: cached.expiresAt,
            plan: cached.plan,
            loadCatalogue: cached.loadCatalogue,
            warnings: cached.warnings
        )
    }

    public var summary: WatchPlanSummary {
        WatchPlanMapper.summary(from: self)
    }

    /// Expiry is the server's `plan_expires_at` exactly as stamped — no local TTL is
    /// added, and the stamp may fall past midnight for a late-evening plan. Parsed with
    /// the fractional-second-tolerant server parser so the cache, the countdown and the
    /// watch start gate all read the same instant.
    public var isExpired: Bool {
        guard let date = PlanExpiry.date(from: expiresAt) else { return false }
        return date < Date()
    }
}

/// Maps an offline plan cache to the display-only summary the watch renders. It formats the
/// server's values and recomputes no prescription.
public enum WatchPlanMapper {
    public static func summary(from cache: WatchPlanCache) -> WatchPlanSummary {
        WatchPlanSummary(
            issuedPlanID: cache.issuedPlanId,
            forDate: cache.forDate,
            sessionType: cache.sessionType,
            items: cache.plan.items.map { item in
                WatchPlanItemSummary(
                    id: item.id,
                    exerciseLabel: humanized(item.exerciseId),
                    setsLabel: item.sets.map(String.init) ?? "—",
                    repsLabel: item.repsLabel,
                    loadLabel: item.loadLabel,
                    effortLabel: item.effortLabel,
                    restLabel: item.restS.map { String($0) + "s rest" } ?? "—",
                    warmupLabel: {
                        guard let warmup = item.warmup, !warmup.isEmpty else { return nil }
                        return warmup.map { "\($0.loadLabel)×\($0.reps)" }.joined(separator: " · ")
                    }()
                )
            },
            warnings: cache.warnings,
            expiresAt: cache.expiresAt,
            executionID: cache.executionId
        )
    }

    private static func humanized(_ exerciseId: String?) -> String {
        guard let exerciseId, !exerciseId.isEmpty else { return "Exercise" }
        return exerciseId
            .split(separator: "_")
            .map { $0.prefix(1).uppercased() + $0.dropFirst() }
            .joined(separator: " ")
    }
}
