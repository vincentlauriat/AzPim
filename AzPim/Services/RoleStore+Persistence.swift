import AzPimCore
import Foundation
import os
import SwiftData

/// Writes of the local store. Azure's answer and the local copy are two results: a failed write never turns an accepted
/// request into an error, and is shown on its own (`storageFailed`).
extension RoleStore {
    nonisolated private static let storageLog = Logger(subsystem: "fr.vincentlauriat.azpim", category: "Storage")

    /// Saves the context; false when it failed. Unsaved changes stay in memory and go with the next save. The log names
    /// the operation and the error code only: no role, justification, ticket or token.
    @discardableResult
    func persist(_ operation: StaticString = #function) -> Bool {
        do {
            try saveContext(context)
            if storageFailed { storageFailed = false }
            return true
        } catch {
            let code = error as NSError
            Self.storageLog.error("""
                Save failed in \(String(describing: operation), privacy: .public): \
                \(code.domain, privacy: .public) \(code.code, privacy: .public)
                """)
            storageFailed = true
            return false
        }
    }

    static var storageFailedText: String {
        String(localized: """
            AzPim couldn't save its data on this device: history may be incomplete. \
            Your requests to Azure are not affected.
            """)
    }

    /// False once the model was deleted (account removed, role gone), possibly while a request was awaited: its
    /// properties must not be read or written any more.
    static func isStored(_ model: any PersistentModel) -> Bool {
        model.modelContext != nil && !model.isDeleted
    }
}
