import AppKit
import GitCore
import SwiftUI

struct SidebarView: View {
    @Bindable var store: RepositoryStore
    @Environment(\.repositoryStatusBarInset) private var windowStatusBarInset
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var statusBarInset: CGFloat { store.destination == .workingCopy ? 0 : windowStatusBarInset }
    private static let filterBarHeight: CGFloat = 34
    @State private var selectedDestinations: Set<Destination> = []
    @State private var topBarHeight: CGFloat = 0
    @State private var bottomBarHeight: CGFloat = 0
    var filter: String { store.sidebarFilter }
    @State private var outline: SidebarOutline

    init(store: RepositoryStore) {
        self.store = store
        let refs = store.snapshot?.references ?? []
        if refs.count <= 500 {
            let input = SidebarOutlineInput(
                references: refs,
                remotes: store.snapshot?.remotes ?? [],
                pinned: store.organization.pinned,
                archived: store.organization.archived,
                filter: store.sidebarFilter
            )
            _outline = State(initialValue: SidebarOutline.make(input))
        } else {
            _outline = State(initialValue: .empty)
        }
    }
    var outlineInput: SidebarOutlineInput { SidebarOutlineInput(references: store.snapshot?.references ?? [], remotes: store.snapshot?.remotes ?? [], pinned: store.organization.pinned, archived: store.organization.archived, filter: filter) }
    var selection: Destination {
        switch store.destination {
        case .worktrees, .worktree:
            if store.worktrees.count > 1, store.selectedWorktreePaths.count == 1, let path = store.selectedWorktreePaths.first {
                return .worktree(path)
            }
            return .worktrees
        case .fileHistory, .comparison: return .history
        case .reference(let name) where !name.hasPrefix("refs/"): return .history
        default: return store.destination
        }
    }
    @AppStorage("sidebar.branchesExpanded") private var branchesExpanded = true
    @AppStorage("sidebar.archivedExpanded") private var archivedExpanded = true
    @AppStorage("sidebar.tagsExpanded") private var tagsExpanded = true
    @AppStorage("sidebar.remotesExpanded") private var remotesExpanded = true
    @AppStorage("sidebar.relatedExpanded") private var relatedExpanded = true
    @AppStorage("sidebar.toolsExpanded") private var toolsExpanded = true

    private var sectionExpanded: [SidebarSectionKind: Bool] {
        [
            .workspace: true,
            .branches: branchesExpanded,
            .archived: archivedExpanded,
            .remotes: remotesExpanded,
            .tags: tagsExpanded,
            .related: relatedExpanded,
            .tools: toolsExpanded
        ]
    }

    private var renderDigest: SidebarRenderDigest {
        SidebarRenderDigest(
            repositoryToken: store.repositoryToken,
            changesCount: store.changes.count,
            stashesCount: store.snapshot?.stashes.count ?? 0,
            hasHEAD: store.snapshot?.hasHEAD ?? false,
            headBranch: store.snapshot?.head.branch,
            headCommit: store.snapshot?.head.hash,
            ahead: store.snapshot?.ahead ?? 0,
            behind: store.snapshot?.behind ?? 0,
            unresolvedUpstream: store.snapshot?.unresolvedUpstream,
            pinnedCount: store.organization.pinned.count,
            archivedCount: store.organization.archived.count,
            remotes: store.snapshot?.remotes ?? [],
            worktreeIDs: store.worktrees.map { "\($0.id):\($0.branch ?? ""):\($0.locked ?? ""):\($0.prunable ?? "")" },
            submoduleIDs: store.submodules.map { "\($0.id):\($0.initialized):\($0.status)" },
            hostedLinkIDs: store.hostedRemoteLinks.map { "\($0.name):\($0.repository.reviewsWebURL.absoluteString)" },
            isBusy: store.isBusy
        )
    }

    private var sidebarInsets: EdgeInsets {
        EdgeInsets(top: topBarHeight, leading: 0, bottom: bottomBarHeight, trailing: 0)
    }

    var body: some View {
        SidebarOutlineView(
            store: store,
            outline: outline,
            digest: renderDigest,
            filter: filter,
            selectedDestinations: selectedDestinations,
            sectionExpanded: sectionExpanded,
            reduceMotion: reduceMotion,
            insets: sidebarInsets,
            onSelectionChange: { values in
                selectedDestinations = values
                // A group selection must not choose an arbitrary branch to preview or activate.
                if values.count == 1, let value = values.first { store.navigate(value) }
            },
            onToggleSection: { kind, expanded in
                setSectionExpanded(kind, expanded)
            }
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(alignment: .top) {
            SidebarRepositoryHeader(store: store)
                .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { topBarHeight = $0 }
                .background {
                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture {}
                        .accessibilityHidden(true)
                }
                .background { ScrollBarBackdrop(edge: .top, showsWindowSurface: false) }
        }
        .overlay(alignment: .bottom) {
            filterBar
                // Reserve room for the status labels while the list scrolls behind them.
                .padding(.bottom, statusBarInset)
                .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { bottomBarHeight = $0 }
                .background {
                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture {}
                        .accessibilityHidden(true)
                }
                .background { ScrollBarBackdrop(edge: .bottom, coveredBottom: statusBarInset, showsWindowSurface: false) }
        }
        // Keep the sidebar's header margin outside the viewport, below the window toolbar.
        .padding(.top, 6)
        .background { SidebarScrollEdges().allowsHitTesting(false).accessibilityHidden(true) }
        .onChange(of: selection, initial: true) { _, value in
            selectedDestinations = [value]
        }
        .task(id: outlineInput) {
            let input = outlineInput
            let value = await Task.detached(priority: .userInitiated) { SidebarOutline.make(input) }.value
            guard !Task.isCancelled else { return }
            outline = value
        }
    }

    private var filterBar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 5) {
                Image(systemName: "line.3.horizontal.decrease").foregroundStyle(.secondary)
                TextField("Filter branches & tags", text: $store.sidebarFilter).textFieldStyle(.plain)
                if !store.sidebarFilter.isEmpty {
                    Button { store.sidebarFilter = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary) }.buttonStyle(.plain).accessibilityLabel("Clear filter")
                }
            }
            .padding(.horizontal, 8).frame(height: 22)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            Menu {
                Button("New Branch…") { store.showingBranchSheet = true }
                Button("New Tag…") { store.manage(.createTag("HEAD")) }
                Button("Add Remote…") { store.manage(.addRemote) }
                Button("Add Worktree…") { store.manageWorktree(.create(nil)) }
                Button("Add Submodule…") { store.manageSubmodule(.add) }
                Divider()
                Button("Recover Deleted Items…") { store.manage(.recovery) }
            } label: { Image(systemName: "plus") }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().disabled(store.isBusy).help("Add branch, tag, remote, worktree or submodule")
            Button { store.navigate(.repositorySettings) } label: { Image(systemName: "gearshape") }.buttonStyle(.borderless).help("Repository settings (⌘5)")
        }.font(.system(size: 11, design: .rounded)).padding(.horizontal, 10).frame(height: Self.filterBarHeight)
    }

    private func setSectionExpanded(_ kind: SidebarSectionKind, _ expanded: Bool) {
        switch kind {
        case .workspace: break
        case .branches: branchesExpanded = expanded
        case .archived: archivedExpanded = expanded
        case .remotes: remotesExpanded = expanded
        case .tags: tagsExpanded = expanded
        case .related: relatedExpanded = expanded
        case .tools: toolsExpanded = expanded
        }
    }
}

struct SidebarRowLabel<Trailing: View>: View {
    private let title: Text
    private let icon: String
    private let iconColor: Color
    private let bold: Bool
    @ViewBuilder private var trailing: Trailing

    init(
        _ title: LocalizedStringKey,
        systemImage icon: String,
        iconColor: Color = .secondary,
        bold: Bool = false,
        @ViewBuilder trailing: () -> Trailing = { EmptyView() }
    ) {
        self.title = Text(title)
        self.icon = icon
        self.iconColor = iconColor
        self.bold = bold
        self.trailing = trailing()
    }

    init(
        verbatim title: String,
        systemImage icon: String,
        iconColor: Color = .secondary,
        bold: Bool = false,
        @ViewBuilder trailing: () -> Trailing = { EmptyView() }
    ) {
        self.title = Text(verbatim: title)
        self.icon = icon
        self.iconColor = iconColor
        self.bold = bold
        self.trailing = trailing()
    }

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: icon)
                .font(.system(size: 12.5, weight: .regular, design: .rounded))
                .foregroundStyle(iconColor)
                .frame(width: 15, alignment: .center)
                .accessibilityHidden(true)
            title
                .bold(bold)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 0)
            trailing
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.leading, 2)
    }
}

/// Identifies the open repository and its HEAD at a glance; clicking switches repositories.
struct SidebarRepositoryHeader: View {
    @Bindable var store: RepositoryStore
    var name: String { store.repositoryDisplayName }
    var accessibilityContext: String {
        let path = store.snapshot?.root.path ?? ""
        guard store.isLinkedWorktree, let entry = store.currentWorktree else { return path }
        return [String(localized: "Worktree"), store.worktreeTitle(entry), path].joined(separator: " · ")
    }
    var body: some View {
        if let snapshot = store.snapshot {
            Button(action: store.showRepositories) {
                HStack(spacing: 10) {
                    RepositoryGlyph(name: name, size: 32)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 5) {
                            Text(name).font(.system(size: 13, weight: .semibold, design: .rounded)).lineLimit(1).truncationMode(.middle)
                            if store.isLinkedWorktree { Chip(text: String(localized: "Worktree"), tint: .accentColor) }
                        }
                        SidebarHeadSummary(branch: snapshot.branch, ahead: snapshot.ahead, behind: snapshot.behind,
                                           worktreeName: store.isLinkedWorktree ? store.currentWorktree.map { store.worktreeTitle($0) } : nil)
                    }
                    Spacer(minLength: 4)
                    Image(systemName: "chevron.up.chevron.down").font(.system(size: 10, weight: .semibold, design: .rounded)).foregroundStyle(.tertiary)
                }
                .padding(.horizontal, 10).padding(.vertical, 8)
                .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: Pico.corner, style: .continuous))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(store.isBusy || store.isOpeningRepository)
            .help("Switch repository\n\(snapshot.root.path)")
            .accessibilityLabel(Text("Repository \(name), branch \(snapshot.branch). Switch repository"))
            .accessibilityValue(accessibilityContext)
            .padding(.horizontal, 10).padding(.bottom, 4)
            .contextMenu {
                Button("Switch Repository…", action: store.showRepositories).disabled(store.isBusy || store.isOpeningRepository)
                Button("Repository Settings") { store.navigate(.repositorySettings) }
                Divider()
                Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([snapshot.root]) }
                Button("Copy Path") { Pico.copy(snapshot.root.path) }
            }
        }
    }
}

private struct SidebarHeadSummary: View {
    let branch: String
    let ahead: Int
    let behind: Int
    var worktreeName: String? = nil
    var body: some View {
        HStack(spacing: 4) {
            if let worktreeName, worktreeName != branch {
                Text(worktreeName).lineLimit(1).truncationMode(.middle)
                Text("·")
            }
            Image(systemName: "arrow.triangle.branch").imageScale(.small)
            Text(branch).lineLimit(1).truncationMode(.middle)
            if ahead > 0 { Text("↑\(ahead)").monospacedDigit() }
            if behind > 0 { Text("↓\(behind)").monospacedDigit() }
        }.font(.system(size: 11, design: .rounded)).foregroundStyle(.secondary)
    }
}
