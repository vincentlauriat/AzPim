#if DEBUG
import AppKit
import AzPimCore
import SwiftUI

extension SnapshotRunner {
    /// Last refresh shown by the renders: today at 09:41, so screenshots do not carry the time they were taken.
    static var frozenRefresh: Date {
        Calendar.current.date(bySettingHour: 9, minute: 41, second: 0, of: .now) ?? .now
    }

    /// Onboarding: the sign-in choice (Microsoft recommended) and the summary after an account was added.
    static func renderOnboarding(env: Env, directory: URL) {
        for scheme in [ColorScheme.dark, .light] {
            let suffix = scheme == .dark ? "dark" : "light"
            for (name, page) in [("signin", OnboardingView(page: 1)), ("summary", OnboardingView(page: 2, added: (9, 3)))] {
                render(page, size: NSSize(width: 520, height: 420), scheme: scheme,
                       to: directory.appending(path: "onboarding-\(name)-\(suffix).png"), env: env)
            }
        }
    }

    /// The group editor with a role this device does not have (its account is signed in on the other device only):
    /// the names that came with it, and why it cannot run here. The item is taken out again after the render.
    static func renderElsewhere(_ favorite: Favorite?, env: Env, scheme: ColorScheme, to url: URL) {
        guard let favorite else { return }
        let saved = favorite.items
        var item = FavoriteItem(eligibleRoleId: "other-device|sched-9", duration: "PT1H")
        item.roleKey = "tenant-b|object-1|entrarole|rd-secreader|/"
        item.roleName = "Security Reader"
        item.scopeName = "Directory"
        item.source = RoleSource.entraRole.rawValue
        favorite.items = saved + [item]
        render(FavoritesView(initialSelection: favorite.id), size: NSSize(width: 900, height: 620), scheme: scheme, to: url, env: env)
        favorite.items = saved
    }
}
#endif
