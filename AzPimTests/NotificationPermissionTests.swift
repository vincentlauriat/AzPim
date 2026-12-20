@testable import AzPim
import Testing
import UserNotifications

/// Settings shows what the expiry reminders need: never asked, allowed, or off (denied, or banners turned off).
struct NotificationPermissionTests {
    @Test func neverAskedOffersToAsk() {
        #expect(NotificationPermission(status: .notDetermined, alerts: .notSupported) == .notAsked)
    }

    @Test func allowedNeedsAlerts() {
        #expect(NotificationPermission(status: .authorized, alerts: .enabled) == .allowed)
        #expect(NotificationPermission(status: .provisional, alerts: .enabled) == .allowed)
        #expect(NotificationPermission(status: .authorized, alerts: .disabled) == .off)
    }

    @Test func deniedIsOff() {
        #expect(NotificationPermission(status: .denied, alerts: .disabled) == .off)
    }
}
