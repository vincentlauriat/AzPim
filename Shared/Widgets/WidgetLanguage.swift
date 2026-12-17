import SwiftUI

/// The language picked in the app's Settings, as the app wrote it to the App Group defaults (`AppLanguageChoice.sharedKey`,
/// `en` or `fr`; absent for System). The widget extension does not link AzPimCore, hence the duplicated literals. Views that
/// show text apply it with `.appLanguage()`: their strings, dates and numbers follow the pick instead of the system.
enum WidgetLanguage {
    static var locale: Locale? {
        UserDefaults(suiteName: "group.fr.vincentlauriat.azpim")?.string(forKey: "appLanguage").map(Locale.init(identifier:))
    }
}

extension View {
    @ViewBuilder func appLanguage() -> some View {
        if let locale = WidgetLanguage.locale { environment(\.locale, locale) } else { self }
    }
}
