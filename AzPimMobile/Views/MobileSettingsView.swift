import AzPimCore
import SwiftData
import SwiftUI

/// Settings on iPhone: the signed-in accounts (Entra roles access, admin consent, sign-out) and adding another one.
/// In the demo: Exit demo instead of the accounts and the Live Activity (the demo shows none).
struct MobileSettingsView: View {
    @Environment(MobileSession.self) private var session
    @Environment(AccountService.self) private var accounts
    @Environment(RoleStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @Environment(LiveActivityController.self) private var liveActivity
    @Environment(\.dynamicTypeSize) private var typeSize
    @AppStorage(LiveActivityController.enabledKey) private var liveActivityEnabled = true
    @Query(sort: \Account.sortOrder) private var accountList: [Account]
    @State private var languageChoice = AppLanguageChoice.stored()
    @State private var busy = false
    @State private var error: String?
    @State private var signingOut: Account?
    @State private var consentAccount: Account?

    var body: some View {
        NavigationStack {
            List {
                if session.isDemo {
                    demoSection
                } else {
                    accountsSection
                    Section { NotificationPermissionRow() } footer: {
                        Text("AzPim reminds you before an activation expires, with Extend.")
                    }
                    liveActivitySection
                    if let sync = store.favoriteSync { favoriteSyncSection(sync) }
                }
                languageSection
                Section {
                    NavigationLink("Diagnostics") { DiagnosticsView() }
                    LabeledContent("Version", value: Self.version)
                } footer: {
                    Text("No server, no telemetry: your tokens never leave this iPhone except to Microsoft.")
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .sheet(item: $consentAccount) { account in
                NavigationStack {
                    ScrollView { AdminConsentSheet(accountId: account.id) }
                        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { consentAccount = nil } } }
                }
            }
            .confirmationDialog(signingOut.map { "Sign out \($0.upn)?" } ?? "",
                                isPresented: Binding(get: { signingOut != nil }, set: { if !$0 { signingOut = nil } }),
                                titleVisibility: .visible, presenting: signingOut) { account in
                Button("Sign out", role: .destructive) { signOut(account) }
            } message: { _ in
                Text("AzPim forgets this account on this iPhone. Your roles in Azure do not change.")
            }
        }
    }

    /// System (English, or French when the iPhone prefers it), English or Français. Applied by the app's `AppleLanguages` at
    /// its next launch; an iOS app never quits itself.
    private var languageSection: some View {
        Section {
            Picker("Language", selection: Binding(get: { languageChoice }, set: { languageChoice = $0; $0.apply() })) {
                Text("System").tag(AppLanguageChoice.system)
                ForEach([AppLanguageChoice.english, .french]) { Text($0.nativeName ?? "").tag($0) }
            }
        } footer: {
            let pending: LocalizedStringKey =
                "The new language applies the next time you open AzPim: close it from the app switcher, then open it again."
            let system: LocalizedStringKey = """
                System follows the language of your iPhone: French if it prefers it, English otherwise. \
                A change applies the next time you open AzPim.
                """
            Text(AppLanguageChoice.needsRelaunch() ? pending : system)
        }
    }

    private var demoSection: some View {
        Section {
            Button("Exit demo", role: .destructive) {
                dismiss()
                session.exitDemo()
            }
        } header: {
            Text("Demo")
        } footer: {
            Text("""
                You are using AzPim with fictional roles: nothing is sent to Microsoft and nothing is kept. \
                Exit the demo to sign in with your Microsoft account.
                """)
        }
    }

    private var accountsSection: some View {
        Section {
            ForEach(accountList) { account in accountRow(account) }
            Button {
                Task { await addAccount() }
            } label: {
                Label("Add a Microsoft account", systemImage: "plus.circle")
            }
            .disabled(busy || !accounts.isMSALConfigured)
        } header: {
            Text("Accounts")
        } footer: {
            if let error { Text(error).foregroundStyle(Theme.danger) }
        }
    }

    private var liveActivitySection: some View {
        Section {
            Toggle("Live Activity", isOn: $liveActivityEnabled)
                .onChange(of: liveActivityEnabled) { liveActivity.sync() }
        } footer: {
            Text("""
                The role that ends first stays on the Lock Screen and in the Dynamic Island, with Extend. \
                It starts when AzPim is open.
                """)
        }
    }

    /// Favorites sync with iCloud (on by default); hidden in the demo, which never syncs.
    private func favoriteSyncSection(_ sync: FavoriteSyncEngine) -> some View {
        Section {
            Toggle("Sync activation groups with iCloud", isOn: Binding(get: { sync.status != .off && sync.status != .unavailable },
                                                               set: { sync.setEnabled($0) }))
                .disabled(sync.status == .unavailable)
            if let message = RoleStore.favoriteSyncMessage(sync.status) {
                Text(message).font(.footnote).foregroundStyle(Theme.danger)
            }
        } footer: {
            Text("""
                Your activation groups, with their roles, durations and justifications, are kept in your own iCloud account \
                and shared with AzPim on your other devices. A change may take a minute or two to arrive.
                """)
        }
    }

    /// The account, its Entra roles state and Sign out: side by side, stacked at accessibility sizes (where the UPN
    /// wraps instead of being cut and each button keeps a whole line).
    private func accountRow(_ account: Account) -> some View {
        let large = typeSize.isAccessibilitySize
        let layout = large ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4)) : AnyLayout(HStackLayout())
        return VStack(alignment: .leading, spacing: 6) {
            Text(account.upn).font(.body.weight(.medium)).lineLimit(large ? nil : 1).truncationMode(.middle)
            Text(account.organizationLabel()).font(.footnote).foregroundStyle(.secondary)
            if let sync = store.syncText(account) {
                Text(sync).font(.footnote)
                    .foregroundStyle(store.staleSince(account) == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(Theme.warning))
            }
            layout {
                switch account.directoryAccess {
                case .enabled:
                    Label("Entra roles enabled", systemImage: "checkmark.circle.fill")
                        .font(.footnote).foregroundStyle(Theme.active)
                        .fixedSize(horizontal: false, vertical: true)
                case .consentRequired:
                    Button { consentAccount = account } label: { Text("Admin consent required…").tapTarget() }
                        .font(.footnote).buttonStyle(.borderless)
                case .notRequested:
                    Button { Task { await enableDirectory(account) } } label: { Text("Enable Entra roles").tapTarget() }
                        .font(.footnote).buttonStyle(.borderless).disabled(busy)
                case .notApplicable:
                    EmptyView()
                }
                if !large { Spacer() }
                Button(role: .destructive) { signingOut = account } label: { Text("Sign out").tapTarget() }
                    .font(.footnote).buttonStyle(.borderless)
            }
        }
        .padding(.vertical, 2)
    }

    private static var version: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "\(short) (\(build))"
    }

    private func addAccount() async {
        busy = true
        defer { busy = false }
        error = nil
        do {
            try await accounts.addMSALAccount()
            await store.refresh()
        } catch {
            self.error = AccountService.message(for: error)
        }
    }

    private func enableDirectory(_ account: Account) async {
        busy = true
        defer { busy = false }
        error = nil
        do {
            try await accounts.enableDirectoryAccess(for: account)
            await store.refresh()
        } catch {
            self.error = AccountService.message(for: error)
        }
    }

    private func signOut(_ account: Account) {
        do {
            try accounts.remove(account)
        } catch {
            self.error = AccountService.message(for: error)
        }
    }
}

private extension View {
    /// A small text button's label, 44 pt tall at least: the whole height is tappable.
    func tapTarget() -> some View {
        frame(minHeight: 44).contentShape(Rectangle())
    }
}
