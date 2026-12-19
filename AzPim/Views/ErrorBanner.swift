#if os(macOS)
import AppKit
#else
import UIKit
#endif
import AzPimCore
import SwiftUI

/// AzPim could not save its own data (`RoleStore.storageFailed`): said apart from Azure's answers.
struct StorageBanner: View {
    var body: some View {
        Label {
            Text(RoleStore.storageFailedText).font(ErrorBanner.font)
        } icon: {
            Image(systemName: "externaldrive.badge.exclamationmark").foregroundStyle(Theme.warning)
        }
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(Theme.warning.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}

/// Panel banner for a refresh problem (AppFlow › Empty and blocked states).
struct ErrorBanner: View {
    let kind: ErrorKind
    let account: String?
    /// « Not up to date: data from 14:32 »: how old what is still shown is.
    var stale: String?
    /// Opens the Microsoft sign-in (MSAL accounts): background refreshes never open it on their own.
    var onSignIn: (() -> Void)?
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Label {
                Text(account.map { String(localized: "\($0): \(kind.message)") } ?? kind.message).font(Self.font)
            } icon: {
                Image(systemName: icon).foregroundStyle(Theme.warning)
            }
            .textSelection(.enabled)
            if let stale { Text(stale).font(Self.font).foregroundStyle(.secondary) }
            if let command = kind.command {
                Button(copied ? "Copied" : "Copy “\(command)”") {
                    #if os(macOS)
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(command, forType: .string)
                    #else
                    UIPasteboard.general.string = command
                    #endif
                    copied = true
                }
                .controlSize(Theme.secondaryControl)
            }
            if case .interactionRequired = kind, let onSignIn {
                Button("Sign in…", action: onSignIn).controlSize(Theme.secondaryControl)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(Theme.warning.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    /// The Mac panel's fixed 12 pt; a Dynamic Type style on iPhone.
    #if os(iOS)
    static let font = Font.footnote
    #else
    static let font = Font.system(size: 12)
    #endif

    private var icon: String {
        switch kind {
        case .throttled: "hourglass"
        case .cliExpired, .cliStepUp, .cliNotFound, .interactionRequired: "person.crop.circle.badge.exclamationmark"
        case .forbidden: "hand.raised.fill"
        default: "exclamationmark.triangle.fill"
        }
    }
}
