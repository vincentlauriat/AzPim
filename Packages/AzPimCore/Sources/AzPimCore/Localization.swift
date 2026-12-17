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

/// The language the user picked: the system's (default), English or French. The pick is the app's own `AppleLanguages`
/// default in its domain, Apple's per-app language setting: the in-app picker writes it, and so do iOS Settings › AzPim ›
/// Language and macOS System Settings › Language & Region › Applications, so all three always agree.
/// `Bundle.main.preferredLocalizations` honours it at the next launch. The widget extension and the Live Activity run in
/// another process: the iPhone app shares the language it runs in through the App Group defaults.
public enum AppLanguageChoice: String, CaseIterable, Identifiable, Sendable {
    case system
    case english = "en"
    case french = "fr"

    public var id: String { rawValue }

    /// The App Group defaults key read by the widget extension (value `en` or `fr`).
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

    /// The pick in the app's own domain: its first `AppleLanguages` entry (`fr`, `fr-FR`, `en-GB`…); System when none or
    /// another language. Read from the persistent domain: the global `AppleLanguages` (the system's list) is not a pick.
    public static func stored(in defaults: UserDefaults = .standard, domain: String? = Bundle.main.bundleIdentifier) -> AppLanguageChoice {
        guard let domain, let languages = defaults.persistentDomain(forName: domain)?[appleLanguagesKey] as? [String],
              let first = languages.first else { return .system }
        switch first.prefix(2) {
        case "en": return .english
        case "fr": return .french
        default: return .system
        }
    }

    /// Applies the pick: it takes effect at the next launch.
    public func apply(to defaults: UserDefaults = .standard) {
        switch self {
        case .system: defaults.removeObject(forKey: Self.appleLanguagesKey)
        case .english, .french: defaults.set([rawValue], forKey: Self.appleLanguagesKey)
        }
    }

    /// iPhone: shares the language the app runs in with the widgets (not the pick: they switch when the app relaunches,
    /// as it does). True when the value changed, so the caller reloads the widget timelines.
    @discardableResult
    public static func shareRunningLanguage(to shared: UserDefaults? = UserDefaults(suiteName: appGroup)) -> Bool {
        guard let shared else { return false }
        let running = running.rawValue
        guard shared.string(forKey: sharedKey) != running else { return false }
        shared.set(running, forKey: sharedKey)
        return true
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
    public static func needsRelaunch(defaults: UserDefaults = .standard, domain: String? = Bundle.main.bundleIdentifier,
                                     running: AppLanguageChoice = .running,
                                     systemResolved: AppLanguageChoice = .systemResolved) -> Bool {
        let stored = stored(in: defaults, domain: domain)
        return (stored == .system ? systemResolved : stored) != running
    }
}
