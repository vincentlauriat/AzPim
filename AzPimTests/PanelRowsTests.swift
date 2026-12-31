@testable import AzPim
import AppKit
import AzPimCore
import SwiftData
import SwiftUI
import Testing

/// The panel builds only the rows in view (#123): what it shows and where ↑/↓ scroll must stay as with every row built.
@MainActor
@Suite(.serialized)
struct PanelRowsTests {
    @Test(arguments: [3, 13, 100]) func sameHeightAsWithEveryRow(roles: Int) async throws {
        let panel = try await HostedPanel(roles: roles), full = try await HostedPanel(roles: roles, everyRow: true)
        defer { panel.close(); full.close() }
        #expect(panel.contentHeight > 300)
        #expect(abs(panel.contentHeight - full.contentHeight) <= 1)
        #expect(abs(panel.height - full.height) <= 1)
    }

    @Test func sameHeightWhileSearchingAndWithPermanentRoles() async throws {
        for (query, permanents) in [("role 0", 0), ("", 40)] {
            let panel = try await HostedPanel(roles: 60, permanents: permanents, query: query)
            let full = try await HostedPanel(roles: 60, permanents: permanents, query: query, everyRow: true)
            defer { panel.close(); full.close() }
            #expect(panel.contentHeight > 1000)
            #expect(abs(panel.contentHeight - full.contentHeight) <= 1)
        }
    }

    /// Down to the last role, then back up: the same scroll position at every step.
    @Test func arrowKeysScrollAsWithEveryRow() async throws {
        let panel = try await HostedPanel(roles: 60), full = try await HostedPanel(roles: 60, everyRow: true)
        defer { panel.close(); full.close() }
        for (key, count) in [(PaletteKey.downArrow, 60), (.upArrow, 59)] {
            for step in 1...count {
                await panel.press(key)
                await full.press(key)
                #expect(abs(panel.offset - full.offset) <= 1, "\(key) \(step)")
            }
            if key == .downArrow { #expect(panel.offset > 1000) }   // it did scroll
        }
    }

    /// ↑ with nothing selected goes to the last role, whose row does not exist yet.
    @Test func upArrowReachesTheLastRow() async throws {
        let panel = try await HostedPanel(roles: 100), full = try await HostedPanel(roles: 100, everyRow: true)
        defer { panel.close(); full.close() }
        await panel.press(.upArrow)
        await full.press(.upArrow)
        #expect(panel.offset > 1000)
        #expect(abs(panel.offset - full.offset) <= 1)
        #expect(panel.isInView(role: 98))
    }

    /// Errors on a row in view and on one not built yet: taller rows make the height of the others an estimate, the
    /// selected row must still be in view.
    @Test func arrowKeysReachRowsPastAnError() async throws {
        let panel = try await HostedPanel(roles: 30)
        defer { panel.close() }
        let before = panel.contentHeight
        for index in [1, 26] {
            panel.store.rowErrors[panel.roleId(index)] = String(repeating: "A long error on this row. ", count: 8)
        }
        await panel.settle()
        #expect(panel.contentHeight > before)
        // Entra roles, then Azure roles, then PIM groups.
        for index in [1, 0, 2].flatMap({ stride(from: $0, to: 30, by: 3) }) {
            await panel.press(.downArrow)
            #expect(panel.isInView(role: index), "role \(index)")
        }
    }

    @Test func assistiveTechnologiesNeedEveryRow() throws {
        #expect(!PanelRowRule.needsEveryRow(voiceOver: false, switchControl: false, keyboard: false))
        #expect(PanelRowRule.needsEveryRow(voiceOver: true, switchControl: false, keyboard: false))
        #expect(PanelRowRule.needsEveryRow(voiceOver: false, switchControl: true, keyboard: false))
        #expect(PanelRowRule.needsEveryRow(voiceOver: false, switchControl: false, keyboard: true))
        let suite = "fr.vincentlauriat.azpim.rows-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(!PanelRowRule.fullKeyboardAccess(in: defaults))
        defaults.set(true, forKey: "FullKeyboardAccessEnabled")
        #expect(PanelRowRule.fullKeyboardAccess(in: defaults))
    }

    /// What VoiceOver finds: every role when every row is built, otherwise those in view.
    @Test func onlyBuiltRowsAreFound() async throws {
        let panel = try await HostedPanel(roles: 100), full = try await HostedPanel(roles: 100, everyRow: true)
        defer { panel.close(); full.close() }
        #expect(full.spokenRoles.count == 100)
        #expect(panel.spokenRoles.count < 50)
    }
}

/// The menu bar panel in a window off the screen, with fictional roles in memory.
@MainActor
private final class HostedPanel {
    let defaults: UserDefaults
    let store: RoleStore
    private let suite = "fr.vincentlauriat.azpim.rows-\(UUID().uuidString)"
    private let container: ModelContainer
    private let accounts: AccountService
    private let account: Account
    private let window: NSWindow

    init(roles: Int, permanents: Int = 0, query: String = "", everyRow: Bool = false) async throws {
        defaults = try #require(UserDefaults(suiteName: suite))
        container = try AzPimStore.makeContainer(inMemory: true)
        let context = container.mainContext
        account = Account(mode: .msal, upn: "user@test", objectId: "oid-1", tenantId: "tenant-1", sortOrder: 0)
        account.directoryAccess = .enabled
        account.lastRefreshAt = .now
        context.insert(account)
        for index in 0..<roles {
            context.insert(EligibleRole(id: "e\(index)", account: account,
                                        source: RoleSource.allCases[index % RoleSource.allCases.count],
                                        roleDefinitionId: "rd-\(index)", roleName: String(format: "Fictional role %03d", index),
                                        scope: "/scope/\(index)", scopeName: "Scope \(index)", scopeType: "subscription"))
        }
        for index in 0..<permanents {
            context.insert(ActiveAssignment(id: "p\(index)", account: account, source: .azureResource,
                                            roleName: "Permanent role \(index)",
                                            scope: "/permanent/\(index)", scopeName: "Scope \(index)",
                                            assignmentType: .assigned, startAt: .now, endAt: nil))
        }
        if permanents > 0 { defaults.set(true, forKey: PreferenceKeys.panelShowPermanentGroup) }
        try context.save()
        accounts = AccountService(context: context)
        store = RoleStore(context: context, accounts: accounts, notifications: NotificationScheduler(center: FakeNotificationCenter()))
        store.snapshotFrozen = true
        store.durationMemory = .inMemory()
        store.ticketMemory = .inMemory()
        store.extendJournal = .inMemory()
        store.loadTimes = .inMemory()
        store.descriptions = RoleDescriptions(url: nil)
        window = NSWindow(contentRect: NSRect(x: -20_000, y: -20_000, width: Theme.panelWidth, height: 640),
                          styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: MenuBarPanel(initialQuery: query).environment(accounts).environment(store)
            .modelContainer(container).defaultAppStorage(defaults).environment(\.buildsEveryPanelRow, everyRow))
        window.orderFrontRegardless()
        await settle()
    }

    func close() {
        window.close()
        UserDefaults.standard.removePersistentDomain(forName: suite)
    }

    func roleId(_ index: Int) -> String { "\(account.id.uuidString)|e\(index)" }

    func settle() async {
        for _ in 0..<3 {
            try? await Task.sleep(for: .milliseconds(2))
            window.contentView?.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
        }
    }

    func press(_ key: PaletteKey) async {
        let monitor: KeyDownMonitor.MonitorView? = find(window.contentView)
        _ = monitor?.handler?(key, false)
        await settle()
    }

    var scroll: NSScrollView? { find(window.contentView) }
    var offset: CGFloat { scroll?.contentView.bounds.origin.y ?? -1 }
    var contentHeight: CGFloat { scroll?.documentView?.frame.height ?? 0 }
    var height: CGFloat { window.contentView?.fittingSize.height ?? 0 }
    /// Labels of the role rows VoiceOver can find.
    var spokenRoles: [String] { labels().filter { $0.hasPrefix("Fictional role") } }

    private func find<V: NSView>(_ view: NSView?) -> V? {
        if let match = view as? V { return match }
        for subview in view?.subviews ?? [] {
            if let match: V = find(subview) { return match }
        }
        return nil
    }

    /// The role's row is built and entirely inside the panel.
    func isInView(role index: Int) -> Bool {
        let name = String(format: "Fictional role %03d,", index)
        guard let row = elements().first(where: { $0.label.hasPrefix(name) }) else { return false }
        return window.frame.insetBy(dx: 0, dy: -1).contains(row.frame)
    }

    private func labels() -> [String] { elements().map(\.label) }

    /// What VoiceOver finds in the panel. By selector: SwiftUI's elements do not declare `NSAccessibilityProtocol`.
    private func elements() -> [(label: String, frame: NSRect)] {
        var found: [(label: String, frame: NSRect)] = []
        func walk(_ element: Any) {
            guard let object = element as? NSObject else { return }
            if object.responds(to: #selector(NSAccessibilityProtocol.accessibilityLabel)),
               let label = object.perform(#selector(NSAccessibilityProtocol.accessibilityLabel))?.takeUnretainedValue() as? String,
               !label.isEmpty {
                found.append((label, (object.value(forKey: "accessibilityFrame") as? NSValue)?.rectValue ?? .zero))
            }
            guard object.responds(to: #selector(NSAccessibilityProtocol.accessibilityChildren)) else { return }
            let children = object.perform(#selector(NSAccessibilityProtocol.accessibilityChildren))?.takeUnretainedValue()
            (children as? [Any])?.forEach(walk)
        }
        // SwiftUI builds the elements once an assistive technology shows up.
        NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
        if let view = window.contentView { walk(view) }
        return found
    }
}
