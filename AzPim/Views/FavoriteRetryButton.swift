import AzPimCore
import SwiftUI

/// Under an activation group's result: sends again only the roles that failed.
struct FavoriteRetryButton: View {
    @Environment(RoleStore.self) private var store
    let favorite: Favorite

    var body: some View {
        let count = store.retryCount(favorite.id)
        if count > 0 {
            Button("Retry failed roles (\(count))") {
                Task {
                    if let text = await store.retryFailedRoles(of: favorite) { VoiceOverAnnouncer.post(text) }
                }
            }
            .disabled(store.isOffline)
            .controlSize(Theme.secondaryControl)
        }
    }
}
