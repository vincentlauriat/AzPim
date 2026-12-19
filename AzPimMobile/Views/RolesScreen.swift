import AzPimCore
import SwiftData
import SwiftUI

/// The iPhone panel (compact width: iPhone, iPhone Duo folded), "Dials" design: the activation that ends first as a hero
/// card with a large dial, the other active roles as small cards, favorites as chips, eligible roles grouped by type.
/// With no activation, the favorites come first, then the eligible roles, and the permanent assignments last.
/// Same rules as the Mac panel (`PanelModel`: one account per identity, one row per role, held roles left out of the
/// eligible list). Tap any role → its detail (`navigation.selection`); Activate / Deactivate on the row or card; swipe
/// an activation to extend it; Extend and Details also in context menus and VoiceOver actions; pull to refresh.
/// Sheets and the selection live in `MobileNavigation`, so they survive a switch to the split view.
struct RolesScreen: View {
    @Environment(RoleStore.self) private var store
    @Environment(MobileNavigation.self) private var navigation
    @Environment(\.dynamicTypeSize) private var typeSize
    @Query(sort: \Account.sortOrder) private var accountList: [Account]
    @Query(sort: \ActiveAssignment.endAt) private var assignments: [ActiveAssignment]
    @Query(sort: Favorite.displayOrder) private var favorites: [Favorite]
    /// Requests that may still be waiting; `isWaiting` decides (a sent one stops blocking the row after 15 min).
    @Query(filter: #Predicate<ActivationRecord> { $0.statusRaw == "pendingApproval" || $0.statusRaw == "sent" })
    private var pendingRecords: [ActivationRecord]
    @State private var runningFavorite: UUID?

    private var supersession: Supersession { store.supersession(accountList) }
    /// Accounts in use: an Azure CLI account replaced by a Microsoft sign-in of the same identity is left out.
    private var activeAccounts: [Account] {
        let supersession = supersession
        return accountList.filter { !supersession.isRetired($0.id) }
    }
    private var model: PanelModel {
        PanelModel(accounts: activeAccounts, assignments: assignments, supersession: supersession, now: store.now)
    }

    var body: some View {
        @Bindable var navigation = navigation
        let model = model
        NavigationStack {
            ScrollViewReader { proxy in
                List {
                    StatusSection(accounts: activeAccounts)
                    if model.activations.isEmpty {
                        // Nothing requested: what can be started first, the permanent assignments last.
                        if !favorites.isEmpty { favoritesSection }
                        eligibleSections(model)
                        if !model.permanents.isEmpty { permanentSection(model) }
                        if favorites.isEmpty && model.eligible.isEmpty && model.permanents.isEmpty {
                            Section { EmptyDialCard().cardRow() }
                        }
                    } else {
                        activeSection(model)
                        if !favorites.isEmpty { favoritesSection }
                        eligibleSections(model)
                    }
                }
                #if DEBUG
                // Demo screenshots of the eligible roles (`AZPIM_DEMO=eligible`): no scrolling from the command line.
                .task { if MobileDemo.screen == "eligible" { proxy.scrollTo(PanelRoleType.entra.title, anchor: .top) } }
                #endif
            }
            .listStyle(.insetGrouped)
            .listSectionSpacing(.compact)
            .refreshable { await store.refresh() }
            .navigationTitle("AzPim")
            .toolbar { MobileToolbar() }
            .navigationDestination(item: $navigation.selection) { id in RoleDetailScreen(rowId: id) }
        }
    }

    // MARK: Eligible roles

    @ViewBuilder private func eligibleSections(_ model: PanelModel) -> some View {
        ForEach(PanelRoleType.allCases, id: \.self) { type in
            let roles = model.eligible.filter { $0.source == type.source }
            if !roles.isEmpty {
                Section(type.title) {
                    ForEach(roles) { role in
                        EligibleRoleRow(role: role, waiting: model.waiting(role, in: pendingRecords, now: store.now))
                    }
                }
                .id(type.title)
            }
        }
    }

    // MARK: Active roles

    /// With at least one activation: the hero, then the other activations and the permanent assignments.
    @ViewBuilder private func activeSection(_ model: PanelModel) -> some View {
        Section {
            if let hero = model.activations.first {
                HeroCard(assignment: hero.assignment, alsoPermanent: hero.alsoPermanent)
                    .id(hero.assignment.id)
                    .cardRow()
                    .swipeActions(edge: .leading) { extendSwipe(hero.assignment) }
            }
            cards(Array(model.activations.dropFirst()) + model.permanents)
        } header: {
            // A heading for the VoiceOver rotor; the hero speaks for itself on screen.
            Text("Active roles")
        }
    }

    /// No activation: the permanent assignments, below the favorites and the eligible roles.
    private func permanentSection(_ model: PanelModel) -> some View {
        Section("Permanent roles") { cards(model.permanents) }
    }

    /// A 2-column grid, or one card per row at accessibility sizes (where each activation gets its swipe back).
    @ViewBuilder private func cards(_ rows: [PanelAssignment]) -> some View {
        if typeSize.isAccessibilitySize {
            ForEach(rows) { row in
                ActiveRoleCard(assignment: row.assignment, alsoPermanent: row.alsoPermanent)
                    .cardRow()
                    .swipeActions(edge: .leading) { extendSwipe(row.assignment) }
            }
        } else if !rows.isEmpty {
            grid(rows).cardRow()
        }
    }

    private func grid(_ rows: [PanelAssignment]) -> some View {
        Grid(horizontalSpacing: 12, verticalSpacing: 12) {
            // Rows identified by their first role, cards by their role: a dial never animates from one role to another.
            ForEach(Array(stride(from: 0, to: rows.count, by: 2)), id: \.self) { index in
                GridRow {
                    ForEach(rows[index..<min(index + 2, rows.count)]) { row in
                        ActiveRoleCard(assignment: row.assignment, alsoPermanent: row.alsoPermanent)
                    }
                    if index + 1 == rows.count { Color.clear.gridCellUnsizedAxes([.horizontal, .vertical]) }
                }
                .id(rows[index].id)
            }
        }
    }

    @ViewBuilder private func extendSwipe(_ assignment: ActiveAssignment) -> some View {
        if let role = assignment.eligibleRole, !store.isBusy(assignment), !store.isOffline {
            Button("Extend") { navigation.extend(role, store: store) }.tint(Theme.accentFill)
        }
    }

    // MARK: Favorites

    private var favoritesSection: some View {
        let selections = store.favoriteDeactivations(favorites, now: store.now)
        return Section {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(favorites) { favorite in
                        FavoriteChip(name: favorite.name,
                                     running: runningFavorite == favorite.id || store.runningFavorites.contains(favorite.id)) {
                            Task { await start(favorite) }
                        }
                        .disabled(favorite.items.isEmpty || runningFavorite != nil || store.isOffline)
                        .contextMenu {
                            Button(role: .destructive) { askToDeactivate(favorite, selections[favorite.id]) } label: {
                                Label("Deactivate activation group", systemImage: "stop.circle")
                            }
                            .disabled(!store.canDeactivate(favorite, selections[favorite.id]) || runningFavorite != nil)
                        }
                        .accessibilityAction(named: "Deactivate activation group") {
                            if store.canDeactivate(favorite, selections[favorite.id]) && runningFavorite == nil {
                                askToDeactivate(favorite, selections[favorite.id])
                            } else {
                                VoiceOverAnnouncer.post(store.isOffline ? ActivationBlock.offline.message
                                                        : String(localized: "No role of this activation group is active."))
                            }
                        }
                    }
                }
                .padding(.vertical, 2)
            }
            .contentMargins(.horizontal, 16, for: .scrollContent)
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
            .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
            if let toast = store.favoriteToast {
                let name = favorites.first { $0.id == toast.favoriteId }?.name ?? String(localized: "Activation group")
                Text("\(name): \(toast.text)").font(.footnote).foregroundStyle(.secondary)
                if let favorite = favorites.first(where: { $0.id == toast.favoriteId }) { FavoriteRetryButton(favorite: favorite) }
            }
        } header: {
            HStack {
                Text("Activation groups")
                Spacer()
                Button { navigation.showFavorites = true } label: {
                    Text("Edit").frame(minHeight: 44).contentShape(Rectangle())
                }
                .font(.subheadline)
                .textCase(nil)
                .accessibilityLabel("Edit activation groups")
            }
        }
    }

    /// Deactivate activation group's question, with the selection shown (run exactly as confirmed).
    private func askToDeactivate(_ favorite: Favorite, _ selection: RoleStore.FavoriteDeactivation?) {
        guard let selection else { return }
        navigation.deactivatingFavorite = FavoriteDeactivationQuestion(favorite: favorite, selection: selection)
    }

    /// Runs the favorite at once, or opens the grouped sheet when a role needs a justification or a ticket.
    private func start(_ favorite: Favorite) async {
        runningFavorite = favorite.id
        defer { runningFavorite = nil }
        if let request = await store.startFavorite(favorite, fromPanel: true) { navigation.askingFavorite = request }
    }
}

/// Offline state, refresh errors and the last result, on top of the panel and of the roles list.
struct StatusSection: View {
    @Environment(RoleStore.self) private var store
    /// Accounts in use (retired ones left out).
    let accounts: [Account]

    var body: some View {
        let banners = accounts.flatMap { account in
            Set((store.refreshErrors[account.id] ?? [:]).values).filter { $0 != .offline }
                .sorted { $0.message < $1.message }.map { Banner(account: account, kind: $0) }
        }
        let recent = store.lastResult.flatMap { $0.isRecent(at: store.now) ? $0 : nil }
        let offline = store.isOffline ? store.lastOnline.map(Self.offlineText) : nil
        if offline != nil || !banners.isEmpty || recent != nil || store.storageFailed {
            Section {
                if let offline {
                    Label(offline, systemImage: "wifi.slash")
                        .font(.callout).foregroundStyle(Theme.warning)
                }
                if store.storageFailed {
                    StorageBanner().listRowInsets(EdgeInsets(top: 4, leading: 8, bottom: 4, trailing: 8))
                }
                ForEach(banners) { banner in
                    let account = banner.account
                    ErrorBanner(kind: banner.kind, account: accounts.count > 1 ? account.upn : nil,
                                stale: store.staleSince(account) == nil ? nil : store.syncText(account),
                                onSignIn: { Task { await store.refresh() } })
                        .listRowInsets(EdgeInsets(top: 4, leading: 8, bottom: 4, trailing: 8))
                }
                if let recent { ResultStatusLine(result: recent) }
            }
        }
    }

    private struct Banner: Identifiable {
        let account: Account
        let kind: ErrorKind
        var id: String { "\(account.id)|\(kind.message)" }
    }

    /// The offline line; also announced by `MobileRootView`.
    static func offlineText(_ lastOnline: Date) -> String {
        String(localized: "Offline · data from \(lastOnline.appFormatted(date: .omitted, time: .shortened))")
    }
}

/// Settings, Favorites, History (with the count of requests waiting for an approver) and the refresh spinner.
struct MobileToolbar: ToolbarContent {
    @Environment(RoleStore.self) private var store
    @Environment(MobileNavigation.self) private var navigation
    @Query(filter: #Predicate<ActivationRecord> { $0.statusRaw == "pendingApproval" })
    private var waiting: [ActivationRecord]

    var body: some ToolbarContent {
        ToolbarItemGroup(placement: .topBarTrailing) {
            Button { navigation.showHistory = true } label: {
                Label("History", systemImage: waiting.isEmpty ? "clock.arrow.circlepath" : "clock.badge.exclamationmark")
            }
            .accessibilityValue(waiting.isEmpty ? "" : String(localized: "\(waiting.count) pending approval"))
            Button { navigation.showFavorites = true } label: { Label("Activation groups", systemImage: "star") }
            Button { navigation.showSettings = true } label: { Label("Settings", systemImage: "gearshape") }
        }
        ToolbarItem(placement: .topBarLeading) {
            if store.isRefreshing { ProgressView() }
        }
    }
}
