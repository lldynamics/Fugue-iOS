import Foundation
import SwiftData

extension Notification {
    /// A save may change a projection without changing its row count. Unknown save
    /// formats conservatively invalidate the projection in the same container.
    @MainActor
    func affectsModels(_ names: Set<String>, in container: ModelContainer) -> Bool {
        guard let saved = object as? ModelContext, saved.container === container else { return false }
        let info = userInfo ?? [:]
        if info[ModelContext.NotificationKey.invalidatedAllIdentifiers.rawValue] as? Bool == true { return true }
        var foundIDs = false
        for key in [ModelContext.NotificationKey.insertedIdentifiers, .updatedIdentifiers, .deletedIdentifiers] {
            let payload = info[key.rawValue] ?? info[key]
            if let ids = payload as? [PersistentIdentifier] {
                if ids.contains(where: { names.contains($0.entityName) }) { return true }
                foundIDs = foundIDs || !ids.isEmpty
            } else if let ids = payload as? Set<PersistentIdentifier> {
                if ids.contains(where: { names.contains($0.entityName) }) { return true }
                foundIDs = foundIDs || !ids.isEmpty
            }
        }
        return !foundIDs
    }
}
