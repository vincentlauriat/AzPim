@testable import AzPim
import AppKit
import AzPimCore
import SwiftData
import SwiftUI
import Testing

/// Roles to measure with; nil (every ordinary test run) skips the measurement.
private let measuredRoles = ProcessInfo.processInfo.environment["AZPIM_MEASURE"].flatMap { Int($0) }

/// Not a check: how long the menu bar panel takes to open, on a store on disk with fictional roles (issue #104).
/// Estimates: the main thread's work until the panel is laid out and drawn, not what the screen shows.
/// Skipped unless asked for with a number of roles. « cold », the first opening after a launch, needs one run per value.
/// Optimized as the released app:
/// `TEST_RUNNER_AZPIM_MEASURE=100 xcodebuild test -project AzPim.xcodeproj -scheme AzPim -only-testing:AzPimTests/PanelOpeningMeasurement
/// SWIFT_OPTIMIZATION_LEVEL=-O SWIFT_COMPILATION_MODE=wholemodule`
@MainActor
@Suite(.serialized, .enabled(if: measuredRoles != nil))
struct PanelOpeningMeasurement {
    private static let runs = 7
    /// Never the user's preferences (a collapsed group would hide rows): the panel's defaults.
    private static let suiteName = "fr.vincentlauriat.azpim.measure"

    @Test func opening() async throws {
        let roles = try #require(measuredRoles)
        let defaults = try #require(UserDefaults(suiteName: Self.suiteName))
        defaults.removePersistentDomain(forName: Self.suiteName)
        defer { defaults.removePersistentDomain(forName: Self.suiteName) }
        let folder = FileManager.default.temporaryDirectory.appending(path: "azpim-measure-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "measure.store")
        try Self.fill(url, roles: roles)
        var first: [Time] = [], again: [Time] = [], tick: [Time] = []
        // The first pass also loads fonts and symbols (« cold »): reported apart.
        for _ in 0...Self.runs {
            let panel = try Panel(url: url, defaults: defaults)
            first.append(await panel.open())
            again.append(await panel.reopen())
            tick.append(await panel.tick())
            #expect(panel.height > 300)   // the rows are really there
            panel.close()
        }
        print("MEASURE \(roles) roles: cold \(Self.text([first[0]])), new panel \(Self.text(first.dropFirst())), "
              + "again \(Self.text(again.dropFirst())), clock tick \(Self.text(tick.dropFirst()))")
    }

    /// Milliseconds: on the clock, and of the main thread's processor (hardly changed by a busy Mac).
    private struct Time {
        let wall: Double, processor: Double
    }

    /// Medians.
    private static func text(_ times: some Collection<Time>) -> String {
        let median = { (values: [Double]) in values.sorted()[values.count / 2] }
        return String(format: "%.0f ms (processor %.0f)", median(times.map(\.wall)), median(times.map(\.processor)))
    }

    private static func fill(_ url: URL, roles: Int) throws {
        let container = try AzPimStore.makeContainer(url: url)   // held: its context stops the app without it
        let context = container.mainContext
        let account = Account(mode: .msal, upn: "user@test", objectId: "oid-1", tenantId: "tenant-1", sortOrder: 0)
        account.directoryAccess = .enabled
        account.lastRefreshAt = .now
        context.insert(account)
        for index in 0..<roles {
            let source = RoleSource.allCases[index % RoleSource.allCases.count]
            context.insert(EligibleRole(id: "\(account.id.uuidString)|e\(index)", account: account, source: source,
                                        roleDefinitionId: "rd-\(index)", roleName: "Fictional role \(index)",
                                        scope: "/scope/\(index)", scopeName: "Scope \(index)", scopeType: "subscription"))
        }
        try context.save()
        withExtendedLifetime(container) {}
    }

    /// The panel in a window off the screen, as `MenuBarExtra` hosts it: kept alive between two openings.
    @MainActor
    private final class Panel {
        private let defaults: UserDefaults
        private let container: ModelContainer
        private let accounts: AccountService
        private let store: RoleStore
        private var window: NSWindow?

        init(url: URL, defaults: UserDefaults) throws {
            self.defaults = defaults
            container = try AzPimStore.makeContainer(url: url)
            accounts = AccountService(context: container.mainContext)
            store = RoleStore(context: container.mainContext, accounts: accounts,
                              notifications: NotificationScheduler(center: FakeNotificationCenter()))
            store.snapshotFrozen = true   // never refreshes
            store.durationMemory = .inMemory()
            store.ticketMemory = .inMemory()
            store.extendJournal = .inMemory()
            store.loadTimes = .inMemory()
            store.descriptions = RoleDescriptions(url: nil)
        }

        var height: CGFloat { window?.contentView?.fittingSize.height ?? 0 }

        func open() async -> Time {
            await time {
                let root = MenuBarPanel().environment(accounts).environment(store).modelContainer(container)
                    .defaultAppStorage(defaults).environment(\.controlActiveState, .key)
                let window = NSWindow(contentRect: NSRect(x: -20_000, y: -20_000, width: Theme.panelWidth, height: 640),
                                      styleMask: [.borderless], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.contentView = NSHostingView(rootView: root)
                self.window = window
                await show()
            }
        }

        func reopen() async -> Time {
            window?.orderOut(nil)
            try? await Task.sleep(for: .milliseconds(50))
            return await time { await show() }
        }

        /// One tick of the countdown clock while the panel is open.
        func tick() async -> Time {
            try? await Task.sleep(for: .milliseconds(50))
            let before = store.now
            let elapsed = await time {
                store.start()
                for _ in 0..<100 where store.now == before { await Task.yield() }
                await draw()
            }
            store.stop()
            #expect(store.now > before)   // the clock did tick
            return elapsed
        }

        func close() {
            window?.close()
            window = nil
        }

        /// An off-screen window never becomes key: tells the panel it did, which is what each opening does.
        private func show() async {
            window?.orderFrontRegardless()
            NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
            await draw()
        }

        /// Two passes: the panel measures its content, then takes its height.
        private func draw() async {
            for _ in 0..<2 {
                await Task.yield()
                window?.contentView?.layoutSubtreeIfNeeded()
                window?.displayIfNeeded()
                CATransaction.flush()
            }
        }

        private func time(_ work: () async -> Void) async -> Time {
            let start = ContinuousClock.now, processor = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            await work()
            return Time(wall: (ContinuousClock.now - start) / .milliseconds(1),
                        processor: Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - processor) / 1_000_000)
        }
    }
}
