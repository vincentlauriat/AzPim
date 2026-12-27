@testable import AzPim
import AzPimCore
import Foundation
import SwiftData
import Testing

/// « Exit demo » drops the demo's services while its clock and refresh loop may still run: a `ModelContext` used after its
/// container is gone stops the app (iPhone 2.1, about 30 s after leaving the demo).
@MainActor
struct StoreLifetimeTests {
    /// A store whose container nobody else holds, as after « Exit demo ».
    private func orphanStore() throws -> RoleStore {
        let container = try AzPimStore.makeContainer(inMemory: true)
        let context = container.mainContext
        let store = RoleStore(context: context, accounts: AccountService(context: context),
                              notifications: NotificationScheduler(center: FakeNotificationCenter()))
        store.durationMemory = .inMemory()
        store.ticketMemory = .inMemory()
        store.extendJournal = .inMemory()
        store.loadTimes = .inMemory()
        store.descriptions = RoleDescriptions(url: nil)
        withExtendedLifetime(container) {}
        return store
    }

    @Test func theStoreKeepsItsContainerAlive() throws {
        let store = try orphanStore()
        #expect(store.activeActivations().isEmpty)   // a fetch: it trapped when the container was gone
        #expect(store.context.container.schema.entities.isEmpty == false)
    }

    @Test func aStoppedStoreIsReleased() async throws {
        weak var released: RoleStore?
        do {
            let store = try orphanStore()
            released = store
            store.start()
            for _ in 0..<20 { await Task.yield() }   // both loops reach their wait (30 s and minutes)
            store.stop()
        }
        for _ in 0..<100 where released != nil { try await Task.sleep(for: .milliseconds(20)) }
        #expect(released == nil)
    }

    @Test func stopEndsTheClockAndTheRefreshLoop() async throws {
        let store = try orphanStore()
        let waits = Counter()
        store.sleep = { _ in
            await waits.add()
            try await Task.sleep(for: .milliseconds(10))
        }
        store.start()
        for _ in 0..<200 where await waits.count < 6 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await waits.count >= 6)   // both loops turn
        store.stop()
        try await Task.sleep(for: .milliseconds(50))
        let stopped = await waits.count
        try await Task.sleep(for: .milliseconds(200))
        #expect(await waits.count == stopped)
    }
}

private actor Counter {
    private(set) var count = 0
    func add() { count += 1 }
}
