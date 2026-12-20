@testable import AzPim
import AzPimCore
import Foundation
import SwiftData
import Testing

/// iCloud key-value storage between two devices: each has its copy, and `exchange` delivers what the other wrote.
@MainActor
private final class DeviceStore: FavoriteSyncStore {
    var values: [String: Data] = [:]
    var outbox: [(key: String, data: Data?)] = []
    var handler: (@MainActor @Sendable (FavoriteSyncChange) -> Void)?
    var identity: Data?
    var keys: [String] { Array(values.keys) }

    func data(forKey key: String) -> Data? { values[key] }
    func set(_ data: Data, forKey key: String) { write(data, key) }
    func removeObject(forKey key: String) { write(nil, key) }
    func synchronize() -> Bool { true }
    func startObserving(_ handler: @escaping @MainActor @Sendable (FavoriteSyncChange) -> Void) { self.handler = handler }
    func stopObserving() { handler = nil }

    private func write(_ data: Data?, _ key: String) {
        values[key] = data
        outbox.append((key, data))
    }
}

/// The same activation group changed on the Mac and the iPhone before iCloud delivered anything: both end up with the
/// same groups, whichever device hears first, and nothing keeps going back and forth.
@MainActor
struct SyncConflictTests {
    @MainActor
    private struct Device {
        let harness: Harness
        let cloud = DeviceStore()
        let defaults: UserDefaults
        var store: RoleStore { harness.store }

        func groups() throws -> [Favorite] { try harness.context.fetch(FetchDescriptor<Favorite>(sortBy: [SortDescriptor(\.name)])) }
        /// Name and duration of each group's roles, as this device would send them.
        func content() throws -> [String: [String]] {
            Dictionary(uniqueKeysWithValues: try groups().map { group in
                (group.name, group.items.map { "\($0.eligibleRoleId.hasSuffix("|e1") ? "e1" : "e2") \($0.duration)" }.sorted())
            })
        }
    }

    private let mac: Device
    private let phone: Device

    init() async throws {
        mac = try await Self.device()
        phone = try await Self.device()
        mac.store.startFavoriteSync(store: mac.cloud, defaults: mac.defaults)
        phone.store.startFavoriteSync(store: phone.cloud, defaults: phone.defaults)
    }

    /// The same person on each device: same roles, but other local account ids.
    private static func device() async throws -> Device {
        let harness = try Harness()
        let (_, sources) = harness.addAccount()
        await sources[0].set(eligible: [Fixture.eligibility("e1"), Fixture.eligibility("e2", role: "Reader")])
        await harness.refresh()
        let suite = "SyncConflictTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        return Device(harness: harness, defaults: defaults)
    }

    /// Delivers until both are quiet. False when they never are.
    private func settle(phoneFirst: Bool = false) -> Bool {
        for _ in 0..<10 {
            let fromMac = mac.cloud.outbox, fromPhone = phone.cloud.outbox
            if fromMac.isEmpty, fromPhone.isEmpty { return true }
            mac.cloud.outbox = []
            phone.cloud.outbox = []
            for (key, data) in fromMac { phone.cloud.values[key] = data }
            for (key, data) in fromPhone { mac.cloud.values[key] = data }
            for device in phoneFirst ? [phone, mac] : [mac, phone] { device.cloud.handler?(FavoriteSyncChange(reason: .server)) }
        }
        return false
    }

    private func role(_ id: String, on device: Device) throws -> EligibleRole {
        try #require(try device.harness.context.fetch(FetchDescriptor<EligibleRole>()).first { $0.remoteId == id })
    }

    /// A group with role e1, known to both devices.
    private func sharedGroup() throws -> (mac: Favorite, phone: Favorite) {
        let made = mac.store.newFavorite(with: try role("e1", on: mac), among: [])
        #expect(settle())
        return (made, try #require(try phone.groups().first { $0.id == made.id }))
    }

    @Test(arguments: [false, true])
    func theLaterEditWinsOnBothDevices(phoneFirst: Bool) async throws {
        let (onMac, onPhone) = try sharedGroup()
        mac.store.setDuration(minutes: 30, roleId: try role("e1", on: mac).id, in: onMac)
        try await Task.sleep(for: .milliseconds(5))   // the dates are compared to the millisecond
        phone.store.add(try role("e2", on: phone), to: onPhone)

        #expect(settle(phoneFirst: phoneFirst))
        #expect(try mac.content() == phone.content())
        #expect(try mac.groups().map(\.items.count) == [2])
        // Each device runs its own role rows.
        #expect(try mac.groups()[0].items.allSatisfy { mac.store.eligibleRole(id: $0.eligibleRoleId) != nil })
    }

    @Test(arguments: [false, true])
    func anEditAfterADeletionElsewhereBringsTheGroupBack(editLast: Bool) async throws {
        let (onMac, onPhone) = try sharedGroup()
        let edit = { phone.store.setDuration(minutes: 45, roleId: try role("e1", on: phone).id, in: onPhone) }
        if !editLast { try edit(); try await Task.sleep(for: .milliseconds(5)) }
        mac.store.delete(onMac)
        if editLast { try await Task.sleep(for: .milliseconds(5)); try edit() }

        #expect(settle())
        #expect(try mac.content() == phone.content())
        #expect(try mac.groups().count == (editLast ? 1 : 0))
    }

    /// Sync off on the iPhone, changes on both sides, then on again.
    @Test func changesMadeWhileSyncIsOffMeetWhenItIsBack() async throws {
        let (onMac, onPhone) = try sharedGroup()
        let sync = try #require(phone.store.favoriteSync)
        sync.setEnabled(false)
        phone.store.setDuration(minutes: 30, roleId: try role("e1", on: phone).id, in: onPhone)
        let alone = phone.store.newFavorite(with: try role("e2", on: phone), among: [onPhone])
        #expect(phone.cloud.outbox.isEmpty)
        try await Task.sleep(for: .milliseconds(5))
        mac.store.setDuration(minutes: 90, roleId: try role("e1", on: mac).id, in: onMac)
        #expect(settle())
        #expect(onPhone.items.first?.duration == "PT30M")   // nothing arrives while off

        sync.setEnabled(true)
        #expect(settle())
        #expect(try mac.content() == phone.content())
        #expect(try mac.groups().contains { $0.id == alone.id })
        #expect(onPhone.items.first?.duration == "PT1H30M")
    }
}
