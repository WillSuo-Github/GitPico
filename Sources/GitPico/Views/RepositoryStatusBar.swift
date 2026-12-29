import AppKit
import GitCore
import SwiftUI

struct RepositoryStatusBar: View {
    static let height: CGFloat = 28
    @Bindable var store: RepositoryStore
    @Environment(\.controlActiveState) private var controlActiveState
    var showsBackground = true
    var alignsTrailing = false
    var showsConflictDrafts: Bool { store.showsRepositoryStatus && (!store.conflictDrafts.isEmpty || store.conflictDraftSaveError != nil) }
    var showsAutomaticRefreshError: Bool { store.showsRepositoryStatus && store.automaticRefreshError != nil }

    var body: some View {
        HStack(spacing: 10) {
            if let data = store.snapshot, !store.isChoosingRepository {
                if alignsTrailing {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 10) {
                            repositorySummary(data)
                            separator
                            repositoryLocation(data)
                        }.fixedSize(horizontal: true, vertical: false)
                        HStack(spacing: 10) {
                            repositorySummary(data)
                            separator
                            repositoryFolder(data, iconOnly: true)
                        }.fixedSize(horizontal: true, vertical: false)
                        HStack(spacing: 10) {
                            repositoryLocation(data, iconOnly: true)
                        }.fixedSize(horizontal: true, vertical: false)
                        repositoryFolder(data, iconOnly: true)
                    }
                    statusWarnings
                } else {
                    repositorySummary(data)
                    Spacer(minLength: 12)
                    statusWarnings
                    repositoryLocation(data)
                }
            } else {
                pickerStatus.foregroundStyle(.secondary)
                Spacer(minLength: 12)
            }
            RepositoryActivityButton(store: store)
            if store.snapshot != nil, !store.isChoosingRepository {
                Button(action: store.refresh) { Image(systemName: "arrow.clockwise").foregroundStyle(.secondary) }
                    .buttonStyle(.borderless).disabled(store.isBusy).help("Refresh (⌘R)").accessibilityLabel("Refresh")
            }
        }
        .font(.system(size: 11, design: .rounded)).lineLimit(1).padding(.horizontal, 14)
        .frame(maxWidth: .infinity, alignment: .trailing)
        .frame(height: Self.height)
        .background {
            Color.clear.contentShape(Rectangle()).onTapGesture {}.accessibilityHidden(true)
        }
        .background(alignment: .bottom) {
            if showsBackground {
                let feather = alignsTrailing ? RepositoryStatusBarBackground.featherHeight : 0
                RepositoryStatusBarBackground(isRunning: store.isPerformingStatusActivity, featherHeight: feather)
                    .frame(height: Self.height + feather)
            }
        }
    }
    private var separator: some View { Divider().frame(height: 12) }

    @ViewBuilder private func repositorySummary(_ data: RepositorySnapshot) -> some View {
        if store.isLinkedWorktree, let current = store.currentWorktree {
            Label("Worktree", systemImage: "folder.badge.gearshape").foregroundStyle(.tint).help(current.path)
            separator
        }
        Label(data.branch, systemImage: "arrow.triangle.branch").labelStyle(.titleAndIcon)
        if data.ahead > 0 || data.behind > 0 {
            HStack(spacing: 6) {
                if data.ahead > 0 { Label("\(data.ahead)", systemImage: "arrow.up") }
                if data.behind > 0 { Label("\(data.behind)", systemImage: "arrow.down") }
            }.labelStyle(.titleAndIcon).foregroundStyle(.secondary).monospacedDigit()
                .help("\(data.ahead) outgoing · \(data.behind) incoming commits")
        }
        separator
        Text(data.changes.isEmpty ? "Clean working copy" : "\(data.changes.count) changed files").foregroundStyle(.secondary)
    }

    @ViewBuilder private var statusWarnings: some View {
        if showsConflictDrafts {
            Button { store.showingConflictDrafts = true } label: {
                Label("\(store.conflictDrafts.count) drafts", systemImage: store.conflictDraftSaveError == nil ? "doc.badge.clock" : "exclamationmark.triangle")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
            .help(store.conflictDraftSaveError ?? String(localized: "Recover saved conflict edits"))
        }
        if showsAutomaticRefreshError, let error = store.automaticRefreshError {
            Button { store.requestAutomaticRefresh() } label: { Image(systemName: "exclamationmark.arrow.circlepath").foregroundStyle(.secondary) }
                .buttonStyle(.borderless).help("Automatic refresh paused: \(error)\nClick to retry.")
        }
    }

    @ViewBuilder private func repositoryLocation(_ data: RepositorySnapshot, iconOnly: Bool = false) -> some View {
        repositoryFolder(data, iconOnly: iconOnly)
            .frame(maxWidth: alignsTrailing && !iconOnly ? 150 : nil)
        separator
        if let updated = store.lastUpdated {
            Group {
                if controlActiveState == .inactive {
                    Text("Updated \(updated.formatted(.relative(presentation: .named)))").foregroundStyle(.tertiary)
                } else {
                    TimelineView(.periodic(from: .now, by: 30)) { _ in
                        Text("Updated \(updated.formatted(.relative(presentation: .named)))").foregroundStyle(.tertiary)
                    }
                }
            }.fixedSize()
        }
    }

    private func repositoryFolder(_ data: RepositorySnapshot, iconOnly: Bool = false) -> some View {
        Button {
            NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: data.root.path)
        } label: {
            if iconOnly {
                Image(systemName: "folder").foregroundStyle(.tertiary)
            } else {
                Label(Pico.abbreviated(data.root.path), systemImage: "folder")
                    .lineLimit(1).truncationMode(.middle).foregroundStyle(.tertiary)
            }
        }
        .buttonStyle(.plain)
        .help("Open Repository in Finder\n\(data.root.path)")
        .accessibilityLabel("Open Repository in Finder")
        .accessibilityValue(data.root.path)
    }

    @ViewBuilder private var pickerStatus: some View {
        if let clone = store.cloneSession {
            Text(cloneStatusText(for: clone))
        } else if store.isBusy, !store.activity.isEmpty {
            Text(store.activity)
        } else {
            Text("Ready to open a repository")
        }
    }

    private func cloneStatusText(for session: RepositoryCloneSession) -> String {
        switch session.phase {
        case .cloning:
            return session.isCancelling ? String(localized: "Cancelling clone…") : String(localized: "Cloning \(session.name)…")
        case .opening:
            return String(localized: "Opening \(session.name)…")
        case .cancelled:
            return String(localized: "Clone cancelled")
        case .failed:
            return String(localized: "Clone failed")
        }
    }
}
