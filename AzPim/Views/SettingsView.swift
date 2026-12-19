import AzPimCore
import MSAL
import ServiceManagement
import SwiftData
import SwiftUI

/// Settings scene: General, Accounts Settings, Diagnostics, About.
struct SettingsView: View {
    let updater: UpdaterController
    @Environment(AccountService.self) private var accounts

    var body: some View {
        TabView {
            GeneralSettingsView()
                .tabItem { Label("General", systemImage: "gearshape") }
            AccountsSettingsView()
                .tabItem { Label("Accounts", systemImage: "person.2") }
            DiagnosticsView()
                .tabItem { Label("Diagnostics", systemImage: "stethoscope") }
            Form {
                LabeledContent("Version", value: Bundle.main.appVersion)
                LabeledContent("Core", value: AzPimCore.version)
                LabeledContent("MSAL", value: MSALPublicClientApplication.sdkVersion ?? "?")
                LabeledContent("Sparkle", value: updater.sparkleVersion)
                LabeledContent("Microsoft sign-in",
                               value: accounts.isMSALConfigured ? String(localized: "Configured") : String(localized: "No client ID"))
                if updater.isEnabled {
                    Button("Check for Updates…") { updater.checkForUpdates() }
                }
            }
            .formStyle(.grouped)
            .tabItem { Label("About", systemImage: "info.circle") }
        }
        .frame(width: 620, height: 520)
    }
}

/// Settings › General: launch at login, as macOS reports it (System Settings › Login Items can change it at any time).
struct GeneralSettingsView: View {
    @Environment(AccountService.self) private var accounts
    @Environment(RoleStore.self) private var store
    @Environment(\.modelContext) private var context
    @State private var status = SMAppService.mainApp.status
    @State private var error: String?

    var body: some View {
        Form {
            Section {
                // On while registered, including while it waits for approval.
                Toggle("Launch AzPim at login", isOn: Binding(
                    get: { status == .enabled || status == .requiresApproval },
                    set: { setLaunchAtLogin($0) }))
                if status == .requiresApproval {
                    LabeledContent {
                        Button("Open Login Items") { SMAppService.openSystemSettingsLoginItems() }
                    } label: {
                        Text("Needs your approval in System Settings › General › Login Items.")
                            .foregroundStyle(.secondary)
                    }
                }
                if let error {
                    Text(error).foregroundStyle(Theme.danger).textSelection(.enabled)
                }
            }
            Section("Language") {
                LanguageSettingsRow()
            }
            Section("Keyboard") {
                QuickActivateShortcutRow()
            }
            if let sync = store.favoriteSync {
                FavoriteSyncSettings(sync: sync)
            }
        }
        .formStyle(.grouped)
        .onAppear(perform: readStatus)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            readStatus()
        }
    }

    private func setLaunchAtLogin(_ enabled: Bool) {
        error = nil
        do {
            if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            // Unsigned debug builds cannot register.
            self.error = String(localized: "Launch at login: \(error.localizedDescription)")
        }
        readStatus()
    }

    /// Shows what macOS registered and keeps the stored setting in step (as onboarding records it: on only when enabled).
    private func readStatus() {
        status = SMAppService.mainApp.status
        let settings = accounts.settings
        let enabled = status == .enabled
        if enabled { error = nil }   // an earlier failure is no longer true (approved in System Settings meanwhile)
        guard settings.launchAtLogin != enabled else { return }
        settings.launchAtLogin = enabled
        try? context.save()
    }
}

/// Settings › General › iCloud: favorites sync (on by default), and what needs the user's attention.
struct FavoriteSyncSettings: View {
    let sync: FavoriteSyncEngine

    var body: some View {
        Section("iCloud") {
            VStack(alignment: .leading, spacing: 2) {
                Toggle("Sync activation groups with iCloud", isOn: Binding(get: { sync.status != .off && sync.status != .unavailable },
                                                                   set: { sync.setEnabled($0) }))
                    .disabled(sync.status == .unavailable)
                Text("""
                    Your activation groups, with their roles, durations and justifications, are kept in your own iCloud account \
                    and shared with AzPim on your other devices. A change may take a minute or two to arrive.
                    """)
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if let message = RoleStore.favoriteSyncMessage(sync.status) {
                Text(message).foregroundStyle(Theme.danger).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// Settings › General › Keyboard: the global shortcut of the quick-activate palette (default ⌃⌥P, or none).
struct QuickActivateShortcutRow: View {
    @AppStorage(PreferenceKeys.quickActivateShortcut) private var stored = GlobalShortcut.defaultShortcut.storageValue
    /// The shortcut macOS refused (another app holds it), shown under the picker.
    @State private var refused: String?

    var body: some View {
        Picker(selection: Binding(get: { stored }, set: { choose($0) })) {
            ForEach(GlobalShortcut.presets, id: \.self) { Text($0.display).tag($0.storageValue) }
            Divider()
            Text("None").tag(GlobalShortcut.noneValue)
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text("Quick activate")
                Text("""
                    Opens a search from any app: ↩ activates with the default duration, ⌘↩ opens the sheet. \
                    In the panel, ⌥-click Activate to skip the sheet.
                    """)
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .onAppear {
            // The launch registration may have been refused.
            if GlobalHotKey.lastError != nil { refused = GlobalShortcut.fromStorage(stored)?.display }
        }
        if let refused {
            Text("\(refused) is already used by another app: the shortcut was not changed. Choose another one.")
                .foregroundStyle(Theme.danger)
        }
    }

    /// Registers the choice first; the stored value changes only once macOS accepted it (the old shortcut stays).
    private func choose(_ value: String) {
        #if DEBUG
        // Snapshots and the test host never take a shortcut from the user's session.
        if SnapshotRunner.directory != nil || SnapshotRunner.isTestHost {
            stored = value
            return
        }
        #endif
        let shortcut = GlobalShortcut.fromStorage(value)
        if GlobalHotKey.register(shortcut) == noErr {
            stored = value
            refused = nil
        } else {
            refused = shortcut?.display ?? value
        }
    }
}

extension Bundle {
    var appVersion: String {
        let short = infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let build = infoDictionary?["CFBundleVersion"] as? String ?? "?"
        return "\(short) (\(build))"
    }
}

/// Settings › General › Language: System (English, or French when the system prefers it), English or Français. The
/// pick is the app's own `AppleLanguages`, read at launch: the app offers to relaunch to apply it.
struct LanguageSettingsRow: View {
    @State private var choice = AppLanguageChoice.stored()
    @State private var needsRelaunch = AppLanguageChoice.needsRelaunch()
    @State private var relaunchError: String?

    var body: some View {
        Picker(selection: Binding(get: { choice }, set: { choose($0) })) {
            Text("System").tag(AppLanguageChoice.system)
            Divider()
            ForEach([AppLanguageChoice.english, .french]) { Text($0.nativeName ?? "").tag($0) }
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text("Language")
                Text("System follows the language of your Mac: French if it prefers it, English otherwise.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        if needsRelaunch {
            LabeledContent {
                Button("Relaunch now") { relaunch() }
            } label: {
                Text("The new language applies after AzPim relaunches.").foregroundStyle(.secondary)
            }
        }
        if let relaunchError {
            Text(relaunchError).foregroundStyle(Theme.danger).textSelection(.enabled)
        }
    }

    private func choose(_ new: AppLanguageChoice) {
        choice = new
        new.apply()
        needsRelaunch = AppLanguageChoice.needsRelaunch()
    }

    /// Quits, then opens the app again a second later: the new instance starts once this one has released the global
    /// shortcut (a second instance started first would fail to register ⌃⌥P). The path is passed as an argument, never
    /// interpolated into the script.
    private func relaunch() {
        relaunchError = nil
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "sleep 1; /usr/bin/open -n \"$1\"", "sh", Bundle.main.bundleURL.path]
        do {
            try process.run()
            NSApp.terminate(nil)
        } catch {
            relaunchError = String(localized: "Could not relaunch AzPim: \(error.localizedDescription). Quit and open it again.")
        }
    }
}
