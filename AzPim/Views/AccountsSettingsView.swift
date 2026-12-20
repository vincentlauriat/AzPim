import AzPimCore
import SwiftData
import SwiftUI
import UniformTypeIdentifiers

/// Accounts Settings (AppFlow): add/remove accounts, mode badge, Entra status, custom client id, preferences.
struct AccountsSettingsView: View {
    @Environment(AccountService.self) private var service
    @Environment(RoleStore.self) private var store
    @Query(sort: \Account.sortOrder) private var accounts: [Account]
    @State private var busy = false
    @State private var error: String?
    @State private var pendingRemoval: Account?
    @State private var confirmingWipe = false

    var body: some View {
        Form {
            Section("Accounts") {
                if accounts.isEmpty {
                    Text("No account yet.").foregroundStyle(.secondary)
                }
                let supersession = store.supersession(accounts)
                ForEach(accounts) { account in
                    AccountRow(account: account, busy: busy, replaced: supersession.isRetired(account.id)) {
                        run { try await service.enableDirectoryAccess(for: account) }
                    } remove: {
                        pendingRemoval = account
                    }
                }
                HStack {
                    Menu("Add Account") {
                        Button("Use Azure CLI session") { run { try await service.addCLIAccount() } }
                        Button("Sign in with Microsoft") { run { try await service.addMSALAccount() } }
                            .disabled(!service.isMSALConfigured)
                    }
                    .fixedSize()
                    if busy { ProgressView().controlSize(.small) }
                    Spacer()
                }
                if let error { Text(error).font(.callout).foregroundStyle(Theme.danger) }
            }
            PreferencesSection(settings: service.settings)
            Section("Privacy") {
                HStack {
                    Text("""
                        Accounts, cached roles and history stay on this Mac only; activation groups also go to your iCloud \
                        while they sync.
                        """)
                        .font(.callout).foregroundStyle(.secondary)
                    Spacer()
                    Button("Delete All Local Data…", role: .destructive) { confirmingWipe = true }
                }
            }
        }
        .formStyle(.grouped)
        .confirmationDialog("Delete all AzPim data on this Mac?", isPresented: $confirmingWipe) {
            Button("Delete All", role: .destructive) {
                // Sync off first: the next pull would bring the favorites back (iCloud keeps them for other devices).
                store.favoriteSync?.reset()
                store.forgetDescriptions()
                do { try service.deleteAllLocalData() } catch { self.error = AccountService.message(for: error) }
                store.pruneDurations()   // no role left: the remembered durations go too
            }
        } message: {
            Text("""
                Signs out every account, deletes cached roles, activation groups, history, and remembered durations and \
                tickets, and turns off activation group sync. The panel layout, shortcut, link and language settings are \
                kept; the other settings return to their defaults. \
                The activation groups in your iCloud stay for your other devices. \
                Your roles in Azure are not changed.
                """)
        }
        .confirmationDialog("Remove \(pendingRemoval?.upn ?? "")?", isPresented: .constant(pendingRemoval != nil),
                            presenting: pendingRemoval) { account in
            Button("Remove", role: .destructive) {
                do {
                    try service.remove(account)
                    store.pruneDurations()   // its roles are gone: so are their remembered durations
                    // Removing a Microsoft sign-in may bring back the Azure CLI account it replaced: load it now,
                    // without opening a sign-in window.
                    Task { await TokenInteraction.$isBackground.withValue(true) { await store.refresh() } }
                } catch {
                    self.error = AccountService.message(for: error)
                }
                pendingRemoval = nil
            }
            Button("Cancel", role: .cancel) { pendingRemoval = nil }
        } message: { _ in
            Text("Its cached roles and history are deleted from this Mac. Your roles in Azure are not changed.")
        }
    }

    private func run(_ action: @escaping @MainActor () async throws -> Void) {
        busy = true
        error = nil
        Task {
            defer { busy = false }
            do {
                try await action()
                await store.refresh()
            } catch {
                self.error = AccountService.message(for: error)
            }
        }
    }
}

private struct AccountRow: View {
    @Environment(RoleStore.self) private var store
    let account: Account
    let busy: Bool
    /// An Azure CLI account superseded by a Microsoft sign-in of the same identity: shown greyed, still removable.
    let replaced: Bool
    let enableEntra: () -> Void
    let remove: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Text(initials).font(.caption.weight(.semibold)).frame(width: 28, height: 28)
                .background(Circle().fill(.quaternary))
            VStack(alignment: .leading, spacing: 2) {
                Text(account.upn).foregroundStyle(replaced ? .secondary : .primary)
                Text(account.organizationLabel()).font(.caption).foregroundStyle(.secondary)
                if !replaced, let sync = store.syncText(account) {
                    Text(sync).font(.caption)
                        .foregroundStyle(store.staleSince(account) == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(Theme.warning))
                }
            }
            Spacer()
            Text(account.mode == .azureCLI ? "CLI" : "Microsoft")
                .font(.caption2.weight(.semibold)).padding(.horizontal, 6).padding(.vertical, 2)
                .background(Capsule().fill(.quaternary))
                .foregroundStyle(replaced ? .secondary : .primary)
            if replaced {
                Text("Replaced by Microsoft sign-in").font(.caption).foregroundStyle(.secondary)
                    .help("The Microsoft sign-in of the same account is used instead: this one is not refreshed.")
            } else {
                entraStatus
            }
            Button(role: .destructive, action: remove) { Image(systemName: "minus.circle") }
                .buttonStyle(.borderless).help("Remove account")
                .accessibilityLabel("Remove account")
        }
    }

    @ViewBuilder private var entraStatus: some View {
        switch account.directoryAccess {
        case .notApplicable:
            Text("Entra: n/a").font(.caption).foregroundStyle(.secondary)
                .help("Entra roles need Microsoft sign-in: the Azure CLI cannot request PIM directory permissions.")
        case .notRequested:
            Button("Enable Entra roles", action: enableEntra).controlSize(.small).disabled(busy)
        case .consentRequired:
            Label("Consent required", systemImage: "info.circle").font(.caption).foregroundStyle(.blue)
        case .enabled:
            Label("Entra roles", systemImage: "checkmark.circle.fill").font(.caption).foregroundStyle(Theme.active)
        }
    }

    private var initials: String {
        account.upn.split(separator: "@").first.map { String($0.prefix(2)).uppercased() } ?? "?"
    }
}

private struct PreferencesSection: View {
    @Environment(RoleStore.self) private var store
    @Bindable var settings: AppSettings
    @State private var clientIdText = ""
    @State private var azPathError: String?
    @AppStorage(DeepLinkHandler.activationKey) private var linksMayActivate = true

    var body: some View {
        Section("Preferences") {
            Stepper("Refresh every \(ISODuration.label(TimeInterval(settings.refreshIntervalMinutes * 60)))",
                    value: $settings.refreshIntervalMinutes, in: 1...30)
                .onChange(of: settings.refreshIntervalMinutes) { store.restartAutoRefresh() }
            Stepper("Notify \(ISODuration.label(TimeInterval(settings.notificationLeadMinutes * 60))) before expiry",
                    value: $settings.notificationLeadMinutes, in: 5...60, step: 5)
            NotificationPermissionRow()
            Stepper("Keep history \(settings.historyRetentionDays) days",
                    value: $settings.historyRetentionDays, in: 7...365, step: 7)
            Picker("Menu bar", selection: $settings.menuBarStyle) {
                Text("Icon").tag(MenuBarStyle.icon)
                Text("Icon + count").tag(MenuBarStyle.iconCount)
                Text("Icon + count + time").tag(MenuBarStyle.iconCountTime)
            }
        }
        Section("Advanced") {
            LabeledContent("Azure CLI") {
                HStack {
                    Text(settings.azCLIPath ?? String(localized: "Auto-detect"))
                        .foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    Button("Choose…", action: chooseAZ)
                    if settings.azCLIPath != nil { Button("Reset") { settings.azCLIPath = nil } }
                }
            }
            if let azPathError { Text(azPathError).font(.caption).foregroundStyle(Theme.danger) }
            // Shortcuts actions that activate obey it too (RoleStore+Intents).
            Toggle("Shortcuts can activate roles and activation groups; links (azpim://activate) can run activation groups.",
                   isOn: $linksMayActivate)
                .help("Each request is still confirmed. Turn off if you never activate from links, scripts or Shortcuts.")
            TextField("Custom client ID", text: $clientIdText, prompt: Text("AzPim app registration"))
                .onSubmit(saveClientId)
                .onAppear { clientIdText = settings.customClientId ?? "" }
            if !clientIdText.isEmpty, Validation.clientId(clientIdText) != nil {
                Text("Must be a GUID.").font(.caption).foregroundStyle(Theme.danger)
            }
        }
    }

    private func saveClientId() {
        let trimmed = clientIdText.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { settings.customClientId = nil } else if Validation.clientId(trimmed) == nil {
            settings.customClientId = trimmed
        }
    }

    private func chooseAZ() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.directoryURL = URL(fileURLWithPath: "/opt/homebrew/bin")
        panel.prompt = String(localized: "Choose az")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        if Validation.azPath(url.path) == nil {
            settings.azCLIPath = url.path
            azPathError = nil
        } else {
            azPathError = String(localized: "Choose the executable named `az`.")
        }
    }
}
