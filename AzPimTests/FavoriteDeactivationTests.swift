@testable import AzPim
import AzPimCore
import Foundation
import SwiftData
import Testing

/// « Deactivate activation group » (`RoleStore+FavoriteDeactivation`): which activations of an activation group it ends, the rules
/// of a row's Deactivate (5 minutes, offline), the summary, and the Shortcuts action's confirmation.
@MainActor
struct FavoriteDeactivationTests {
    let harness: Harness
    let account: Account
    let arm: FakeSource
    let owner = Fixture.eligibility("e1", role: "Owner")
    let reader = Fixture.eligibility("e2", role: "Reader")
    let contributor = Fixture.eligibility("e3", role: "Contributor")
    let auditor = Fixture.eligibility("e4", role: "Auditor")

    init() async throws {
        harness = try Harness()
        let (account, sources) = harness.addAccount()
        self.account = account
        arm = sources[0]
        await arm.set(eligible: [owner, reader, contributor, auditor])
    }

    private func id(_ eligibility: String) -> String { "\(account.id.uuidString)|\(eligibility)" }

    /// A group of Owner, Reader, Contributor (permanent only) and Auditor (not active); Global, outside the group, is
    /// active too.
    private func group() -> Favorite {
        let favorite = Favorite(name: "Morning", items: ["e1", "e2", "e3", "e4"].map {
            FavoriteItem(eligibleRoleId: id($0), duration: "PT1H")
        })
        harness.context.insert(favorite)
        return favorite
    }

    private func activate(readerAge: TimeInterval = 3600) async {
        let outside = Fixture.eligibility("e5", role: "Global")
        let permanent = RemoteAssignment(id: "p3", source: .azureResource, roleDefinitionId: contributor.roleDefinitionId,
                                         roleName: "Contributor", scope: contributor.scope, scopeName: contributor.scopeName,
                                         type: .assigned, startAt: .now.addingTimeInterval(-86_400), endAt: nil,
                                         linkedEligibilityId: nil)
        await arm.set(eligible: [owner, reader, contributor, auditor, outside], assignments: [
            Fixture.activation(owner, instance: "i1"),
            Fixture.activation(reader, instance: "i2", start: .now.addingTimeInterval(-readerAge)),
            permanent,
            Fixture.activation(outside, instance: "i5")
        ])
        await harness.refresh()
    }

    /// Only the group's timed activations: not a permanent assignment, not a role outside the group, not one inactive.
    @Test func selectsTheGroupsActivationsOnly() async throws {
        await activate()
        let selection = harness.store.favoriteDeactivation(group())
        #expect(Set(selection.deactivatable.map(\.name)) == ["Owner", "Reader"])
        #expect(selection.tooRecent.isEmpty)
        #expect(Set(selection.deactivatable.map(\.roleId)) == [id("e1"), id("e2")])
        #expect(selection.inProgress.isEmpty)
    }

    /// A role activated less than 5 minutes ago is listed apart, never sent, and the summary says why.
    @Test func aRecentActivationIsSkipped() async throws {
        await activate(readerAge: 60)
        let favorite = group()
        let selection = harness.store.favoriteDeactivation(favorite)
        #expect(selection.deactivatable.map(\.name) == ["Owner"])
        #expect(selection.tooRecent.map(\.name) == ["Reader"])
        #expect(RoleStore.favoriteDeactivationMessage(selection).contains("Reader"))

        let text = await harness.store.deactivateFavorite(favorite, confirmed: selection)
        #expect(await arm.deactivateCount == 1)
        #expect(text == IntentSummary.deactivated([.init(name: "Owner"), .init(
            name: "Reader", error: String(localized: "Can't deactivate within 5 minutes of activation"))]))
        #expect(harness.store.favoriteToast?.favoriteId == favorite.id)
        #expect(harness.store.favoriteToast?.text == text)
    }

    /// Deactivates the group's activations, one request each, then the other activation is still there.
    @Test func deactivatesAndSumsUp() async throws {
        await activate()
        let favorite = group()
        let text = await harness.store.deactivateFavorite(favorite, confirmed: harness.store.favoriteDeactivation(favorite))
        #expect(text == IntentSummary.deactivated([.init(name: "Owner"), .init(name: "Reader")]))
        #expect(await arm.deactivateCount == 2)
        #expect(harness.store.intentRoles().filter(\.active).map(\.name) == ["Global"])
        #expect(harness.store.favoriteDeactivation(favorite).isEmpty)
        #expect(harness.store.runningFavorites.isEmpty)
        #expect(await harness.store.deactivateFavorite(favorite, confirmed: harness.store.favoriteDeactivation(favorite))
                == "No role of this activation group is active.")
        #expect(await arm.deactivateCount == 2)
    }

    /// The run sends exactly what the question showed: a role listed as skipped (activated just under 5 minutes before
    /// the question) is not sent, even once it has passed 5 minutes when Deactivate is tapped.
    @Test func aSkippedRoleStaysSkipped() async throws {
        await activate(readerAge: 330)
        let favorite = group()
        let shown = harness.store.favoriteDeactivation(favorite, now: .now.addingTimeInterval(-60))
        #expect(shown.tooRecent.map(\.name) == ["Reader"])
        #expect(harness.store.favoriteDeactivation(favorite).tooRecent.isEmpty)   // past 5 minutes now
        let text = await harness.store.deactivateFavorite(favorite, confirmed: shown)
        #expect(await arm.deactivateCount == 1)
        #expect(text == IntentSummary.deactivated([.init(name: "Owner"), .init(
            name: "Reader", error: String(localized: "Can't deactivate within 5 minutes of activation"))]))
    }

    /// A row with another request in flight (an extension) is listed as in progress, counted, and not sent.
    @Test func aBusyRoleIsListedNotSent() async throws {
        await activate()
        let favorite = group()
        harness.store.extending.insert(id("e2"))
        let selection = harness.store.favoriteDeactivation(favorite)
        #expect(selection.inProgress.map(\.name) == ["Reader"])
        #expect(RoleStore.favoriteDeactivationMessage(selection).contains(String(localized: "In progress:")))
        let text = await harness.store.deactivateFavorite(favorite, confirmed: selection)
        harness.store.extending.remove(id("e2"))
        #expect(await arm.deactivateCount == 1)
        #expect(text == IntentSummary.deactivated([.init(name: "Owner"),
                                                   .init(name: "Reader", error: String(localized: "in progress"))]))
    }

    /// The Shortcuts action refuses, before asking, while the group runs.
    @Test func theIntentRefusesWhileRunning() async throws {
        await activate()
        let favorite = group()
        harness.store.runningFavorites.insert(favorite.id)
        var asked = false
        await #expect(throws: RoleStore.IntentFailure.self) {
            try await harness.store.intentDeactivateFavorite(id: favorite.id, confirm: { _ in asked = true; return true })
        }
        #expect(!asked)
        #expect(await arm.deactivateCount == 0)
    }

    /// Azure's error lands in the summary, by role.
    @Test func aFailureIsListed() async throws {
        await activate()
        await arm.set(deactivate: .failure(PIMError.http(status: 400, code: nil, message: "Boom")))
        let favorite = group()
        var selection = harness.store.favoriteDeactivation(favorite)
        selection.deactivatable.removeAll { $0.name != "Owner" }
        let text = await harness.store.deactivateFavorite(favorite, confirmed: selection)
        #expect(await arm.deactivateCount == 1)
        #expect(text.hasPrefix(IntentSummary.deactivated([.init(name: "Owner", error: "x")]).components(separatedBy: " — ")[0]))
        #expect(text.contains("Owner: ") && text.contains("Boom"))
    }

    /// A shortcut stopped during the first request: the roles after it are not sent, and said so.
    @Test func nothingMoreIsSentOnceCancelled() async throws {
        await activate()
        let store = harness.store, favorite = group()
        let selection = store.favoriteDeactivation(favorite)
        await arm.set(deactivate: .success(RequestOutcome(requestId: "d", status: .sent)), removes: false)
        await arm.set(requestStatus: .success(.sent))
        // Cancels the task it runs in, from inside the first request.
        var stop: (@MainActor () -> Void)?
        let cancel: @MainActor () -> Void = { stop?() }
        await arm.set(duringDeactivate: { await cancel() })
        let run = Task { await store.deactivateFavorite(favorite, confirmed: selection) }
        stop = { run.cancel() }   // before `run` starts: both are on the main actor
        let text = await run.value
        #expect(await arm.deactivateCount == 1)
        #expect(text.contains(String(localized: "not sent")))
        #expect(store.refreshErrors[account.id]?.isEmpty != false)   // the refresh at the end is not cancelled
        #expect(store.runningFavorites.isEmpty && store.inFlight.isEmpty)
    }

    /// Azure only accepts the requests: the second one is sent while the first is still being checked.
    @Test func theChecksRunTogether() async throws {
        await activate()
        await arm.set(deactivate: .success(RequestOutcome(requestId: "d", status: .sent)), removes: false)
        await arm.set(requestStatus: .success(.sent))
        let arm = arm
        var sentAtFirstCheck: Int?
        harness.duringSleep = {
            guard sentAtFirstCheck == nil else { return }
            for _ in 0..<500 where await arm.deactivateCount < 2 { await Task.yield() }
            if sentAtFirstCheck == nil { sentAtFirstCheck = await arm.deactivateCount }
        }
        let favorite = group()
        let text = await harness.store.deactivateFavorite(favorite, confirmed: harness.store.favoriteDeactivation(favorite))
        #expect(sentAtFirstCheck == 2)
        #expect(await arm.deactivateCount == 2)
        #expect(text.contains("Owner: ") && text.contains("Reader: "))   // neither is reported as done
        #expect(harness.store.inFlight.isEmpty)
    }

    /// The Shortcuts action lists the roles first; declined, nothing is sent. A group with no active role asks nothing.
    @Test func theIntentConfirmsFirst() async throws {
        await activate()
        let favorite = group()
        var shown = ""
        await #expect(throws: RoleStore.intentCancelled) {
            try await harness.store.intentDeactivateFavorite(id: favorite.id, confirm: { shown = $0; return false })
        }
        #expect(shown.contains("Owner") && shown.contains("Reader") && !shown.contains("Global"))
        #expect(!shown.contains("Contributor"))
        #expect(await arm.deactivateCount == 0)

        let text = try await harness.store.intentDeactivateFavorite(id: favorite.id, confirm: { _ in true })
        #expect(text == IntentSummary.deactivated([.init(name: "Owner"), .init(name: "Reader")]))
        var asked = false
        let none = try await harness.store.intentDeactivateFavorite(id: favorite.id, confirm: { _ in asked = true; return true })
        #expect(none == "No role of this activation group is active.")
        #expect(!asked)
        await #expect(throws: RoleStore.IntentFailure.self) {
            try await harness.store.intentDeactivateFavorite(id: UUID(), confirm: { _ in true })
        }
    }
}
