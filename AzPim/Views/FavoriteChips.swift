import AppKit
import AzPimCore
import SwiftUI

/// Activation group chips and the last result (T4.2): a click runs the group, the context menu deactivates its roles.
struct FavoriteChips: View {
    @Environment(RoleStore.self) private var store
    let favorites: [Favorite]
    /// A role needs a ticket, or a justification it does not have: the grouped sheet asks first.
    let ask: (FavoriteRunRequest) -> Void
    /// Favorites whose roles and policies are being read before the run or the grouped sheet.
    @State private var checking: Set<UUID> = []
    /// Deactivate group's question (from the chip's context menu): the group and the activations it lists.
    @State private var deactivating: (favoriteId: UUID, selection: RoleStore.FavoriteDeactivation)?

    var body: some View {
        if !favorites.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(favorites) { favorite in
                            Button {
                                Task { await start(favorite) }
                            } label: {
                                HStack(spacing: 4) {
                                    if store.runningFavorites.contains(favorite.id) || checking.contains(favorite.id) {
                                        ProgressView().controlSize(.mini)
                                    } else {
                                        Image(systemName: "star.fill").imageScale(.small).accessibilityHidden(true)
                                    }
                                    Text(favorite.name).lineLimit(1)
                                }
                            }
                            .buttonStyle(.bordered)
                            .tint(Theme.violet)
                            .controlSize(.regular)
                            .disabled(favorite.items.isEmpty || store.runningFavorites.contains(favorite.id)
                                      || checking.contains(favorite.id) || store.isOffline)
                            .help("Activate \(favorite.items.count) roles")
                            .contextMenu {
                                Button("Deactivate group", role: .destructive) { askToDeactivate(favorite) }
                                    .disabled(!canDeactivate(favorite))
                            }
                            .accessibilityAction(named: "Deactivate group") { askToDeactivate(favorite) }
                            .popover(isPresented: Binding(get: { deactivating?.favoriteId == favorite.id },
                                                          set: { if !$0 { deactivating = nil } })) {
                                deactivateQuestion(favorite)
                            }
                        }
                    }
                }
                if let toast = store.favoriteToast {
                    let name = favorites.first { $0.id == toast.favoriteId }?.name ?? String(localized: "Activation group")
                    HStack(alignment: .top) {
                        Text("\(name): \(toast.text)").font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                        Spacer()
                        Button {
                            store.favoriteToast = nil
                        } label: {
                            Label("Dismiss", systemImage: "xmark").labelStyle(.iconOnly).imageScale(.small)
                        }
                        .buttonStyle(.borderless)
                    }
                }
            }
        }
    }
}

extension FavoriteChips {
    /// Reads the roles once: runs at once, or hands them to the grouped sheet.
    private func start(_ favorite: Favorite) async {
        guard checking.insert(favorite.id).inserted else { return }
        defer { checking.remove(favorite.id) }
        if let request = await store.startFavorite(favorite, fromPanel: true) { ask(request) }
    }

    /// A role of the group is active (one activated less than 5 minutes ago too: the question says why it is skipped).
    private func canDeactivate(_ favorite: Favorite) -> Bool {
        !store.isOffline && !store.runningFavorites.contains(favorite.id) && !checking.contains(favorite.id)
            && !store.favoriteDeactivation(favorite, now: store.now).isEmpty
    }

    private func askToDeactivate(_ favorite: Favorite) {
        guard canDeactivate(favorite) else {
            VoiceOverAnnouncer.post(store.isOffline ? ActivationBlock.offline.message
                                    : String(localized: "No role of this activation group is active."))
            return
        }
        deactivating = (favorite.id, store.favoriteDeactivation(favorite, now: store.now))
    }

    /// As a row's Deactivate: a popover with the list, Cancel and Deactivate.
    private func deactivateQuestion(_ favorite: Favorite) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(RoleStore.favoriteDeactivationTitle(favorite)).font(.headline)
            Text(RoleStore.favoriteDeactivationMessage(deactivating?.selection ?? .init()))
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Cancel") { deactivating = nil }
                    .keyboardShortcut(.cancelAction)
                Button("Deactivate", role: .destructive) {
                    let ids = deactivating?.selection.roleIds ?? []
                    deactivating = nil
                    Task { VoiceOverAnnouncer.post(await store.deactivateFavorite(favorite, only: ids)) }
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(14)
        .frame(width: 300)
    }
}
