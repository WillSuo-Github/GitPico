import GitCore
import SwiftUI

struct BranchCleanupSheet: View {
    let store: RepositoryStore
    let base: String
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @State private var candidates: [BranchCleanupCandidate] = []
    @State private var selected: Set<String> = []
    @State private var staleDays = 90
    @State private var loading = true
    @State private var error: String?
    private var targets: [Reference] { candidates.filter { selected.contains($0.id) && $0.canArchive }.map(\.branch) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            SheetHeader(
                "Review Branch Cleanup",
                subtitle: "Archive branches to hide them from the sidebar. Commits and branch references are kept; unarchive them at any time."
            )

            HStack(spacing: 10) {
                HStack(spacing: 5) {
                    Image(systemName: "arrow.triangle.branch")
                        .font(.system(size: 11, weight: .medium, design: .rounded))
                        .foregroundStyle(.secondary)
                    Text("Compared with \(base.replacingOccurrences(of: "refs/heads/", with: ""))")
                        .font(.system(size: 12, weight: .medium, design: .rounded))
                }
                Spacer()
                Picker("Inactive for", selection: $staleDays) {
                    Text("30 days").tag(30); Text("90 days").tag(90); Text("180 days").tag(180)
                }
                .font(.system(size: 12, design: .rounded))
                .fixedSize()
            }
            .padding(.horizontal, 2)

            Group {
                if loading {
                    ProgressView("Checking local branches…")
                        .controlSize(.small)
                        .frame(maxWidth: .infinity, minHeight: 180)
                } else if candidates.isEmpty {
                    Text("No cleanup suggestions for this base.")
                        .font(.system(size: 12, design: .rounded))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, minHeight: 140)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(candidates) { candidate in
                                HStack(alignment: .top, spacing: 10) {
                                    Toggle(isOn: Binding(get: { selected.contains(candidate.id) }, set: { if $0 { selected.insert(candidate.id) } else { selected.remove(candidate.id) } })) {
                                        VStack(alignment: .leading, spacing: 3) {
                                            Text(candidate.branch.name).font(.system(size: 12.5, weight: .medium, design: .rounded))
                                            Text(candidate.reasons.joined(separator: " · ")).font(.system(size: 11, design: .rounded)).foregroundStyle(.secondary)
                                            if let protection = candidate.protection {
                                                Label(protection, systemImage: "lock").font(.system(size: 11, design: .rounded)).foregroundStyle(Pico.warning)
                                            }
                                        }
                                    }
                                    .toggleStyle(.checkbox)
                                    .disabled(!candidate.canArchive)
                                    Spacer(minLength: 8)
                                    Text(candidate.lastCommitDate.formatted(date: .abbreviated, time: .omitted))
                                        .font(.system(size: 11, design: .rounded))
                                        .foregroundStyle(.tertiary)
                                }
                                .padding(.horizontal, 12)
                                .padding(.vertical, 9)
                                .overlay(alignment: .top) {
                                    if candidate.id != candidates.first?.id {
                                        Divider().opacity(0.6).padding(.horizontal, 12)
                                    }
                                }
                            }
                        }
                    }
                    .frame(minHeight: 120, maxHeight: 260)
                }
            }
            .background(Color.primary.opacity(colorScheme == .dark ? 0.055 : 0.032), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
            .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).strokeBorder(Color.primary.opacity(colorScheme == .dark ? 0.12 : 0.08), lineWidth: 0.5))

            Text("Tracking status reflects the last fetch. Patch equivalence is a review hint, not proof of a hosted PR merge. Combined patches are compared with the last 200 first-parent commits in the base.")
                .font(.system(size: 11, design: .rounded))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 2)

            if let error { Text(error).font(.system(size: 11.5, design: .rounded)).foregroundStyle(Pico.deletion).textSelection(.enabled) }

            HStack(spacing: 8) {
                Button("Select Eligible") { selected = Set(candidates.filter(\.canArchive).map(\.id)) }
                    .disabled(loading || candidates.isEmpty)
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Archive \(targets.count) Branches") {
                    let branches = targets
                    store.perform("Archiving branches…") { try await $0.archiveCleanupBranches(branches) }
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(loading || targets.isEmpty || store.isBusy)
            }
            .padding(.top, 2)
        }
        .padding(.horizontal, 22)
        .padding(.top, 20)
        .padding(.bottom, 18)
        .frame(width: 560)
        .task(id: staleDays) {
            loading = true; error = nil; selected = []; candidates = []
            guard let repository = store.repository else { loading = false; return }
            do {
                let value = try await repository.branchCleanupCandidates(base: base, staleDays: staleDays)
                guard !Task.isCancelled else { return }
                candidates = value; loading = false
            } catch { if !Task.isCancelled { self.error = error.localizedDescription; loading = false } }
        }
    }
}
