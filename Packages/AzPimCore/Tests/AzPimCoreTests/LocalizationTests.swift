import Foundation
@testable import AzPimCore
import Testing

let english = Locale(identifier: "en_US")
let french = Locale(identifier: "fr_FR")

/// Formatter output with ordinary spaces: the system may put a no-break or narrow no-break space between a number and
/// its unit, depending on the OS version.
func plain(_ text: String) -> String {
    text.replacingOccurrences(of: "\u{00A0}", with: " ").replacingOccurrences(of: "\u{202F}", with: " ")
}

/// French and English strings of the core (its `.strings` / `.stringsdict`), with an explicit locale.
struct LocalizationTests {
    @Test func heroSummaryPlurals() {
        #expect(HeroSummary(activeCount: 0, nextExpiry: nil, pendingCount: 0, locale: french).line == "0 actif")
        #expect(HeroSummary(activeCount: 1, nextExpiry: "42 min", pendingCount: 0, locale: french).line
                == "1 actif · prochaine expiration dans 42 min")
        #expect(HeroSummary(activeCount: 4, nextExpiry: nil, pendingCount: 2, locale: french).line
                == "4 actifs · 2 en attente")
        #expect(HeroSummary(activeCount: 1, nextExpiry: "42m", pendingCount: 1, locale: english).line
                == "1 active · next expiry in 42m · 1 pending")
    }

    /// A synced activation group received without a name gets this one, in the app's language.
    @MainActor @Test func unnamedActivationGroup() {
        #expect(L10n.string("Activation group", locale: french) == "Groupe d’activation")
        #expect(L10n.string("Activation group", locale: english) == "Activation group")
        let name = FavoriteSyncEngine.name("  ", taken: [])
        #expect(name == L10n.string("Activation group", locale: nil))
    }

    @Test func spokenPendingPlurals() {
        #expect(MenuBarBadge(activeCount: 0, pendingCount: 1).spokenPending(locale: french) == "1 demande en attente d’approbation")
        #expect(MenuBarBadge(activeCount: 0, pendingCount: 3).spokenPending(locale: french) == "3 demandes en attente d’approbation")
        #expect(MenuBarBadge(activeCount: 0, pendingCount: 1).spokenPending(locale: english) == "1 request waiting for approval")
    }

    @Test func requestDecisionInFrench() {
        let text = RequestDecision.notification(status: .denied, roleName: "Owner", scopeName: "rg", locale: french)
        #expect(text?.title == "Demande refusée\u{00A0}: Owner")
        #expect(text?.body == "rg — l’approbateur a refusé la demande.")
    }

    @Test func durationLabels() {
        #expect(plain(ISODuration.label(5_400, locale: french)) == "1 h 30 min")
        #expect(plain(ISODuration.label(7_200, locale: french)) == "2 h")
        #expect(plain(ISODuration.label(2_700, locale: french)) == "45 min")
        #expect(plain(ISODuration.label(5_400, locale: english)) == "1 hr 30 min")
        #expect(plain(ActivationBlock.durationTooLong(maxMinutes: 480).message(locale: french))
                == "La stratégie autorise 8 h au maximum.")
        #expect(plain(ErrorKind.throttled(retryAfter: nil).message(locale: french))
                == "Microsoft limite les requêtes — réessayez dans 30 s.")
        #expect(plain(ErrorKind.throttled(retryAfter: 90).message(locale: english))
                == "Microsoft is throttling requests — try again in 1 min 30 sec.")
    }

    @Test func favoriteSummaryInFrench() {
        let summary = FavoriteRun.summary([.init(roleName: "Reader", status: .provisioned),
                                           .init(roleName: "Owner", status: .sent),
                                           .init(roleName: "Contributor", status: nil)], locale: french)
        #expect(summary == "Activés\u{00A0}: 1 sur 3, 1 envoyée, pas encore confirmée — Contributor\u{00A0}: échec")
    }

    @Test func positionalArgumentsKeepTheirOrder() {
        #expect(Validation.Failure.outOfRange("refreshIntervalMinutes", 1...30).userMessage(locale: french)
                == "Intervalle d’actualisation\u{00A0}: entre 1 et 30")
        #expect(Validation.Failure.tooLong("name", max: 40).userMessage(locale: english) == "Name is limited to 40 characters")
    }

    /// A key the tables miss falls back to English silently: every sentence must read differently in French.
    @Test func everyMessageIsTranslated() {
        let blocks: [ActivationBlock] = [.inProgress, .pending, .offline, .durationTooLong(maxMinutes: 90), .durationTooShort,
                                         .justificationRequired, .justificationTooLong, .ticketSystemRequired,
                                         .ticketSystemTooLong, .ticketRequired, .ticketTooLong]
        let errors: [ErrorKind] = [.offline, .timedOut, .throttled(retryAfter: 10), .cliNotFound, .cliExpired(command: "az login"),
                                   .cliStepUp(command: "az login"), .interactionRequired, .consentRequired, .forbidden("x")]
        let failures: [Validation.Failure] = [.empty("name"), .empty("justification"), .empty("ticket"), .empty("ticketSystem"),
                                              .empty("duration"), .tooLong("justification", max: 500), .outOfRange("duration", 5...60),
                                              .invalidFormat("clientId"), .invalidFormat("azCLIPath"), .duplicate("name"),
                                              .duplicate("ticket"), .exceedsPolicy(max: 3_600)]
        var pairs = blocks.map { ($0.message(locale: english), $0.message(locale: french)) }
        pairs += errors.map { ($0.message(locale: english), $0.message(locale: french)) }
        pairs += failures.map { ($0.userMessage(locale: english), $0.userMessage(locale: french)) }
        for status in [RequestStatus.provisioned, .denied, .failed, .canceled] {
            let inEnglish = RequestDecision.notification(status: status, roleName: "R", scopeName: "S", locale: english)
            let inFrench = RequestDecision.notification(status: status, roleName: "R", scopeName: "S", locale: french)
            pairs += [(inEnglish?.title ?? "", inFrench?.title ?? ""), (inEnglish?.body ?? "", inFrench?.body ?? "")]
        }
        pairs.append((PaletteCommand.alreadyActiveHint(locale: english), PaletteCommand.alreadyActiveHint(locale: french)))
        for (source, translated) in pairs {
            #expect(!translated.isEmpty && source != translated, "not translated: \(source)")
        }
    }

    @Test func extendPlanReasonsInFrench() {
        let plan = ExtendPlan.decide(policy: RolePolicy(requiresMFA: true), lastJustification: "x", lastDuration: nil,
                                     activeSince: .distantPast, locale: french)
        #expect(plan == .blocked("Ce rôle exige la MFA\u{00A0}: ouvrez le panneau pour l’activer à nouveau."))
    }

    /// A language the core has no table for reads English, not whatever `Bundle.module` would pick for the system.
    @Test func unsupportedLanguageFallsBackToEnglish() {
        let german = Locale(identifier: "de_DE")
        #expect(L10n.bundle(for: german).bundlePath.hasSuffix("en.lproj"))
        #expect(HeroSummary(activeCount: 2, nextExpiry: nil, pendingCount: 1, locale: german).line == "2 active · 1 pending")
        #expect(MenuBarBadge(activeCount: 0, pendingCount: 1).spokenPending(locale: german) == "1 request waiting for approval")
    }
}

struct AppLanguageChoiceTests {
    /// A throwaway defaults domain: an absolute-path suite name keeps its plist in a temporary directory instead of
    /// ~/Library/Preferences, and the directory goes at the end of the test.
    private func withDefaults(_ body: (UserDefaults, String) -> Void) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AppLanguageChoiceTests-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let name = directory.appendingPathComponent("defaults").path
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        body(defaults, name)
    }

    @Test func frenchAndEnglishSetAppleLanguagesInTheAppDomain() {
        withDefaults { defaults, name in
            AppLanguageChoice.french.apply(to: defaults)
            #expect(defaults.stringArray(forKey: "AppleLanguages") == ["fr"])
            #expect(AppLanguageChoice.stored(in: defaults, domain: name) == .french)
            AppLanguageChoice.english.apply(to: defaults)
            #expect(defaults.stringArray(forKey: "AppleLanguages") == ["en"])
            #expect(AppLanguageChoice.stored(in: defaults, domain: name) == .english)
        }
    }

    @Test func systemRemovesTheKeyAndIsTheDefault() {
        withDefaults { defaults, name in
            #expect(AppLanguageChoice.stored(in: defaults, domain: name) == .system)
            AppLanguageChoice.system.apply(to: defaults)   // System when already System: nothing to remove, still fine
            #expect(AppLanguageChoice.stored(in: defaults, domain: name) == .system)
            AppLanguageChoice.french.apply(to: defaults)
            AppLanguageChoice.system.apply(to: defaults)
            #expect(defaults.persistentDomain(forName: name)?["AppleLanguages"] == nil)
            #expect(AppLanguageChoice.stored(in: defaults, domain: name) == .system)
        }
    }

    @Test func theOSPerAppSettingIsRead() {
        withDefaults { defaults, name in
            defaults.set(["fr-FR"], forKey: "AppleLanguages")
            #expect(AppLanguageChoice.stored(in: defaults, domain: name) == .french)
            defaults.set(["en-GB", "fr-FR"], forKey: "AppleLanguages")
            #expect(AppLanguageChoice.stored(in: defaults, domain: name) == .english)
            defaults.set(["de-DE"], forKey: "AppleLanguages")
            #expect(AppLanguageChoice.stored(in: defaults, domain: name) == .system)
        }
    }

    @Test func relaunchIsNeededOnlyWhenWhatTheAppWouldShowDiffersFromWhatItShows() {
        withDefaults { defaults, name in
            func needs(_ running: AppLanguageChoice, _ system: AppLanguageChoice) -> Bool {
                AppLanguageChoice.needsRelaunch(defaults: defaults, domain: name, running: running, systemResolved: system)
            }
            #expect(!needs(.english, .english))
            #expect(needs(.english, .french))
            AppLanguageChoice.french.apply(to: defaults)
            #expect(needs(.english, .english))
            #expect(!needs(.french, .english))
            AppLanguageChoice.system.apply(to: defaults)
            #expect(needs(.french, .english))
        }
    }

    @Test func systemPicksFrenchOnlyWhenTheSystemPrefersIt() {
        #expect(AppLanguageChoice.resolve(systemLanguages: ["fr-FR", "en-FR"]) == .french)
        #expect(AppLanguageChoice.resolve(systemLanguages: ["de-DE", "fr-FR"]) == .french)
        #expect(AppLanguageChoice.resolve(systemLanguages: ["en-US", "fr-FR"]) == .english)
        #expect(AppLanguageChoice.resolve(systemLanguages: ["de-DE"]) == .english)
    }

    @Test func sharingTheRunningLanguageReportsAChangeOnce() {
        withDefaults { shared, _ in
            #expect(AppLanguageChoice.shareRunningLanguage(to: shared))
            #expect(shared.string(forKey: AppLanguageChoice.sharedKey) == AppLanguageChoice.running.rawValue)
            #expect(!AppLanguageChoice.shareRunningLanguage(to: shared))
        }
    }
}
