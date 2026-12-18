import AzPimCore
import SwiftUI

/// Top of the Roles Window, the iPhone's « Dials » look: the activation that ends first as a hero card with a large
/// dial, the others as cards beside it (scrolling sideways, so the table below keeps its room). Permanent assignments
/// stay in the table. Click a card → its row and detail.
struct ActiveRolesBand: View {
    @Environment(RoleStore.self) private var store
    /// Activations, the one ending first on top (`PanelModel.activations`).
    let activations: [PanelAssignment]
    /// Eligible role of the row shown in the detail pane.
    let selectedId: String?
    let select: (String) -> Void
    /// Extend results by eligible role id, until dismissed or the next Extend of that role; after a minute, only those
    /// of a role no longer active stay (a failed re-activation must not go unnoticed).
    @State private var extendResults: [String: ExtendResult] = [:]

    private struct ExtendResult: Equatable {
        let token = UUID()
        let roleName: String, text: String
        var old = false
    }

    private static let height: CGFloat = 178

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "bolt.fill").font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(activations.isEmpty ? Theme.slate : Theme.active)
                    .accessibilityHidden(true)
                Text("Active roles").font(.headline).accessibilityAddTraits(.isHeader)
                Text("\(activations.count)").font(.headline).monospacedDigit().foregroundStyle(.secondary)
            }
            if let hero = activations.first {
                HStack(spacing: 12) {
                    card(hero, hero: true).frame(width: 340)
                    if activations.count > 1 {
                        ScrollView(.horizontal) {
                            HStack(spacing: 12) {
                                ForEach(activations.dropFirst()) { card($0, hero: false).frame(width: 190) }
                            }
                        }
                        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
                    } else {
                        Spacer(minLength: 0)
                    }
                }
                .frame(height: Self.height)
            } else {
                // Fixed: its wrapping text, measured at the narrowest width, would raise the window's minimum height.
                EmptyDialCard().frame(height: 96)
            }
            ForEach(shownResults, id: \.key) { id, result in
                HStack(spacing: 6) {
                    // Two lines at most: long wrapping text would raise the window's minimum height.
                    Text("\(result.roleName): \(result.text)").font(.caption).foregroundStyle(.secondary)
                        .textSelection(.enabled).lineLimit(2).help(result.text)
                    Button { extendResults[id] = nil } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Dismiss")
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var shownResults: [(key: String, value: ExtendResult)] {
        let active = Set(activations.compactMap { $0.assignment.eligibleRole?.id })
        return extendResults.filter { !$0.value.old || !active.contains($0.key) }.sorted { $0.value.roleName < $1.value.roleName }
    }

    private func card(_ row: PanelAssignment, hero: Bool) -> some View {
        let id = row.assignment.detailRowId
        return ActiveDialCard(assignment: row.assignment, alsoPermanent: row.alsoPermanent, hero: hero,
                              selected: id != nil && id == selectedId,
                              open: id.map { id in { select(id) } }, extend: extend)
            .id(row.id)   // a dial never animates from one role to another
    }

    /// As the panel's Extend: says it started, then how it ended (its errors included).
    private func extend(_ role: EligibleRole) {
        // Copies: a refresh may delete the role while the request runs.
        let id = role.id, name = "\(role.displayRoleName) · \(role.displayScopeName)"
        extendResults[id] = nil
        VoiceOverAnnouncer.post(String(localized: "Extending \(role.displayRoleName)…"))
        Task {
            let text = await store.extend(eligibleRoleId: id)
            let result = ExtendResult(roleName: name, text: text)
            extendResults[id] = result
            VoiceOverAnnouncer.post(text)
            try? await Task.sleep(for: .seconds(60))
            if extendResults[id]?.token == result.token { extendResults[id]?.old = true }
        }
    }
}

/// An activation of the Roles Window: dial, role, scope, time left, Extend and Deactivate. `hero`: larger, with titled
/// buttons.
private struct ActiveDialCard: View {
    @Environment(RoleStore.self) private var store
    let assignment: ActiveAssignment
    let alsoPermanent: Bool
    let hero: Bool
    let selected: Bool
    let open: (() -> Void)?
    let extend: (EligibleRole) -> Void
    @State private var confirming = false

    private var remaining: TimeInterval { assignment.endAt.map { $0.timeIntervalSince(store.now) } ?? .infinity }
    private var tooRecent: Bool { assignment.isTooRecentToDeactivate(at: store.now) }
    private var busy: Bool { store.isBusy(assignment) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if hero { heroContent } else { smallContent }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(hero ? 16 : 14)
        .dialCard(radius: 18, glow: hero ? Theme.remaining(remaining) : nil)
        .overlay {
            if selected { RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(Theme.accent, lineWidth: 2) }
        }
        .onTapGesture { open?() }
        .contextMenu { menu }
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder private var heroContent: some View {
        HStack(spacing: 16) {
            ActivationDial(assignment: assignment, size: 88)
            VStack(alignment: .leading, spacing: 2) {
                title(.title3.weight(.semibold), lines: 2)
                if assignment.endAt != nil {
                    Text(Countdown.long(remaining))
                        .font(.system(.title2, design: .rounded, weight: .semibold)).monospacedDigit()
                        .foregroundStyle(Theme.remaining(remaining)).lineLimit(1).minimumScaleFactor(0.7)
                        .accessibilityHidden(true)   // spoken in words by the title
                }
            }
            Spacer(minLength: 0)
        }
        Spacer(minLength: 0)
        HStack(spacing: 10) {
            if busy {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity)
            } else {
                if let role = assignment.eligibleRole {
                    Button { extend(role) } label: {
                        Label("Extend", systemImage: "clock.arrow.circlepath").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent).tint(Theme.accentFill)
                    .disabled(store.isOffline)
                    .accessibilityLabel("Extend \(assignment.displayRoleName)")
                }
                Button(role: .destructive) { confirming = true } label: {
                    Label("Deactivate", systemImage: "stop.circle").frame(maxWidth: .infinity)
                        .foregroundStyle(canDeactivate ? Theme.danger : Color.secondary)
                }
                .buttonStyle(.bordered)
                .disabled(!canDeactivate)
                .accessibilityLabel("Deactivate \(assignment.displayRoleName)")
                .help(deactivateHelp)
                .popover(isPresented: $confirming) { DeactivateQuestion(assignment: assignment, isPresented: $confirming) }
            }
        }
        .controlSize(.large)
        .frame(height: 30)
    }

    @ViewBuilder private var smallContent: some View {
        HStack(alignment: .top, spacing: 8) {
            ActivationDial(assignment: assignment, size: 48)
            Spacer(minLength: 0)
            if busy {
                ProgressView().controlSize(.small)
            } else {
                if let role = assignment.eligibleRole {
                    Button { extend(role) } label: { symbol("clock.arrow.circlepath", Theme.accent, enabled: !store.isOffline) }
                        .disabled(store.isOffline)
                        .help("Extend")
                        .accessibilityLabel("Extend \(assignment.displayRoleName)")
                }
                Button { confirming = true } label: { symbol("stop.fill", Theme.danger, enabled: canDeactivate) }
                    .disabled(!canDeactivate)
                    .help(deactivateHelp)
                    .accessibilityLabel("Deactivate \(assignment.displayRoleName)")
                    .popover(isPresented: $confirming) { DeactivateQuestion(assignment: assignment, isPresented: $confirming) }
            }
        }
        .buttonStyle(.plain)
        title(.body.weight(.semibold), lines: 1)
        Spacer(minLength: 0)
        if assignment.endAt != nil {
            Text(Countdown.compact(remaining))
                .font(.system(.title3, design: .rounded, weight: .semibold)).monospacedDigit()
                .foregroundStyle(Theme.remaining(remaining))
                .accessibilityHidden(true)   // spoken in words by the title
        }
    }

    /// Role, scope and the row's last error: one VoiceOver element that opens the detail.
    @ViewBuilder private func title(_ font: Font, lines: Int) -> some View {
        if let open {
            titleText(font, lines: lines).accessibilityAddTraits(.isButton).accessibilityAction { open() }
        } else {
            titleText(font, lines: lines)
        }
    }

    private func titleText(_ font: Font, lines: Int) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(assignment.displayRoleName).font(font).lineLimit(lines).help(assignment.displayRoleName)
            Text(assignment.displayScopeName).font(.callout).foregroundStyle(.secondary)
                .lineLimit(1).truncationMode(.middle).help(assignment.displayScopeName)
            if let error = store.rowErrors[assignment.id] {
                Text(error).font(.caption).foregroundStyle(Theme.danger).lineLimit(1).help(error)
            } else if alsoPermanent {
                Label("also permanent", systemImage: "lock").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    .help("Also assigned permanently: deactivating ends the activation only")
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(SpokenRole.label(role: assignment.displayRoleName, source: assignment.source,
                                             scope: assignment.displayScopeName,
                                             state: busy ? .busy : .active(remaining: remaining.isFinite ? remaining : nil),
                                             alsoPermanent: alsoPermanent, error: store.rowErrors[assignment.id]))
        .accessibilityAddTraits(selected ? [.isSelected, .updatesFrequently] : .updatesFrequently)
    }

    @ViewBuilder private var menu: some View {
        if !busy {
            if let role = assignment.eligibleRole { Button("Extend") { extend(role) }.disabled(store.isOffline) }
            Button("Deactivate…", role: .destructive) { confirming = true }.disabled(!canDeactivate)
        }
        if let role = assignment.eligibleRole { AddToFavoriteMenu(role: role) }
    }

    private var canDeactivate: Bool { !tooRecent && !store.isOffline }
    private var deactivateHelp: LocalizedStringKey {
        tooRecent ? "Can't deactivate within 5 minutes of activation" : "Deactivate"
    }

    private func symbol(_ name: String, _ tint: Color, enabled: Bool) -> some View {
        Image(systemName: name)
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(tint)
            .frame(width: 28, height: 28)
            .background(tint.opacity(0.14), in: Circle())
            .opacity(enabled ? 1 : 0.4)
            .contentShape(Circle())
    }
}
