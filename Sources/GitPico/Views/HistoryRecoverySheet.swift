import GitCore
import SwiftUI

struct HistoryRecoverySheet: View {
    var store: RepositoryStore
    let request: RecoveryRequest
    @State private var expected: HeadPosition?
    @State private var restoreFiles = false
    @State private var branchName = ""
    @State private var error: String?
    @Environment(\.dismiss) private var dismiss

    var title: LocalizedStringResource {
        switch request.action {
        case .undo(let record, let redo): redo ? "Redo \(record.title)…" : "Undo \(record.title)…"
        case .restore: "Restore HEAD"
        case .branch: "Recover as Branch"
        }
    }
    var target: String? {
        switch request.action {
        case .undo(let record, let redo): (redo ? record.after : record.before).hash
        case .restore(let hash), .branch(let hash): hash
        }
    }
    var requiresClean: Bool { if case .undo(let record, _) = request.action { record.restoresFiles } else { restoreFiles } }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            SheetHeader(title)

            VStack(alignment: .leading, spacing: 8) {
                SheetInfoRow(label: "Current branch", value: store.snapshot?.branch ?? "", icon: "arrow.triangle.branch")
                Divider().opacity(0.6)
                SheetInfoRow(
                    label: "Current HEAD",
                    value: expected.map { $0.hash.map { String($0.prefix(12)) } ?? String(localized: "Unborn branch") } ?? String(localized: "Loading…"),
                    monospaced: true
                )
                Divider().opacity(0.6)
                SheetInfoRow(
                    label: "Target",
                    value: target.map { String($0.prefix(12)) } ?? String(localized: "Before initial commit"),
                    monospaced: true
                )
            }
            .sheetSurface(padding: 12)

            switch request.action {
            case .branch:
                TextField("recovered/my-commit", text: $branchName)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12.5, design: .rounded))
                Text("Creates a new branch at this commit and keeps the current checkout unchanged.")
                    .font(.system(size: 11.5, design: .rounded))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 2)
            case .restore:
                VStack(alignment: .leading, spacing: 0) {
                    restoreOptionRow(selected: !restoreFiles, title: "Keep staged and working files") { restoreFiles = false }
                    Divider().opacity(0.6)
                    restoreOptionRow(selected: restoreFiles, title: "Restore tracked files · clean working copy required") { restoreFiles = true }
                }
                .sheetSurface(padding: 0)
                Text("Moves the current branch to the selected commit. The current tip is retained for Undo and Reflog recovery.")
                    .font(.system(size: 11.5, design: .rounded))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 2)
            case .undo(let record, _):
                Text(record.restoresFiles ? "Restores the branch and tracked files. Commit or stash local edits first." : "Moves the branch tip while preserving the index and every working file. Undoing a commit makes its changes staged again.")
                    .font(.system(size: 11.5, design: .rounded))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 2)
            }

            if requiresClean && !store.changes.isEmpty {
                SheetNoticeRow(
                    icon: "exclamationmark.triangle.fill",
                    text: String(localized: "Commit or stash all local changes before this operation."),
                    tint: .primary,
                    iconColor: Pico.warning
                )
                .padding(.horizontal, 2)
            }
            if let error {
                Text(error).font(.system(size: 11.5, design: .rounded)).foregroundStyle(Pico.deletion)
            }

            ManagementFooter(
                title: title,
                disabled: expected == nil || store.isBusy || (requiresClean && !store.changes.isEmpty) || store.snapshot?.operation != RepositoryOperation.none || isEmptyBranch
            ) {
                execute()
            }
        }
        .padding(.horizontal, 22)
        .padding(.top, 20)
        .padding(.bottom, 18)
        .frame(width: 440)
        .task {
            do { expected = try await store.repository?.headPosition() }
            catch { self.error = error.localizedDescription }
        }
    }

    private func restoreOptionRow(selected: Bool, title: LocalizedStringResource, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Text(title)
                    .font(.system(size: 12, weight: selected ? .medium : .regular, design: .rounded))
                    .foregroundStyle(.primary)
                Spacer(minLength: 8)
                Image(systemName: "checkmark")
                    .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                    .foregroundStyle(.tint)
                    .opacity(selected ? 1 : 0)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }

    var isEmptyBranch: Bool { if case .branch = request.action { branchName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } else { false } }
    func execute() {
        guard let expected else { return }
        switch request.action {
        case .undo(let record, let redo): store.undoHistory(record, redo: redo)
        case .restore(let hash): store.restoreHistory(hash: hash, expected: expected, restoreFiles: restoreFiles)
        case .branch(let hash): store.recoverBranch(branchName, hash: hash)
        }
        dismiss()
    }
}
