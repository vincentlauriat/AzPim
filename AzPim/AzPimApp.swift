import AzPimCore
import ServiceManagement
import SwiftData
import SwiftUI

@main
struct AzPimApp: App {
    @State private var updater = UpdaterController()
    private let container: ModelContainer
    @State private var accounts: AccountService
    @State private var store: RoleStore

    init() {
        #if DEBUG
        // Snapshot mode, or the host of the unit tests: memory only, before anything opens or migrates the user's store.
        if let env = SnapshotRunner.makeEnvironment() ?? SnapshotRunner.makeTestHostEnvironment() {
            container = env.container
            _accounts = State(initialValue: env.accounts)
            _store = State(initialValue: env.store)
            SnapshotRunner.run(env)
            return
        }
        #endif
        let migrating = AzPimStore.needsLegacyMigration()
        Self.copyLegacyStore(migrating: migrating)
        do {
            container = try AzPimStore.makeContainer()
        } catch {
            if migrating {
                // Do not keep a copy that cannot open: remove it (only the AzPim files); the next launch retries.
                AzPimStore.storeFiles(AzPimStore.defaultURL).forEach { try? FileManager.default.removeItem(at: $0) }
                let detail = String(describing: error), copy = AzPimStore.defaultURL.path, legacy = AzPimStore.legacyURL.path
                Self.stop(String(localized: "AzPim could not open the data copied from AzurePim."),
                          info: String(localized: """
                            The copy at \(copy) was removed; AzurePim's data at \(legacy) was not changed.
                            \(detail)
                            """))
            }
            // The local store is required; failing silently to memory would lose favorites and history.
            fatalError("AzPim could not open its local store at \(AzPimStore.defaultURL.path): \(error)")
        }
        Self.adoptLegacySetup(context: container.mainContext)
        let accountService = AccountService(context: container.mainContext)
        _accounts = State(initialValue: accountService)
        let notifications = NotificationScheduler()
        let roleStore = RoleStore(context: container.mainContext, accounts: accountService, notifications: notifications)
        notifications.onExtend = { roleId in await roleStore.extendFromNotification(eligibleRoleId: roleId) }
        notifications.onOpen = { roleId in
            NSApp.activate(ignoringOtherApps: true)
            // Routed like a deep link: opens the main window on that role in the Roles Window.
            if let url = DeepLinkHandler.roleURL(roleId) { NSWorkspace.shared.open(url) }
        }
        _store = State(initialValue: roleStore)
        // Started at launch, independent of any view (a menu bar label is not guaranteed to run `.task`).
        DeepLinkHandler.store = roleStore
        // Global shortcut (default ⌃⌥P) → quick-activate palette. Production path only: snapshots and the test host
        // returned above and never take the shortcut from the user's session.
        let palette = QuickPaletteController(container: container, accounts: accountService, store: roleStore)
        GlobalHotKey.onPress = { palette.toggle() }
        // Favorites sync with iCloud: only signed builds carry the key-value store entitlement (release.sh); an unsigned
        // Debug build never touches iCloud.
        roleStore.startFavoriteSync(store: UbiquitousFavoriteStore.isEntitled ? UbiquitousFavoriteStore() : nil)
        Task { @MainActor in roleStore.start(); GlobalHotKey.registerStored() }
    }

    /// 0.9.x shipped as AzurePim: copies its store once, so favorites and history survive the rename. A store being
    /// written by AzurePim could be copied half-way: asks to quit it first.
    private static func copyLegacyStore(migrating: Bool) {
        if migrating, !NSRunningApplication.runningApplications(withBundleIdentifier: PreferenceKeys.legacyDomain).isEmpty {
            stop(String(localized: "Quit AzurePim, then open AzPim again."),
                 info: String(localized: """
                    AzPim copies AzurePim's activation groups and history once, on its first launch, \
                    and cannot do it while AzurePim is running.
                    """), code: 0)
        }
        do {
            try AzPimStore.migrateLegacyStore()
        } catch {
            let detail = String(describing: error), from = AzPimStore.legacyURL.path, destination = AzPimStore.defaultURL.path
            stop(String(localized: "AzPim could not copy AzurePim's data."),
                 info: String(localized: "From \(from) to \(destination): \(detail)\nAzurePim's data was not changed."))
        }
    }

    /// Shows a launch error and quits: used before any window exists, so it cannot be a sheet.
    private static func stop(_ message: String, info: String, code: Int32 = 1) -> Never {
        NSApplication.shared.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = code == 0 ? .informational : .critical
        alert.messageText = message
        alert.informativeText = info
        alert.addButton(withTitle: String(localized: "Quit"))
        alert.runModal()
        exit(code)
    }

    /// Once, after the AzurePim -> AzPim rename: carries over the app's own preferences (so "links may activate
    /// favorites" stays off for whoever turned it off) and, when the user had launch at login, registers AzPim
    /// itself, since onboarding will not run again. Runs while AzurePim's data exists and the marker is not set;
    /// safe to retry, `copyLegacy` never overwrites.
    private static func adoptLegacySetup(context: ModelContext) {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: PreferenceKeys.legacyAdopted),
              defaults.persistentDomain(forName: PreferenceKeys.legacyDomain) != nil
                || FileManager.default.fileExists(atPath: AzPimStore.legacyURL.path) else { return }
        if let domain = Bundle.main.bundleIdentifier {
            PreferenceKeys.copyLegacy(into: defaults, domain: domain)
        }
        if let settings = try? AzPimStore.settings(in: context), settings.onboardingCompleted, settings.launchAtLogin {
            // Unsigned debug builds cannot register; the status below then records it as off.
            try? SMAppService.mainApp.register()
            // What macOS actually registered, not what was asked (as in onboarding).
            settings.launchAtLogin = SMAppService.mainApp.status == .enabled
            guard (try? context.save()) != nil else { return }
        }
        defaults.set(true, forKey: PreferenceKeys.legacyAdopted)
        if NSWorkspace.shared.urlForApplication(withBundleIdentifier: PreferenceKeys.legacyDomain) != nil {
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(1))
                NSApp.activate(ignoringOtherApps: true)
                let alert = NSAlert()
                alert.messageText = String(localized: "AzurePim is still installed.")
                alert.informativeText = String(localized: """
                    AzPim replaces it and has copied its data. Remove AzurePim from Applications and its entry \
                    from System Settings › General › Login Items.
                    """)
                alert.runModal()
            }
        }
    }

    var body: some Scene {
        MenuBarExtra {
            MenuBarPanel()
                .environment(accounts)
                .environment(store)
                .modelContainer(container)
        } label: {
            MenuBarLabel()
                .environment(accounts)
                .environment(store)
                .modelContainer(container)
        }
        .menuBarExtraStyle(.window)

        Window("AzPim", id: WindowID.main) {
            MainWindow()
                .frame(minWidth: 990, minHeight: 520)
                .onOpenURL { DeepLinkHandler.handle($0) }
                .environment(accounts)
                .environment(store)
                .modelContainer(container)
        }
        .defaultSize(width: 1100, height: 720)
        .handlesExternalEvents(matching: ["open", "activate", "role"])
        .commands {
            CommandGroup(replacing: .newItem) {}
        }

        Window("Welcome to AzPim", id: WindowID.onboarding) {
            OnboardingView()
                .environment(accounts)
                .environment(store)
                .modelContainer(container)
        }
        .windowResizability(.contentSize)
        .handlesExternalEvents(matching: ["onboarding"])

        WindowGroup("Admin consent", id: WindowID.consent, for: UUID.self) { $accountId in
            AdminConsentSheet(accountId: accountId)
                .environment(accounts)
                .environment(store)
                .modelContainer(container)
        }
        .windowResizability(.contentSize)
        .handlesExternalEvents(matching: [])

        Settings {
            SettingsView(updater: updater)
                .environment(accounts)
                .environment(store)
                .modelContainer(container)
        }
    }
}

enum WindowID {
    static let main = "main"
    static let onboarding = "onboarding"
    static let consent = "consent"
}
