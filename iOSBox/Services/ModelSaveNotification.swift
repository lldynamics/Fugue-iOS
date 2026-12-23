import Combine
import Foundation
import SwiftData

/// Capture only IDs while the saving context still owns a live container.
struct SavedModelChanges: Sendable {
    let identifiers: Set<PersistentIdentifier>

    nonisolated init?(_ event: Notification, in container: ModelContainer) {
        guard let saved = event.object as? ModelContext, saved.container === container else { return nil }
        let info = event.userInfo ?? [:]
        var ids = Set<PersistentIdentifier>()
        if info[ModelContext.NotificationKey.invalidatedAllIdentifiers.rawValue] as? Bool != true {
            for key in [ModelContext.NotificationKey.insertedIdentifiers, .updatedIdentifiers, .deletedIdentifiers] {
                let payload = info[key.rawValue] ?? info[key]
                if let array = payload as? [PersistentIdentifier] { ids.formUnion(array) }
                else if let set = payload as? Set<PersistentIdentifier> { ids.formUnion(set) }
            }
        }
        identifiers = ids
    }

    /// Unknown save formats conservatively invalidate the projection.
    func affectsModels(_ names: Set<String>) -> Bool {
        identifiers.isEmpty || identifiers.contains { names.contains($0.entityName) }
    }
}

extension NotificationCenter {
    nonisolated func modelSaves(in container: ModelContainer) -> AnyPublisher<SavedModelChanges, Never> {
        // SwiftData's ModelContext.container is not safe to access on a later
        // run loop turn after another workspace or a test store was released.
        publisher(for: ModelContext.didSave)
            .compactMap { SavedModelChanges($0, in: container) }
            .receive(on: RunLoop.main)
            .eraseToAnyPublisher()
    }
}
