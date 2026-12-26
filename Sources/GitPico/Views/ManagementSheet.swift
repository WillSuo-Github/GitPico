import GitCore
import SwiftUI

struct ManagementSheet: View {
    let store: RepositoryStore
    let request: ManagementRequest
    var body: some View {
        switch request.action {
        case .createBranch(let revision, let upstream): BranchCreateSheet(store: store, revision: revision, upstream: upstream)
        case .createTag(let revision): TagCreateSheet(store: store, revision: revision)
        case .renameBranch(let ref): ReferenceEditSheet(store: store, reference: ref, action: .rename)
        case .deleteBranch(let ref): ReferenceEditSheet(store: store, reference: ref, action: .delete)
        case .upstream(let ref): ReferenceEditSheet(store: store, reference: ref, action: .upstream)
        case .renameTag(let ref): ReferenceEditSheet(store: store, reference: ref, action: .rename)
        case .deleteTag(let ref): ReferenceEditSheet(store: store, reference: ref, action: .delete)
        case .deleteReferences(let references, let token): ReferenceBatchDeleteSheet(store: store, references: references, repositoryToken: token)
        case .inspectTag(let ref): TagInformationSheet(store: store, reference: ref)
        case .addRemote: RemoteEditSheet(store: store, remote: nil, action: .edit)
        case .editRemote(let remote): RemoteEditSheet(store: store, remote: remote, action: .edit)
        case .renameRemote(let remote): RemoteEditSheet(store: store, remote: remote, action: .rename)
        case .removeRemote(let remote): RemoteEditSheet(store: store, remote: remote, action: .remove)
        case .publish(let ref, let remote, let destination, let force): RemotePushSheet(store: store, source: ref, remoteName: remote, destination: destination, force: force)
        case .fetch(let remote, let mode):
            RemoteFetchSheet(store: store, initialRemote: remote, mode: mode)
        case .recovery: ManagementRecoverySheet(store: store)
        }
    }
}

struct RevisionField: View {
    let store: RepositoryStore
    @Binding var value: String
    @Environment(\.colorScheme) private var colorScheme
    var body: some View {
        HStack(spacing: 6) {
            TextField("Revision", text: $value)
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .accessibilityLabel("Revision")
            Menu {
                Button("HEAD") { value = "HEAD" }
                ForEach(store.snapshot?.references ?? []) { ref in Button(ref.name) { value = ref.fullName } }
            } label: {
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 10, weight: .medium, design: .rounded))
                    .foregroundStyle(.secondary)
                    .frame(width: 24, height: 22)
                    .background(Color.primary.opacity(colorScheme == .dark ? 0.08 : 0.055), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
        }
        .accessibilityElement(children: .contain)
    }
}

struct ManagementFooter: View {
    let title: LocalizedStringResource
    var disabled = false
    var destructive = false
    let submit: () -> Void
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        HStack(spacing: 8) {
            Spacer()
            Button("Cancel") { dismiss() }
                .keyboardShortcut(.cancelAction)
            Button(title, role: destructive ? .destructive : nil, action: submit)
                .buttonStyle(.borderedProminent)
                .tint(destructive ? Pico.deletion : nil)
                .keyboardShortcut(.defaultAction)
                .disabled(disabled)
        }
        .padding(.top, 2)
    }
}
