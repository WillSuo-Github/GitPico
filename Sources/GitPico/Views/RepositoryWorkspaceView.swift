import SwiftUI

struct RepositoryWorkspaceView: View {
    @Bindable var workspace: RepositoryWorkspace
    @Bindable var tab: RepositoryTab
    @State private var columnVisibility: NavigationSplitViewVisibility = .automatic
    @State private var showingStarInvitation = false
    @Environment(\.controlActiveState) private var activeState
    @Environment(\.openURL) private var openURL
    private let sidebarTitlebar: SidebarTitlebarAccessory?
    var presentsAlerts: Bool
    var descriptorChanged: () -> Void
    private var showsRepository: Bool { !tab.showsRepositoryPicker && tab.store.snapshot != nil }
    private var statusBarInset: CGFloat { showsRepository ? RepositoryStatusBar.height : 0 }
    private var canPresentStarInvitation: Bool {
        presentsAlerts && activeState == .key && workspace.selectedID == tab.id
            && showsRepository && !tab.isBusy && workspace.error == nil && tab.store.error == nil
            && workspace.preferences.canInviteToStar(repositoryCount: workspace.library.document.repositories.count)
    }
    init(workspace: RepositoryWorkspace, tab: RepositoryTab? = nil, presentsAlerts: Bool = true,
         sidebarTitlebar: SidebarTitlebarAccessory? = nil, descriptorChanged: @escaping () -> Void = {}) {
        self.workspace = workspace
        self.tab = tab ?? workspace.activeTab
        self.presentsAlerts = presentsAlerts
        self.sidebarTitlebar = sidebarTitlebar
        self.descriptorChanged = descriptorChanged
    }
    var body: some View {
        Group {
            if showsRepository {
                splitView
                    .toolbar(id: RepositoryToolbar.customizationIdentifier) {
                        RepositoryToolbar(store: tab.store)
                    }
            } else {
                splitView
                    .toolbar(id: RepositoryPickerToolbar.toolbarIdentifier) {
                        RepositoryPickerToolbar(store: tab.store)
                    }
            }
        }
        .toolbar(removing: .title)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if !showsRepository { RepositoryStatusBar(store: tab.store) }
        }
        .overlay(alignment: .bottom) {
            if showsRepository { WorkspaceStatusBar(store: tab.store, layer: .controls) }
        }
        .onAppear {
            let visibility = $columnVisibility
            sidebarTitlebar?.toggleSidebar = {
                let showsSidebar = visibility.wrappedValue != .detailOnly
                withAnimation { visibility.wrappedValue = showsSidebar ? .detailOnly : .all }
            }
        }
        .onChange(of: columnVisibility, initial: true) { _, visibility in
            sidebarTitlebar?.updateSidebarVisibility(visibility != .detailOnly)
        }
        .onChange(of: tab.title, initial: true) { descriptorChanged() }
        .onChange(of: tab.isBusy) { descriptorChanged() }
        .onChange(of: tab.showsActivitySpinner) { descriptorChanged() }
        .onChange(of: tab.store.snapshot == nil) { descriptorChanged() }
        .onChange(of: tab.showsRepositoryPicker) { descriptorChanged() }
        .alert("Repository Tabs", isPresented: Binding(get: { presentsAlerts && workspace.selectedID == tab.id && workspace.error != nil }, set: { if !$0 { workspace.error = nil } })) {
            Button("OK") { workspace.error = nil }
        } message: { Text(workspace.error ?? "") }
        .onChange(of: canPresentStarInvitation, initial: true) { _, ready in
            if ready && workspace.preferences.claimStarInvitation(repositoryCount: workspace.library.document.repositories.count) {
                showingStarInvitation = true
            }
        }
        .alert("Enjoying GitPico?", isPresented: $showingStarInvitation) {
            Button("Open on GitHub") {
                openURL(URL(string: "https://github.com/WillSuo-Github/GitPico")!)
            }
            Button("Dismiss", role: .cancel) {}
        } message: {
            Text("A star on GitHub helps other developers discover GitPico.")
        }
    }

    private var splitView: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            VStack(spacing: 0) {
                Group {
                    if showsRepository {
                        SidebarView(store: tab.store)
                            .environment(\.repositoryStatusBarInset, statusBarInset)
                    } else {
                        RepositoryPickerSidebarView(workspace: workspace, tab: tab)
                    }
                }
                .safeAreaPadding(.bottom, showsRepository ? 0 : RepositoryStatusBar.height)
            }
            .frame(minWidth: 240)
            .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { width in
                sidebarTitlebar?.updateSidebarWidth(width)
            }
            .navigationSplitViewColumnWidth(min: 240, ideal: 280, max: 400)
            .toolbar(removing: .sidebarToggle)
        } detail: {
            VStack(spacing: 0) {
                if let warning = workspace.draftSaveWarning {
                    NoticeBanner(icon: "exclamationmark.triangle.fill", title: "Commit drafts could not be saved", message: warning) {
                        Button("Retry", action: workspace.flushDrafts)
                    }
                }
                if let warning = workspace.sessionSaveWarning {
                    NoticeBanner(icon: "exclamationmark.triangle.fill", title: "Workspace could not be saved", message: warning) {
                        Button("Retry", action: workspace.retrySessionSave)
                    }
                }
                ContentView(store: tab.store, showsSidebar: false, statusBarInset: statusBarInset)
            }
            .safeAreaPadding(.bottom, showsRepository ? 0 : RepositoryStatusBar.height)
            .overlay(alignment: .bottom) {
                if showsRepository { WorkspaceStatusBar(store: tab.store, layer: .backdrop) }
            }
        }
        .navigationSplitViewStyle(.balanced)
        .background {
            if showsRepository { Rectangle().fill(.windowBackground).ignoresSafeArea(.container, edges: .top) }
        }
        .frame(minWidth: 1080, minHeight: 680)
        .disabled(tab.isOpening)
    }
}

private struct WorkspaceStatusBar: View {
    enum Layer { case controls, backdrop }

    let store: RepositoryStore
    let layer: Layer

    var body: some View {
        if store.destination != .workingCopy {
            switch layer {
            case .controls:
                RepositoryStatusBar(store: store, showsBackground: false)
            case .backdrop:
                RepositoryStatusBarBackground(
                    isRunning: store.isPerformingStatusActivity,
                    featherHeight: RepositoryStatusBarBackground.featherHeight
                )
                .frame(height: RepositoryStatusBar.height + RepositoryStatusBarBackground.featherHeight)
            }
        }
    }
}
