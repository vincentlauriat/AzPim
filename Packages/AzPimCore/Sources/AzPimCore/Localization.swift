import Foundation

/// The language the app shows (its main bundle's pick among its localizations: en, fr), with the user's region.
/// Formatters use it, so a Mac in an unsupported language never mixes English sentences with units in its own language.
public enum AppLanguage {
    public static var locale: Locale {
        let language = Bundle.main.preferredLocalizations.first ?? "en"
        var components = Locale.Components(locale: .current)
        components.languageComponents = Locale.Language.Components(identifier: language)
        return Locale(components: components)
    }
}

/// Strings of the core, from its own tables (`Resources/{en,fr}.lproj`; SwiftPM 6.1 does not compile a String Catalog).
/// `locale` nil: the app's language (`AppLanguage`). An explicit locale (tests) picks that language's table and formats
/// numbers and plurals with it.
enum L10n {
    static func string(_ value: String.LocalizationValue, locale: Locale?) -> String {
        let locale = locale ?? AppLanguage.locale
        return String(localized: value, bundle: bundle(for: locale), locale: locale)
    }

    /// The `.lproj` of the locale's language; English for a language the core does not have.
    static func bundle(for locale: Locale) -> Bundle {
        let code = locale.language.languageCode?.identifier ?? "en"
        for language in [code, "en"] {
            if let path = Bundle.module.path(forResource: language, ofType: "lproj"), let bundle = Bundle(path: path) {
                return bundle
            }
        }
        return .module
    }
}

/// The language the user picked in Settings: the system's (default), English or French. The choice is applied the way
/// Apple's per-app language setting is: the app's own `AppleLanguages` default, which `Bundle.main.preferredLocalizations`
/// honours at the next launch. The widget extension and the Live Activity run in another process: they read the choice
/// from the App Group defaults.
public enum AppLanguageChoice: String, CaseIterable, Identifiable, Sendable {
    case system
    case english = "en"
    case french = "fr"

    public var id: String { rawValue }

    /// The picker's own key (the user's pick, not the system's `AppleLanguages`, which also holds the system's list).
    public static let storageKey = "appLanguageChoice"
    /// The same pick, written for the widget extension to the App Group defaults (value `en` or `fr`; absent for System).
    public static let sharedKey = "appLanguage"
    public static let appGroup = "group.fr.vincentlauriat.azpim"
    private static let appleLanguagesKey = "AppleLanguages"

    /// Each language in its own language; nil for System (localized by the caller).
    public var nativeName: String? {
        switch self {
        case .system: nil
        case .english: "English"
        case .french: "Français"
        }
    }

    /// The pick stored in `defaults`; System when none.
    public static func stored(in defaults: UserDefaults = .standard) -> AppLanguageChoice {
        defaults.string(forKey: storageKey).flatMap(AppLanguageChoice.init(rawValue:)) ?? .system
    }

    /// Stores the pick and applies it: it takes effect at the next launch. `shared` (the App Group defaults) lets the
    /// widgets follow; nil where the App Group is not available (unsigned build).
    public func apply(to defaults: UserDefaults = .standard,
                      shared: UserDefaults? = UserDefaults(suiteName: AppLanguageChoice.appGroup)) {
        switch self {
        case .system:
            defaults.removeObject(forKey: Self.storageKey)
            defaults.removeObject(forKey: Self.appleLanguagesKey)
            shared?.removeObject(forKey: Self.sharedKey)
        case .english, .french:
            defaults.set(rawValue, forKey: Self.storageKey)
            defaults.set([rawValue], forKey: Self.appleLanguagesKey)
            shared?.set(rawValue, forKey: Self.sharedKey)
        }
    }

    /// The language the running app shows (what `Bundle.main` picked at launch: en or fr).
    public static var running: AppLanguageChoice {
        Bundle.main.preferredLocalizations.first.flatMap { AppLanguageChoice(rawValue: String($0.prefix(2))) } ?? .english
    }

    /// The language the system alone would give the app: French when the system's preferred languages pick it among the
    /// app's localizations, else English. Read from the global domain, which the app's own `AppleLanguages` shadows.
    public static var systemResolved: AppLanguageChoice {
        let preferences = CFPreferencesCopyValue("AppleLanguages" as CFString, kCFPreferencesAnyApplication,
                                                 kCFPreferencesCurrentUser, kCFPreferencesAnyHost) as? [String] ?? []
        return resolve(systemLanguages: preferences)
    }

    static func resolve(systemLanguages: [String]) -> AppLanguageChoice {
        let picked = Bundle.preferredLocalizations(from: ["en", "fr"], forPreferences: systemLanguages).first
        return picked == "fr" ? .french : .english
    }

    /// True when the stored pick is not what the running app shows: a relaunch is needed.
    public static func needsRelaunch(defaults: UserDefaults = .standard, running: AppLanguageChoice = .running,
                                     systemResolved: AppLanguageChoice = .systemResolved) -> Bool {
        let stored = stored(in: defaults)
        return (stored == .system ? systemResolved : stored) != running
    }
}
