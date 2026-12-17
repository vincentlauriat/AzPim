import Foundation

/// What a role does, as the role detail explains it under its details: a curated French text for the common built-in
/// roles, else Microsoft's own description (Graph `roleDefinition.description`, ARM `properties.description`), else for a
/// PIM group its description or a generic sentence about member and owner access.
public struct RoleExplanation: Sendable, Equatable {
    public enum Origin: Sendable, Equatable {
        /// Written for this app (`BuiltInRoles`), in the app's language.
        case curated
        /// Microsoft's description of a built-in role, in the app's language (English).
        case microsoft
        /// Microsoft's description of a built-in role in English while the app is in another language: captioned.
        case microsoftEnglish
        /// Written by the tenant's administrators: a custom role's or a PIM group's description (no caption).
        case tenant
        /// No description known: a generic sentence about PIM group access.
        case generic
    }

    public let text: String
    public let origin: Origin

    public init(text: String, origin: Origin) {
        self.text = text
        self.origin = origin
    }

    /// Picks the text to show. `described`: the cached description (the group's for a PIM group), nil when unknown.
    /// French: the curated text when the role is known, else the description (Microsoft's English one captioned).
    /// English: the description, else the curated English text (demo). A PIM group without description gets the
    /// generic sentence.
    public static func resolve(source: RoleSource, roleDefinitionId: String?, roleName: String,
                               described: RoleDescriptionInfo?, locale: Locale? = nil) -> RoleExplanation? {
        let locale = locale ?? AppLanguage.locale
        let text = described?.text.flatMap(RoleDescriptionParser.clean)
        let builtIn = described?.isBuiltIn ?? false
        if source == .pimGroup {
            if let text { return RoleExplanation(text: text, origin: .tenant) }
            return RoleExplanation(text: genericSentence(owner: (roleDefinitionId ?? roleName).lowercased() == "owner",
                                                         locale: locale), origin: .generic)
        }
        let curated = BuiltInRoles.find(source: source, roleDefinitionId: roleDefinitionId)
        if isFrench(locale) {
            if let curated { return RoleExplanation(text: curated.french, origin: .curated) }
            return text.map { RoleExplanation(text: $0, origin: builtIn ? .microsoftEnglish : .tenant) }
        }
        if let text { return RoleExplanation(text: text, origin: builtIn ? .microsoft : .tenant) }
        return curated?.english.map { RoleExplanation(text: $0, origin: .curated) }
    }

    /// True when the curated text is what `resolve` shows: Microsoft's description need not be read.
    public static func isCurated(source: RoleSource, roleDefinitionId: String?, locale: Locale? = nil) -> Bool {
        isFrench(locale ?? AppLanguage.locale) && BuiltInRoles.find(source: source, roleDefinitionId: roleDefinitionId) != nil
    }

    private static func genericSentence(owner: Bool, locale: Locale) -> String {
        owner ? L10n.string("""
            Owners manage this group: they can add or remove its members and owners and change its settings. Being an \
            owner does not give the access granted to members.
            """, locale: locale)
            : L10n.string("""
            Members of this group get the access granted to it: its Azure and Entra role assignments and the apps and \
            resources shared with it.
            """, locale: locale)
    }

    private static func isFrench(_ locale: Locale) -> Bool { locale.language.languageCode?.identifier == "fr" }
}

/// A role's description as Microsoft returns it. `text` nil: the role has none.
public struct RoleDescriptionInfo: Codable, Sendable, Equatable {
    public var text: String?
    /// A built-in role (Microsoft's text, in English). False for custom roles and groups (the tenant's text).
    public var isBuiltIn: Bool

    public init(text: String?, isBuiltIn: Bool) {
        self.text = text.flatMap(RoleDescriptionParser.clean)
        self.isBuiltIn = isBuiltIn
    }
}

/// Reads the description out of Microsoft's answers.
public enum RoleDescriptionParser {
    /// Graph `unifiedRoleDefinition` (`isBuiltIn`) or `group`: `description` at the top level.
    public static func graph(_ object: [String: Any]) -> RoleDescriptionInfo {
        RoleDescriptionInfo(text: object["description"] as? String, isBuiltIn: (object["isBuiltIn"] as? Bool) ?? false)
    }

    /// ARM role definition: `properties.description`, built-in when `properties.type` is `BuiltInRole`.
    public static func arm(_ object: [String: Any]) -> RoleDescriptionInfo {
        let properties = object["properties"] as? [String: Any]
        return RoleDescriptionInfo(text: properties?["description"] as? String,
                                   isBuiltIn: (properties?["type"] as? String) == "BuiltInRole")
    }

    /// Trimmed; nil when empty.
    static func clean(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

/// Descriptions read from Microsoft, kept outside the SwiftData store in a small JSON file (`RoleDescriptions.json`),
/// keyed by role (`key(source:roleDefinitionId:scope:)`) with their fetch date: refetched after `maxAge`.
/// Also maps the local id of an assignment to its role definition id, which `ActiveAssignment` does not store: a
/// permanent assignment (no eligible role) still finds its description.
public struct RoleDescriptionCache: Codable, Sendable, Equatable {
    public struct Entry: Codable, Sendable, Equatable {
        public var description: RoleDescriptionInfo
        public var fetchedAt: Date

        public init(description: RoleDescriptionInfo, fetchedAt: Date) {
            self.description = description
            self.fetchedAt = fetchedAt
        }
    }

    public static let maxAge: TimeInterval = 30 * 86_400
    /// A refresh writes an unchanged description again only after this long (the file is not rewritten every time).
    public static let refreshAge: TimeInterval = 86_400

    public var entries: [String: Entry] = [:]
    /// Local `ActiveAssignment.id` → role definition id.
    public var definitions: [String: String] = [:]

    public init() {}

    /// Entra and Azure roles: the role definition's GUID (the last component of an ARM id, so the same built-in role
    /// under two subscriptions shares one entry). PIM groups: the group id (the row's scope), whose description it is.
    public static func key(source: RoleSource, roleDefinitionId: String?, scope: String) -> String? {
        if source == .pimGroup {
            return scope.isEmpty ? nil : "\(source.rawValue)|\(scope.lowercased())"
        }
        guard let id = roleDefinitionId.map(BuiltInRoles.definitionId), !id.isEmpty else { return nil }
        return "\(source.rawValue)|\(id)"
    }

    public func description(for key: String) -> RoleDescriptionInfo? { entries[key]?.description }

    /// True when never read, or read more than `maxAge` ago.
    public func needsFetch(_ key: String, now: Date = .now) -> Bool {
        guard let entry = entries[key] else { return true }
        return now.timeIntervalSince(entry.fetchedAt) > Self.maxAge
    }

    public mutating func record(_ description: RoleDescriptionInfo, for key: String, at date: Date = .now) {
        entries[key] = Entry(description: description, fetchedAt: date)
    }

    /// A refresh's answer: recorded when new, different, or older than `refreshAge`. False when nothing changed.
    @discardableResult
    public mutating func refresh(_ description: RoleDescriptionInfo, for key: String, at date: Date = .now) -> Bool {
        if let entry = entries[key], entry.description == description,
           date.timeIntervalSince(entry.fetchedAt) < Self.refreshAge { return false }
        record(description, for: key, at: date)
        return true
    }

    /// Forgets the assignments of the accounts not in `accountIds` (local ids start with the account id).
    public mutating func keepDefinitions(ofAccounts accountIds: Set<UUID>) {
        definitions = definitions.filter { key, _ in
            UUID(uuidString: String(key.prefix { $0 != "|" })).map(accountIds.contains) ?? false
        }
    }

    /// Empty when the file is missing or unreadable.
    public static func load(from url: URL) -> RoleDescriptionCache {
        guard let data = try? Data(contentsOf: url),
              let cache = try? JSONDecoder.roleDescriptions.decode(RoleDescriptionCache.self, from: data) else { return .init() }
        return cache
    }

    public func save(to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder.roleDescriptions.encode(self).write(to: url, options: .atomic)
    }

    /// `Application Support/AzPim/RoleDescriptions.json`.
    public static var defaultURL: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appending(path: "AzPim/RoleDescriptions.json")
    }
}

private extension JSONEncoder {
    static var roleDescriptions: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = .sortedKeys
        return encoder
    }
}

private extension JSONDecoder {
    static var roleDescriptions: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}

/// A common built-in role with its text for this app. `id`: the Entra role template id, or the Azure built-in role
/// definition GUID (the same in every tenant). Sources: learn.microsoft.com « Microsoft Entra built-in roles » and
/// « Azure built-in roles ».
public struct BuiltInRole: Sendable, Equatable {
    public let source: RoleSource
    public let id: String
    /// Microsoft's English display name (`named(_:source:)`: the demo tenant's fixtures).
    public let name: String
    public let french: String
    /// Microsoft's description, kept only for the demo tenant's roles (shown in English without network).
    public let english: String?
}

public enum BuiltInRoles {
    /// The GUID of a role definition id: an ARM id ends with `/roleDefinitions/<guid>`; an Entra id is the GUID itself.
    public static func definitionId(_ roleDefinitionId: String) -> String {
        (roleDefinitionId.split(separator: "/").last.map(String.init) ?? roleDefinitionId).lowercased()
    }

    /// By GUID only: a custom role keeps its own description even if it borrowed a built-in name.
    public static func find(source: RoleSource, roleDefinitionId: String?) -> BuiltInRole? {
        guard let raw = roleDefinitionId else { return nil }
        let id = definitionId(raw)
        return all.first { $0.source == source && $0.id == id }
    }

    /// By Microsoft's English name: only for fixtures that carry no GUID (the demo tenant).
    public static func named(_ name: String, source: RoleSource) -> BuiltInRole? {
        all.first { $0.source == source && $0.name.caseInsensitiveCompare(name) == .orderedSame }
    }

    // swiftlint:disable line_length
    public static let all: [BuiltInRole] = [
        // MARK: Microsoft Entra roles (template ids)
        BuiltInRole(source: .entraRole, id: "62e90394-69f5-4237-9190-012177145e10", name: "Global Administrator",
                    french: "Accès complet à toute l’administration de Microsoft Entra ID et des services Microsoft 365 qui s’y appuient. C’est le rôle le plus puissant du locataire : il peut attribuer tous les autres rôles.",
                    english: nil),
        BuiltInRole(source: .entraRole, id: "f2ef992c-3afb-46b9-b7cf-a126ee74c451", name: "Global Reader",
                    french: "Peut consulter tout ce que voit un administrateur général, sans rien modifier. Utile pour les audits et le support.",
                    english: "Can read everything that a Global Administrator can, but not update anything."),
        BuiltInRole(source: .entraRole, id: "e8611ab8-c189-46e8-94e1-60213ab1f814", name: "Privileged Role Administrator",
                    french: "Gère les attributions de rôles Microsoft Entra et Privileged Identity Management (PIM), y compris celles des rôles les plus privilégiés.",
                    english: nil),
        BuiltInRole(source: .entraRole, id: "fe930be7-5e62-47db-91af-98c3a49a38b1", name: "User Administrator",
                    french: "Crée et gère les utilisateurs et les groupes, et réinitialise les mots de passe des utilisateurs et de certains administrateurs.",
                    english: "Can manage all aspects of users and groups, including resetting passwords for limited admins."),
        BuiltInRole(source: .entraRole, id: "4d6ac14f-3453-41d0-bef9-a3e0c569773a", name: "License Administrator",
                    french: "Attribue et retire les licences des produits Microsoft aux utilisateurs et aux groupes.",
                    english: "Can manage product licenses on users and groups."),
        BuiltInRole(source: .entraRole, id: "5d6b6bb7-de71-4623-b4af-96380a352509", name: "Security Reader",
                    french: "Consulte les informations et rapports de sécurité de Microsoft Entra ID et de Microsoft 365, sans pouvoir les modifier.",
                    english: "Can read security information and reports in Microsoft Entra ID and Office 365."),
        BuiltInRole(source: .entraRole, id: "194ae4cb-b126-40b2-bd5b-6091b380977d", name: "Security Administrator",
                    french: "Gère les fonctionnalités de sécurité : stratégies, alertes, protection des identités et paramètres de Microsoft Defender.",
                    english: nil),
        BuiltInRole(source: .entraRole, id: "5f2222b1-57c3-48ba-8ad5-d4759f1fde6f", name: "Security Operator",
                    french: "Crée et gère les événements de sécurité et applique les mesures de confinement des identités lors d’un incident.",
                    english: nil),
        BuiltInRole(source: .entraRole, id: "9b895d92-2cd3-44c7-9d02-a6ac2d5ea5c3", name: "Application Administrator",
                    french: "Crée et gère les inscriptions d’applications et les applications d’entreprise, y compris leurs secrets, certificats et le proxy d’application.",
                    english: nil),
        BuiltInRole(source: .entraRole, id: "158c047a-c907-4556-b7ef-446551a6b5f7", name: "Cloud Application Administrator",
                    french: "Comme l’administrateur d’applications, mais sans le proxy d’application : gère les inscriptions d’applications et les applications d’entreprise.",
                    english: nil),
        BuiltInRole(source: .entraRole, id: "c4e39bd9-1100-46d3-8c65-fb160da0071f", name: "Authentication Administrator",
                    french: "Gère les méthodes d’authentification (MFA, mot de passe) des utilisateurs non administrateurs et de certains rôles limités.",
                    english: nil),
        BuiltInRole(source: .entraRole, id: "7be44c8a-adaf-4e2a-84d6-ab2649e08a13", name: "Privileged Authentication Administrator",
                    french: "Gère les méthodes d’authentification de tous les utilisateurs, administrateurs généraux compris.",
                    english: nil),
        BuiltInRole(source: .entraRole, id: "729827e3-9c14-49f7-bb1b-9608f156bbb8", name: "Helpdesk Administrator",
                    french: "Réinitialise les mots de passe des utilisateurs non administrateurs et de certains rôles limités, et révoque leurs sessions.",
                    english: nil),
        BuiltInRole(source: .entraRole, id: "966707d0-3269-4727-9be2-8c3a10f19b9d", name: "Password Administrator",
                    french: "Réinitialise les mots de passe des utilisateurs non administrateurs et des autres administrateurs de mots de passe.",
                    english: nil),
        BuiltInRole(source: .entraRole, id: "fdd7a751-b60b-444a-984c-02652fe8fa1c", name: "Groups Administrator",
                    french: "Crée et gère les groupes, leurs membres et leurs paramètres, dont les stratégies d’expiration et de nommage.",
                    english: nil),
        BuiltInRole(source: .entraRole, id: "b1be1c3e-b65d-4f19-8427-f6fa0d97feb9", name: "Conditional Access Administrator",
                    french: "Gère les stratégies d’accès conditionnel, qui décident dans quelles conditions un utilisateur peut se connecter.",
                    english: nil),
        BuiltInRole(source: .entraRole, id: "29232cdf-9323-42fd-ade2-1d097af3e4de", name: "Exchange Administrator",
                    french: "Administre Exchange Online : boîtes aux lettres, règles de transport, connecteurs et paramètres de messagerie.",
                    english: nil),
        BuiltInRole(source: .entraRole, id: "f28a1f50-f6e7-4571-818b-6a12f2af6b6c", name: "SharePoint Administrator",
                    french: "Administre SharePoint Online et OneDrive : sites, partage et paramètres du service.",
                    english: nil),
        BuiltInRole(source: .entraRole, id: "69091246-20e8-4a56-aa4d-066075b2a7a8", name: "Teams Administrator",
                    french: "Administre Microsoft Teams : équipes, stratégies de réunion et de messagerie, téléphonie.",
                    english: nil),
        BuiltInRole(source: .entraRole, id: "3a2c62db-5318-420d-8d74-23affee5d9d5", name: "Intune Administrator",
                    french: "Administre Microsoft Intune : appareils, stratégies de conformité et de configuration, applications déployées.",
                    english: nil),
        BuiltInRole(source: .entraRole, id: "7698a772-787b-4ac8-901f-60d6b08affd2", name: "Cloud Device Administrator",
                    french: "Accès limité à la gestion des appareils dans Microsoft Entra ID : activer, désactiver ou supprimer un appareil et lire ses clés BitLocker.",
                    english: nil),
        BuiltInRole(source: .entraRole, id: "b0f54661-2d74-4c50-afa3-1ec803f12efe", name: "Billing Administrator",
                    french: "Effectue les tâches de facturation courantes : moyens de paiement, achats, abonnements et factures.",
                    english: nil),
        BuiltInRole(source: .entraRole, id: "17315797-102d-40b4-93e0-432062caca18", name: "Compliance Administrator",
                    french: "Lit et gère la configuration et les rapports de conformité de Microsoft Entra ID et de Microsoft 365 (Microsoft Purview).",
                    english: nil),
        BuiltInRole(source: .entraRole, id: "4a5d8f65-41da-4de4-8968-e035b65339cf", name: "Reports Reader",
                    french: "Consulte les rapports de connexion et d’audit, ainsi que les rapports d’utilisation de Microsoft 365.",
                    english: nil),
        BuiltInRole(source: .entraRole, id: "f023fd81-a637-4b56-95fd-791ac0226033", name: "Service Support Administrator",
                    french: "Consulte l’état des services Microsoft, ouvre et suit les demandes de support.",
                    english: nil),
        BuiltInRole(source: .entraRole, id: "88d8e3e3-8f55-4a1e-953a-9b9898b8876b", name: "Directory Readers",
                    french: "Lit les informations de base de l’annuaire (utilisateurs, groupes, applications). Rôle surtout attribué aux applications et aux invités.",
                    english: nil),

        // MARK: Azure built-in roles (role definition GUIDs)
        BuiltInRole(source: .azureResource, id: "8e3af657-a8ff-443c-a75c-2fe8c4bcb635", name: "Owner",
                    french: "Accès complet à toutes les ressources de l’étendue, y compris l’attribution de rôles Azure à d’autres personnes.",
                    english: nil),
        BuiltInRole(source: .azureResource, id: "b24988ac-6180-42a0-ab88-20f7382dd24c", name: "Contributor",
                    french: "Crée, modifie et supprime toutes les ressources de l’étendue, mais ne peut pas attribuer de rôles Azure.",
                    english: "Grants full access to manage all resources, but does not allow you to assign roles in Azure RBAC, manage assignments in Azure Blueprints, or share image galleries."),
        BuiltInRole(source: .azureResource, id: "acdd72a7-3385-48ef-bd42-f606fba81ae7", name: "Reader",
                    french: "Consulte toutes les ressources de l’étendue, sans pouvoir rien modifier.",
                    english: "View all resources, but does not allow you to make any changes."),
        BuiltInRole(source: .azureResource, id: "18d7d88d-d35e-4fb5-a5c3-7773c20a72d9", name: "User Access Administrator",
                    french: "Gère l’accès des utilisateurs aux ressources Azure : attribue et retire des rôles sur l’étendue.",
                    english: nil),
        BuiltInRole(source: .azureResource, id: "f58310d9-a9f6-439a-9e8d-f62e7b41a168", name: "Role Based Access Control Administrator",
                    french: "Attribue et retire des rôles Azure sur l’étendue (des conditions peuvent limiter lesquels), sans autre moyen de gérer l’accès, comme Azure Policy.",
                    english: nil),
        BuiltInRole(source: .azureResource, id: "00482a5a-887f-4fb3-b363-3b7fe8e74483", name: "Key Vault Administrator",
                    french: "Toutes les opérations sur le contenu d’un coffre de clés : secrets, clés et certificats. Ne gère ni le coffre lui-même ni ses attributions de rôles.",
                    english: "Perform all data plane operations on a key vault and all objects in it, including certificates, keys, and secrets. Cannot manage key vault resources or manage role assignments. Only works for key vaults that use the 'Azure role-based access control' permission model."),
        BuiltInRole(source: .azureResource, id: "b86a8fe4-44ce-4948-aee5-eccb2c155cd7", name: "Key Vault Secrets Officer",
                    french: "Crée, lit, modifie et supprime les secrets d’un coffre de clés, sans gérer les autorisations.",
                    english: "Perform any action on the secrets of a key vault, except manage permissions. Only works for key vaults that use the 'Azure role-based access control' permission model."),
        BuiltInRole(source: .azureResource, id: "4633458b-17de-408a-b874-0445c86b69e6", name: "Key Vault Secrets User",
                    french: "Lit la valeur des secrets d’un coffre de clés, sans pouvoir les modifier.",
                    english: nil),
        BuiltInRole(source: .azureResource, id: "21090545-7ca7-4776-b22c-e363652d74d2", name: "Key Vault Reader",
                    french: "Consulte les métadonnées d’un coffre de clés et de ses objets, sans lire la valeur des secrets ni des clés.",
                    english: nil),
        BuiltInRole(source: .azureResource, id: "b7e6dc6d-f1e8-4753-8033-0f276bb0955b", name: "Storage Blob Data Owner",
                    french: "Accès complet aux conteneurs et blobs Azure Storage, y compris la gestion de leurs listes de contrôle d’accès (POSIX).",
                    english: nil),
        BuiltInRole(source: .azureResource, id: "ba92f5b4-2d11-453d-a403-e96b0029c9fe", name: "Storage Blob Data Contributor",
                    french: "Lit, écrit et supprime les conteneurs et blobs Azure Storage.",
                    english: nil),
        BuiltInRole(source: .azureResource, id: "2a2b9908-6ea1-4ae2-8e65-a410df84e7d1", name: "Storage Blob Data Reader",
                    french: "Lit et liste les conteneurs et blobs Azure Storage.",
                    english: nil),
        BuiltInRole(source: .azureResource, id: "17d1049b-9a84-46fb-8f53-869881c3d3ab", name: "Storage Account Contributor",
                    french: "Gère les comptes de stockage et donne accès à leurs clés d’accès, qui permettent de lire et d’écrire les données (autorisation par clé partagée).",
                    english: nil),
        BuiltInRole(source: .azureResource, id: "9980e02c-c2be-4d73-94e8-173b1dc7cf3c", name: "Virtual Machine Contributor",
                    french: "Crée et gère les machines virtuelles (disques, logiciels, comptes locaux par les extensions), sans gérer le réseau virtuel ni le compte de stockage auxquels elles sont reliées, ni attribuer de rôles.",
                    english: nil),
        BuiltInRole(source: .azureResource, id: "1c0163c0-47e6-4577-8991-ea5c82e286e4", name: "Virtual Machine Administrator Login",
                    french: "Se connecte aux machines virtuelles avec Microsoft Entra ID en tant qu’administrateur.",
                    english: nil),
        BuiltInRole(source: .azureResource, id: "fb879df8-f326-4884-b1cf-06f3ad86be52", name: "Virtual Machine User Login",
                    french: "Se connecte aux machines virtuelles avec Microsoft Entra ID en tant qu’utilisateur standard.",
                    english: nil),
        BuiltInRole(source: .azureResource, id: "4d97b98b-1d4f-4787-a291-c67834d212e7", name: "Network Contributor",
                    french: "Crée et gère les réseaux (réseaux virtuels, passerelles, équilibreurs de charge…), sans déployer ni gérer de machines virtuelles.",
                    english: nil),
        BuiltInRole(source: .azureResource, id: "fb1c8493-542b-48eb-b624-b4c8fea62acd", name: "Security Admin",
                    french: "Consulte et modifie la configuration de Microsoft Defender pour le cloud : stratégie de sécurité, connecteurs, et peut ignorer alertes et recommandations.",
                    english: nil),
        BuiltInRole(source: .azureResource, id: "39bc4728-0917-49c7-9d2c-d95423bc2eb4", name: "Security Reader",
                    french: "Consulte les alertes, recommandations et stratégies de Microsoft Defender pour le cloud, sans rien modifier.",
                    english: nil),
        BuiltInRole(source: .azureResource, id: "43d0d8ad-25c7-4714-9337-8ba259a9fe05", name: "Monitoring Reader",
                    french: "Lit les données de supervision : métriques, journaux et paramètres d’alerte.",
                    english: nil),
        BuiltInRole(source: .azureResource, id: "749f88d5-cbae-40b8-bcfc-e573ddc772fa", name: "Monitoring Contributor",
                    french: "Lit les données de supervision et modifie les paramètres de supervision (alertes, paramètres de diagnostic).",
                    english: nil),
        BuiltInRole(source: .azureResource, id: "73c42c96-874c-492b-b04d-ab87d138a893", name: "Log Analytics Reader",
                    french: "Consulte les données de supervision et interroge les espaces de travail Log Analytics.",
                    english: nil),
        BuiltInRole(source: .azureResource, id: "6d8ee4ec-f05a-4a1d-8b00-a9b17e38b437", name: "SQL Server Contributor",
                    french: "Gère les serveurs et bases de données Azure SQL, sans accès à leur contenu ni à leurs stratégies de sécurité.",
                    english: nil),
        BuiltInRole(source: .azureResource, id: "de139f84-1756-47ae-9be6-808fbbe84772", name: "Website Contributor",
                    french: "Gère les sites web App Service, sans gérer les plans App Service auxquels ils sont rattachés.",
                    english: nil),
        BuiltInRole(source: .azureResource, id: "b1ff04bb-8a4e-4dc4-8eb5-8693973ce19b", name: "Azure Kubernetes Service RBAC Cluster Admin",
                    french: "Accès complet aux ressources Kubernetes d’un cluster AKS, quel que soit l’espace de noms.",
                    english: nil),
        BuiltInRole(source: .azureResource, id: "72fafb9e-0641-4937-9268-a91bfd8191a3", name: "Cost Management Reader",
                    french: "Consulte les données de coûts, les budgets et la configuration de Cost Management.",
                    english: nil)
    ]
    // swiftlint:enable line_length
}
