import AzPimCore
import SwiftUI

/// The Deactivate question of an active role, in a popover on its button (panel row, Roles Window cards).
struct DeactivateQuestion: View {
    @Environment(RoleStore.self) private var store
    let assignment: ActiveAssignment
    @Binding var isPresented: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Deactivate \(assignment.displayRoleName)?").font(.headline)
            Text(assignment.displayScopeName).font(.caption).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancel") { isPresented = false }
                    .keyboardShortcut(.cancelAction)
                Button("Deactivate", role: .destructive) {
                    isPresented = false
                    let id = assignment.id
                    Task {
                        if await store.deactivate(assignment) != .done { VoiceOverAnnouncer.post(store.rowErrors[id]) }
                    }
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(14)
        .frame(width: 260)
    }
}
