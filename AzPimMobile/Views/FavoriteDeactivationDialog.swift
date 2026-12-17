import AzPimCore
import SwiftUI

/// Deactivate group's question (panel chip's context menu, an activation group's detail): the active roles it ends,
/// those skipped because activated less than 5 minutes ago, then Deactivate. The summary goes to the group's toast
/// and to VoiceOver.
private struct FavoriteDeactivationDialog: ViewModifier {
    @Environment(RoleStore.self) private var store
    @Binding var favorite: Favorite?

    func body(content: Content) -> some View {
        let selection = favorite.map { store.favoriteDeactivation($0, now: store.now) }
        content.confirmationDialog(favorite.map(RoleStore.favoriteDeactivationTitle) ?? "",
                                   isPresented: Binding(get: { favorite != nil }, set: { if !$0 { favorite = nil } }),
                                   titleVisibility: .visible, presenting: favorite) { favorite in
            Button("Deactivate", role: .destructive) {
                let ids = selection?.roleIds ?? []
                Task { VoiceOverAnnouncer.post(await store.deactivateFavorite(favorite, only: ids)) }
            }
        } message: { _ in
            Text(RoleStore.favoriteDeactivationMessage(selection ?? .init()))
        }
    }
}

extension View {
    func favoriteDeactivationDialog(_ favorite: Binding<Favorite?>) -> some View {
        modifier(FavoriteDeactivationDialog(favorite: favorite))
    }
}

extension RoleStore {
    /// Deactivate group is offered while a role of the group is active (one activated less than 5 minutes ago too:
    /// the question says why it is skipped), online, and the group not running.
    func canDeactivate(_ favorite: Favorite) -> Bool {
        !isOffline && !runningFavorites.contains(favorite.id) && !favoriteDeactivation(favorite, now: now).isEmpty
    }
}
