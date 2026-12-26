import GitCore
import SwiftUI

struct IntegrationSheet: View {
    var store: RepositoryStore
    let request: IntegrationRequest
    @State private var revision = ""
    @State private var commit: Commit?
    @State private var mainline = 1
    @State private var loadError: String?
    @State private var expectedHead: HeadPosition?
    @Environment(\.dismiss) private var dismiss

    var targets: [Reference] { (store.snapshot?.references ?? []).filter { !$0.isCurrent && !$0.name.hasSuffix("/HEAD") } }
    var title: LocalizedStringResource { "\(request.action.title)" }
    private var currentBranch: String { store.snapshot?.branch ?? "" }
    private var selectedTarget: Reference? { request.sourceReference ?? targets.first(where: { $0.fullName == revision }) }
    private var isCommitAction: Bool { request.revision != nil || request.action == .cherryPick || request.action == .revert }

    private var explanation: LocalizedStringResource {
        switch request.action {
        case .revert:
            "Creates a new commit reversing these changes and preserves existing history. If conflicts occur, resolve them and use Continue or Abort."
        case .rebase:
            "Rebase replays the current branch's commits onto the selected branch and changes their hashes."
        default:
            "The operation updates the current branch. If conflicts occur, resolve them and use Continue or Abort."
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            SheetHeader(title: title) {
                if let ref = selectedTarget {
                    SheetHashBadge(hash: ref.hash)
                } else if let rev = request.revision, !rev.isEmpty {
                    SheetHashBadge(hash: rev)
                }
            }

            if isCommitAction {
                VStack(alignment: .leading, spacing: 10) {
                    SheetInfoRow(label: "Current branch", value: currentBranch, icon: "arrow.triangle.branch")
                    if let commit {
                        Divider().opacity(0.6)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(commit.subject)
                                .font(.system(size: 12.5, weight: .medium, design: .rounded))
                                .lineLimit(2)
                            Text(String(commit.hash.prefix(12)))
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                    }
                    if request.action == .revert, let commit, commit.parents.count > 1 {
                        Divider().opacity(0.6)
                        VStack(alignment: .leading, spacing: 5) {
                            Picker("Mainline parent", selection: $mainline) {
                                ForEach(Array(commit.parents.enumerated()), id: \.offset) { index, hash in
                                    Text("Parent \(index + 1) · \(hash.prefix(12))").tag(index + 1)
                                }
                            }
                            .font(.system(size: 12, design: .rounded))
                            Text("Revert reverses the merge's changes relative to this parent.")
                                .font(.system(size: 11, design: .rounded))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .sheetSurface(padding: 12)
            } else {
                // Visual branch flow strip matching PullReviewSheet
                HStack(spacing: 8) {
                    if let source = request.sourceReference {
                        HStack(spacing: 4.5) {
                            Image(systemName: source.isRemote ? "cloud" : "arrow.triangle.branch")
                                .font(.system(size: 11, weight: .medium, design: .rounded))
                                .foregroundStyle(.secondary)
                            Text(source.name)
                                .font(.system(size: 12, weight: .medium, design: .rounded))
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    } else {
                        Picker(request.action == .merge ? "Merge branch" : "Rebase onto", selection: $revision) {
                            Text("Choose a branch…").tag("")
                            ForEach(targets) { ref in Text(ref.name).tag(ref.fullName) }
                        }
                        .labelsHidden()
                        .fixedSize()
                    }

                    Image(systemName: "arrow.forward")
                        .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                        .foregroundStyle(.tertiary)

                    HStack(spacing: 4.5) {
                        Image(systemName: "arrow.triangle.branch")
                            .font(.system(size: 11, weight: .medium, design: .rounded))
                            .foregroundStyle(.secondary)
                        Text(currentBranch)
                            .font(.system(size: 12, weight: .semibold, design: .rounded))
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }

                    Spacer(minLength: 4)
                }
                .sheetSurface(padding: 10)
            }

            if let loadError {
                Text(loadError)
                    .font(.system(size: 11.5, design: .rounded))
                    .foregroundStyle(Pico.deletion)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Text(explanation)
                .font(.system(size: 11.5, design: .rounded))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 2)

            if !store.changes.isEmpty {
                SheetNoticeRow(
                    icon: "exclamationmark.triangle.fill",
                    text: String(localized: AppPreferences.shared.offerAutomaticStash ? "You will be offered to stash local changes before continuing." : "Commit or stash local changes first."),
                    tint: .primary,
                    iconColor: Pico.warning
                )
                .padding(.horizontal, 2)
            }

            ManagementFooter(
                title: title,
                disabled: store.isBusy || (!store.changes.isEmpty && !AppPreferences.shared.offerAutomaticStash) || (request.revision == nil && revision.isEmpty) || store.snapshot?.operation != RepositoryOperation.none || expectedHead == nil || (request.revision != nil && commit == nil)
            ) {
                store.integrate(request, revision: request.revision ?? revision, mainline: request.action == .revert && (commit?.parents.count ?? 0) > 1 ? mainline : nil, expectedHead: expectedHead)
                dismiss()
            }
        }
        .padding(.horizontal, 22)
        .padding(.top, 20)
        .padding(.bottom, 18)
        .frame(width: 430)
        .onAppear { revision = request.revision ?? targets.first?.fullName ?? "" }
        .task {
            guard let repository = store.repository else { return }
            do {
                if let captured = request.expectedHead { expectedHead = captured }
                else { expectedHead = try await repository.headPosition() }
                if let revision = request.revision { commit = try await repository.commit(at: revision) }
            } catch { loadError = error.localizedDescription }
        }
    }
}

struct OperationBanner: View {
    var store: RepositoryStore
    @State private var confirmAbort = false
    @State private var confirmSkip = false
    var body: some View {
        if let operation = store.snapshot?.operation, operation != .none {
            NoticeBanner(icon: "arrow.triangle.merge", title: "\(operation.inProgressTitle)", message: store.changes.contains(where: \.isConflicted) ? String(localized: "Resolve and stage conflicts in Working Copy, then continue.") : String(localized: "All conflicts are resolved. Continue to finish.")) {
                Button("Show Conflicts") { store.navigate(.workingCopy) }.disabled(store.destination == .workingCopy)
                Button("Abort…") { confirmAbort = true }
                if operation == .cherryPick || operation == .revert { Button("Skip…") { confirmSkip = true } }
                Button("Continue", action: store.continueOperation).buttonStyle(.borderedProminent).disabled(store.changes.contains(where: \.isConflicted))
            }.disabled(store.isBusy)
                .confirmationDialog("Abort this operation?", isPresented: $confirmAbort, titleVisibility: .visible) {
                    Button("Abort Operation", role: .destructive, action: store.abortOperation)
                } message: { Text("Git will restore the pre-operation state. Edits made while resolving conflicts may be lost.") }
                .confirmationDialog("Skip this commit?", isPresented: $confirmSkip, titleVisibility: .visible) {
                    Button("Skip Commit", role: .destructive, action: store.skipCurrentCommit)
                } message: { Text("Discards edits for the current step and continues with the next commit. The starting branch tip remains in recovery checkpoints.") }
        }
    }
}
