@testable import AzPim
import AzPimCore
import Foundation
import SwiftData
import Testing

/// Refreshes asked while one runs, and accounts removed meanwhile.
@MainActor
struct RefreshQueueTests {
    /// Several requests during the end of a pass (reminders): one more pass, as the user's when one of them was.
    @Test func requestsDuringThePlanningGetOnePass() async throws {
        let harness = try Harness()
        let (_, sources) = harness.addAccount()
        await sources[0].set(eligible: [Fixture.eligibility("e1")])
        await sources[0].set(policy: .failure(URLError(.badServerResponse)))
        let store = harness.store
        store.historyVisible = true   // counts the passes: one listing each
        harness.center.duringPending = {
            await harness.refresh()
            await TokenInteraction.$isBackground.withValue(false) { await store.refresh() }   // asked by the user
            await harness.refresh()
            // Read again by the extra pass only if the user's intent survives the two timers.
            await sources[0].set(eligible: [Fixture.eligibility("e1"), Fixture.eligibility("e2")])
        }
        await harness.refresh()
        #expect(await sources[0].pendingCount == 2)
        #expect(await sources[0].policyReadsInBackground == [true, false])
        #expect(!store.isRefreshing)
    }

    /// Removed while its policies are read: nothing of it comes back.
    @Test func anAccountRemovedDuringAPolicyReadStaysRemoved() async throws {
        let harness = try Harness()
        let (account, sources) = harness.addAccount()
        let id = account.id
        await sources[0].set(eligible: [Fixture.eligibility("e1"), Fixture.eligibility("e2")])
        harness.store.historyVisible = true
        let context = harness.context
        let container = harness.container
        await sources[0].set(duringPolicy: {
            await MainActor.run {
                let context = container.mainContext
                for account in (try? context.fetch(FetchDescriptor<Account>())) ?? [] { context.delete(account) }
                try? context.save()
            }
        })
        await harness.refresh()
        #expect(try context.fetchCount(FetchDescriptor<Account>()) == 0)
        #expect(try context.fetchCount(FetchDescriptor<EligibleRole>()) == 0)
        #expect(harness.store.pending[id] == nil)
        await harness.refresh()
        #expect(harness.store.refreshErrors[id] == nil)
    }
}
