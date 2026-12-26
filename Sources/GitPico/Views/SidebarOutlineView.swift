import AppKit
import GitCore
import SwiftUI
import UniformTypeIdentifiers

enum SidebarSectionKind: String, CaseIterable, Hashable {
    case workspace
    case branches
    case archived
    case remotes
    case tags
    case related
    case tools

    var isCollapsible: Bool { self != .workspace }

    var localizedTitle: String {
        switch self {
        case .workspace: String(localized: "Workspace")
        case .branches: String(localized: "Branches")
        case .archived: String(localized: "Archived Branches")
        case .remotes: String(localized: "Remotes")
        case .tags: String(localized: "Tags")
        case .related: String(localized: "Related Repositories")
        case .tools: String(localized: "Tools")
        }
    }
}

struct SidebarRenderDigest: Equatable {
    let repositoryToken: UUID
    let changesCount: Int
    let stashesCount: Int
    let hasHEAD: Bool
    let headBranch: String?
    let headCommit: String?
    let ahead: Int
    let behind: Int
    let unresolvedUpstream: String?
    let pinnedCount: Int
    let archivedCount: Int
    let remotes: [String]
    let worktreeIDs: [String]
    let submoduleIDs: [String]
    let hostedLinkIDs: [String]
    let isBusy: Bool
}

struct SidebarOutlineView: NSViewRepresentable {
    let store: RepositoryStore
    let outline: SidebarOutline
    let digest: SidebarRenderDigest
    let filter: String
    let selectedDestinations: Set<Destination>
    let sectionExpanded: [SidebarSectionKind: Bool]
    let reduceMotion: Bool
    let insets: EdgeInsets
    let onSelectionChange: (Set<Destination>) -> Void
    let onToggleSection: (SidebarSectionKind, Bool) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> NSScrollView { context.coordinator.makeView() }
    func updateNSView(_ nsView: NSScrollView, context: Context) {
        context.coordinator.update(self)
    }

    @MainActor final class Coordinator: NSObject, NSOutlineViewDataSource, NSOutlineViewDelegate {
        let outlineView = SidebarNSOutlineView()
        private var input: SidebarOutlineView?
        private var rootNodes: [SidebarOutlineNode] = []
        private var nodesByID: [String: SidebarOutlineNode] = [:]
        private var expandedFolders: Set<String> = []
        private var sectionToggleGenerations: [SidebarSectionKind: Int] = [:]
        private var pendingSectionTargets: [SidebarSectionKind: Bool] = [:]
        private var lastRepositoryToken: UUID?
        private var updating = false
        private var suppressingCollapseSelectionSync = false
        private var hasAppliedInitialTopScroll = false
        private let dragPasteboardType = NSPasteboard.PasteboardType(UTType.picoDrag.identifier)

        func makeView() -> NSScrollView {
            let scroll = SidebarNSScrollView()
            scroll.automaticallyAdjustsContentInsets = false
            scroll.hasVerticalScroller = true
            scroll.hasHorizontalScroller = false
            scroll.autohidesScrollers = true
            scroll.scrollerStyle = .overlay
            scroll.drawsBackground = false

            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("sidebar"))
            column.resizingMask = .autoresizingMask
            outlineView.addTableColumn(column)
            outlineView.outlineTableColumn = column
            outlineView.headerView = nil
            outlineView.style = .sourceList
            outlineView.backgroundColor = .clear
            outlineView.floatsGroupRows = false
            outlineView.usesAutomaticRowHeights = false
            outlineView.rowSizeStyle = .custom
            outlineView.intercellSpacing = .zero
            outlineView.indentationMarkerFollowsCell = true
            outlineView.autoresizesOutlineColumn = true
            outlineView.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
            outlineView.autoresizingMask = [.width]
            outlineView.allowsMultipleSelection = true
            outlineView.allowsEmptySelection = true
            outlineView.dataSource = self
            outlineView.delegate = self
            outlineView.target = self
            outlineView.doubleAction = #selector(handleDoubleClick(_:))
            outlineView.setDraggingSourceOperationMask(.copy, forLocal: true)
            outlineView.setDraggingSourceOperationMask([], forLocal: false)
            outlineView.registerForDraggedTypes([dragPasteboardType])
            outlineView.coordinator = self
            outlineView.setAccessibilityLabel(String(localized: "Repository sidebar"))

            scroll.documentView = outlineView
            return scroll
        }

        func update(_ value: SidebarOutlineView) {
            let old = input
            input = value
            let repoChanged = lastRepositoryToken != nil && lastRepositoryToken != value.store.repositoryToken
            lastRepositoryToken = value.store.repositoryToken

            updating = true
            defer { updating = false }

            if repoChanged {
                expandedFolders.removeAll()
                pendingSectionTargets.removeAll()
                sectionToggleGenerations.removeAll()
                hasAppliedInitialTopScroll = false
            }

            // Update scroll insets to keep top repository header and bottom filter/status bar clear.
            if let scroll = outlineView.enclosingScrollView {
                let previousTopInset = scroll.contentView.contentInsets.top
                let previousOffsetFromTop = scroll.contentView.bounds.minY + previousTopInset
                let wasAtTop = previousOffsetFromTop <= 1
                let insetsChanged = old?.insets != value.insets
                if insetsChanged || old == nil {
                    scroll.automaticallyAdjustsContentInsets = false
                    let edge = NSEdgeInsets(top: value.insets.top, left: 0, bottom: value.insets.bottom, right: 0)
                    scroll.contentInsets = edge
                    scroll.scrollerInsets = edge
                    if (wasAtTop || !hasAppliedInitialTopScroll), value.insets.top > 0 {
                        hasAppliedInitialTopScroll = true
                        scrollToTop(scroll)
                    }
                }
            }

            let oldRootIDs = rootNodes.map(\.id)
            let oldChildrenByID = Dictionary(uniqueKeysWithValues: nodesByID.values.map { ($0.id, $0.children.map(\.id)) })
            let newRoots = buildTree(from: value)
            let newRootIDs = newRoots.map(\.id)
            rootNodes = newRoots

            // Prune stale cached nodes that are no longer part of the tree.
            var liveIDs: Set<String> = []
            func collectIDs(_ nodes: [SidebarOutlineNode]) {
                for node in nodes {
                    liveIDs.insert(node.id)
                    collectIDs(node.children)
                }
            }
            collectIDs(newRoots)
            nodesByID = nodesByID.filter { liveIDs.contains($0.key) }

            let needsFullReload = old == nil || repoChanged || oldRootIDs != newRootIDs
            var structureChanged = needsFullReload
            if needsFullReload {
                outlineView.reloadData()
                for sectionNode in rootNodes {
                    guard case .section(let kind, _, _) = sectionNode.payload else { continue }
                    let shouldExpand = !kind.isCollapsible || (value.sectionExpanded[kind] ?? true)
                    if shouldExpand {
                        outlineView.expandItem(sectionNode, expandChildren: false)
                    } else {
                        outlineView.collapseItem(sectionNode, collapseChildren: false)
                    }
                }
                restoreExpandedFolders(in: rootNodes)
            } else {
                // Reload only expanded parents whose child lists changed, keeping untouched subtrees and animations intact.
                if reconcileChildren(of: newRoots, oldChildrenByID: oldChildrenByID) {
                    structureChanged = true
                }
                // Re-apply expanded folders inside reloaded subtrees.
                restoreExpandedFolders(in: newRoots)
                // Animate section expand/collapse if @AppStorage changed externally.
                syncSectionExpansions(old: old, new: value)
            }

            let selectionChanged = old?.selectedDestinations != value.selectedDestinations
            if structureChanged || selectionChanged {
                syncSelectionToOutline(value.selectedDestinations)
            }
            let contentChanged = structureChanged
                || selectionChanged
                || old?.digest != value.digest
                || old?.filter != value.filter
                || old?.sectionExpanded != value.sectionExpanded
            if contentChanged {
                refreshVisibleCells()
            }
        }

        private func scrollToTop(_ scroll: NSScrollView) {
            let clip = scroll.contentView
            var origin = clip.bounds.origin
            origin.y = -clip.contentInsets.top
            clip.scroll(to: clip.constrainBoundsRect(NSRect(origin: origin, size: clip.bounds.size)).origin)
            scroll.reflectScrolledClipView(clip)
        }

        // MARK: - Tree Construction

        private func node(id: String, payload: SidebarNodePayload, children: [SidebarOutlineNode] = []) -> SidebarOutlineNode {
            if let existing = nodesByID[id] {
                existing.payload = payload
                existing.children = children
                return existing
            }
            let created = SidebarOutlineNode(id: id, payload: payload, children: children)
            nodesByID[id] = created
            return created
        }

        private func buildTree(from value: SidebarOutlineView) -> [SidebarOutlineNode] {
            let store = value.store
            let snapshot = store.snapshot
            let outline = value.outline
            var sections: [SidebarOutlineNode] = []

            // 1. Workspace (always expanded)
            let workspaceChildren: [SidebarOutlineNode] = [
                node(
                    id: "dest:workingCopy",
                    payload: .destination(
                        .workingCopy,
                        title: String(localized: "Working Copy"),
                        icon: "square.and.pencil",
                        bold: !store.changes.isEmpty,
                        countBadge: store.changes.isEmpty ? nil : store.changes.count,
                        countStyle: .workingCopy,
                        dropTarget: .workingCopy
                    )
                ),
                node(
                    id: "dest:history",
                    payload: .destination(
                        .history,
                        title: String(localized: "History"),
                        icon: "clock.arrow.circlepath"
                    )
                ),
                node(
                    id: "dest:stashes",
                    payload: .destination(
                        .stashes,
                        title: String(localized: "Stashes"),
                        icon: "tray.full",
                        countBadge: (snapshot?.stashes.count ?? 0) > 0 ? snapshot?.stashes.count : nil,
                        countStyle: .pill,
                        dropTarget: .stashes
                    )
                )
            ]
            sections.append(node(
                id: "section:workspace",
                payload: .section(.workspace, collapsedHead: nil, dropTarget: nil),
                children: workspaceChildren
            ))

            // 2. Branches
            let branchCollapsedHead = outline.currentInBranches.flatMap { ref in
                BranchSyncStatus.current(ref, snapshot: snapshot).map { (ref, $0) }
            }
            var branchChildren: [SidebarOutlineNode] = outline.pinned.map { ref in
                referenceNode(ref, scope: "pinned", title: ref.name, icon: "pin", snapshot: snapshot)
            }
            branchChildren.append(contentsOf: outline.branches.map {
                referenceTreeNode($0, scope: "branches", leafIcon: "arrow.triangle.branch", snapshot: snapshot)
            })
            sections.append(node(
                id: "section:branches",
                payload: .section(.branches, collapsedHead: branchCollapsedHead, dropTarget: .branches),
                children: branchChildren
            ))

            // 3. Archived Branches (shown only when non-empty)
            if !outline.archived.isEmpty {
                let archivedCollapsedHead = outline.currentInArchived.flatMap { ref in
                    BranchSyncStatus.current(ref, snapshot: snapshot).map { (ref, $0) }
                }
                let archivedChildren = outline.archived.map {
                    referenceTreeNode($0, scope: "archived", leafIcon: "archivebox", snapshot: snapshot)
                }
                sections.append(node(
                    id: "section:archived",
                    payload: .section(.archived, collapsedHead: archivedCollapsedHead, dropTarget: nil),
                    children: archivedChildren
                ))
            }

            // 4. Remotes
            let remoteNames = snapshot?.remotes ?? []
            var remoteChildren: [SidebarOutlineNode] = remoteNames.map { remote in
                let children = (outline.remotes[remote] ?? []).map {
                    referenceTreeNode($0, scope: "remote:\(remote)", leafIcon: "arrow.triangle.branch", snapshot: nil)
                }
                return node(
                    id: "remote-root:\(remote)",
                    payload: .remoteRoot(name: remote),
                    children: children
                )
            }
            if remoteNames.isEmpty {
                remoteChildren.append(node(
                    id: "action:addRemote",
                    payload: .action(.addRemote, title: String(localized: "Add Remote…"), icon: "plus.circle", enabled: true)
                ))
            }
            sections.append(node(
                id: "section:remotes",
                payload: .section(.remotes, collapsedHead: nil, dropTarget: nil),
                children: remoteChildren
            ))

            // 5. Tags
            var tagChildren = outline.tags.map {
                referenceTreeNode($0, scope: "tags", leafIcon: "tag", snapshot: nil)
            }
            if outline.tags.isEmpty {
                if value.filter.isEmpty {
                    tagChildren.append(node(
                        id: "action:newTag",
                        payload: .action(.newTag, title: String(localized: "New Tag…"), icon: "plus.circle", enabled: snapshot?.hasHEAD == true)
                    ))
                } else {
                    tagChildren.append(node(
                        id: "placeholder:noMatchingTags",
                        payload: .placeholder(String(localized: "No matching tags"))
                    ))
                }
            }
            sections.append(node(
                id: "section:tags",
                payload: .section(.tags, collapsedHead: nil, dropTarget: .tags),
                children: tagChildren
            ))

            // 6. Related Repositories
            let linkedWorktreeCount = store.worktrees.filter { !$0.isMain && !$0.isBare }.count
            var relatedChildren: [SidebarOutlineNode] = [
                node(
                    id: "dest:worktrees",
                    payload: .destination(
                        .worktrees,
                        title: String(localized: "Worktrees"),
                        icon: "folder.badge.gearshape",
                        countBadge: linkedWorktreeCount > 0 ? linkedWorktreeCount : nil,
                        countStyle: .pill
                    )
                )
            ]
            if store.worktrees.count > 1 {
                for entry in store.worktrees where !entry.isBare {
                    let isCurrent = entry.path == snapshot?.root.path
                    relatedChildren.append(node(
                        id: "dest:worktree:\(entry.path)",
                        payload: .worktree(
                            entry: entry,
                            title: store.worktreeTitle(entry),
                            location: store.worktreePresentation.location(for: entry),
                            branchTooltip: store.worktreePresentation.branch(for: entry) ?? String(localized: "Detached HEAD"),
                            isCurrent: isCurrent
                        )
                    ))
                }
            }
            relatedChildren.append(node(
                id: "dest:submodules",
                payload: .destination(
                    .submodules,
                    title: String(localized: "Submodules"),
                    icon: "shippingbox",
                    countBadge: store.submodules.count > 0 ? store.submodules.count : nil,
                    countStyle: .pill
                )
            ))
            for entry in store.submodules {
                relatedChildren.append(node(
                    id: "submodule:\(entry.id)",
                    payload: .submodule(entry)
                ))
            }
            sections.append(node(
                id: "section:related",
                payload: .section(.related, collapsedHead: nil, dropTarget: nil),
                children: relatedChildren
            ))

            // 7. Tools
            var toolChildren: [SidebarOutlineNode] = []
            let hostedLinks = store.hostedRemoteLinks
            if !hostedLinks.isEmpty {
                let title: String
                if hostedLinks.count == 1, let first = hostedLinks.first {
                    title = first.repository.provider == .github
                        ? String(localized: "Pull Requests on GitHub")
                        : String(localized: "Merge Requests on GitLab")
                } else {
                    title = String(localized: "Pull / Merge Requests on Web")
                }
                toolChildren.append(node(
                    id: "action:hostedReview",
                    payload: .action(.hostedReview(hostedLinks), title: title, icon: "arrow.up.right.square", enabled: true)
                ))
            }
            toolChildren.append(node(
                id: "dest:branchesReview",
                payload: .destination(.branchesReview, title: String(localized: "Branches Review"), icon: "arrow.left.arrow.right")
            ))
            toolChildren.append(node(
                id: "dest:reflog",
                payload: .destination(.reflog, title: String(localized: "Reflog"), icon: "list.bullet.rectangle")
            ))
            sections.append(node(
                id: "section:tools",
                payload: .section(.tools, collapsedHead: nil, dropTarget: nil),
                children: toolChildren
            ))

            return sections
        }

        private func referenceNode(_ ref: Reference, scope: String, title: String, icon: String, snapshot: RepositorySnapshot?) -> SidebarOutlineNode {
            let syncStatus = BranchSyncStatus.current(ref, snapshot: snapshot)
            return node(
                id: "ref:\(scope):\(ref.fullName)",
                payload: .reference(ref, title: title, icon: icon, syncStatus: syncStatus)
            )
        }

        private func referenceTreeNode(_ refNode: ReferenceNode, scope: String, leafIcon: String, snapshot: RepositorySnapshot?) -> SidebarOutlineNode {
            if let ref = refNode.reference {
                return referenceNode(ref, scope: scope, title: refNode.name, icon: leafIcon, snapshot: snapshot)
            }
            let children = (refNode.children ?? []).map {
                referenceTreeNode($0, scope: scope, leafIcon: leafIcon, snapshot: snapshot)
            }
            let collapsedHead = refNode.currentReference.flatMap { ref in
                BranchSyncStatus.current(ref, snapshot: snapshot).map { (ref, $0) }
            }
            return node(
                id: "folder:\(scope):\(refNode.id)",
                payload: .folder(name: refNode.name, collapsedHead: collapsedHead),
                children: children
            )
        }

        // MARK: - Reconciliation & Expansion

        @discardableResult
        private func reconcileChildren(of nodes: [SidebarOutlineNode], oldChildrenByID: [String: [String]]) -> Bool {
            var changed = false
            for node in nodes {
                let row = outlineView.row(forItem: node)
                guard row >= 0 else { continue }
                let oldIDs = oldChildrenByID[node.id]
                let newIDs = node.children.map(\.id)
                if oldIDs != newIDs {
                    // Reload even when collapsed so AppKit's cached child count and items stay fresh on next expand.
                    outlineView.reloadItem(node, reloadChildren: true)
                    changed = true
                } else if outlineView.isItemExpanded(node),
                          reconcileChildren(of: node.children, oldChildrenByID: oldChildrenByID) {
                    changed = true
                }
            }
            return changed
        }

        private func restoreExpandedFolders(in nodes: [SidebarOutlineNode]) {
            for node in nodes {
                guard outlineView.row(forItem: node) >= 0 else { continue }
                if node.isExpandableContainer {
                    if expandedFolders.contains(node.id), !outlineView.isItemExpanded(node) {
                        outlineView.expandItem(node, expandChildren: false)
                    }
                }
                if outlineView.isItemExpanded(node) {
                    restoreExpandedFolders(in: node.children)
                }
            }
        }

        private func syncSectionExpansions(old: SidebarOutlineView?, new: SidebarOutlineView) {
            for sectionNode in rootNodes {
                guard case .section(let kind, _, _) = sectionNode.payload, kind.isCollapsible else { continue }
                // Skip syncing while a user-initiated section animation is in flight (AppStorage persists on completion).
                if pendingSectionTargets[kind] != nil { continue }
                let desired = new.sectionExpanded[kind] ?? true
                if outlineView.isItemExpanded(sectionNode) != desired {
                    let shouldAnimate = old != nil && !new.reduceMotion
                    setExpanded(desired, for: sectionNode, animated: shouldAnimate, completion: nil)
                }
            }
        }

        private func setExpanded(
            _ expand: Bool,
            for node: SidebarOutlineNode,
            animated: Bool,
            completion: (@MainActor @Sendable () -> Void)? = nil
        ) {
            guard outlineView.isItemExpanded(node) != expand else {
                completion?()
                return
            }

            if !expand {
                clearSelectedDescendants(of: node)
            }

            let row = outlineView.row(forItem: node)
            let performToggle = {
                if animated,
                   row >= 0,
                   let rowView = self.outlineView.rowView(atRow: row, makeIfNecessary: true),
                   let toggleButton = rowView.subviews.first(where: { $0 is NSButton }) as? NSButton,
                   let action = toggleButton.action {
                    // Firing the row's native outline disclosure/show-hide button invokes AppKit's clipped slide animation
                    // symmetrically for both collapse and expand, preserving all nested expanded folders automatically.
                    _ = toggleButton.sendAction(action, to: toggleButton.target)
                }
                if self.outlineView.isItemExpanded(node) != expand {
                    if expand {
                        self.outlineView.expandItem(node, expandChildren: false)
                    } else {
                        self.outlineView.collapseItem(node, collapseChildren: false)
                    }
                }
            }

            if animated {
                NSAnimationContext.runAnimationGroup({ context in
                    context.duration = 0.22
                    context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                    performToggle()
                }, completionHandler: {
                    guard let completion else { return }
                    Task { @MainActor in
                        completion()
                    }
                })
            } else {
                performToggle()
                completion?()
            }

            if expand, let selected = input?.selectedDestinations {
                syncSelectionToOutline(selected)
            }
            refreshCell(for: node, animatedChevron: animated && node.isCollapsibleSection)
        }

        func toggleExpansion(of node: SidebarOutlineNode, animated: Bool) {
            guard node.isCollapsibleSection || node.isExpandableContainer else { return }
            let target = !outlineView.isItemExpanded(node)
            let shouldAnimate = animated && !(input?.reduceMotion ?? false)

            if node.isExpandableContainer {
                if target { expandedFolders.insert(node.id) }
                else { expandedFolders.remove(node.id) }
            }

            var completion: (@MainActor @Sendable () -> Void)? = nil
            if case .section(let kind, _, _) = node.payload, kind.isCollapsible {
                let generation = (sectionToggleGenerations[kind] ?? 0) + 1
                sectionToggleGenerations[kind] = generation
                pendingSectionTargets[kind] = target
                // Persist @AppStorage only after NSOutlineView's expand/collapse animation finishes so SwiftUI's
                // non-animated updateNSView/layout pass cannot interrupt a newly started insertRows animation.
                completion = { [weak self] in
                    guard let self, self.sectionToggleGenerations[kind] == generation else { return }
                    self.pendingSectionTargets.removeValue(forKey: kind)
                    self.input?.onToggleSection(kind, target)
                }
            }

            let wasUpdating = updating
            updating = true
            setExpanded(target, for: node, animated: shouldAnimate, completion: completion)
            updating = wasUpdating
        }

        private func clearSelectedDescendants(of parent: SidebarOutlineNode) {
            let selected = outlineView.selectedRowIndexes
            guard !selected.isEmpty else { return }
            var toDeselect = IndexSet()
            for row in selected {
                guard let candidate = outlineView.item(atRow: row) as? SidebarOutlineNode else { continue }
                if isDescendant(candidate, of: parent) {
                    toDeselect.insert(row)
                }
            }
            guard !toDeselect.isEmpty else { return }
            let previousSuppress = suppressingCollapseSelectionSync
            suppressingCollapseSelectionSync = true
            for row in toDeselect {
                outlineView.deselectRow(row)
            }
            suppressingCollapseSelectionSync = previousSuppress
        }

        private func isDescendant(_ candidate: SidebarOutlineNode, of ancestor: SidebarOutlineNode) -> Bool {
            var current = outlineView.parent(forItem: candidate) as? SidebarOutlineNode
            while let parent = current {
                if parent === ancestor { return true }
                current = outlineView.parent(forItem: parent) as? SidebarOutlineNode
            }
            return false
        }

        // MARK: - Selection Sync

        private func syncSelectionToOutline(_ destinations: Set<Destination>) {
            var desiredIndexes = IndexSet()
            var hasWorktreeDetailRow = false
            var worktreesOverviewRow: Int?
            for row in 0..<outlineView.numberOfRows {
                guard let node = outlineView.item(atRow: row) as? SidebarOutlineNode,
                      let destination = node.destination else { continue }
                if case .worktree = destination { hasWorktreeDetailRow = true }
                if destination == .worktrees { worktreesOverviewRow = row }
                if destinations.contains(destination) {
                    desiredIndexes.insert(row)
                }
            }
            // In single-worktree repositories, individual `.worktree(path)` rows are omitted; keep `Worktrees` selected.
            if desiredIndexes.isEmpty,
               !hasWorktreeDetailRow,
               let overviewRow = worktreesOverviewRow,
               destinations.contains(where: { if case .worktree = $0 { return true }; return false }) {
                desiredIndexes.insert(overviewRow)
            }
            if outlineView.selectedRowIndexes != desiredIndexes {
                outlineView.selectRowIndexes(desiredIndexes, byExtendingSelection: false)
            }
        }

        private func refreshVisibleCells() {
            let visible = outlineView.rows(in: outlineView.visibleRect)
            let range: Range<Int>
            if visible.location != NSNotFound, visible.length > 0 {
                range = visible.location..<min(outlineView.numberOfRows, NSMaxRange(visible))
            } else {
                range = 0..<outlineView.numberOfRows
            }
            for row in range {
                guard let node = outlineView.item(atRow: row) as? SidebarOutlineNode,
                      let view = outlineView.view(atColumn: 0, row: row, makeIfNecessary: false) else { continue }
                configureCell(view, for: node, row: row, animatedChevron: false)
            }
        }

        private func refreshCell(for node: SidebarOutlineNode, animatedChevron: Bool) {
            let row = outlineView.row(forItem: node)
            guard row >= 0, let view = outlineView.view(atColumn: 0, row: row, makeIfNecessary: false) else { return }
            configureCell(view, for: node, row: row, animatedChevron: animatedChevron)
        }

        // MARK: - Actions & Context Menu

        @objc private func handleDoubleClick(_ sender: Any?) {
            guard let input else { return }
            let clicked = outlineView.clickedRow
            guard clicked >= 0, let node = outlineView.item(atRow: clicked) as? SidebarOutlineNode,
                  let destination = node.destination else { return }
            let selection: Set<Destination>
            if outlineView.selectedRowIndexes.contains(clicked) {
                let selected = Set(outlineView.selectedRowIndexes.compactMap {
                    (outlineView.item(atRow: $0) as? SidebarOutlineNode)?.destination
                })
                selection = selected.isEmpty ? [destination] : selected
            } else {
                selection = [destination]
            }
            input.store.activateSidebarSelection(selection)
        }

        func activateCurrentSelection() -> Bool {
            guard let input else { return false }
            let selection = Set(outlineView.selectedRowIndexes.compactMap {
                (outlineView.item(atRow: $0) as? SidebarOutlineNode)?.destination
            })
            guard !selection.isEmpty else { return false }
            input.store.activateSidebarSelection(selection)
            return true
        }

        func handleActionRowClick(_ node: SidebarOutlineNode, at row: Int) {
            guard let input else { return }
            switch node.payload {
            case .action(let kind, _, _, let enabled):
                guard enabled else { return }
                switch kind {
                case .addRemote:
                    input.store.manage(.addRemote)
                case .newTag:
                    input.store.manage(.createTag("HEAD"))
                case .hostedReview(let links):
                    if links.count == 1, let first = links.first {
                        NSWorkspace.shared.open(first.repository.reviewsWebURL)
                    } else if links.count > 1 {
                        let menu = NSHostingMenu(rootView: SidebarHostedLinksMenu(links: links))
                        let rect = outlineView.rect(ofRow: row)
                        menu.popUp(positioning: nil, at: NSPoint(x: rect.minX + 16, y: rect.maxY), in: outlineView)
                    }
                }
            case .submodule(let entry):
                if entry.initialized {
                    input.store.openSubmodule(entry)
                } else {
                    input.store.manageSubmodule(.manage(entry, .initialize))
                }
            default:
                break
            }
        }

        func menu(for row: Int) -> NSMenu? {
            guard let input, row >= 0, let node = outlineView.item(atRow: row) as? SidebarOutlineNode else { return nil }
            let store = input.store
            switch node.payload {
            case .remoteRoot(let remote):
                guard let value = store.managedRemotes.first(where: { $0.name == remote }) else { return nil }
                return NSHostingMenu(rootView: SidebarRemoteContextActions(store: store, remote: value))
            case .submodule(let entry):
                return NSHostingMenu(rootView: SubmoduleContextActions(store: store, entry: entry))
            default:
                guard let clickedDestination = node.destination else { return nil }
                let destinations: Set<Destination>
                if outlineView.selectedRowIndexes.contains(row) {
                    let selected = Set(outlineView.selectedRowIndexes.compactMap {
                        (outlineView.item(atRow: $0) as? SidebarOutlineNode)?.destination
                    })
                    destinations = selected.isEmpty ? [clickedDestination] : selected
                } else {
                    destinations = [clickedDestination]
                }
                let selection = SidebarContextSelection(destinations, references: store.snapshot?.references ?? [])
                // Avoid returning an empty menu for destinations without context actions (e.g. History, Stashes, Reflog).
                if destinations.count == 1 {
                    switch clickedDestination {
                    case .reference, .workingCopy, .worktree, .worktrees, .submodules:
                        break
                    default:
                        return nil
                    }
                }
                return NSHostingMenu(rootView: SidebarSelectionContextActions(
                    store: store,
                    selection: selection,
                    repositoryToken: store.repositoryToken
                ))
            }
        }

        // MARK: - NSOutlineViewDataSource

        func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
            guard let node = item as? SidebarOutlineNode else { return rootNodes.count }
            return node.children.count
        }

        func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
            guard let node = item as? SidebarOutlineNode else { return rootNodes[index] }
            return node.children[index]
        }

        func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
            guard let node = item as? SidebarOutlineNode else { return false }
            return node.isExpandable
        }

        func outlineView(_ outlineView: NSOutlineView, pasteboardWriterForItem item: Any) -> (any NSPasteboardWriting)? {
            guard let input, !input.store.isBusy,
                  let node = item as? SidebarOutlineNode,
                  case .reference(let ref, _, _, _) = node.payload,
                  let data = try? JSONEncoder().encode(input.store.makeDragToken(.reference(ref))) else { return nil }
            let pbItem = NSPasteboardItem()
            pbItem.setData(data, forType: dragPasteboardType)
            return pbItem
        }

        func outlineView(_ outlineView: NSOutlineView, validateDrop info: any NSDraggingInfo, proposedItem item: Any?, proposedChildIndex index: Int) -> NSDragOperation {
            guard let input,
                  index == NSOutlineViewDropOnItemIndex,
                  let node = item as? SidebarOutlineNode,
                  let target = node.dropTarget,
                  let tokens = readDragTokens(from: info.draggingPasteboard),
                  input.store.canAcceptDrop(tokens, on: target) else { return [] }
            let mask = info.draggingSourceOperationMask
            if mask.contains(.copy) { return .copy }
            if mask.contains(.move) { return .move }
            return []
        }

        func outlineView(_ outlineView: NSOutlineView, acceptDrop info: any NSDraggingInfo, item: Any?, childIndex index: Int) -> Bool {
            guard let input,
                  index == NSOutlineViewDropOnItemIndex,
                  let node = item as? SidebarOutlineNode,
                  let target = node.dropTarget,
                  let tokens = readDragTokens(from: info.draggingPasteboard) else { return false }
            return input.store.acceptDrop(tokens, on: target)
        }

        private func readDragTokens(from pasteboard: NSPasteboard) -> [PicoDragToken]? {
            let items = pasteboard.pasteboardItems ?? []
            guard !items.isEmpty, items.count <= 512 else { return nil }
            var tokens: [PicoDragToken] = []
            for item in items {
                guard let data = item.data(forType: dragPasteboardType), data.count <= 512,
                      let token = try? JSONDecoder().decode(PicoDragToken.self, from: data) else { return nil }
                tokens.append(token)
            }
            return tokens
        }

        // MARK: - NSOutlineViewDelegate

        func outlineView(_ outlineView: NSOutlineView, isGroupItem item: Any) -> Bool {
            guard let node = item as? SidebarOutlineNode else { return false }
            return node.isSection
        }

        func outlineView(_ outlineView: NSOutlineView, rowViewForItem item: Any) -> NSTableRowView? {
            guard let node = item as? SidebarOutlineNode, node.isSection else { return nil }
            if let reused = outlineView.makeView(withIdentifier: SidebarOutlineRowView.reuseID, owner: nil) as? SidebarOutlineRowView {
                return reused
            }
            let rowView = SidebarOutlineRowView()
            rowView.identifier = SidebarOutlineRowView.reuseID
            return rowView
        }

        func outlineView(_ outlineView: NSOutlineView, shouldShowOutlineCellForItem item: Any) -> Bool {
            guard let node = item as? SidebarOutlineNode else { return false }
            if case .section(let kind, _, _) = node.payload { return kind.isCollapsible }
            return true
        }

        func outlineView(_ outlineView: NSOutlineView, shouldCollapseItem item: Any) -> Bool {
            guard let node = item as? SidebarOutlineNode else { return true }
            if case .section(let kind, _, _) = node.payload { return kind.isCollapsible }
            return true
        }

        func outlineView(_ outlineView: NSOutlineView, shouldSelectItem item: Any) -> Bool {
            guard let node = item as? SidebarOutlineNode else { return false }
            if case .worktree(let entry, _, _, _, _) = node.payload, entry.prunable != nil {
                return false
            }
            return node.destination != nil
        }

        func outlineView(_ outlineView: NSOutlineView, heightOfRowByItem item: Any) -> CGFloat {
            guard let node = item as? SidebarOutlineNode else { return 28 }
            switch node.payload {
            case .section: return 24
            case .worktree: return 38
            default: return 28
            }
        }

        func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
            guard let node = item as? SidebarOutlineNode else { return nil }
            let row = outlineView.row(forItem: node)
            let cell: NSView
            switch node.payload {
            case .section:
                let view = outlineView.makeView(withIdentifier: SidebarSectionHeaderCellView.reuseID, owner: nil) as? SidebarSectionHeaderCellView
                    ?? SidebarSectionHeaderCellView()
                view.onToggle = { [weak self, weak node] in
                    guard let self, let node else { return }
                    self.toggleExpansion(of: node, animated: true)
                }
                cell = view
            case .worktree:
                cell = outlineView.makeView(withIdentifier: SidebarWorktreeCellView.reuseID, owner: nil) as? SidebarWorktreeCellView
                    ?? SidebarWorktreeCellView()
            default:
                cell = outlineView.makeView(withIdentifier: SidebarRowCellView.reuseID, owner: nil) as? SidebarRowCellView
                    ?? SidebarRowCellView()
            }
            configureCell(cell, for: node, row: row, animatedChevron: false)
            return cell
        }

        private func configureCell(_ view: NSView, for node: SidebarOutlineNode, row: Int, animatedChevron: Bool) {
            let isSelected = row >= 0 && outlineView.selectedRowIndexes.contains(row)
            let isExpanded = outlineView.isItemExpanded(node)

            switch (node.payload, view) {
            case (.section(let kind, let collapsedHead, _), let header as SidebarSectionHeaderCellView):
                header.configure(
                    title: kind.localizedTitle,
                    isCollapsible: kind.isCollapsible,
                    isExpanded: isExpanded,
                    collapsedHead: isExpanded ? nil : collapsedHead,
                    animatedChevron: animatedChevron && !(input?.reduceMotion ?? false)
                )
            case (.worktree(let entry, let title, let location, let branchTooltip, let isCurrent), let wtCell as SidebarWorktreeCellView):
                wtCell.configure(
                    entry: entry,
                    title: title,
                    location: location,
                    branchTooltip: branchTooltip,
                    isCurrent: isCurrent,
                    isRowSelected: isSelected
                )
            case (.destination(_, let title, let icon, let bold, let countBadge, let countStyle, _), let rowCell as SidebarRowCellView):
                rowCell.configure(
                    title: title,
                    icon: icon,
                    iconTint: .secondaryLabelColor,
                    isBold: bold,
                    textTone: .primary,
                    leadingIndent: 0,
                    countBadge: countBadge,
                    countStyle: countStyle,
                    headBadge: nil,
                    isRowSelected: isSelected,
                    isEnabled: true,
                    toolTip: nil
                )
            case (.reference(let ref, let title, let icon, let syncStatus), let rowCell as SidebarRowCellView):
                let iconTint: NSColor = ref.isCurrent && !isSelected ? .controlAccentColor : .secondaryLabelColor
                let badge = syncStatus.map { SidebarHeadBadgeContent(status: $0, containedBranchName: nil) }
                let tip = ref.name + (ref.isCurrent ? String(localized: " · Current branch") : String(localized: " · Click to preview history"))
                rowCell.configure(
                    title: title,
                    icon: icon,
                    iconTint: iconTint,
                    isBold: false,
                    textTone: .primary,
                    leadingIndent: 0,
                    countBadge: nil,
                    countStyle: .pill,
                    headBadge: badge,
                    isRowSelected: isSelected,
                    isEnabled: true,
                    toolTip: tip
                )
            case (.folder(let name, let collapsedHead), let rowCell as SidebarRowCellView):
                let badge = (!isExpanded ? collapsedHead : nil).map {
                    SidebarHeadBadgeContent(status: $0.1, containedBranchName: $0.0.name)
                }
                rowCell.configure(
                    title: name,
                    icon: "folder",
                    iconTint: .secondaryLabelColor,
                    isBold: false,
                    textTone: .primary,
                    leadingIndent: 0,
                    countBadge: nil,
                    countStyle: .pill,
                    headBadge: badge,
                    isRowSelected: false,
                    isEnabled: true,
                    toolTip: nil
                )
            case (.remoteRoot(let name), let rowCell as SidebarRowCellView):
                rowCell.configure(
                    title: name,
                    icon: "cloud",
                    iconTint: .secondaryLabelColor,
                    isBold: false,
                    textTone: .primary,
                    leadingIndent: 0,
                    countBadge: nil,
                    countStyle: .pill,
                    headBadge: nil,
                    isRowSelected: false,
                    isEnabled: true,
                    toolTip: nil
                )
            case (.submodule(let entry), let rowCell as SidebarRowCellView):
                rowCell.configure(
                    title: entry.path,
                    icon: "shippingbox",
                    iconTint: .secondaryLabelColor,
                    isBold: false,
                    textTone: .primary,
                    leadingIndent: 12,
                    countBadge: nil,
                    countStyle: .pill,
                    headBadge: nil,
                    isRowSelected: false,
                    isEnabled: true,
                    toolTip: nil
                )
            case (.action(let kind, let title, let icon, let enabled), let rowCell as SidebarRowCellView):
                let isHosted: Bool
                if case .hostedReview = kind { isHosted = true } else { isHosted = false }
                rowCell.configure(
                    title: title,
                    icon: icon,
                    iconTint: .secondaryLabelColor,
                    isBold: false,
                    textTone: isHosted ? .primary : .secondary,
                    leadingIndent: 0,
                    countBadge: nil,
                    countStyle: .pill,
                    headBadge: nil,
                    isRowSelected: false,
                    isEnabled: enabled,
                    toolTip: isHosted ? String(localized: "Open in your browser") : nil
                )
            case (.placeholder(let title), let rowCell as SidebarRowCellView):
                rowCell.configure(
                    title: title,
                    icon: nil,
                    iconTint: .tertiaryLabelColor,
                    isBold: false,
                    textTone: .tertiary,
                    leadingIndent: 0,
                    countBadge: nil,
                    countStyle: .pill,
                    headBadge: nil,
                    isRowSelected: false,
                    isEnabled: true,
                    toolTip: nil
                )
            default:
                break
            }
        }

        func outlineViewSelectionDidChange(_ notification: Notification) {
            refreshVisibleCells()
            guard !updating, !suppressingCollapseSelectionSync, let input else { return }
            let destinations = Set(outlineView.selectedRowIndexes.compactMap { row in
                (outlineView.item(atRow: row) as? SidebarOutlineNode)?.destination
            })
            // Ignore programmatic test selection of non-selectable items (e.g. Right Arrow expansion on remote roots).
            if destinations.isEmpty, !outlineView.selectedRowIndexes.isEmpty { return }
            input.onSelectionChange(destinations)
        }

        func outlineViewItemWillCollapse(_ notification: Notification) {
            guard let node = notification.userInfo?["NSObject"] as? SidebarOutlineNode else { return }
            clearSelectedDescendants(of: node)
        }

        func outlineViewItemDidCollapse(_ notification: Notification) {
            guard let node = notification.userInfo?["NSObject"] as? SidebarOutlineNode else { return }
            guard !updating else { return }
            if node.isExpandableContainer {
                expandedFolders.remove(node.id)
            } else if case .section(let kind, _, _) = node.payload, kind.isCollapsible {
                input?.onToggleSection(kind, false)
            }
            refreshCell(for: node, animatedChevron: true)
        }

        func outlineViewItemDidExpand(_ notification: Notification) {
            guard let node = notification.userInfo?["NSObject"] as? SidebarOutlineNode else { return }
            guard !updating else { return }
            if node.isExpandableContainer {
                expandedFolders.insert(node.id)
            } else if case .section(let kind, _, _) = node.payload, kind.isCollapsible {
                input?.onToggleSection(kind, true)
            }
            let wasUpdating = updating
            updating = true
            if let selected = input?.selectedDestinations {
                syncSelectionToOutline(selected)
            }
            updating = wasUpdating
            refreshCell(for: node, animatedChevron: true)
        }
    }
}

// MARK: - Model & Node Types

private enum SidebarCountStyle {
    case workingCopy
    case pill
}

private enum SidebarActionKind {
    case addRemote
    case newTag
    case hostedReview([HostedRemoteLink])
}

private enum SidebarNodePayload {
    case section(SidebarSectionKind, collapsedHead: (Reference, BranchSyncStatus)?, dropTarget: PicoDropTarget?)
    case destination(
        Destination,
        title: String,
        icon: String,
        bold: Bool = false,
        countBadge: Int? = nil,
        countStyle: SidebarCountStyle = .pill,
        dropTarget: PicoDropTarget? = nil
    )
    case reference(Reference, title: String, icon: String, syncStatus: BranchSyncStatus?)
    case folder(name: String, collapsedHead: (Reference, BranchSyncStatus)?)
    case remoteRoot(name: String)
    case worktree(entry: ManagedWorktree, title: String, location: String, branchTooltip: String, isCurrent: Bool)
    case submodule(ManagedSubmodule)
    case action(SidebarActionKind, title: String, icon: String, enabled: Bool)
    case placeholder(String)
}

@MainActor final class SidebarOutlineNode: NSObject {
    let id: String
    fileprivate var payload: SidebarNodePayload
    var children: [SidebarOutlineNode]

    fileprivate init(id: String, payload: SidebarNodePayload, children: [SidebarOutlineNode] = []) {
        self.id = id
        self.payload = payload
        self.children = children
        super.init()
    }

    override var hash: Int { id.hashValue }
    override func isEqual(_ object: Any?) -> Bool {
        guard let other = object as? SidebarOutlineNode else { return false }
        return id == other.id
    }

    var isSection: Bool {
        if case .section = payload { return true }
        return false
    }

    var isCollapsibleSection: Bool {
        if case .section(let kind, _, _) = payload { return kind.isCollapsible }
        return false
    }

    var isExpandableContainer: Bool {
        switch payload {
        case .folder, .remoteRoot: return true
        default: return false
        }
    }

    var isExpandable: Bool {
        switch payload {
        case .section, .folder, .remoteRoot: return true
        default: return false
        }
    }

    var destination: Destination? {
        switch payload {
        case .destination(let destination, _, _, _, _, _, _): return destination
        case .reference(let ref, _, _, _): return .reference(ref.fullName)
        case .worktree(let entry, _, _, _, _): return .worktree(entry.path)
        default: return nil
        }
    }

    var dropTarget: PicoDropTarget? {
        switch payload {
        case .section(_, _, let target): return target
        case .destination(_, _, _, _, _, _, let target): return target
        case .remoteRoot(let name): return .remote(name)
        case .reference(let ref, _, _, _): return .reference(ref)
        default: return nil
        }
    }

    var isActionRow: Bool {
        switch payload {
        case .action, .submodule: return true
        default: return false
        }
    }
}

// MARK: - Custom NSOutlineView Subclass

/// Keeps the sidebar on overlay scrollers even when macOS "Show scroll bars: Always" (.legacy) is enabled.
/// Legacy scrollers shrink the outline view's width when content crosses the viewport height during an expand,
/// which triggers `resizeSubviews` mid-insert and cancels AppKit's `NSTableRowData` expand animation.
private final class SidebarNSScrollView: NSScrollView {
    override var scrollerStyle: NSScroller.Style {
        get { super.scrollerStyle }
        set { super.scrollerStyle = .overlay }
    }
}

/// Group row view that keeps AppKit's hover show/hide proxy at zero size and locks the section header cell
/// to a fixed horizontal inset so hovering a section never shrinks the cell or shifts its trailing chevron.
private final class SidebarOutlineRowView: NSTableRowView {
    static let reuseID = NSUserInterfaceItemIdentifier("SidebarGroupRow")

    override func layout() {
        super.layout()
        guard isGroupRowStyle else { return }
        let horizontalInset: CGFloat = 14
        for subview in subviews {
            if subview is SilentOutlineToggleButton {
                subview.frame = .zero
            } else if subview is SidebarSectionHeaderCellView {
                subview.frame = NSRect(
                    x: horizontalInset,
                    y: 0,
                    width: max(0, bounds.width - horizontalInset * 2),
                    height: bounds.height
                )
            }
        }
    }
}

/// Non-drawing, never-hidden proxy for AppKit's group Show/Hide button so collapsible sections use
/// NSOutlineView's native clipped expand/collapse animation while our header cell draws the always-visible chevron.
private final class SilentOutlineToggleButton: NSButton {
    override var isHidden: Bool {
        get { false }
        set { super.isHidden = false }
    }
    override var intrinsicContentSize: NSSize { .zero }
    override func sizeToFit() {}
    override func draw(_ dirtyRect: NSRect) {}
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func isAccessibilityElement() -> Bool { false }
}

final class SidebarNSOutlineView: NSOutlineView {
    weak var coordinator: SidebarOutlineView.Coordinator?

    override func makeView(withIdentifier identifier: NSUserInterfaceItemIdentifier, owner: Any?) -> NSView? {
        if identifier == NSOutlineView.showHideButtonIdentifier,
           let native = super.makeView(withIdentifier: identifier, owner: owner) as? NSButton {
            let proxy = SilentOutlineToggleButton(frame: .zero)
            proxy.identifier = identifier
            proxy.isBordered = false
            proxy.title = ""
            proxy.target = native.target
            proxy.action = native.action
            return proxy
        }
        return super.makeView(withIdentifier: identifier, owner: owner)
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let row = self.row(at: point)
        if row >= 0, let node = item(atRow: row) as? SidebarOutlineNode {
            if node.isCollapsibleSection {
                coordinator?.toggleExpansion(of: node, animated: true)
                return
            }
            if node.isExpandableContainer {
                let disclosureRect = frameOfOutlineCell(atRow: row)
                // Let AppKit track clicks on the native disclosure triangle natively to avoid double-toggling.
                if disclosureRect.contains(point) {
                    super.mouseDown(with: event)
                    return
                }
                coordinator?.toggleExpansion(of: node, animated: true)
                return
            }
            if node.isActionRow {
                if event.clickCount == 1 {
                    coordinator?.handleActionRowClick(node, at: row)
                }
                return
            }
        }
        super.mouseDown(with: event)
    }

    override func keyDown(with event: NSEvent) {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if modifiers.isEmpty, (event.keyCode == 36 || event.keyCode == 76) {
            if coordinator?.activateCurrentSelection() == true { return }
        }
        super.keyDown(with: event)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let point = convert(event.locationInWindow, from: nil)
        return coordinator?.menu(for: row(at: point))
    }
}

// MARK: - Context Menu Helpers

private struct SidebarRemoteContextActions: View {
    let store: RepositoryStore
    let remote: RemoteConfiguration

    var body: some View {
        Button("Fetch…") { store.manage(.fetch(remote)) }
        Button("Edit Remote…") { store.manage(.editRemote(remote)) }
        Button("Rename Remote…") { store.manage(.renameRemote(remote)) }
        Button("Remove Remote…", role: .destructive) { store.manage(.removeRemote(remote)) }
    }
}

private struct SidebarHostedLinksMenu: View {
    let links: [HostedRemoteLink]

    var body: some View {
        ForEach(links, id: \.name) { link in
            Button("\(link.name) · \(link.repository.project)") {
                NSWorkspace.shared.open(link.repository.reviewsWebURL)
            }
        }
    }
}

// MARK: - Native AppKit Cell Views

/// Layer-backed single-line label backed by `CATextLayer`.
/// Unlike `NSTextField`, `CATextLayer` retains its rendered glyphs when AppKit reparents removing
/// `NSTableRowView`s into `NSTableRowsClipView` during macOS 26 collapse animations.
private final class SidebarLabelNSView: NSView {
    private let textLayer = CATextLayer()

    var stringValue: String = "" {
        didSet {
            if oldValue != stringValue {
                invalidateIntrinsicContentSize()
                setAccessibilityValue(stringValue)
                applyTextLayer()
            }
        }
    }

    var font: NSFont = .picoRounded(ofSize: 13) {
        didSet {
            if oldValue != font {
                invalidateIntrinsicContentSize()
                applyTextLayer()
            }
        }
    }

    var textColor: NSColor = .labelColor {
        didSet { applyTextLayer() }
    }

    var alignment: NSTextAlignment = .left {
        didSet {
            if oldValue != alignment { applyTextLayer() }
        }
    }

    var truncationMode: CATextLayerTruncationMode = .middle {
        didSet {
            if oldValue != truncationMode {
                textLayer.truncationMode = truncationMode
                applyTextLayer()
            }
        }
    }

    override var isFlipped: Bool { true }
    override var wantsUpdateLayer: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        textLayer.truncationMode = truncationMode
        textLayer.isWrapped = false
        textLayer.contentsScale = NSScreen.main?.backingScaleFactor ?? 2
        // Disable CATextLayer's implicit 0.25s `contents` crossfade so selection color flips on the exact same frame.
        textLayer.actions = [
            "contents": NSNull(),
            "bounds": NSNull(),
            "position": NSNull(),
            "frame": NSNull(),
            "foregroundColor": NSNull(),
            "string": NSNull()
        ]
        layer?.addSublayer(textLayer)
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
    }

    required init?(coder: NSCoder) { nil }

    override func isAccessibilityElement() -> Bool { !isHidden && !stringValue.isEmpty }
    override func accessibilityRole() -> NSAccessibility.Role? { .staticText }
    override func accessibilityValue() -> Any? { stringValue }

    override var intrinsicContentSize: NSSize {
        let measured = (stringValue as NSString).size(withAttributes: [.font: font])
        return NSSize(width: ceil(measured.width), height: ceil(measured.height))
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyTextLayer()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        applyTextLayer()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyTextLayer()
    }

    override func layout() {
        super.layout()
        let frameChanged = textLayer.frame != bounds
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        textLayer.frame = bounds
        if frameChanged {
            textLayer.displayIfNeeded()
        }
        CATransaction.commit()
    }

    override func updateLayer() {
        applyTextLayer()
    }

    private func applyTextLayer() {
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        var resolvedCGColor = textColor.cgColor
        effectiveAppearance.performAsCurrentDrawingAppearance {
            resolvedCGColor = (textColor.usingColorSpace(.extendedSRGB) ?? textColor).cgColor
        }
        let mode: CATextLayerAlignmentMode = switch alignment {
        case .right: .right
        case .center: .center
        default: .left
        }
        // Use plain String + CATextLayer's native font/color/truncationMode; combining NSAttributedString with
        // NSParagraphStyle.lineBreakMode causes CATextLayer to drop strings wider than bounds.width.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        textLayer.contentsScale = scale
        textLayer.font = font
        textLayer.fontSize = font.pointSize
        textLayer.foregroundColor = resolvedCGColor
        textLayer.alignmentMode = mode
        textLayer.truncationMode = truncationMode
        textLayer.isWrapped = false
        textLayer.frame = bounds
        textLayer.string = stringValue
        textLayer.displayIfNeeded()
        CATransaction.commit()
    }
}

private struct SidebarHeadBadgeContent: Equatable {
    let status: BranchSyncStatus
    let containedBranchName: String?
}

private final class SidebarSectionHeaderCellView: NSTableCellView {
    static let reuseID = NSUserInterfaceItemIdentifier("SidebarSectionHeader")
    var onToggle: (() -> Void)?

    private let titleLabel = SidebarLabelNSView()
    private let badgeView = CurrentBranchBadgeNSView()
    private let chevronLayer = CAShapeLayer()
    private var isCollapsible = false
    private var isExpanded = true
    private var isHovering = false
    private var trackingAreaRef: NSTrackingArea?

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        identifier = Self.reuseID
        wantsLayer = true

        titleLabel.font = .picoRounded(ofSize: 11, weight: .semibold)
        titleLabel.textColor = .secondaryLabelColor
        titleLabel.truncationMode = .end

        // Pure CAShapeLayer chevron so AppKit never resets layer.transform during layout or initial window display.
        let path = CGMutablePath()
        path.move(to: CGPoint(x: 5.2, y: 3.5))
        path.addLine(to: CGPoint(x: 9.2, y: 7.0))
        path.addLine(to: CGPoint(x: 5.2, y: 10.5))
        chevronLayer.path = path
        chevronLayer.fillColor = nil
        chevronLayer.lineWidth = 1.35
        chevronLayer.lineCap = .round
        chevronLayer.lineJoin = .round
        chevronLayer.bounds = CGRect(x: 0, y: 0, width: 14, height: 14)
        chevronLayer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        chevronLayer.actions = [
            "position": NSNull(),
            "bounds": NSNull(),
            "strokeColor": NSNull(),
            "opacity": NSNull(),
            "hidden": NSNull()
        ]
        layer?.addSublayer(chevronLayer)

        addSubview(titleLabel)
        addSubview(badgeView)
    }

    required init?(coder: NSCoder) { nil }

    func configure(
        title: String,
        isCollapsible: Bool,
        isExpanded: Bool,
        collapsedHead: (Reference, BranchSyncStatus)?,
        animatedChevron: Bool
    ) {
        self.isCollapsible = isCollapsible
        let expansionChanged = self.isExpanded != isExpanded
        self.isExpanded = isExpanded

        titleLabel.stringValue = title
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        chevronLayer.isHidden = !isCollapsible
        CATransaction.commit()

        if let (ref, status) = collapsedHead {
            badgeView.isHidden = false
            badgeView.configure(status: status, isSelected: false, containedBranchName: ref.name)
        } else {
            badgeView.isHidden = true
        }

        updateHoverAppearance()
        updateChevronRotation(animated: animatedChevron && expansionChanged)

        // Accessibility metadata matching SidebarSectionHeader.
        setAccessibilityElement(isCollapsible)
        setAccessibilityRole(isCollapsible ? .button : .staticText)
        setAccessibilityLabel(title)
        if isCollapsible {
            let stateText = isExpanded ? String(localized: "Expanded") : String(localized: "Collapsed")
            if let (ref, status) = collapsedHead {
                setAccessibilityValue("\(stateText), \(ref.name), \(status.text)")
            } else {
                setAccessibilityValue(stateText)
            }
        }
        needsLayout = true
    }

    override func accessibilityPerformPress() -> Bool {
        guard isCollapsible else { return false }
        onToggle?()
        return true
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef { removeTrackingArea(existing) }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovering = true
        updateHoverAppearance()
    }

    override func mouseExited(with event: NSEvent) {
        isHovering = false
        updateHoverAppearance()
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        isHovering = false
        updateHoverAppearance()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateHoverAppearance()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateHoverAppearance()
    }

    private func updateHoverAppearance() {
        let active = isCollapsible && isHovering
        let color: NSColor = active ? .labelColor : .secondaryLabelColor
        titleLabel.textColor = color
        var strokeCG = color.cgColor
        effectiveAppearance.performAsCurrentDrawingAppearance {
            strokeCG = (color.usingColorSpace(.extendedSRGB) ?? color).cgColor
        }
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        chevronLayer.contentsScale = scale
        chevronLayer.strokeColor = strokeCG
        chevronLayer.opacity = active ? 1.0 : 0.85
        CATransaction.commit()
    }

    private func updateChevronRotation(animated: Bool) {
        // Parent layer is geometry-flipped (+Y down), so +pi/2 rotates chevron.right clockwise to point down.
        let targetAngle: CGFloat = isExpanded ? (.pi / 2) : 0
        let transform = CATransform3DMakeRotation(targetAngle, 0, 0, 1)
        if animated {
            let anim = CABasicAnimation(keyPath: "transform")
            anim.fromValue = chevronLayer.presentation()?.transform ?? chevronLayer.transform
            anim.toValue = transform
            anim.duration = 0.16
            anim.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            chevronLayer.add(anim, forKey: "chevronRotation")
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        chevronLayer.transform = transform
        CATransaction.commit()
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        let h = bounds.height
        var rightEdge = w - 2

        if !chevronLayer.isHidden {
            let size: CGFloat = 14
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            chevronLayer.position = CGPoint(x: rightEdge - size / 2, y: floor((h - size) / 2) + size / 2)
            CATransaction.commit()
            rightEdge -= size + 4
        }

        if !badgeView.isHidden {
            let badgeSize = badgeView.intrinsicContentSize
            badgeView.frame = NSRect(
                x: rightEdge - badgeSize.width,
                y: floor((h - badgeSize.height) / 2),
                width: badgeSize.width,
                height: badgeSize.height
            )
            rightEdge -= badgeSize.width + 4
        }

        let titleHeight = ceil(titleLabel.intrinsicContentSize.height)
        titleLabel.frame = NSRect(
            x: 2,
            y: floor((h - titleHeight) / 2),
            width: max(0, rightEdge - 2),
            height: titleHeight
        )
    }
}

private enum SidebarTextTone {
    case primary
    case secondary
    case tertiary
}

private final class SidebarRowCellView: NSTableCellView {
    static let reuseID = NSUserInterfaceItemIdentifier("SidebarRow")

    private let iconView = NSImageView()
    private let titleLabel = SidebarLabelNSView()
    private let countLabel = SidebarLabelNSView()
    private let headBadgeView = CurrentBranchBadgeNSView()

    private var iconTint: NSColor = .secondaryLabelColor
    private var textTone: SidebarTextTone = .primary
    private var leadingIndent: CGFloat = 0
    private var countStyle: SidebarCountStyle = .pill
    private var headBadgeContent: SidebarHeadBadgeContent?
    private var isRowSelected = false
    private var isEnabled = true
    private var hasIcon = true

    override var isFlipped: Bool { true }

    override var backgroundStyle: NSView.BackgroundStyle {
        didSet { updateColors() }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        identifier = Self.reuseID
        wantsLayer = true

        iconView.imageScaling = .scaleNone
        iconView.setAccessibilityElement(false)

        titleLabel.truncationMode = .middle

        countLabel.alignment = .right
        countLabel.truncationMode = .none

        addSubview(iconView)
        addSubview(titleLabel)
        addSubview(countLabel)
        addSubview(headBadgeView)
    }

    required init?(coder: NSCoder) { nil }

    func configure(
        title: String,
        icon: String?,
        iconTint: NSColor,
        isBold: Bool,
        textTone: SidebarTextTone,
        leadingIndent: CGFloat,
        countBadge: Int?,
        countStyle: SidebarCountStyle,
        headBadge: SidebarHeadBadgeContent?,
        isRowSelected: Bool,
        isEnabled: Bool,
        toolTip: String?
    ) {
        self.iconTint = iconTint
        self.textTone = textTone
        self.leadingIndent = leadingIndent
        self.countStyle = countStyle
        self.headBadgeContent = headBadge
        self.isRowSelected = isRowSelected
        self.isEnabled = isEnabled
        self.toolTip = toolTip

        if let icon {
            hasIcon = true
            iconView.isHidden = false
            let config = NSImage.SymbolConfiguration(pointSize: 12.5, weight: .regular)
            iconView.image = NSImage(systemSymbolName: icon, accessibilityDescription: nil)?
                .withSymbolConfiguration(config)
        } else {
            hasIcon = false
            iconView.isHidden = true
            iconView.image = nil
        }

        titleLabel.stringValue = title
        titleLabel.font = .picoRounded(ofSize: 13, weight: isBold ? .semibold : .regular)

        if let countBadge {
            countLabel.isHidden = false
            countLabel.stringValue = "\(countBadge)"
            switch countStyle {
            case .workingCopy:
                countLabel.font = .picoRounded(ofSize: 10, weight: .bold, monospacedDigits: true)
            case .pill:
                countLabel.font = .picoRounded(ofSize: 11, weight: .medium, monospacedDigits: true)
            }
        } else {
            countLabel.isHidden = true
        }

        if let headBadge {
            headBadgeView.isHidden = false
            headBadgeView.configure(
                status: headBadge.status,
                isSelected: isRowSelected || backgroundStyle == .emphasized,
                containedBranchName: headBadge.containedBranchName
            )
        } else {
            headBadgeView.isHidden = true
        }

        alphaValue = isEnabled ? 1.0 : 0.45
        updateColors()
        needsLayout = true
    }

    private func updateColors() {
        let emphasized: Bool
        if let rowView = superview as? NSTableRowView {
            emphasized = rowView.isSelected && rowView.isEmphasized
        } else {
            emphasized = backgroundStyle == .emphasized
        }
        if emphasized {
            iconView.contentTintColor = .alternateSelectedControlTextColor
            titleLabel.textColor = .alternateSelectedControlTextColor
            countLabel.textColor = .alternateSelectedControlTextColor.withAlphaComponent(0.85)
        } else {
            iconView.contentTintColor = iconTint
            switch textTone {
            case .primary: titleLabel.textColor = .labelColor
            case .secondary: titleLabel.textColor = .secondaryLabelColor
            case .tertiary: titleLabel.textColor = .tertiaryLabelColor
            }
            countLabel.textColor = .secondaryLabelColor
        }
        if let headBadge = headBadgeContent {
            headBadgeView.configure(
                status: headBadge.status,
                isSelected: isRowSelected || emphasized,
                containedBranchName: headBadge.containedBranchName
            )
        }
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        let h = bounds.height
        var leftEdge: CGFloat = 2 + leadingIndent
        var rightEdge: CGFloat = w - 2

        if hasIcon {
            iconView.frame = NSRect(x: leftEdge, y: floor((h - 16) / 2), width: 15, height: 16)
            leftEdge += 15 + 6
        }

        if !headBadgeView.isHidden {
            let size = headBadgeView.intrinsicContentSize
            headBadgeView.frame = NSRect(
                x: rightEdge - size.width,
                y: floor((h - size.height) / 2),
                width: size.width,
                height: size.height
            )
            rightEdge -= size.width + 6
        } else if !countLabel.isHidden {
            let size = countLabel.intrinsicContentSize
            let trailingPad: CGFloat = 4
            countLabel.frame = NSRect(
                x: rightEdge - trailingPad - size.width,
                y: floor((h - size.height) / 2),
                width: size.width,
                height: size.height
            )
            rightEdge -= size.width + trailingPad + 6
        }

        let titleHeight = ceil(titleLabel.intrinsicContentSize.height)
        titleLabel.frame = NSRect(
            x: leftEdge,
            y: floor((h - titleHeight) / 2),
            width: max(0, rightEdge - leftEdge),
            height: titleHeight
        )
    }
}

private final class SidebarWorktreeCellView: NSTableCellView {
    static let reuseID = NSUserInterfaceItemIdentifier("SidebarWorktree")

    private let iconView = NSImageView()
    private let titleLabel = SidebarLabelNSView()
    private let locationLabel = SidebarLabelNSView()
    private let mainChip = SidebarChipNSView()
    private let currentChip = SidebarChipNSView()

    private var isRowSelected = false
    private var isMainEntry = false
    private var isCurrentEntry = false

    override var isFlipped: Bool { true }

    override var backgroundStyle: NSView.BackgroundStyle {
        didSet { updateColors() }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        identifier = Self.reuseID
        wantsLayer = true

        iconView.imageScaling = .scaleNone
        iconView.setAccessibilityElement(false)

        titleLabel.font = .picoRounded(ofSize: 13, weight: .regular)
        titleLabel.truncationMode = .middle

        locationLabel.font = .picoRounded(ofSize: 10, weight: .regular)
        locationLabel.truncationMode = .middle

        addSubview(iconView)
        addSubview(titleLabel)
        addSubview(mainChip)
        addSubview(currentChip)
        addSubview(locationLabel)
    }

    required init?(coder: NSCoder) { nil }

    func configure(
        entry: ManagedWorktree,
        title: String,
        location: String,
        branchTooltip: String,
        isCurrent: Bool,
        isRowSelected: Bool
    ) {
        let iconName = entry.locked != nil ? "lock" : "folder.badge.gearshape"
        let config = NSImage.SymbolConfiguration(pointSize: 12.5, weight: .regular)
        iconView.image = NSImage(systemSymbolName: iconName, accessibilityDescription: nil)?
            .withSymbolConfiguration(config)
        titleLabel.stringValue = title
        locationLabel.stringValue = location
        toolTip = entry.path + "\n" + branchTooltip
        alphaValue = entry.prunable != nil ? 0.45 : 1.0

        self.isMainEntry = entry.isMain
        self.isCurrentEntry = isCurrent
        mainChip.isHidden = !entry.isMain
        currentChip.isHidden = !isCurrent
        self.isRowSelected = isRowSelected
        updateColors()
        needsLayout = true
    }

    private func updateColors() {
        let emphasized: Bool
        if let rowView = superview as? NSTableRowView {
            emphasized = rowView.isSelected && rowView.isEmphasized
        } else {
            emphasized = backgroundStyle == .emphasized
        }
        iconView.contentTintColor = emphasized ? .alternateSelectedControlTextColor : .secondaryLabelColor
        titleLabel.textColor = emphasized ? .alternateSelectedControlTextColor : .labelColor
        locationLabel.textColor = emphasized ? .alternateSelectedControlTextColor.withAlphaComponent(0.8) : .secondaryLabelColor
        if isMainEntry {
            mainChip.configure(
                text: String(localized: "Main"),
                tint: emphasized ? .alternateSelectedControlTextColor : .secondaryLabelColor
            )
        }
        if isCurrentEntry {
            currentChip.configure(
                text: String(localized: "Current"),
                tint: emphasized ? .alternateSelectedControlTextColor : .controlAccentColor
            )
        }
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        let leftBase: CGFloat = 14
        iconView.frame = NSRect(x: leftBase, y: 4, width: 15, height: 16)
        let textX = leftBase + 15 + 6
        var topRight = w - 2

        if !currentChip.isHidden {
            let size = currentChip.intrinsicContentSize
            currentChip.frame = NSRect(x: topRight - size.width, y: 4, width: size.width, height: size.height)
            topRight -= size.width + 5
        }
        if !mainChip.isHidden {
            let size = mainChip.intrinsicContentSize
            mainChip.frame = NSRect(x: topRight - size.width, y: 4, width: size.width, height: size.height)
            topRight -= size.width + 5
        }

        let titleH = ceil(titleLabel.intrinsicContentSize.height)
        titleLabel.frame = NSRect(x: textX, y: 3, width: max(0, topRight - textX), height: titleH)

        let locH = ceil(locationLabel.intrinsicContentSize.height)
        locationLabel.frame = NSRect(x: textX, y: 3 + titleH + 2, width: max(0, w - 2 - textX), height: locH)
    }
}

private final class SidebarChipNSView: NSView {
    private var text = ""
    private var tint: NSColor = .secondaryLabelColor
    private let font = NSFont.picoRounded(ofSize: 9.5, weight: .medium)
    private let pillLayer = CAShapeLayer()
    private let textLayer = CATextLayer()
    override var isFlipped: Bool { true }
    override var wantsUpdateLayer: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        let noActions: [String: CAAction] = [
            "contents": NSNull(),
            "bounds": NSNull(),
            "position": NSNull(),
            "path": NSNull(),
            "fillColor": NSNull(),
            "strokeColor": NSNull()
        ]
        pillLayer.actions = noActions
        textLayer.actions = noActions
        textLayer.alignmentMode = .center
        textLayer.isWrapped = false
        layer?.addSublayer(pillLayer)
        layer?.addSublayer(textLayer)
    }

    required init?(coder: NSCoder) { nil }

    func configure(text: String, tint: NSColor) {
        self.text = text
        self.tint = tint
        invalidateIntrinsicContentSize()
        applyLayers()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyLayers()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        applyLayers()
    }

    override var intrinsicContentSize: NSSize {
        let measured = (text as NSString).size(withAttributes: [.font: font])
        return NSSize(width: ceil(measured.width) + 10, height: ceil(measured.height) + 4)
    }

    override func layout() {
        super.layout()
        applyLayers()
    }

    override func updateLayer() {
        applyLayers()
    }

    private func applyLayers() {
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        var fillCG = tint.withAlphaComponent(0.14).cgColor
        var textCG = tint.cgColor
        effectiveAppearance.performAsCurrentDrawingAppearance {
            fillCG = tint.withAlphaComponent(0.14).cgColor
            textCG = (tint.usingColorSpace(.extendedSRGB) ?? tint).cgColor
        }
        let radius = bounds.height / 2
        let measured = (text as NSString).size(withAttributes: [.font: font])
        let textY = (bounds.height - measured.height) / 2
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        pillLayer.frame = bounds
        pillLayer.path = CGPath(roundedRect: bounds, cornerWidth: radius, cornerHeight: radius, transform: nil)
        pillLayer.fillColor = fillCG
        pillLayer.strokeColor = nil
        textLayer.contentsScale = scale
        textLayer.font = font
        textLayer.fontSize = font.pointSize
        textLayer.foregroundColor = textCG
        textLayer.alignmentMode = .center
        textLayer.frame = CGRect(x: 0, y: textY, width: bounds.width, height: ceil(measured.height))
        textLayer.string = text
        textLayer.displayIfNeeded()
        CATransaction.commit()
    }
}

/// Pure AppKit mirror of `CurrentBranchBadge` backed by `CAShapeLayer` + `CATextLayer` so it stays
/// crisp and visible even during macOS 26 `NSOutlineView` collapse animations.
private final class CurrentBranchBadgeNSView: NSView {
    private var status: BranchSyncStatus?
    private var isSelected = false
    private var containedBranchName: String?
    private let font = NSFont.picoRounded(ofSize: 9, weight: .bold, monospacedDigits: true)
    private let fillLayer = CAShapeLayer()
    private let strokeLayer = CAShapeLayer()
    private let textLayer = CATextLayer()

    override var isFlipped: Bool { true }
    override var wantsUpdateLayer: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        let noActions: [String: CAAction] = [
            "contents": NSNull(),
            "bounds": NSNull(),
            "position": NSNull(),
            "path": NSNull(),
            "fillColor": NSNull(),
            "strokeColor": NSNull()
        ]
        fillLayer.actions = noActions
        strokeLayer.actions = noActions
        textLayer.actions = noActions
        strokeLayer.fillColor = nil
        strokeLayer.lineCap = .round
        textLayer.alignmentMode = .center
        textLayer.isWrapped = false
        layer?.addSublayer(fillLayer)
        layer?.addSublayer(strokeLayer)
        layer?.addSublayer(textLayer)
    }

    required init?(coder: NSCoder) { nil }

    func configure(status: BranchSyncStatus, isSelected: Bool, containedBranchName: String?) {
        let changed = self.status != status || self.isSelected != isSelected || self.containedBranchName != containedBranchName
        self.status = status
        self.isSelected = isSelected
        self.containedBranchName = containedBranchName
        let tip = containedBranchName.map { "\($0)\n\(status.help)" } ?? status.help
        self.toolTip = tip
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityLabel(tip)
        if changed {
            invalidateIntrinsicContentSize()
            applyLayers()
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyLayers()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        applyLayers()
    }

    override func layout() {
        super.layout()
        applyLayers()
    }

    override var intrinsicContentSize: NSSize {
        guard let status else { return .zero }
        let measured = (status.text as NSString).size(withAttributes: [.font: font])
        let vPad: CGFloat = containedBranchName != nil ? 2.5 : 3.0
        return NSSize(width: ceil(measured.width) + 12, height: ceil(measured.height) + vPad * 2)
    }

    override func updateLayer() {
        applyLayers()
    }

    private func applyLayers() {
        guard let status, bounds.width > 0, bounds.height > 0 else { return }
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let radius = bounds.height / 2

        var fillCG: CGColor = NSColor.clear.cgColor
        var strokeCG: CGColor?
        var strokeWidth: CGFloat = 0
        var strokeInset: CGFloat = 0
        var dashPattern: [NSNumber]?
        var textColor: NSColor = .white

        effectiveAppearance.performAsCurrentDrawingAppearance {
            if containedBranchName != nil {
                let tint = NSColor.controlAccentColor
                let foreground: NSColor = isSelected ? .labelColor : tint
                let border: NSColor = isSelected ? .labelColor.withAlphaComponent(0.8) : tint.withAlphaComponent(isDark ? 0.85 : 0.78)
                let fill: NSColor = isSelected ? .labelColor.withAlphaComponent(0.12) : tint.withAlphaComponent(isDark ? 0.14 : 0.08)
                fillCG = fill.cgColor
                strokeCG = border.cgColor
                strokeWidth = 1.0
                strokeInset = 0.5
                dashPattern = [3.0, 2.5]
                textColor = foreground.usingColorSpace(.extendedSRGB) ?? foreground
            } else {
                let accent = NSColor.controlAccentColor
                let ink = contrastInk(for: accent)
                fillCG = accent.cgColor
                if isSelected {
                    strokeCG = ink.cgColor
                    strokeWidth = 1.5
                    strokeInset = 0.75
                }
                textColor = ink.usingColorSpace(.extendedSRGB) ?? ink
            }
        }

        let measured = (status.text as NSString).size(withAttributes: [.font: font])
        let textY = (bounds.height - measured.height) / 2

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        fillLayer.frame = bounds
        fillLayer.path = CGPath(roundedRect: bounds, cornerWidth: radius, cornerHeight: radius, transform: nil)
        fillLayer.fillColor = fillCG

        strokeLayer.frame = bounds
        if let strokeCG {
            let strokeRect = bounds.insetBy(dx: strokeInset, dy: strokeInset)
            let strokeRadius = strokeRect.height / 2
            strokeLayer.path = CGPath(roundedRect: strokeRect, cornerWidth: strokeRadius, cornerHeight: strokeRadius, transform: nil)
            strokeLayer.strokeColor = strokeCG
            strokeLayer.lineWidth = strokeWidth
            strokeLayer.lineDashPattern = dashPattern
        } else {
            strokeLayer.path = nil
            strokeLayer.strokeColor = nil
        }

        textLayer.contentsScale = scale
        textLayer.font = font
        textLayer.fontSize = font.pointSize
        textLayer.foregroundColor = textColor.cgColor
        textLayer.alignmentMode = .center
        textLayer.frame = CGRect(x: 0, y: textY, width: bounds.width, height: ceil(measured.height))
        textLayer.string = status.text
        textLayer.displayIfNeeded()
        CATransaction.commit()
    }

    private func contrastInk(for color: NSColor) -> NSColor {
        guard let srgb = color.usingColorSpace(.sRGB) else { return .white }
        func linear(_ c: CGFloat) -> CGFloat {
            c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        let luminance = 0.2126 * linear(srgb.redComponent) + 0.7152 * linear(srgb.greenComponent) + 0.0722 * linear(srgb.blueComponent)
        return luminance > 0.179 ? .black : .white
    }
}
