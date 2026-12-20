import AzPimCore
import SwiftData
import SwiftUI

/// Roles Window (AppFlow, T4.6): every eligible and active role of every account, searchable, with a detail pane.
struct RolesView: View {
    @Environment(RoleStore.self) private var store
    @Query(sort: \Account.sortOrder) private var accounts: [Account]
    @Query(sort: \EligibleRole.roleName) private var roles: [EligibleRole]
    @Query(sort: \ActiveAssignment.roleName) private var assignments: [ActiveAssignment]
    @State private var search = ""
    @State private var source: RoleSource?
    @State private var accountId: UUID?
    @State private var state: RoleStateFilter = .all
    @State private var selection: RoleRow.ID?

    /// Accounts in use: an Azure CLI account replaced by a Microsoft sign-in of the same identity is left out.
    private var activeAccounts: [Account] {
        let supersession = store.supersession(accounts)
        return accounts.filter { !supersession.isRetired($0.id) }
    }
    /// Eligible roles of the accounts in use, without superseded ones.
    private var activeRoles: [EligibleRole] {
        let supersession = store.supersession(accounts)
        return roles.filter { role in role.account.map { !supersession.hides($0.id, role.source) } == true }
    }
    /// Activations by expiry, with the panel's rules (one account per identity, one row per role).
    private var activations: [PanelAssignment] {
        PanelModel(accounts: activeAccounts, assignments: assignments, supersession: store.supersession(accounts),
                   now: store.now).activations
    }

    private var rows: [RoleRow] {
        RoleRows.filter(RoleRows.make(roles: roles, assignments: assignments, supersession: store.supersession(accounts),
                                      now: store.now),
                        source: source, accountId: accountId, state: state, search: search)
    }

    var body: some View {
        VStack(spacing: 0) {
            ActiveRolesBand(activations: activations, selectedId: rows.contains { $0.id == selection } ? selection : nil,
                            select: show)
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            Divider()
            split
        }
        .searchable(text: $search, prompt: "Search roles and scopes")
        .toolbar { toolbarItems }
        .navigationTitle("Roles")
        .onChange(of: store.focusedRoleId, initial: true) { _, id in
            guard let id else { return }
            show(id)
            store.focusedRoleId = nil
        }
    }

    /// Selects a role, clearing the filters only when they hide it.
    private func show(_ id: RoleRow.ID) {
        if !rows.contains(where: { $0.id == id }) {
            search = ""
            source = nil
            accountId = nil
            state = .all
        }
        selection = id
    }

    private var split: some View {
        let accounts = activeAccounts   // once, not for each cell
        return HSplitView {
            Table(rows, selection: $selection) {
                // The role name gets the room; a long scope is cut in the middle instead.
                TableColumn("Role") { row in
                    RoleNameCell(row: row)
                }
                .width(min: 150, ideal: 230)
                TableColumn("Scope") { row in Text(row.displayScopeName).lineLimit(1).truncationMode(.middle) }
                    .width(min: 80, ideal: 140)
                TableColumn("State") { row in StateBadge(row: row, now: store.now) }
                    .width(min: 120, ideal: 150)
                // Always present: conditional table columns need macOS 14.4.
                TableColumn("Account") { row in Text(row.account?.shortLabel(among: accounts) ?? "") }
                    .width(min: 56, ideal: 80)
            }
            .contextMenu(forSelectionType: RoleRow.ID.self) { ids in
                if let id = ids.first, let role = rows.first(where: { $0.id == id })?.role {
                    AddToFavoriteMenu(role: role)
                }
            }
            .frame(minWidth: 480)

            Group {
                if let row = rows.first(where: { $0.id == selection }) {
                    RoleDetail(row: row).id(row.id)   // its question and dial never move to another role
                } else {
                    ContentUnavailableView(activeRoles.isEmpty ? emptyTitle : String(localized: "Select a role"),
                                           systemImage: "key.horizontal",
                                           description: Text(accounts.isEmpty ? String(localized: "Add an account to get started.") : ""))
                }
            }
            .frame(minWidth: 260, idealWidth: 300, maxWidth: 340, maxHeight: .infinity)
        }
    }

    /// No eligible role at all: say why (error, first load) before claiming there is none.
    private var emptyTitle: String {
        if accounts.isEmpty { return String(localized: "No account") }
        if store.refreshErrors.values.contains(where: { !$0.isEmpty }) { return String(localized: "Eligible roles couldn't be loaded") }
        if accounts.allSatisfy({ store.isFirstLoad($0) }) { return String(localized: "Loading eligible roles…") }
        return String(localized: "No eligible role")
    }

    @ToolbarContentBuilder private var toolbarItems: some ToolbarContent {
        ToolbarItemGroup {
            Picker("Source", selection: $source) {
                Text("All sources").tag(RoleSource?.none)
                Text("Azure resources").tag(RoleSource?.some(.azureResource))
                Text("Entra roles").tag(RoleSource?.some(.entraRole))
                Text("PIM groups").tag(RoleSource?.some(.pimGroup))
            }
            Picker("State", selection: $state) {
                ForEach(RoleStateFilter.allCases) { Text($0.title).tag($0) }
            }
            if activeAccounts.count > 1 {
                Picker("Account", selection: $accountId) {
                    Text("All accounts").tag(UUID?.none)
                    ForEach(activeAccounts) { Text($0.shortLabel(among: activeAccounts)).tag(UUID?.some($0.id)) }
                }
            }
            Button {
                Task { await store.refresh() }
            } label: {
                Label("Refresh", systemImage: "arrow.clockwise")
            }
            .disabled(store.isRefreshing)
        }
    }
}

/// Role column: a small dial while the role is activated, else its source in a tinted square.
private struct RoleNameCell: View {
    let row: RoleRow

    var body: some View {
        HStack(spacing: 8) {
            if let assignment = row.assignment, assignment.endAt != nil {
                ActivationDial(assignment: assignment, size: 26)
            } else {
                SourceBadge(source: row.source, size: 26)
            }
            Text(row.displayRoleName).fontWeight(row.assignment?.endAt != nil ? .semibold : .regular).lineLimit(1)
        }
        .padding(.vertical, 3)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: "\(row.displayRoleName), \(TypeTag.text(row.source))"))
    }
}

private struct StateBadge: View {
    let row: RoleRow
    let now: Date

    var body: some View {
        if row.isPermanent {
            Text("Permanent").foregroundStyle(.secondary)
        } else if let end = row.assignment?.endAt {
            let left = Countdown.long(end.timeIntervalSince(now))
            Text(row.heldPermanently ? String(localized: "\(left) · also permanent") : left)
                .foregroundStyle(Theme.active).monospacedDigit()
                .accessibilityLabel(String(localized: "\(Countdown.spoken(end.timeIntervalSince(now))) left"))
        } else if row.heldPermanently {
            Text("Active · permanent").foregroundStyle(Theme.active)
                .help("Also assigned permanently: already held without an activation")
        } else {
            Text("Eligible").foregroundStyle(.secondary)
        }
    }
}

private struct RoleDetail: View {
    @Environment(RoleStore.self) private var store
    let row: RoleRow
    @State private var activating = false
    @State private var confirmingDeactivate = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 12) {
                        if let assignment = row.assignment, assignment.endAt != nil {
                            ActivationDial(assignment: assignment, size: 56)
                        } else {
                            SourceBadge(source: row.source, size: 40)
                        }
                        Text(row.displayRoleName).font(.display(22, weight: .semibold))
                    }
                    Text(row.displayScopeName).foregroundStyle(.secondary)
                    StateBadge(row: row, now: store.now)
                }
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 6) {
                    detail("Source", sourceName(row.source))
                    detail("Account", row.account?.upn ?? "—")
                    if let role = row.role {
                        detail("Assignment", memberName(role.memberType))
                    }
                    detail("Scope path", row.scope)
                    if let end = row.assignment?.endAt {
                        detail("Ends", end.appFormatted(date: .abbreviated, time: .shortened))
                    }
                }
                .font(.callout)
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .card()
                if let explanation = store.explanation(for: row) { about(explanation) }
                if let role = row.role {
                    policy(role)
                    actions(role)
                } else {
                    Text("Permanent assignment: managed by your administrator, not through PIM.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                if let error = store.rowErrors[row.id] ?? row.assignment.flatMap({ store.rowErrors[$0.id] }) {
                    Text(error).font(.caption).foregroundStyle(Theme.danger).textSelection(.enabled)
                }
                if let result = store.lastResult, result.roleId != nil, result.roleId == row.role?.id,
                   result.isRecent(at: store.now) {
                    ResultStatusLine(result: result)
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .task(id: row.id) {
            if let role = row.role { await store.ensurePolicy(for: role) }
            await store.ensureDescription(for: row)
        }
        .sheet(isPresented: $activating) {
            if let role = row.role {
                ActivationSheet(role: role, fromPanel: false) { activating = false }.frame(width: 360)
            }
        }
    }

    /// What the role does: curated, Microsoft's (captioned when in English in another language), or the group's.
    private func about(_ explanation: RoleExplanation) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            SectionLabel(text: String(localized: "About this role"))
            Text(explanation.text).font(.callout).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            if explanation.origin == .microsoftEnglish {
                Text("Microsoft's description (in English)").font(.caption).foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .card()
    }

    @ViewBuilder private func policy(_ role: EligibleRole) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            SectionLabel(text: String(localized: "Policy"))
            if role.policyFetchedAt == nil {
                Text("Policy unavailable").font(.callout).foregroundStyle(.secondary)
            } else {
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 4) {
                    detail("Maximum", role.maxDuration.flatMap(ISODuration.seconds).map { ISODuration.label($0) } ?? "—")
                    let required = String(localized: "Required"), notRequired = String(localized: "No")
                    detail("Justification", role.requiresJustification ? required : String(localized: "Optional"))
                    detail("Ticket", role.requiresTicket ? required : notRequired)
                    detail("MFA", role.requiresMFA ? required : notRequired)
                    detail("Approval", role.requiresApproval ? required : notRequired)
                }
                .font(.callout)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .card()
    }

    @ViewBuilder private func actions(_ role: EligibleRole) -> some View {
        let block = row.assignment == nil ? activateBlock(role) : nil
        // Side by side, stacked when the pane is too narrow for both titles in full.
        ViewThatFits(in: .horizontal) {
            HStack { actionButtons(role, block: block) }
            VStack(alignment: .leading) { actionButtons(role, block: block) }
        }
        .onChange(of: row.assignment?.id) { confirmingDeactivate = false }
        .popover(isPresented: $confirmingDeactivate) {
            if let assignment = row.assignment {
                DeactivateQuestion(assignment: assignment, isPresented: $confirmingDeactivate)
            }
        }
        // Why Activate… cannot be pressed (the form itself is checked in the sheet).
        if !store.busy.contains(role.id), let block {
            Text(block.message).font(.caption).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private func actionButtons(_ role: EligibleRole, block: ActivationBlock?) -> some View {
        Group {
            if store.busy.contains(role.id) || row.assignment.map(store.isBusy) == true {
                ProgressView().controlSize(.small)
            } else if let assignment = row.assignment {
                Button("Deactivate", role: .destructive) { confirmingDeactivate = true }
                    .disabled(assignment.isTooRecentToDeactivate(at: .now) || store.isOffline)
                    .help("Azure refuses deactivation within 5 minutes of activation")
            } else {
                Button("Activate…") { activating = true }.buttonStyle(.borderedProminent).tint(Theme.accentFill)
                    .disabled(block != nil)
            }
            Menu("Add to activation group") { AddToFavoriteMenu(role: role) }
        }
        .fixedSize()
    }

    /// Read once per body; `store.now` follows the store clock (a sent request's 15-minute window).
    private func activateBlock(_ role: EligibleRole) -> ActivationBlock? {
        // Duration and form are the sheet's: only the state is checked here.
        ActivationBlock.reason(.init(inProgress: store.busy.contains(role.id),
                                     pending: store.waitingRequest(for: role, at: store.now) != nil,
                                     offline: store.isOffline, minutes: ActivationDuration.minMinutes(policyMax: role.maxDuration),
                                     policyMax: role.maxDuration, requiresJustification: false))
    }

    private func detail(_ label: LocalizedStringKey, _ value: String) -> some View {
        GridRow {
            Text(label).foregroundStyle(.secondary)
            Text(value).textSelection(.enabled).lineLimit(3).truncationMode(.middle)
        }
    }

    private func sourceName(_ source: RoleSource) -> String {
        switch source {
        case .azureResource: String(localized: "Azure resource")
        case .entraRole: String(localized: "Entra role")
        case .pimGroup: String(localized: "PIM group")
        }
    }

    private func memberName(_ type: MemberType) -> String {
        switch type {
        case .direct: String(localized: "Direct")
        case .group: String(localized: "Via group")
        case .inherited: String(localized: "Inherited")
        }
    }
}
