import AppKit
import SwiftUI

@MainActor final class NativeRepositoryWindows: RepositoryWindowRouting {
    let workspace: RepositoryWorkspace
    let permitsPresentation: Bool
    private(set) var controllers: [UUID: RepositoryWindowController] = [:]
    private var observers: [ObjectIdentifier: NSKeyValueObservation] = [:]
    private var membershipObservers: [ObjectIdentifier: NSKeyValueObservation] = [:]
    private var nativeClosing: Set<UUID> = []
    private var closedGroups: [WorkspaceWindowGroup] = []
    private var synchronizing = false
    private var needsSynchronization = false
    private var stopping = false
    private var membershipUpdateScheduled = false
    private var lastSelectedID: UUID?
    private var preparedAnchorID: UUID?
    private var configuredToolbars: Set<ObjectIdentifier> = []
    /// While a saved session is restored at launch, windows are built and arranged hidden, then shown once in their final state.
    private(set) var presentationHeld = false
    private var heldSelections: [UUID] = []

    init(workspace: RepositoryWorkspace, permitsPresentation: Bool = true) {
        self.workspace = workspace
        self.permitsPresentation = permitsPresentation
    }
    func start() {
        workspace.windowRouting = self
        if !presentationHeld { workspaceChanged() }
    }
    func stop() {
        stopping = true
        workspace.windowRouting = nil
        observers.removeAll()
        membershipObservers.removeAll()
        configuredToolbars.removeAll()
        let windows = controllers.values.compactMap(\.window)
        controllers.removeAll()
        for window in windows { closeManagedWindow(window) }
    }
    private func closeManagedWindow(_ window: NSWindow) {
        window.delegate = nil
        window.close()
        // A closed AppKit window can outlive its controller. Its hosting view and shared
        // toolbar must be detached before another window restores the toolbar configuration.
        window.contentViewController = nil
        for index in window.titlebarAccessoryViewControllers.indices.reversed()
            where window.titlebarAccessoryViewControllers[index] is SidebarTitlebarAccessory {
            window.removeTitlebarAccessoryViewController(at: index)
        }
        if let toolbar = window.toolbar { configuredToolbars.remove(ObjectIdentifier(toolbar)) }
        window.toolbar = nil
    }
    func window(for id: UUID) -> RepositoryNativeWindow? { controllers[id]?.window as? RepositoryNativeWindow }
    func prepareNewTab(from id: UUID) {
        if let group = closedGroups.first(where: { $0.tabs.contains(id) }),
           group.tabs.count > 1 || workspace.tabs.first(where: { $0.id == id })?.root != nil {
            reopenIfClosed()
        }
        preparedAnchorID = id
    }
    func newTab(from id: UUID) {
        workspace.newTab(from: id)
    }
    func holdPresentation() { presentationHeld = true }
    func releasePresentation() {
        guard presentationHeld else { return }
        presentationHeld = false
        synchronizing = true
        // Show one window per native group (the last recorded selection wins), with the active group last.
        func group(_ window: RepositoryNativeWindow) -> ObjectIdentifier { window.tabGroup.map(ObjectIdentifier.init) ?? ObjectIdentifier(window) }
        var fronts: [ObjectIdentifier: RepositoryNativeWindow] = [:]
        for id in heldSelections where !nativeClosing.contains(id) {
            if let window = window(for: id) { fronts[group(window)] = window }
        }
        heldSelections.removeAll()
        for window in controllers.values.compactMap({ $0.window as? RepositoryNativeWindow }) where fronts[group(window)] == nil {
            fronts[group(window)] = window.tabGroup?.selectedWindow as? RepositoryNativeWindow ?? window
        }
        let active = window(for: workspace.selectedID).map(group)
        let ordered = fronts.filter { $0.key != active }.map(\.value) + fronts.filter { $0.key == active }.map(\.value)
        for window in ordered {
            if window.tabGroup?.selectedWindow !== window { window.tabGroup?.selectedWindow = window }
            if permitsPresentation { window.orderFront(nil) }
        }
        synchronizing = false
        workspaceChanged()
    }
    /// Selecting a tab of a hidden native group orders it on screen, so a held launch only records the choice.
    private func selectInGroup(_ window: RepositoryNativeWindow) {
        if presentationHeld { heldSelections.append(window.tabID); return }
        window.tabGroup?.selectedWindow = window
    }
    func closeSelectedWindow() {
        window(for: workspace.selectedID)?.performClose(nil)
    }
    func reopenIfClosed() {
        guard !presentationHeld, closedGroups.contains(where: { $0.tabs.contains(workspace.selectedID) }) else { return }
        let groups = closedGroups
        closedGroups.removeAll()
        holdPresentation()
        for tab in workspace.tabs where groups.contains(where: { $0.tabs.contains(tab.id) }) {
            if !tab.showsRepositoryPicker, tab.store.isHistoryDestination, let hash = tab.store.selectedCommit?.hash {
                tab.store.historyReveal = HistoryReveal(hash: hash, atTop: false)
            }
        }
        workspaceChanged()
        restoreWindows(groups)
        releasePresentation()
    }
    func reopen() {
        guard !presentationHeld else { return }
        if !closedGroups.isEmpty { reopenIfClosed(); return }
        workspaceChanged()
    }
    func workspaceChanged() {
        guard !stopping, !workspace.isShuttingDown else { return }
        if synchronizing { needsSynchronization = true; return }
        repeat {
            needsSynchronization = false
            synchronizing = true
            reconcile()
            synchronizing = false
        } while needsSynchronization
    }
    private func reconcile() {
        // A new tab replaces a lone, closed repository chooser.
        if controllers.isEmpty, workspace.tabs.count == 2, closedGroups.count == 1,
           let group = closedGroups.first, group.tabs.count == 1,
           let tab = workspace.tabs.first(where: { group.tabs.contains($0.id) }),
           tab.id != workspace.selectedID, tab.root == nil, !tab.isBusy {
            closedGroups.removeAll()
            _ = workspace.close(tab.id)
        }
        let ids = Set(workspace.tabs.map(\.id))
        closedGroups = closedGroups.compactMap { group in
            var group = group
            group.tabs.removeAll { !ids.contains($0) }
            guard let first = group.tabs.first else { return nil }
            if !group.tabs.contains(group.selected) { group.selected = first }
            return group
        }
        let hiddenIDs = Set(closedGroups.flatMap(\.tabs))
        for id in Array(controllers.keys) where !ids.contains(id) && !nativeClosing.contains(id) {
            if let window = controllers.removeValue(forKey: id)?.window { closeManagedWindow(window) }
        }
        var anchor = (preparedAnchorID ?? lastSelectedID).flatMap { window(for: $0) }
        preparedAnchorID = nil
        if anchor == nil || nativeClosing.contains(anchor!.tabID) {
            anchor = controllers.keys.filter { !nativeClosing.contains($0) }.compactMap { window(for: $0) }.first
        }
        for tab in workspace.tabs where controllers[tab.id] == nil && !hiddenIDs.contains(tab.id) {
            let window = makeWindow(tab)
            if let anchor, anchor !== window { anchor.addTabbedWindow(window, ordered: .above) }
            else { anchor = window }
        }
        observeGroups()
        if let window = window(for: workspace.selectedID), !nativeClosing.contains(window.tabID) {
            lastSelectedID = window.tabID
            if window.tabGroup?.selectedWindow !== window { selectInGroup(window) }
            if permitsPresentation, !presentationHeld, !window.isKeyWindow { window.makeKeyAndOrderFront(nil) }
        }
    }
    private func makeWindow(_ tab: RepositoryTab) -> RepositoryNativeWindow {
        let window = RepositoryNativeWindow(tabID: tab.id, permitsPresentation: permitsPresentation)
        window.repositoryWindows = self
        let sidebarTitlebar = SidebarTitlebarAccessory(store: tab.store)
        let content = RepositoryWorkspaceView(workspace: workspace, tab: tab, presentsAlerts: permitsPresentation,
                                              sidebarTitlebar: sidebarTitlebar) { [weak self] in
            self?.updateDescriptor(tab.id)
        }
        window.contentViewController = NSHostingController(
            rootView: content
                .fontDesign(.rounded)
                .environment(\.layoutDirection, AppLocalization.layoutDirection)
        )
        window.addTitlebarAccessoryViewController(sidebarTitlebar)
        window.setFrame(NSRect(origin: window.frame.origin, size: NSSize(width: 1420, height: 900)), display: false)
        if permitsPresentation {
            if let source = lastSelectedID.flatMap({ self.window(for: $0) }) { window.setFrame(source.frame, display: false) }
            else {
                if !window.setFrameUsingName("GitPico.RepositoryWindow") { window.center() }
                _ = window.setFrameAutosaveName("GitPico.RepositoryWindow")
            }
        } else { window.setFrameOrigin(NSPoint(x: -10000, y: -10000)) }
        let controller = RepositoryWindowController(window: window)
        controller.repositoryWindows = self
        window.delegate = controller
        controllers[tab.id] = controller
        updateDescriptor(tab.id)
        DispatchQueue.main.async { [weak self] in self?.updateDescriptor(tab.id) }
        return window
    }
    func updateDescriptor(_ id: UUID) {
        guard let tab = workspace.tabs.first(where: { $0.id == id }), let window = window(for: id) else { return }
        let title = tab.root == nil ? String(localized: "Repositories") : tab.title
        window.title = title
        window.tab.title = title
        window.tab.toolTip = tab.showsRepositoryPicker ? String(localized: "Choose a repository") : (tab.root?.path ?? String(localized: "Choose a repository"))
        let attachment = NSTextAttachment()
        attachment.image = NSImage(systemSymbolName: tab.showsRepositoryPicker ? "square.grid.2x2" : tab.store.isLinkedWorktree ? "folder.badge.gearshape" : "folder", accessibilityDescription: nil)
        attachment.bounds = NSRect(x: 0, y: -2, width: 13, height: 13)
        let label = NSMutableAttributedString(attachment: attachment)
        label.append(NSAttributedString(string: "  " + title))
        window.tab.attributedTitle = label
        if tab.showsActivitySpinner {
            if window.tab.accessoryView == nil {
                let progress = NSProgressIndicator(frame: NSRect(x: 0, y: 0, width: 14, height: 14))
                progress.style = .spinning; progress.controlSize = .small
                progress.startAnimation(nil)
                window.tab.accessoryView = progress
                progress.widthAnchor.constraint(equalToConstant: 14).isActive = true
                progress.heightAnchor.constraint(equalToConstant: 14).isActive = true
            }
        } else { window.tab.accessoryView = nil }
        if let toolbar = window.toolbar {
            configureToolbar(toolbar)
        }
        let sidebarTitlebar = window.titlebarAccessoryViewControllers.compactMap { $0 as? SidebarTitlebarAccessory }.first
        sidebarTitlebar?.updateAvailability()
        DispatchQueue.main.async { [weak self] in
            if let self, let toolbar = self.window(for: id)?.toolbar { self.configureToolbar(toolbar) }
            sidebarTitlebar?.updateWidth()
        }
        // Let the workspace paint one surface through the titlebar and its pinned headers.
        window.titlebarAppearsTransparent = true
        window.setRepositoryDropEnabled(tab.acceptsRepositoryDrops)
        if let content = window.contentViewController { configureContentLayout(content) }
    }
    private func configureToolbar(_ toolbar: NSToolbar) {
        if toolbar.identifier == RepositoryPickerToolbar.toolbarIdentifier {
            toolbar.allowsUserCustomization = false
            toolbar.autosavesConfiguration = false
            toolbar.displayMode = .iconOnly
        } else if configuredToolbars.insert(ObjectIdentifier(toolbar)).inserted {
            let key = "NSToolbar Configuration \(toolbar.identifier)"
            let saved = UserDefaults.standard.dictionary(forKey: key)
            if saved?["TB Display Mode"] == nil {
                toolbar.displayMode = .iconOnly
            }
        }
        if let searchItem = toolbar.items.first(where: { $0.itemIdentifier.rawValue == "repository.search" }), searchItem.label.isEmpty {
            let title = String(localized: "Search")
            searchItem.label = title
            searchItem.paletteLabel = title
        }
    }
    private func configureContentLayout(_ controller: NSViewController) {
        if let split = controller as? NSSplitViewController {
            for item in split.splitViewItems where item.behavior == .sidebar { item.allowsFullHeightLayout = false }
        }
        for child in controller.children { configureContentLayout(child) }
    }
    private func observeGroups() {
        let groups = controllers.keys.compactMap { window(for: $0)?.tabGroup }
        let ids = Set(groups.map(ObjectIdentifier.init))
        observers = observers.filter { ids.contains($0.key) }
        membershipObservers = membershipObservers.filter { ids.contains($0.key) }
        for group in groups where observers[ObjectIdentifier(group)] == nil {
            let id = ObjectIdentifier(group)
            observers[id] = group.observe(\.selectedWindow, options: [.new]) { [weak self] _, _ in
                MainActor.assumeIsolated {
                    self?.selectionChanged(in: id)
                }
            }
            membershipObservers[id] = group.observe(\.windows, options: [.new]) { [weak self] _, _ in
                MainActor.assumeIsolated { self?.membershipChanged() }
            }
        }
        for group in groups { updateTabBarVisibility(group) }
    }
    private func membershipChanged() {
        guard !stopping, !workspace.isShuttingDown, !membershipUpdateScheduled else { return }
        membershipUpdateScheduled = true
        // AppKit emits this KVO while mutating the native group. Re-entering tab-bar
        // layout from that callback can hang older AppKit; inspect only after it returns.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.membershipUpdateScheduled = false
            guard !self.stopping, !self.workspace.isShuttingDown else { return }
            self.observeGroups()
            self.workspace.scheduleSessionSave()
        }
    }
    private func updateTabBarVisibility(_ group: NSWindowTabGroup) {
        let shouldShow = group.windows.count > 1
        guard group.isTabBarVisible != shouldShow,
              let window = group.selectedWindow ?? group.windows.first else { return }
        window.toggleTabBar(nil)
    }
    private func selectionChanged(in id: ObjectIdentifier) {
        guard let group = controllers.keys.compactMap({ window(for: $0)?.tabGroup }).first(where: { ObjectIdentifier($0) == id }),
              let selected = group.selectedWindow as? RepositoryNativeWindow else { return }
        didSelect(selected)
    }
    func didSelect(_ window: RepositoryNativeWindow) {
        guard !stopping, !workspace.isShuttingDown, !synchronizing, controllers[window.tabID] != nil else { return }
        lastSelectedID = window.tabID
        observeGroups()
        if workspace.selectedID != window.tabID { workspace.select(window.tabID) }
    }
    func cycleNativeTabs(_ offset: Int) -> Bool {
        guard let window = window(for: workspace.selectedID), let group = window.tabGroup else { return false }
        let ids = group.windows.compactMap { ($0 as? RepositoryNativeWindow)?.tabID }
        guard let index = ids.firstIndex(of: workspace.selectedID), !ids.isEmpty else { return false }
        workspace.select(ids[(index + offset % ids.count + ids.count) % ids.count])
        return true
    }
    func sessionWindows() -> [WorkspaceWindowGroup] {
        var seen = Set(closedGroups.flatMap(\.tabs))
        return closedGroups + workspace.tabs.compactMap { tab in
            guard !seen.contains(tab.id), let window = window(for: tab.id) else { return nil }
            let group = windowGroup(for: window)
            seen.formUnion(group.tabs)
            return group
        }
    }
    private func windowGroup(for window: RepositoryNativeWindow) -> WorkspaceWindowGroup {
        let members = window.tabGroup?.windows.compactMap { ($0 as? RepositoryNativeWindow)?.tabID } ?? [window.tabID]
        let selected = (window.tabGroup?.selectedWindow as? RepositoryNativeWindow)?.tabID ?? window.tabID
        let frame = window.frame
        return WorkspaceWindowGroup(tabs: members, selected: selected, x: frame.origin.x, y: frame.origin.y, width: frame.width, height: frame.height)
    }
    func closeWindowGroup(_ window: RepositoryNativeWindow) {
        let group = windowGroup(for: window)
        let members = Set(group.tabs)
        guard workspace.tabs.filter({ members.contains($0.id) }).allSatisfy(workspace.prepareToClose) else { return }
        workspace.saveSession()
        if let warning = workspace.sessionSaveWarning {
            workspace.error = warning
            return
        }
        closedGroups.append(group)
        synchronizing = true
        let windows = group.tabs.compactMap { controllers.removeValue(forKey: $0)?.window }
        for window in windows { closeManagedWindow(window) }
        synchronizing = false
        if let remaining = (NSApp.keyWindow as? RepositoryNativeWindow)?.tabID, controllers[remaining] != nil {
            workspace.select(remaining)
        } else if let remaining = workspace.tabs.first(where: { controllers[$0.id] != nil })?.id {
            workspace.select(remaining)
        }
        workspace.saveSession()
    }
    private func visibleFrame(_ frame: NSRect) -> NSRect {
        guard !NSScreen.screens.contains(where: { $0.visibleFrame.intersects(frame) }), let screen = NSScreen.main else { return frame }
        return NSRect(origin: screen.visibleFrame.origin, size: frame.size)
    }
    func restoreWindows(_ groups: [WorkspaceWindowGroup]) {
        guard !groups.isEmpty else { return }
        synchronizing = true
        defer { synchronizing = false; observeGroups(); workspaceChanged() }
        for group in groups {
            let windows = group.tabs.compactMap { window(for: $0) }
            guard let anchor = windows.first else { continue }
            for window in windows { window.tabGroup?.removeWindow(window) }
            for (index, window) in windows.enumerated().dropFirst() {
                if let tabGroup = anchor.tabGroup {
                    // Relative insertion after the anchor reverses the trailing tabs.
                    tabGroup.insertWindow(window, at: index)
                } else {
                    anchor.addTabbedWindow(window, ordered: .above)
                }
            }
            if permitsPresentation {
                let frame = visibleFrame(NSRect(x: group.x, y: group.y, width: group.width, height: group.height))
                for window in windows { window.setFrame(frame, display: false) }
            }
            if let selected = window(for: group.selected) { selectInGroup(selected) }
        }
    }
    func shouldClose(_ window: RepositoryNativeWindow) -> Bool {
        if workspace.isShuttingDown { return true }
        guard let tab = workspace.tabs.first(where: { $0.id == window.tabID }) else { return true }
        if workspace.tabs.count == 1 {
            guard workspace.prepareToClose(tab) else { return false }
            // Preserve the last tab's live navigation without showing a replacement chooser.
            closedGroups = sessionWindows()
            workspace.saveSession()
            return true
        }
        nativeClosing.insert(tab.id)
        let result = workspace.close(tab.id)
        nativeClosing.remove(tab.id)
        return result
    }
    func didClose(_ window: RepositoryNativeWindow) {
        controllers.removeValue(forKey: window.tabID)
        guard !stopping, !workspace.isShuttingDown else { return }
        if workspace.tabs.count == 1, workspace.selectedID == window.tabID {
            if closedGroups.isEmpty {
                closedGroups = [windowGroup(for: window)]
                workspace.saveSession()
            }
            return
        }
        if workspace.tabs.contains(where: { $0.id == window.tabID }) { _ = workspace.close(window.tabID) }
        workspaceChanged()
    }
}
