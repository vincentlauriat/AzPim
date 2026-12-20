import Foundation
import SwiftData

extension Account {
    /// Name of the account's organization, or its tenant id. When another organization has the same name (Azure calls
    /// many of them "Default Directory"), the start of the tenant id tells them apart: « Contoso (1a2b3c4d) ».
    /// `accounts`: the ones to tell apart, by default every stored account.
    public func organizationLabel(among accounts: [Account]? = nil) -> String {
        guard let tenantName else { return tenantId }
        let others = accounts ?? (try? modelContext?.fetch(FetchDescriptor<Account>())) ?? []
        let shared = others.contains { $0.tenantName == tenantName && $0.tenantId.lowercased() != tenantId.lowercased() }
        return shared ? "\(tenantName) (\(tenantId.prefix(8)))" : tenantName
    }

    /// Short name in lists and filters: the organization, or the sign-in name when its name is not known or another of
    /// these accounts has the same. One person in two organizations of the same name: the organizations, told apart.
    public func shortLabel(among accounts: [Account]) -> String {
        guard let tenantName else { return upn }
        let namesakes = accounts.filter { $0.id != id && $0.tenantName == tenantName }
        guard !namesakes.isEmpty else { return tenantName }
        return namesakes.contains { $0.upn.lowercased() == upn.lowercased() } ? organizationLabel(among: accounts) : upn
    }
}
