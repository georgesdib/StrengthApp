import Foundation

/// The bodyweight-only HealthKit import body.
///
/// The server keeps the route name `/api/ios/v1/healthkit/readiness` for bodyweight, but the
/// client sends only `bodyweight_kg` samples. HRV and resting heart rate are no longer read or
/// uploaded.
public struct HealthKitBodyweightRequest: Encodable, Equatable {
    public let date: String
    public let samples: [HealthKitBodyweightSample]

    public init(date: String, samples: [HealthKitBodyweightSample]) {
        self.date = date
        self.samples = samples
    }
}

/// One bodyweight sample in the server's HealthKit import shape.
public struct HealthKitBodyweightSample: Encodable, Equatable {
    public let field: String
    public let value: Double
    public let sampleId: String
    public let sampleAt: String
    public let sourceName: String
    public let sourceBundleId: String?
    public let sourceClass: String
    public let sourceModel: String?
    public let sourceManufacturer: String?

    public init(
        value: Double,
        sampleId: String,
        sampleAt: String,
        sourceName: String,
        sourceBundleId: String?,
        sourceClass: String,
        sourceModel: String?,
        sourceManufacturer: String?,
        field: String = "bodyweight_kg"
    ) {
        self.field = field
        self.value = value
        self.sampleId = sampleId
        self.sampleAt = sampleAt
        self.sourceName = sourceName
        self.sourceBundleId = sourceBundleId
        self.sourceClass = sourceClass
        self.sourceModel = sourceModel
        self.sourceManufacturer = sourceManufacturer
    }
}

/// The import acknowledgement. The server's existing payload is wider; the client only needs the
/// request to succeed and no longer decodes readiness from it.
public struct HealthKitBodyweightUploadResult: Decodable, Equatable {
    public init() {}

    public init(from decoder: Decoder) throws { _ = decoder }
}
