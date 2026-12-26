import GitCore
import SwiftUI

struct AutomaticStashSheet: View {
    let store: RepositoryStore
    let request: AutomaticStashRequest
    @State private var restoreAfter = false
    @State private var message = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            SheetHeader(
                "Stash Current Local Changes",
                subtitle: "Your working copy contains uncommitted changes. Save them on the stash before continuing?"
            )

            VStack(alignment: .leading, spacing: 10) {
                SheetInfoRow(label: "Operation", value: String(localized: request.title), icon: "tray.and.arrow.down")
                Divider().opacity(0.6)
                TextField("Optional Stash Message", text: $message)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12, design: .rounded))
                Toggle("Re-Apply Changes After Operation is Finished", isOn: $restoreAfter)
                    .toggleStyle(.checkbox)
                    .font(.system(size: 12, design: .rounded))
            }
            .sheetSurface(padding: 12)

            Text("Includes untracked files. Reapplying restores the staging area too. Saved work remains recoverable if the operation or restoration needs attention.")
                .font(.system(size: 11, design: .rounded))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 2)

            HStack(spacing: 8) {
                Button("Abort") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Spacer(minLength: 8)
                Button("Do Not Stash") {
                    store.perform(request.title, refresh: request.refresh, action: request.action)
                    dismiss()
                }
                Button("Stash Changes") {
                    store.runAutomaticStash(request, message: message, restoreAfter: restoreAfter)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(store.changes.contains(where: \.isConflicted))
            }
            .padding(.top, 2)
        }
        .padding(.horizontal, 22)
        .padding(.top, 20)
        .padding(.bottom, 18)
        .frame(width: 450)
    }
}

struct AutomaticStashBanner: View {
    let store: RepositoryStore
    var body: some View {
        if let record = store.automaticStash {
            NoticeBanner(icon: "tray.full.fill", title: record.phase == .waiting ? "Automatic stash waiting" : "Review automatic stash",
                         message: record.phase == .waiting ? String(localized: "Saved before \(record.title). Finish or abort the Git operation to restore the saved changes and index.") : String(localized: "Restoration was attempted or interrupted. Inspect the working copy, resolve conflicts and finish recovery; saved content is retained and nothing is replayed automatically.")) {
                Button("Show Stashes") { store.navigate(.stashes) }
                Button("Keep Saved Stash") { store.completeAutomaticStash(keepSaved: true) }.disabled(store.snapshot?.operation != RepositoryOperation.none || store.changes.contains(where: \.isConflicted))
                if record.phase == .waiting {
                    Button("Restore Changes") { store.restoreAutomaticStash() }.buttonStyle(.borderedProminent).disabled(!store.changes.isEmpty || store.snapshot?.operation != RepositoryOperation.none)
                } else if record.phase == .applying || record.phase == .needsReview {
                    Button("Finish Recovery") { store.completeAutomaticStash(keepSaved: false) }.buttonStyle(.borderedProminent).disabled(store.changes.contains(where: \.isConflicted) || store.snapshot?.operation != RepositoryOperation.none)
                }
            }.disabled(store.isBusy)
        }
    }
}
