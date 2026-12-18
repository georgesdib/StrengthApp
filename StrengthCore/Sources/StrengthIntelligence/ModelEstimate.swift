import Foundation
import StrengthCore
#if canImport(FoundationModels) && os(iOS)
import FoundationModels
#endif

/// One labelled number a model computed rather than read from the training data.
///
/// Display-only by contract (`ADR-INT-025`): no rule, load, prescription, selection or deload
/// reads an estimate, the authoritative value is shown first, and the athlete
/// can switch the block off. The wire shape mirrors the server's `estimates` entries.
public struct ModelEstimate: Codable, Equatable, Sendable {
    /// The server-resolved value from the facts, present only when a server paired it.
    public struct Authoritative: Codable, Equatable, Sendable {
        public let value: Double
        public let unit: String?
        public init(value: Double, unit: String? = nil) {
            self.value = value
            self.unit = unit
        }
    }

    /// The authoritative field this estimate pairs with, or nil for a free-text estimate.
    public let field: String?
    public let label: String
    public let value: Double
    public let unit: String?
    public let basis: String?
    /// Provenance filled from the actual call, never from the model's text.
    public let model: String
    /// ISO-8601 UTC, filled from the actual call.
    public let generatedAt: String
    public let limitations: [String]
    public let authoritative: Authoritative?

    public init(
        field: String? = nil,
        label: String,
        value: Double,
        unit: String? = nil,
        basis: String? = nil,
        model: String,
        generatedAt: String,
        limitations: [String] = [],
        authoritative: Authoritative? = nil
    ) {
        self.field = field
        self.label = label
        self.value = value
        self.unit = unit
        self.basis = basis
        self.model = model
        self.generatedAt = generatedAt
        self.limitations = limitations
        self.authoritative = authoritative
    }

    private enum CodingKeys: String, CodingKey {
        case field, label, value, unit, basis, model, limitations, authoritative
        case generatedAt = "generated_at"
    }

    /// Lenient decode of the server shape: a missing label, model or time falls back rather than
    /// failing the whole block, and a numeric string is accepted the way the server accepts one.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let field = (try? container.decodeIfPresent(String.self, forKey: .field)) ?? nil
        let label = (try? container.decodeIfPresent(String.self, forKey: .label)) ?? nil
        let unit = (try? container.decodeIfPresent(String.self, forKey: .unit)) ?? nil
        let basis = (try? container.decodeIfPresent(String.self, forKey: .basis)) ?? nil
        let model = (try? container.decodeIfPresent(String.self, forKey: .model)) ?? nil
        let generatedAt = (try? container.decodeIfPresent(String.self, forKey: .generatedAt)) ?? nil
        let limitations = (try? container.decodeIfPresent([String].self, forKey: .limitations)) ?? nil
        let authoritative = (try? container.decodeIfPresent(Authoritative.self, forKey: .authoritative)) ?? nil
        let raw = (try? container.decodeIfPresent(Double.self, forKey: .value)) ?? nil
        let rawText = (try? container.decodeIfPresent(String.self, forKey: .value)) ?? nil
        guard let value = raw ?? rawText.flatMap(Self.number(from:)) else {
            throw DecodingError.dataCorruptedError(
                forKey: .value,
                in: container,
                debugDescription: "an estimate value must be a number"
            )
        }
        self.init(
            field: field,
            label: label?.isEmpty == false ? label ?? "Model estimate" : "Model estimate",
            value: value,
            unit: unit,
            basis: basis,
            model: model ?? "model",
            generatedAt: generatedAt ?? "",
            limitations: limitations ?? [],
            authoritative: authoritative
        )
    }

    /// The value as it is spoken and shown: "142.5 kg", or "72" for a dimensionless score.
    public var valueText: String {
        unit.map { "\(Self.numberText(value)) \($0)" } ?? Self.numberText(value)
    }

    /// The authoritative value, when a server supplied one.
    public var authoritativeText: String? {
        guard let authoritative else { return nil }
        return authoritative.unit.map {
            "\(Self.numberText(authoritative.value)) \($0)"
        } ?? Self.numberText(authoritative.value)
    }

    /// "30 Nov 2026 at 22:05" in the athlete's locale; the raw stamp when it does not parse.
    public var generatedAtText: String {
        guard let date = Self.date(from: generatedAt) else { return generatedAt }
        let formatter = DateFormatter()
        formatter.locale = Locale.current
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }
}

// MARK: - Rules mirrored from the server

/// Bounds and allowlists mirrored from `strength_coach/intelligence/estimates.py`. They live in
/// one place here so the client cannot drift from the server's caps.
public enum ModelEstimateRules {
    /// The only field names that may pair with an authoritative value.
    public static let fields: Set<String> = ["e1rm_kg", "load_kg"]
    public static let maxCount = 8
    public static let maxLabel = 120
    public static let maxBasis = 240
    public static let maxUnit = 16
    public static let maxLimitations = 3
    public static let maxLimitation = 240

    public static func defaultUnit(for field: String?) -> String? {
        switch field {
        case "e1rm_kg", "load_kg": return "kg"
        default: return nil
        }
    }
}

// MARK: - Normalising model output

/// One raw estimate as the model wrote it, before the client applies the server's rules.
public struct ModelEstimateDraft: Decodable, Equatable, Sendable {
    public var field: String?
    public var label: String?
    public var value: Double?
    public var unit: String?
    public var basis: String?
    public var limitations: [String]?

    public init(
        field: String? = nil,
        label: String? = nil,
        value: Double? = nil,
        unit: String? = nil,
        basis: String? = nil,
        limitations: [String]? = nil
    ) {
        self.field = field
        self.label = label
        self.value = value
        self.unit = unit
        self.basis = basis
        self.limitations = limitations
    }

    private enum CodingKeys: String, CodingKey {
        case field, label, value, unit, basis, limitations
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        field = (try? container.decodeIfPresent(String.self, forKey: .field)) ?? nil
        label = (try? container.decodeIfPresent(String.self, forKey: .label)) ?? nil
        unit = (try? container.decodeIfPresent(String.self, forKey: .unit)) ?? nil
        basis = (try? container.decodeIfPresent(String.self, forKey: .basis)) ?? nil
        limitations = (try? container.decodeIfPresent([String].self, forKey: .limitations)) ?? nil
        if let number = (try? container.decodeIfPresent(Double.self, forKey: .value)) ?? nil {
            value = number
        } else if let text = (try? container.decodeIfPresent(String.self, forKey: .value)) ?? nil {
            value = ModelEstimate.number(from: text)
        } else {
            value = nil
        }
    }
}

public extension ModelEstimate {
    /// The label the app shows for an on-device estimate.
    static let onDeviceName = "On this iPhone"
    /// The label the app shows for an external estimate.
    static let deepSeekName = "DeepSeek"
    /// The opt-out switch shared by Settings and every estimates block.
    static let toggleKey = "intelligence.estimates.enabled"

    /// Estimates are shown unless the athlete turned the switch off.
    static func enabled(in defaults: UserDefaults = .standard) -> Bool {
        (defaults.object(forKey: toggleKey) as? Bool) ?? true
    }

    /// Applies the server's rules to whatever the model returned: a missing value drops the entry,
    /// a field outside the allowlist becomes a free-text estimate, a missing label or unit falls
    /// back, and provenance is filled from the call.
    static func normalize(
        _ drafts: [ModelEstimateDraft],
        model: String,
        generatedAt: Date = Date()
    ) -> [ModelEstimate] {
        let stamp = isoStamp(generatedAt)
        return drafts.prefix(ModelEstimateRules.maxCount).compactMap { draft in
            guard let value = draft.value, value.isFinite else { return nil }
            let field = knownField(draft.field)
            let label = text(draft.label, limit: ModelEstimateRules.maxLabel)
                ?? field
                ?? "Model estimate"
            let unit = text(draft.unit, limit: ModelEstimateRules.maxUnit)
                ?? ModelEstimateRules.defaultUnit(for: field)
            return ModelEstimate(
                field: field,
                label: label,
                value: value,
                unit: unit,
                basis: text(draft.basis, limit: ModelEstimateRules.maxBasis),
                model: model,
                generatedAt: stamp,
                limitations: limitations(draft.limitations)
            )
        }
    }

    /// The number strings an estimate makes grounded in prose. An estimate's value is allowed to
    /// reappear in the answer; nothing else is.
    static func groundingNumbers(_ estimates: [ModelEstimate]) -> Set<String> {
        estimates.reduce(into: Set<String>()) { union, estimate in
            union.formUnion(NarrativeContext.magnitudeNumbers(estimate.value))
        }
    }

    /// "142.5" or "72" — the same rendering the server and the UI use.
    static func numberText(_ value: Double) -> String {
        guard value.isFinite else { return "" }
        if value == value.rounded(), abs(value) < 9e15 {
            return String(Int(value))
        }
        var text = String(format: "%.2f", value)
        while text.hasSuffix("0") { text.removeLast() }
        if text.hasSuffix(".") { text.removeLast() }
        return text
    }

    static func number(from text: String) -> Double? {
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: ",", with: ".")
        return Double(cleaned)
    }

    static func isoStamp(_ date: Date = Date()) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }

    private static func date(from stamp: String) -> Date? {
        guard !stamp.isEmpty else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: stamp)
    }

    private static func knownField(_ raw: String?) -> String? {
        guard let field = text(raw, limit: 64), ModelEstimateRules.fields.contains(field) else {
            return nil
        }
        return field
    }

    private static func text(_ raw: String?, limit: Int) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return String(trimmed.prefix(limit))
    }

    private static func limitations(_ raw: [String]?) -> [String] {
        guard let raw else { return [] }
        return raw.compactMap { text($0, limit: ModelEstimateRules.maxLimitation) }
            .prefix(ModelEstimateRules.maxLimitations)
            .map { $0 }
    }
}

// MARK: - The generated shape

#if canImport(FoundationModels) && os(iOS)
/// The on-device shape of one estimate. Mapped into `ModelEstimate` and never used directly.
@available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *)
@Generable
public struct GeneratedEstimate {
    @Guide(description: "The plan field this estimates: e1rm_kg or load_kg. Empty when none applies.")
    public var field: String

    @Guide(description: "Three words for the number, such as estimated e1RM.")
    public var label: String

    @Guide(description: "The number you estimated, not a number from the facts.")
    public var value: Double

    @Guide(description: "kg for a load, or empty for a score with no unit.")
    public var unit: String

    @Guide(description: "One short sentence on how you arrived at it.")
    public var basis: String

    public init(field: String = "", label: String = "", value: Double = 0,
                unit: String = "", basis: String = "") {
        self.field = field
        self.label = label
        self.value = value
        self.unit = unit
        self.basis = basis
    }
}
#else
/// The estimate shape used when the system language model is unavailable at compile time;
/// display-only.
public struct GeneratedEstimate: Sendable {
    public var field: String
    public var label: String
    public var value: Double
    public var unit: String
    public var basis: String

    public init(field: String = "", label: String = "", value: Double = 0,
                unit: String = "", basis: String = "") {
        self.field = field
        self.label = label
        self.value = value
        self.unit = unit
        self.basis = basis
    }
}
#endif

public extension GeneratedEstimate {
    /// Applies the shared rules to one generated estimate, filling provenance from this call.
    func asEstimate(model: String, generatedAt: Date = Date()) -> ModelEstimate? {
        ModelEstimate.normalize(
            [ModelEstimateDraft(
                field: field.isEmpty ? nil : field,
                label: label,
                value: value,
                unit: unit,
                basis: basis
            )],
            model: model,
            generatedAt: generatedAt
        ).first
    }
}
