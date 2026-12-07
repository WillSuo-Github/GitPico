import AppKit
import GitCore
import SwiftUI

struct RepositoryToolbarLabel: View {
    let title: LocalizedStringResource
    let systemImage: String

    init(_ title: LocalizedStringResource, systemImage: String) {
        self.title = title
        self.systemImage = systemImage
    }

    var body: some View {
        Label {
            Text(title)
        } icon: {
            Image(systemName: systemImage)
                .resizable()
                .scaledToFit()
                .frame(width: 16, height: 16)
                // Align the two tray outlines on the same baseline.
                .offset(y: systemImage == "tray.and.arrow.up" ? -0.5 : 0)
        }
    }
}

/// Repository navigation and Undo/Redo lead; an open center separates remote sync,
/// stash, external tools and search on the trailing side. Refresh lives in the status bar (⌘R).
struct RepositoryToolbar: CustomizableToolbarContent {
    static let customizationIdentifier = "GitPico.repositoryToolbar"

    @Bindable var store: RepositoryStore
    var showsWorkspaceNavigation = true
    var body: some CustomizableToolbarContent {
        if showsWorkspaceNavigation {
            ToolbarItem(id: "repository.back", placement: .navigation) {
                Button(action: store.goBack) { RepositoryToolbarLabel("Back", systemImage: "chevron.backward") }
                    .disabled(!store.canGoBack)
                    .help(Text(verbatim: String(localized: "Back") + " (⌘[)"))
            }
            ToolbarItem(id: "repository.forward", placement: .navigation) {
                Button(action: store.goForward) { RepositoryToolbarLabel("Forward", systemImage: "chevron.forward") }
                    .disabled(!store.canGoForward)
                    .help(Text(verbatim: String(localized: "Forward") + " (⌘])"))
            }
        }
        ToolbarItem(id: "repository.undo", placement: .navigation) {
            Button {
                if let record = store.undoAvailability?.undo { store.recoveryRequest = RecoveryRequest(action: .undo(record, false)) }
            } label: { RepositoryToolbarLabel("Undo", systemImage: "arrow.uturn.backward") }
            .help(store.undoAvailability?.undo.map { String(localized: "Undo \($0.title) (⌥⌘Z)") } ?? String(localized: "No Git operation to undo"))
            .disabled(store.isBusy || store.undoAvailability?.undo == nil)
        }
        ToolbarItem(id: "repository.redo", placement: .navigation) {
            Button {
                if let record = store.undoAvailability?.redo { store.recoveryRequest = RecoveryRequest(action: .undo(record, true)) }
            } label: { RepositoryToolbarLabel("Redo", systemImage: "arrow.uturn.forward") }
            .help(store.undoAvailability?.redo.map { String(localized: "Redo \($0.title) (⇧⌥⌘Z)") } ?? String(localized: "No Git operation to redo"))
            .disabled(store.isBusy || store.undoAvailability?.redo == nil)
        }
        // An empty principal view preserves AppKit's trailing action layout.
        // ToolbarSpacer alone is folded away when there is no principal item.
        ToolbarItem(id: "repository.centerSpacing", placement: .principal) {
            RepositoryToolbarActivityView(store: store)
        }
        .sharedBackgroundVisibility(.hidden)
        .customizationBehavior(.disabled)
        ToolbarItem(id: "repository.fetch", placement: .primaryAction) {
            RepositorySyncButton(store: store, action: .fetch)
        }
        ToolbarItem(id: "repository.pull", placement: .primaryAction) {
            RepositorySyncButton(store: store, action: .pull)
        }
        ToolbarItem(id: "repository.push", placement: .primaryAction) {
            RepositorySyncButton(store: store, action: .push)
        }
        ToolbarSpacer(.fixed, placement: .primaryAction)
        ToolbarItem(id: "repository.stash", placement: .primaryAction) {
            Button {
                store.showingStashSheet = true
            } label: {
                RepositoryToolbarLabel("Save Stash…", systemImage: "tray.and.arrow.down")
            }
            .disabled(!store.canInspectRepository || store.isBusy || store.changes.isEmpty || store.changes.contains(where: \.isConflicted))
            .help(Text(verbatim: String(localized: "Save Stash…") + " (⇧⌘S)"))
        }
        ToolbarItem(id: "repository.applyStash", placement: .primaryAction) {
            ApplyStashToolbarMenu(store: store)
        }
        ToolbarSpacer(.fixed, placement: .primaryAction)
        ToolbarItem(id: "repository.terminal", placement: .primaryAction) {
            TerminalToolbarButton(store: store)
        }
        ToolbarSpacer(.fixed, placement: .primaryAction)
        ToolbarItem(id: "repository.openExternal", placement: .primaryAction) {
            OpenExternalToolbarMenu(store: store)
        }
        if case .configured(let editor) = store.resolvedDefaultEditor {
            ToolbarItem(id: "repository.defaultEditor", placement: .primaryAction) {
                Button {
                    store.openInEditor(editor)
                } label: {
                    Label {
                        Text("Open in \(editor.name)")
                    } icon: {
                        // App icons include transparent margins around the artwork.
                        Image(nsImage: editor.menuIcon)
                            .renderingMode(.original)
                            .resizable()
                            .frame(width: 19, height: 19)
                    }
                }
                .disabled(!store.canInspectRepository)
                .help(Text(verbatim: String(localized: "Open in \(editor.name)") + " (⌃⌘E)"))
            }
        }
        ToolbarItem(id: "repository.refresh", placement: .primaryAction) {
            Button(action: store.refresh) {
                RepositoryToolbarLabel("Refresh", systemImage: "arrow.clockwise")
            }
            .disabled(!store.canUseRepository)
            .help(Text(verbatim: String(localized: "Refresh") + " (⌘R)"))
        }
        .defaultCustomization(.hidden)
        ToolbarItem(id: "repository.finder", placement: .primaryAction) {
            Button(action: store.revealRepositoryInFinder) {
                RepositoryToolbarLabel("Reveal in Finder", systemImage: "folder")
            }
            .disabled(!store.canInspectRepository)
            .help("Reveal in Finder")
        }
        .defaultCustomization(.hidden)
        ToolbarItem(id: "repository.newBranch", placement: .primaryAction) {
            Button {
                store.showingBranchSheet = true
            } label: {
                RepositoryToolbarLabel("New Branch", systemImage: "arrow.triangle.branch")
            }
            .disabled(!store.canIntegrate)
            .help(Text(verbatim: String(localized: "New Branch…") + " (⇧⌘B)"))
        }
        .defaultCustomization(.hidden)
        ToolbarSpacer(.fixed, placement: .primaryAction)
        ToolbarItem(id: "repository.search", placement: .primaryAction) {
            RepositorySearchView(store: store)
                .frame(width: 240)
                .accessibilityLabel("Search")
        }
    }
}

struct RepositoryPickerToolbar: CustomizableToolbarContent {
    static let toolbarIdentifier = "GitPico.pickerToolbar"

    @Bindable var store: RepositoryStore
    var body: some CustomizableToolbarContent {
        if store.workspace != nil {
            ToolbarItem(id: "picker.back", placement: .navigation) {
                Button(action: store.goBack) { RepositoryToolbarLabel("Back", systemImage: "chevron.backward") }
                    .disabled(!store.canGoBack)
                    .help(Text(verbatim: String(localized: "Back") + " (⌘[)"))
            }
            .customizationBehavior(.disabled)
            ToolbarItem(id: "picker.forward", placement: .navigation) {
                Button(action: store.goForward) { RepositoryToolbarLabel("Forward", systemImage: "chevron.forward") }
                    .disabled(!store.canGoForward)
                    .help(Text(verbatim: String(localized: "Forward") + " (⌘])"))
            }
            .customizationBehavior(.disabled)
        }
    }
}

struct TerminalToolbarButton: View {
    let store: RepositoryStore
    @State private var catalog = ExternalAppCatalog.shared

    private var resolvedTerminal: ResolvedExternalApp {
        catalog.resolve(kind: .terminal, settings: store.toolPreferences.value)
    }

    private var helpText: String {
        switch resolvedTerminal {
        case .configured(let app), .automatic(let app):
            return String(localized: "Open in \(app.name) (⌃⌘T)")
        case .missingConfigured:
            return String(localized: "Configured terminal not found. Update Default Terminal in Settings → External Tools.")
        case .unavailable:
            return String(localized: "Open in Terminal (⌃⌘T)")
        }
    }

    var body: some View {
        Button {
            store.openInTerminal(catalog: catalog)
        } label: {
            RepositoryToolbarLabel("Terminal", systemImage: "terminal")
        }
        .disabled(!store.canInspectRepository)
        .help(helpText)
    }
}

struct OpenExternalToolbarMenu: View {
    let store: RepositoryStore
    @State private var catalog = ExternalAppCatalog.shared
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        let links = store.hostedRemoteLinks
        let primaryEditor = store.resolvedDefaultEditor.app
        let editors = [primaryEditor].compactMap { $0 } + catalog.installedEditors.filter { $0.url != primaryEditor?.url }
        Menu {
            if !editors.isEmpty {
                Section("Editor") {
                    ForEach(editors) { app in
                        Button {
                            store.openInEditor(app, catalog: catalog)
                        } label: {
                            Label {
                                Text("Open in \(app.name)")
                            } icon: {
                                Image(nsImage: app.menuIcon)
                            }
                        }
                    }
                }
                Divider()
            }
            Button {
                store.revealRepositoryInFinder()
            } label: {
                Label("Reveal in Finder", systemImage: "folder")
            }
            Button {
                store.copyRepositoryPath()
            } label: {
                Label("Copy Path", systemImage: "doc.on.doc")
            }
            if !links.isEmpty {
                Divider()
                if links.count == 1, let link = links.first {
                    Link(destination: link.repository.webURL) {
                        Label(
                            link.repository.provider == .github ? "Open on GitHub" : "Open on GitLab",
                            systemImage: "globe"
                        )
                    }
                    HostedReviewWebMenu(store: store)
                } else {
                    Menu {
                        ForEach(links) { link in
                            Link("\(link.name) · \(link.repository.project)", destination: link.repository.webURL)
                        }
                    } label: {
                        Label("Open Repository on Web", systemImage: "globe")
                    }
                    HostedReviewWebMenu(store: store)
                }
            }
            Divider()
            Button {
                AppSettingsNavigation.shared.selection = .externalTools
                openSettings()
            } label: {
                Label("External Tool Settings…", systemImage: "gearshape")
            }
        } label: {
            RepositoryToolbarLabel("Open In", systemImage: "arrow.up.forward.square")
        }
        .menuIndicator(.hidden)
        .disabled(!store.canInspectRepository)
        .help("Open In")
    }
}

private struct ApplyStashToolbarMenu: View {
    let store: RepositoryStore

    var body: some View {
        let stashes = store.snapshot?.stashes ?? []
        Menu {
            if !stashes.isEmpty {
                Section("Apply Stash") {
                    ForEach(stashes.prefix(20)) { stash in
                        Button(stash.subject) { store.applyStash(stash) }
                    }
                }
                .disabled(store.isBusy)
                Divider()
            }
            Button("Show All Stashes") { store.navigate(.stashes) }
        } label: {
            RepositoryToolbarLabel("Apply Stash", systemImage: "tray.and.arrow.up")
        }
        .menuIndicator(.hidden)
        .disabled(!store.canInspectRepository)
        .help("Apply Stash")
    }
}
