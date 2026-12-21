import AzPimCore
import SwiftData
import SwiftUI

/// Favorites Window (AppFlow, T4.2): create, rename, reorder, delete; per-role duration and justification.
struct FavoritesView: View {
    @Environment(RoleStore.self) private var store
    @Query(sort: Favorite.displayOrder) private var favorites: [Favorite]
    @State private var selection: Favorite.ID?
    @State private var confirmingDelete: Favorite?
    /// Favorite selected when the view appears (snapshot renders).
    var initialSelection: Favorite.ID?

    var body: some View {
        HSplitView {
            List(selection: $selection) {
                ForEach(favorites) { favorite in
                    HStack(spacing: 10) {
                        Image(systemName: "star.fill").foregroundStyle(Theme.violet)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(favorite.name).font(.system(size: 13, weight: .medium))
                            Text("\(favorite.items.count) roles")
                                .font(.system(size: 11)).foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 2)
                    .tag(favorite.id)
                }
                .onMove(perform: move)
            }
            .onDeleteCommand { confirmingDelete = favorites.first { $0.id == selection } }
            .safeAreaInset(edge: .bottom) {
                HStack(spacing: 0) {
                    Button(action: add) { Label("New activation group", systemImage: "plus").labelStyle(.iconOnly) }
                        .help("New activation group")
                    Button {
                        confirmingDelete = favorites.first { $0.id == selection }
                    } label: {
                        Label("Delete activation group", systemImage: "minus").labelStyle(.iconOnly)
                    }
                    .disabled(selection == nil)
                    .help("Delete activation group")
                    Spacer()
                }
                .buttonStyle(.borderless)
                .padding(8)
            }
            // After the inset: its bar would widen the pane around the list.
            .frame(minWidth: 200, idealWidth: 220, maxWidth: 280)

            Group {
                if let favorite = favorites.first(where: { $0.id == selection }) {
                    FavoriteEditor(favorite: favorite, others: favorites.filter { $0.id != favorite.id }.map(\.name))
                        .id(favorite.id)
                } else {
                    ContentUnavailableView("No activation group selected", systemImage: "star",
                                           description: Text("An activation group activates several roles in one click."))
                }
            }
            .frame(minWidth: 380, maxWidth: .infinity, maxHeight: .infinity)
        }
        .confirmationDialog("Delete “\(confirmingDelete?.name ?? "")”?", isPresented: Binding(
            get: { confirmingDelete != nil }, set: { if !$0 { confirmingDelete = nil } })) {
            Button("Delete", role: .destructive) {
                if let favorite = confirmingDelete {
                    store.delete(favorite)
                    selection = nil
                }
                confirmingDelete = nil
            }
        }
        .navigationTitle("Activation groups")
        .onAppear { if selection == nil { selection = initialSelection } }
    }

    private func add() {
        selection = store.newEmptyFavorite(among: favorites).id
    }

    private func move(from source: IndexSet, to destination: Int) {
        store.moveFavorites(favorites, from: source, to: destination)
    }
}

private struct FavoriteEditor: View {
    @Environment(RoleStore.self) private var store
    @Query(sort: \EligibleRole.roleName) private var roles: [EligibleRole]
    /// Read so the editor follows activations and deactivations (Deactivate activation group's state).
    @Query private var assignments: [ActiveAssignment]
    @Bindable var favorite: Favorite
    let others: [String]
    @State private var name = ""
    @State private var nameError: String?
    /// The grouped sheet asks for the justification and the tickets first.
    @State private var asking: FavoriteRunRequest?
    /// The roles and policies are being read before the run or the grouped sheet.
    @State private var checking = false
    /// Deactivate activation group's question: the activations it lists, run exactly as shown.
    @State private var deactivating: RoleStore.FavoriteDeactivation?

    var body: some View {
        Form {
            Section {
                // Saved on Return or when the editor closes: the deep link should not change at every keystroke.
                TextField("Name", text: $name)
                    .onSubmit(rename)
                if let nameError { Text(nameError).font(.caption).foregroundStyle(Theme.danger) }
                Text("Deep link: \(DeepLink.activate(favorite: favorite.name)?.absoluteString ?? "—")")
                    .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            }
            Section("Roles") {
                if favorite.items.isEmpty {
                    Text("Add at least one role.").foregroundStyle(.secondary)
                }
                ForEach(favorite.items, id: \.eligibleRoleId) { item in
                    itemRow(item: item)
                }
                Menu("Add role") {
                    // Not the roles of an Azure CLI account replaced by a Microsoft sign-in: they are not used.
                    let supersession = store.supersession()
                    ForEach(roles.filter { role in
                        !favorite.items.contains { $0.eligibleRoleId == role.id }
                            && role.account.map { !supersession.hides($0.id, role.source) } == true
                    }) { role in
                        Button("\(role.displayRoleName) — \(role.displayScopeName)") {
                            store.add(role, to: favorite)
                        }
                    }
                }
                .fixedSize()
            }
            Section {
                HStack {
                    Button("Run now") { Task { await runNow() } }
                        .disabled(favorite.items.isEmpty || store.runningFavorites.contains(favorite.id) || checking
                                  || store.isOffline)
                    deactivateButton
                    if store.runningFavorites.contains(favorite.id) || checking { ProgressView().controlSize(.small) }
                    if let toast = store.favoriteToast, toast.favoriteId == favorite.id {
                        Text(toast.text).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                        FavoriteRetryButton(favorite: favorite)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .sheet(item: $asking) { request in
            FavoriteActivationSheet(request: request, fromPanel: false) { asking = nil }.frame(width: 380)
        }
        .confirmationDialog(RoleStore.favoriteDeactivationTitle(favorite),
                            isPresented: Binding(get: { deactivating != nil }, set: { if !$0 { deactivating = nil } }),
                            presenting: deactivating) { selection in
            Button("Deactivate", role: .destructive) { deactivate(selection) }
        } message: { selection in
            Text(RoleStore.favoriteDeactivationMessage(selection))
        }
        .onAppear { name = favorite.name }
        .onDisappear(perform: rename)
    }

    /// Enabled while a role of the group is active (one activated less than 5 minutes ago too: the question says why
    /// it is skipped).
    private var deactivateButton: some View {
        let selection = store.favoriteDeactivation(favorite, now: store.now)
        return Button("Deactivate activation group", role: .destructive) { deactivating = selection }
            .disabled(selection.isEmpty || store.runningFavorites.contains(favorite.id) || checking || store.isOffline)
            .help(selection.isEmpty ? "No role of this activation group is active." : "Deactivate activation group")
    }

    /// Deactivates what the question listed; the summary goes to the group's toast and to VoiceOver.
    private func deactivate(_ selection: RoleStore.FavoriteDeactivation) {
        Task { VoiceOverAnnouncer.post(await store.deactivateFavorite(favorite, confirmed: selection)) }
    }

    @ViewBuilder private func itemRow(item: FavoriteItem) -> some View {
        let role = roles.first { $0.id == item.eligibleRoleId }
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                VStack(alignment: .leading, spacing: 1) {
                    Text(role?.displayRoleName ?? item.unresolvedTitle.name)
                        .foregroundStyle(role == nil ? .secondary : .primary)
                    Text(role?.displayScopeName ?? item.unresolvedTitle.scope).font(.caption).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                    if role == nil, let note = item.unresolvedNote {
                        Text(note).font(.caption).foregroundStyle(Theme.caption)
                    }
                }
                Spacer()
                Button {
                    store.removeItem(item.eligibleRoleId, from: favorite)
                } label: {
                    Label("Remove from activation group", systemImage: "minus.circle").labelStyle(.iconOnly)
                }
                .buttonStyle(.borderless)
                .help("Remove from activation group")
            }
            DurationPicker(minutes: durationBinding(item.eligibleRoleId, policyMax: role?.maxDuration),
                           policyMax: role?.maxDuration)
            TextField("Justification", text: justificationBinding(item.eligibleRoleId),
                      prompt: Text(role?.lastJustification ?? String(localized: "Uses the last justification of this role")))
                .font(.callout)
            if role?.requiresTicket == true {
                Text("Asks for the ticket when the activation group runs.").font(.caption).foregroundStyle(Theme.warning)
            }
        }
        .padding(.vertical, 2)
    }

    /// Bindings resolve the item by role id at each access: an index could point to a neighbour after a removal.
    /// The favorite keeps its own saved duration, shown capped by the role's current policy (the run caps it too).
    private func durationBinding(_ roleId: String, policyMax: String?) -> Binding<Int> {
        Binding(get: { RoleStore.favoriteDurationMinutes(favorite, roleId: roleId, policyMax: policyMax) },
                set: { store.setDuration(minutes: $0, roleId: roleId, in: favorite) })
    }

    private func justificationBinding(_ roleId: String) -> Binding<String> {
        Binding(get: { favorite.items.first { $0.eligibleRoleId == roleId }?.justification ?? "" },
                set: { store.setJustification($0, roleId: roleId, in: favorite) })
    }

    /// Reads the roles once: runs at once, or hands them to the grouped sheet.
    private func runNow() async {
        guard !checking else { return }
        checking = true
        defer { checking = false }
        asking = await store.startFavorite(favorite, fromPanel: false)
    }

    private func rename() {
        // Deleting the favorite closes the editor: `onDisappear` must not write to a deleted model.
        guard favorite.modelContext != nil, !favorite.isDeleted else { return }
        switch store.rename(favorite, to: name, others: others) {
        case .success:
            nameError = nil
        case .failure(let failure):
            nameError = String(localized: "\(failure.userMessage) — kept “\(favorite.name)”.")
        }
    }
}
