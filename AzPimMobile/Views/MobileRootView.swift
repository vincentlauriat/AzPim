import AzPimCore
import SwiftData
import SwiftUI

/// Onboarding until an account is signed in, then the roles: the panel in compact width (iPhone, iPhone Duo folded),
/// a split view (roles list | role detail) in regular width (iPhone Duo unfolded, any iPhone in landscape). The selection,
/// the sheets and the deactivate question are held here, above that switch, so a fold or an unfold keeps them.
/// Coming back to the foreground refreshes data older than a minute, as opening the Mac panel does.
struct MobileRootView: View {
    @Environment(MobileSession.self) private var session
    @Environment(RoleStore.self) private var store
    @Environment(LiveActivityController.self) private var liveActivity
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Query private var accountList: [Account]
    @State private var navigation: MobileNavigation

    init(navigation: MobileNavigation = MobileNavigation()) {
        _navigation = State(initialValue: navigation)
    }

    var body: some View {
        @Bindable var navigation = navigation
        GeometryReader { geometry in
            Group {
                if accountList.isEmpty {
                    MobileOnboardingView()
                } else if MobileLayout.isRegular(sizeClass: sizeClass, width: MobileLayout.windowWidth(geometry)) {
                    // The split view collapses to one column in a compact size class: wide enough is regular.
                    RolesSplitView().environment(\.horizontalSizeClass, .regular)
                } else {
                    RolesScreen()
                }
            }
        }
        // The demo (« Try the demo »): a thin strip under every screen, in both layouts (at the top it would run under
        // the navigation bar's floating toolbar).
        .safeAreaInset(edge: .bottom, spacing: 0) { if session.isDemo { DemoStrip() } }
        .environment(navigation)
        .sheet(item: $navigation.activating) { role in
            ScrollView { ActivationSheet(role: role) { navigation.activating = nil }.padding(.top, 8) }
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
        .sheet(item: $navigation.askingFavorite) { request in
            ScrollView { FavoriteActivationSheet(request: request) { navigation.askingFavorite = nil }.padding(.top, 8) }
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $navigation.choosingFavorite) {
            FavoriteChooserSheet { navigation.choosingFavorite = false }
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $navigation.showSettings) { MobileSettingsView() }
        .sheet(isPresented: $navigation.showHistory) { MobileHistoryView() }
        .sheet(isPresented: $navigation.showFavorites) { FavoritesScreen().environment(navigation) }
        .confirmationDialog(navigation.deactivating.map { String(localized: "Deactivate \($0.displayRoleName)?") } ?? "",
                            isPresented: Binding(get: { navigation.deactivating != nil },
                                                 set: { if !$0 { navigation.deactivating = nil } }),
                            titleVisibility: .visible, presenting: navigation.deactivating) { assignment in
            Button("Deactivate", role: .destructive) {
                // The card leaves the screen (or shows the error): VoiceOver hears which.
                let id = assignment.id, name = assignment.displayRoleName
                Task {
                    // Said as soon as Azure answers, then the refresh `deactivate` would have run.
                    let result = await store.deactivate(assignment, refreshAfter: false)
                    VoiceOverAnnouncer.post(result == .done ? String(localized: "\(name): deactivated") : store.rowErrors[id])
                    if result != .failed { await store.refresh() }
                }
            }
        } message: { assignment in
            Text(assignment.displayScopeName)
        }
        .favoriteDeactivationDialog($navigation.deactivatingFavorite)
        // Favorites widget: the favorite's confirmation; Live Activity's Extend: the role's detail (MSAL's redirect stays
        // with the App's handler).
        .onOpenURL { url in
            navigation.openFavorite(url, store: store)
            navigation.openRole(url, store: store)
        }
        // A tapped expiry notification, or its Extend (which opens the app on iPhone): shows that role.
        .onChange(of: store.focusedRoleId, initial: true) { _, id in
            guard let id else { return }
            if let role = store.resolvedRole(id: id) { navigation.selection = role.id }
            store.focusedRoleId = nil
        }
        // VoiceOver hears the offline line and each new refresh error, as on the Mac panel (they appear without moving
        // the focus). Here, above the layout switch, so a fold or a scrolled list never says them twice.
        .onChange(of: store.isOffline ? store.lastOnline.map(StatusSection.offlineText) : nil) { _, new in
            VoiceOverAnnouncer.post(new)
        }
        .onChange(of: refreshErrorTexts) { old, new in new.filter { !old.contains($0) }.forEach(VoiceOverAnnouncer.post) }
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active else { return }
            store.panelOpenedAt = .now
            // A Live Activity can only start in the foreground: a role activated elsewhere gets one now.
            liveActivity.sync()
            Task { await store.refreshIfStale() }
        }
    }

    /// The refresh errors the panel's banners show (`StatusSection`: accounts in use, offline aside), prefixed with the
    /// account when there are several, as on the Mac panel.
    private var refreshErrorTexts: [String] {
        let supersession = store.supersession(accountList)
        let accounts = accountList.filter { !supersession.isRetired($0.id) }
        return (store.storageFailed ? [RoleStore.storageFailedText] : []) + accounts.flatMap { account in
            Set((store.refreshErrors[account.id] ?? [:]).values).filter { $0 != .offline }.map(\.message).sorted().map {
                accounts.count > 1 ? String(localized: "\(account.upn): \($0)") : $0
            }
        }
    }
}

/// Shown while the demo runs: the data is fictional, and Settings has Exit demo. Its text stops growing at the first
/// accessibility size: a strip always on screen must not take the content's room.
private struct DemoStrip: View {
    var body: some View {
        Label("Demo · fictional data", systemImage: "theatermasks")
            .font(.caption.weight(.semibold))
            .dynamicTypeSize(...DynamicTypeSize.accessibility1)
            .foregroundStyle(Theme.violet)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
            .background(.bar)
            .accessibilityElement(children: .combine)
    }
}
