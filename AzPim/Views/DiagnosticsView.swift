#if os(macOS)
import AppKit
#else
import UIKit
#endif
import AzPimCore
import SwiftData
import SwiftUI

/// Settings › Diagnostics, on the Mac and the iPhone: what each account can read, the last sync, iCloud, and a report to
/// copy that names nobody.
struct DiagnosticsView: View {
    @Environment(RoleStore.self) private var store
    @Query(sort: \Account.sortOrder) private var accountList: [Account]
    @State private var copied = false

    var body: some View {
        let supersession = store.supersession(accountList)
        let accounts = accountList.filter { !supersession.isRetired($0.id) }
        Form {
            ForEach(accounts) { account in
                Section(account.upn) {
                    LabeledContent("Last complete sync",
                                   value: account.lastRefreshAt.map { RoleStore.syncTime($0) } ?? String(localized: "Never"))
                    ForEach(RoleSource.allCases, id: \.self) { sourceRow($0, account) }
                }
            }
            if let sync = store.favoriteSync { cloudSection(sync) }
            Section {
                if let total = store.timing?.totalText { LabeledContent("Duration of the last refresh", value: total) }
                let log = store.loadTimes.load()
                if let usual = log.usualTotal(readingPolicies: false) {
                    LabeledContent("Usual duration of a refresh", value: RefreshTiming.text(.seconds(usual)))
                }
                if let usual = log.usualTotal(readingPolicies: true) {
                    LabeledContent("Usual duration when policies are read", value: RefreshTiming.text(.seconds(usual)))
                }
                HStack {
                    Button("Check again") { Task { await store.refresh() } }.disabled(store.isRefreshing)
                    if store.isRefreshing { ProgressView().controlSize(.small) }
                }
                Button(copied ? "Copied" : "Copy the report") { copy(accounts) }
            } footer: {
                Text("The report lists states, dates and counts only: no account, organization or role name.")
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Diagnostics")
        .onChange(of: store.isRefreshing) { copied = false }   // the copied report is the old one
    }

    private func sourceRow(_ source: RoleSource, _ account: Account) -> some View {
        let state = store.state(of: source, for: account)
        return LabeledContent {
            Text(state.text).foregroundStyle(state.isProblem ? Theme.warning : .secondary)
                .multilineTextAlignment(.trailing).textSelection(.enabled)
        } label: {
            switch source {
            case .azureResource: Text("Azure resources")
            case .entraRole: Text("Entra roles")
            case .pimGroup: Text("PIM groups")
            }
        }
    }

    private func cloudSection(_ sync: FavoriteSyncEngine) -> some View {
        Section {
            LabeledContent("Activation groups") {
                switch sync.status {
                case .syncing: Text("Syncing")
                case .off: Text("Sync is off")
                case .quotaExceeded, .accountChanged, .unavailable: Text("Needs attention").foregroundStyle(Theme.warning)
                }
            }
            if let message = RoleStore.favoriteSyncMessage(sync.status) {
                Text(message).font(.footnote).foregroundStyle(Theme.warning)
            }
            if let pull = sync.lastPull { LabeledContent("iCloud copy last read", value: RoleStore.syncTime(pull)) }
            if let push = sync.lastPush { LabeledContent("iCloud copy last updated", value: RoleStore.syncTime(push)) }
            if sync.waitingCount > 0 { LabeledContent("Groups held back", value: "\(sync.waitingCount)") }
        } header: {
            Text(verbatim: "iCloud")
        } footer: {
            Text("""
                These dates are about the copy on this device. The system exchanges it with iCloud when it chooses and does \
                not say when.
                """)
        }
    }

    private func copy(_ accounts: [Account]) {
        let info = Bundle.main.infoDictionary
        let version = "\(info?["CFBundleShortVersionString"] ?? "?") (\(info?["CFBundleVersion"] ?? "?"))"
        let report = store.diagnosticReport(accounts, version: version)
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(report, forType: .string)
        #else
        UIPasteboard.general.string = report
        #endif
        copied = true
    }
}
