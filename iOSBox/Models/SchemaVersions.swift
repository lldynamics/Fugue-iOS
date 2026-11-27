import Foundation
import SwiftData

/// Clean pre-1.0 schema baseline. Legacy V1-V11 migration scaffolding was intentionally
/// dropped per the zero-legacy-baggage cutover.
enum SchemaV1: VersionedSchema {
    static let versionIdentifier = Schema.Version(1, 0, 0)

    static var models: [any PersistentModel.Type] {
        [
            ProviderConfig.self,
            AssistantPreset.self,
            Conversation.self,
            ChatMessage.self,
            RequestRecord.self,
            PersonalMemory.self,
            BookVolume.self,
            PersonaProfile.self,
            ShelfReadingState.self,
            ReadingAnnotation.self,
            PracticeMeterRecord.self
        ]
    }
}

typealias CurrentSchema = SchemaV1

enum IOSBoxMigrationPlan: SchemaMigrationPlan {
    static var schemas: [any VersionedSchema.Type] {
        [SchemaV1.self]
    }

    static var stages: [MigrationStage] {
        []
    }
}
