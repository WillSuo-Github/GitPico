import AppKit
import Observation
import SwiftUI

@MainActor final class NativeRepositoryWindows: RepositoryWindowRouting {
    struct BackgroundPrewarmPolicy: Equatable, Sendable {
        var initialDelay: Duration
        var stepDelay: Duration
        var busyRetryDelay: Duration

        static let `default` = Self(
            initialDelay: .milliseconds(1200),
            stepDelay: .milliseconds(300),
            busyRetryDelay: .milliseconds(400)
        )
    }

    let workspace: RepositoryWorkspace
    let permitsPresentation: Bool
    var backgroundPrewarmPolicy: BackgroundPrewarmPolicy?
    private(set) var controllers: [UUID: RepositoryWindowController] = [:]
    private var mountingWindows: Set<ObjectIdentifier> = []
    private var pendingPresentationFronts: [ObjectIdentifier: UUID] = [:]
    private var pendingPresentationQueue: [ObjectIdentifier] = []
    private var presentationGeneration = 0
    private var prewarmGeneration = 0
    private var prewarmTask: Task<Void, Never>?
    private var observers: [ObjectIdentifier: NSKeyValueObservation] = [:]
    private var membershipObservers: [ObjectIdentifier: NSKeyValueObservation] = [:]
    private var occlusionObservers: [ObjectIdentifier: NSObjectProtocol] = [:]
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

    init(
        workspace: RepositoryWorkspace,
        permitsPresentation: Bool = true,
        backgroundPrewarmPolicy: BackgroundPrewarmPolicy? = nil
    ) {
        self.workspace = workspace
        self.permitsPresentation = permitsPresentation
        self.backgroundPrewarmPolicy = backgroundPrewarmPolicy ?? (permitsPresentation ? .default : nil)
    }
    func start() {
        workspace.windowRouting = self
        if !presentationHeld { workspaceChanged() }
    }
    func stop() {
        stopping = true
        presentationGeneration += 1
        cancelBackgroundPrewarm()
        pendingPresentationFronts.removeAll()
        pendingPresentationQueue.removeAll()
        mountingWindows.removeAll()
        workspace.windowRouting = nil
        observers.removeAll()
        membershipObservers.removeAll()
        for observer in occlusionObservers.values { NotificationCenter.default.removeObserver(observer) }
        occlusionObservers.removeAll()
        configuredToolbars.removeAll()
        let windows = controllers.values.compactMap(\.window)
        controllers.removeAll()
        for window in windows { closeManagedWindow(window) }
    }
    private func detachWindowContent(_ window: NSWindow) {
        if let observer = occlusionObservers.removeValue(forKey: ObjectIdentifier(window)) {
            NotificationCenter.default.removeObserver(observer)
        }
        if let repoWindow = window as? RepositoryNativeWindow {
            clearPendingPresentation(forClosed: repoWindow)
        }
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
    private func closeManagedWindow(_ window: NSWindow) {
        window.delegate = nil
        window.close()
        detachWindowContent(window)
    }
    private func groupIdentifier(for window: RepositoryNativeWindow) -> ObjectIdentifier {
        window.tabGroup.map(ObjectIdentifier.init) ?? ObjectIdentifier(window)
    }
    private func clearPendingPresentation(for window: RepositoryNativeWindow) {
        let groupID = groupIdentifier(for: window)
        pendingPresentationFronts.removeValue(forKey: groupID)
        pendingPresentationQueue.removeAll { $0 == groupID }
    }
    private func clearPendingPresentation(forClosed window: RepositoryNativeWindow) {
        let closedID = window.tabID
        guard let entry = pendingPresentationFronts.first(where: { $0.value == closedID }) else { return }
        let groupID = entry.key
        if let replacement = controllers.values.compactMap({ $0.window as? RepositoryNativeWindow })
            .first(where: { $0 !== window && groupIdentifier(for: $0) == groupID }) {
            pendingPresentationFronts[groupID] = replacement.tabID
        } else {
            pendingPresentationFronts.removeValue(forKey: groupID)
            pendingPresentationQueue.removeAll { $0 == groupID }
        }
    }
    func window(for id: UUID) -> RepositoryNativeWindow? { controllers[id]?.window as? RepositoryNativeWindow }
    func isTabVisiblyPresented(_ id: UUID) -> Bool {
        guard let window = window(for: id),
              window.contentViewController != nil else { return false }
        guard permitsPresentation else { return true }
        return window.isVisible && window.occlusionState.contains(.visible)
    }
    private func flushDeferredRefreshIfVisible(for id: UUID) {
        guard isTabVisiblyPresented(id),
              let tab = workspace.tabs.first(where: { $0.id == id }) else { return }
        tab.store.flushDeferredAutomaticRefreshIfNeeded()
    }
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
    func holdPresentation() {
        presentationHeld = true
        presentationGeneration += 1
        cancelBackgroundPrewarm()
        pendingPresentationFronts.removeAll()
        pendingPresentationQueue.removeAll()
    }
    func releasePresentation() {
        guard presentationHeld else { return }
        presentationHeld = false
        presentationGeneration += 1
        let generation = presentationGeneration
        pendingPresentationFronts.removeAll()
        pendingPresentationQueue.removeAll()
        synchronizing = true
        // Show one window per native group (the last recorded selection wins), with the active group last.
        var fronts: [ObjectIdentifier: RepositoryNativeWindow] = [:]
        var groupOrder: [ObjectIdentifier] = []
        func recordFront(_ window: RepositoryNativeWindow) {
            let id = groupIdentifier(for: window)
            if fronts[id] == nil { groupOrder.append(id) }
            fronts[id] = window
        }
        for id in heldSelections where !nativeClosing.contains(id) {
            if let window = window(for: id) { recordFront(window) }
        }
        heldSelections.removeAll()
        for window in controllers.values.compactMap({ $0.window as? RepositoryNativeWindow }) where fronts[groupIdentifier(for: window)] == nil {
            recordFront(window.tabGroup?.selectedWindow as? RepositoryNativeWindow ?? window)
        }
        let active = window(for: workspace.selectedID).map(groupIdentifier(for:))
        let activeFronts = groupOrder.filter { $0 == active }.compactMap { fronts[$0] }
        let secondaryGroupIDs = groupOrder.filter { $0 != active }
        let secondaryFronts = secondaryGroupIDs.compactMap { fronts[$0] }
        for window in activeFronts {
            mountContentIfNeeded(for: window)
            if window.tabGroup?.selectedWindow !== window { window.tabGroup?.selectedWindow = window }
            if permitsPresentation { window.orderFront(nil) }
            flushDeferredRefreshIfVisible(for: window.tabID)
        }
        if permitsPresentation {
            for groupID in secondaryGroupIDs {
                if let window = fronts[groupID] {
                    pendingPresentationFronts[groupID] = window.tabID
                    pendingPresentationQueue.append(groupID)
                }
            }
        } else {
            for window in secondaryFronts {
                if window.tabGroup?.selectedWindow !== window { window.tabGroup?.selectedWindow = window }
            }
        }
        synchronizing = false
        workspaceChanged()
        if permitsPresentation, !pendingPresentationQueue.isEmpty {
            presentNextSecondaryWindow(relativeTo: activeFronts.last?.tabID, generation: generation)
        } else {
            scheduleBackgroundPrewarmIfNeeded()
        }
    }
    private func presentNextSecondaryWindow(relativeTo anchorID: UUID?, generation: Int) {
        guard !pendingPresentationQueue.isEmpty else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.stopping, !self.workspace.isShuttingDown,
                  !self.presentationHeld, self.presentationGeneration == generation else { return }
            while !self.pendingPresentationQueue.isEmpty {
                let groupID = self.pendingPresentationQueue.removeFirst()
                guard let nextID = self.pendingPresentationFronts.removeValue(forKey: groupID),
                      let window = self.window(for: nextID),
                      !self.nativeClosing.contains(nextID),
                      !window.isVisible else { continue }
                self.synchronizing = true
                self.mountContentIfNeeded(for: window)
                if window.tabGroup?.selectedWindow !== window { window.tabGroup?.selectedWindow = window }
                let anchor = self.window(for: self.workspace.selectedID) ?? anchorID.flatMap { self.window(for: $0) }
                if let anchor, anchor !== window, anchor.isVisible {
                    window.order(.below, relativeTo: anchor.windowNumber)
                } else {
                    window.orderFront(nil)
                }
                self.synchronizing = false
                self.flushDeferredRefreshIfVisible(for: window.tabID)
                break
            }
            if !self.pendingPresentationQueue.isEmpty {
                self.presentNextSecondaryWindow(relativeTo: anchorID, generation: generation)
            } else {
                self.scheduleBackgroundPrewarmIfNeeded()
            }
        }
    }
    private func cancelBackgroundPrewarm() {
        prewarmGeneration += 1
        prewarmTask?.cancel()
        prewarmTask = nil
    }
    private func shouldDeferBackgroundPrewarm() -> Bool {
        if presentationHeld || synchronizing || !pendingPresentationQueue.isEmpty { return true }
        if workspace.isSystemAsleep || workspace.tabs.contains(where: \.isBusy) { return true }
        if permitsPresentation {
            if NSApp.modalWindow != nil { return true }
            if controllers.values.compactMap(\.window).contains(where: { $0.attachedSheet != nil || $0.inLiveResize }) {
                return true
            }
        }
        return false
    }
    /// Selects the next unmounted tab to warm quietly in the background, prioritizing tabs
    /// closest to the active tab in its window group before warming other window groups.
    func nextBackgroundPrewarmCandidate() -> RepositoryNativeWindow? {
        func isEligible(_ id: UUID) -> RepositoryNativeWindow? {
            guard !nativeClosing.contains(id),
                  let window = window(for: id),
                  window.contentViewController == nil else { return nil }
            return window
        }
        var visited = Set<UUID>()
        if let activeWindow = window(for: workspace.selectedID),
           let members = activeWindow.tabGroup?.windows.compactMap({ ($0 as? RepositoryNativeWindow)?.tabID }),
           let selectedIndex = members.firstIndex(of: activeWindow.tabID) {
            var ordered: [UUID] = []
            for distance in 1..<members.count {
                let right = selectedIndex + distance
                if right < members.count { ordered.append(members[right]) }
                let left = selectedIndex - distance
                if left >= 0 { ordered.append(members[left]) }
            }
            for id in ordered {
                visited.insert(id)
                if let candidate = isEligible(id) { return candidate }
            }
        }
        for tab in workspace.tabs where !visited.contains(tab.id) {
            if let candidate = isEligible(tab.id) { return candidate }
        }
        return nil
    }
    private func scheduleBackgroundPrewarmIfNeeded() {
        guard let policy = backgroundPrewarmPolicy,
              !stopping, !workspace.isShuttingDown, !presentationHeld,
              nextBackgroundPrewarmCandidate() != nil else { return }
        cancelBackgroundPrewarm()
        let generation = prewarmGeneration
        prewarmTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: policy.initialDelay) } catch { return }
            while let self,
                  !Task.isCancelled,
                  !self.stopping,
                  !self.workspace.isShuttingDown,
                  self.prewarmGeneration == generation {
                if self.shouldDeferBackgroundPrewarm() {
                    do { try await Task.sleep(for: policy.busyRetryDelay) } catch { return }
                    continue
                }
                guard let candidate = self.nextBackgroundPrewarmCandidate() else { break }
                self.mountContentIfNeeded(for: candidate)
                guard self.nextBackgroundPrewarmCandidate() != nil else { break }
                do { try await Task.sleep(for: policy.stepDelay) } catch { return }
            }
            if let self, self.prewarmGeneration == generation {
                self.prewarmTask = nil
            }
        }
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
        if let window = window(for: workspace.selectedID), !nativeClosing.contains(window.tabID) {
            lastSelectedID = window.tabID
            if !presentationHeld {
                clearPendingPresentation(for: window)
                mountContentIfNeeded(for: window)
            }
            if window.tabGroup?.selectedWindow !== window { selectInGroup(window) }
            if permitsPresentation, !presentationHeld, !window.isKeyWindow { window.makeKeyAndOrderFront(nil) }
            if !presentationHeld { flushDeferredRefreshIfVisible(for: window.tabID) }
        }
        observeGroups()
    }
    func prepareForPresentationIfNeeded(_ window: RepositoryNativeWindow) {
        guard !presentationHeld, !synchronizing else { return }
        clearPendingPresentation(for: window)
        mountContentIfNeeded(for: window)
    }
    private func makeWindow(_ tab: RepositoryTab) -> RepositoryNativeWindow {
        let window = RepositoryNativeWindow(tabID: tab.id, permitsPresentation: permitsPresentation)
        window.repositoryWindows = self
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
        let windowKey = ObjectIdentifier(window)
        occlusionObservers[windowKey] = NotificationCenter.default.addObserver(
            forName: NSWindow.didChangeOcclusionStateNotification,
            object: window,
            queue: .main
        ) { [weak self, weak window] _ in
            MainActor.assumeIsolated {
                guard let self, let window, !self.stopping, !self.workspace.isShuttingDown else { return }
                self.flushDeferredRefreshIfVisible(for: window.tabID)
            }
        }
        updateDescriptor(tab.id)
        observeDescriptor(for: window)
        return window
    }
    /// Mounts the SwiftUI workspace graph lazily so restoring or reopening a multi-tab
    /// group does not instantiate every hidden tab's ViewGraph synchronously on the main thread.
    private func mountContentIfNeeded(for window: RepositoryNativeWindow) {
        guard !stopping, !workspace.isShuttingDown else { return }
        let id = window.tabID
        let windowKey = ObjectIdentifier(window)
        guard controllers[id]?.window === window,
              window.contentViewController == nil,
              mountingWindows.insert(windowKey).inserted,
              let tab = workspace.tabs.first(where: { $0.id == id }) else { return }
        defer { mountingWindows.remove(windowKey) }
        let savedFrame = (window.tabGroup?.selectedWindow as? RepositoryNativeWindow)?.frame ?? window.frame
        let sidebarTitlebar = SidebarTitlebarAccessory(store: tab.store)
        let content = RepositoryWorkspaceView(workspace: workspace, tab: tab, presentsAlerts: permitsPresentation,
                                              sidebarTitlebar: sidebarTitlebar) { [weak self] in
            self?.updateDescriptor(id)
        }
        let hosting = NSHostingController(
            rootView: content
                .fontDesign(.rounded)
                .environment(\.layoutDirection, AppLocalization.layoutDirection)
        )
        window.contentViewController = hosting
        window.addTitlebarAccessoryViewController(sidebarTitlebar)
        if window.frame != savedFrame { window.setFrame(savedFrame, display: false) }
        updateDescriptor(id)
        DispatchQueue.main.async { [weak self] in self?.updateDescriptor(id) }
    }
    private func observeDescriptor(for window: RepositoryNativeWindow) {
        let id = window.tabID
        guard !stopping, !workspace.isShuttingDown,
              self.window(for: id) === window,
              window.contentViewController == nil,
              let tab = workspace.tabs.first(where: { $0.id == id }) else { return }
        withObservationTracking {
            _ = tab.title
            _ = tab.isBusy
            _ = tab.showsActivitySpinner
            _ = tab.showsRepositoryPicker
            _ = tab.acceptsRepositoryDrops
            _ = tab.store.snapshot == nil
            _ = tab.store.isLinkedWorktree
        } onChange: { [weak self, weak window] in
            Task { @MainActor [weak self, weak window] in
                guard let self, let window,
                      !self.stopping, !self.workspace.isShuttingDown,
                      self.window(for: id) === window,
                      window.contentViewController == nil else { return }
                self.updateDescriptor(id)
                self.observeDescriptor(for: window)
            }
        }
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
        if window.contentViewController != nil {
            DispatchQueue.main.async { [weak self] in
                if let self, let toolbar = self.window(for: id)?.toolbar { self.configureToolbar(toolbar) }
                sidebarTitlebar?.updateWidth()
            }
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
        let existingGroupIDs = Set(observers.keys)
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
        for group in groups {
            updateTabBarVisibility(group)
            let groupID = ObjectIdentifier(group)
            guard !presentationHeld,
                  pendingPresentationFronts[groupID] == nil,
                  let selected = group.selectedWindow as? RepositoryNativeWindow else { continue }
            if selected.isVisible || (!synchronizing && !existingGroupIDs.contains(groupID)) {
                mountContentIfNeeded(for: selected)
            }
        }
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
        clearPendingPresentation(for: window)
        mountContentIfNeeded(for: window)
        observeGroups()
        flushDeferredRefreshIfVisible(for: window.tabID)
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
        let groupID = window.tabGroup.map(ObjectIdentifier.init) ?? ObjectIdentifier(window)
        let pending = pendingPresentationFronts[groupID].flatMap { members.contains($0) ? $0 : nil }
        let selected = pending ?? (window.tabGroup?.selectedWindow as? RepositoryNativeWindow)?.tabID ?? window.tabID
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
        cancelBackgroundPrewarm()
        synchronizing = true
        let windows = group.tabs.compactMap { controllers.removeValue(forKey: $0)?.window }
        for window in windows { closeManagedWindow(window) }
        synchronizing = false
        if let remaining = (NSApp.keyWindow as? RepositoryNativeWindow)?.tabID, controllers[remaining] != nil {
            workspace.select(remaining)
        } else if let remaining = pendingPresentationQueue.compactMap({ pendingPresentationFronts[$0] }).first(where: { controllers[$0] != nil }) {
            workspace.select(remaining)
        } else if let remaining = controllers.values.compactMap({ ($0.window?.tabGroup?.selectedWindow as? RepositoryNativeWindow)?.tabID }).first(where: { controllers[$0] != nil }) {
            workspace.select(remaining)
        } else if let remaining = workspace.tabs.first(where: { controllers[$0.id] != nil })?.id {
            workspace.select(remaining)
        }
        workspace.saveSession()
        scheduleBackgroundPrewarmIfNeeded()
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
            if let selected = window(for: group.selected) {
                if !presentationHeld, selected.tabID == workspace.selectedID || permitsPresentation {
                    mountContentIfNeeded(for: selected)
                }
                selectInGroup(selected)
            }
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
        detachWindowContent(window)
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
