import AppIntents
#if os(iOS)
import CoreSpotlight
import SwiftUI
#endif
import Foundation

/// One exercise in the owner's library, identified by the server's exercise id.
///
/// The entity carries an id and a display name only: it is a parameter type, not a metric.
public struct ExerciseEntity: AppEntity, Identifiable, Hashable {
    public static var typeDisplayRepresentation = TypeDisplayRepresentation(name: "Exercise")
    public static var defaultQuery = ExerciseEntityQuery()

    public let id: String
    public let name: String

    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }

    public var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(name)")
    }
}

#if os(iOS)
public enum ExerciseEntitySpotlightIndex {
    public static let name = "com.georgesdibpersonalteam.StrengthApp.Exercises"

    public static func index(_ entities: [ExerciseEntity]) async throws {
        try await CSSearchableIndex(name: name).indexAppEntities(entities)
    }
}

/// Exercises are the only entity indexed for Spotlight: they carry a name and an id, not training
/// data. Completed sessions stay inside the app (plan §7.6, decision 14).
extension ExerciseEntity: IndexedEntity {}

extension ExerciseEntity: SnippetRepresentableEntity {
    public static var snippet: some EntitySnippetContent<Self> {
        CardSnippet(supportedFamilies: [.standard]) { entity, _ in
            VStack(alignment: .leading, spacing: 6) {
                Text("Exercise")
                    .font(.headline)
                Text(entity.name)
                    .font(.title3.weight(.semibold))
            }
            .padding(12)
            .frame(maxWidth: 340, alignment: .leading)
        }
    }
}

extension ExerciseEntityQuery: IndexedEntityQuery {
    public func reindexEntities(
        for identifiers: [ExerciseEntity.ID],
        indexDescription: CSSearchableIndexDescription
    ) async throws {
        let wanted = Set(identifiers)
        let catalogue = try await IntentServices.provider().exerciseCatalogue()
        let entities = catalogue.filter { wanted.contains($0.id) }
        try await ExerciseEntitySpotlightIndex.index(entities)
    }

    public func reindexAllEntities(
        indexDescription: CSSearchableIndexDescription
    ) async throws {
        let entities = try await IntentServices.provider().exerciseCatalogue()
        try await ExerciseEntitySpotlightIndex.index(entities)
    }
}
#endif

/// Resolves exercises from the server catalogue through the registered provider.
public struct ExerciseEntityQuery: EntityQuery {
    public init() {}

    public func entities(for identifiers: [String]) async throws -> [ExerciseEntity] {
        let provider = try await IntentServices.provider()
        let catalogue = try await provider.exerciseCatalogue()
        let wanted = Set(identifiers)
        return catalogue.filter { wanted.contains($0.id) }
    }

    public func suggestedEntities() async throws -> [ExerciseEntity] {
        let provider = try await IntentServices.provider()
        return try await provider.exerciseCatalogue()
    }
}
