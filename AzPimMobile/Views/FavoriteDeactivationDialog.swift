import AzPimCore
import SwiftUI

/// Deactivate activation group's question: the group and the selection captured when it opened, run exactly as shown.
struct FavoriteDeactivationQuestion {
    let favorite: Favorite
    let selection: RoleStore.FavoriteDeactivation
}

/// The question (panel chip's context menu, an activation group's detail): the active roles it ends, those skipped
/// because activated less than 5 minutes ago or in progress, then Deactivate. The summary goes to the group's toast and
/// to VoiceOver.
private struct FavoriteDeactivationDialog: ViewModifier {
    @Environment(RoleStore.self) private var store
    @Binding var question: FavoriteDeactivationQuestion?

    func body(content: Content) -> some View {
        content.confirmationDialog(question.map { RoleStore.favoriteDeactivationTitle($0.favorite) } ?? "",
                                   isPresented: Binding(get: { question != nil }, set: { if !$0 { question = nil } }),
                                   titleVisibility: .visible, presenting: question) { question in
            Button("Deactivate", role: .destructive) {
                Task {
                    VoiceOverAnnouncer.post(await store.deactivateFavorite(question.favorite, confirmed: question.selection))
                }
            }
        } message: { question in
            Text(RoleStore.favoriteDeactivationMessage(question.selection))
        }
    }
}

extension View {
    func favoriteDeactivationDialog(_ question: Binding<FavoriteDeactivationQuestion?>) -> some View {
        modifier(FavoriteDeactivationDialog(question: question))
    }
}

extension RoleStore {
    /// Deactivate activation group is offered while a role of the group is active (one activated less than 5 minutes
    /// ago, or in progress, too: the question says why it is not sent), online, and the group not running.
    func canDeactivate(_ favorite: Favorite, _ selection: FavoriteDeactivation?) -> Bool {
        !isOffline && !runningFavorites.contains(favorite.id) && selection?.isEmpty == false
    }
}
