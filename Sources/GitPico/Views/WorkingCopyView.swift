import AppKit
import GitCore
import SwiftUI

struct WorkingCopyView: View {
    @Bindable var store: RepositoryStore
    @State private var preferences = AppPreferences.shared
    @State private var entered = false
    var files: [WorkingFileEntry] { store.workingList.files }
    var isFiltered: Bool { !store.search.isEmpty || store.workingOnlyConflicts || store.showAllFiles || store.showIgnoredFiles }
    var body: some View {
        let treeRows = preferences.workingTreeView ? store.visibleWorkingTreeRows : []
        let hasFolders = store.hasWorkingTreeFolders
        let showFolderCheckboxes = !store.changes.isEmpty
        let selection = store.selectedWorkingFiles
        let selectionActions = WorkingSelectionActions(targets: selection.isEmpty ? [] : store.workingTargets())
        PersistentSplitView(name: "working", width: 340) {
            PinnedScrollPane { insets in
                Group {
                    if preferences.workingTreeView {
                        List(selection: Binding<Set<String>>(get: { store.selectedWorkingFiles }, set: { paths in
                            store.setWorkingSelection(paths, keepingActiveFile: true)
                        })) {
                            ForEach(treeRows) { row in
                                switch row.kind {
                                case .folder(let folder, let isExpanded):
                                    WorkingFolderRow(
                                        store: store,
                                        folder: folder,
                                        depth: row.depth,
                                        isExpanded: isExpanded,
                                        showsCheckboxColumn: showFolderCheckboxes
                                    )
                                    .listRowInsets(EdgeInsets(top: 2, leading: 8, bottom: 2, trailing: 8))
                                case .file(let file):
                                    workingFileItem(file, showsParentFolder: false, isSelected: selection.contains(file.path), selectionActions: selectionActions)
                                        .padding(.leading, WorkingTreeLayout.fileLeadingInset(depth: row.depth, hasFolders: hasFolders))
                                        .background(alignment: .leading) {
                                            WorkingTreeIndentGuides(
                                                depth: row.depth,
                                                isSelected: selection.contains(file.path)
                                            )
                                        }
                                        .tag(file.path)
                                        .listRowInsets(EdgeInsets(top: 2, leading: 8, bottom: 2, trailing: 8))
                                }
                            }
                        }.listStyle(.plain).pinnedScrollInsets(insets)
                    } else {
                        WorkingFlatList(store: store, files: files, selection: selection, insets: insets)
                    }
                }
                .staggeredEntrance(isShowing: entered, index: 0, style: .pane)
                .overlay {
                    if files.isEmpty && store.isLoadingWorkingFiles { ProgressView("Loading files…") }
                    else if files.isEmpty { EmptyPane(title: isFiltered ? String(localized: "No matching files") : String(localized: "Nothing to commit"), subtitle: isFiltered ? String(localized: "Change the file filter or refresh.") : String(localized: "Your working copy matches HEAD. Show All Files to browse the tree."), icon: isFiltered ? "line.3.horizontal.decrease.circle" : "checkmark.seal") }
                }
            } top: {
                WorkingListHeader(store: store, selectionCount: selection.count, selectionActions: selectionActions)
                if store.snapshot?.operation != RepositoryOperation.none {
                    WorkingOperationPanel(store: store, onlyConflicts: $store.workingOnlyConflicts)
                }
            } bottom: {
                if store.snapshot?.operation == RepositoryOperation.none {
                    CommitComposer(store: store)
                        .staggeredEntrance(isShowing: entered, index: 1, style: .card)
                }
            }
            .environment(\.repositoryStatusBarInset, 0)
        } trailing: {
            WorkingDiffView(store: store)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .environment(\.repositoryStatusBarInset, RepositoryStatusBar.height)
                .overlay(alignment: .bottom) {
                    RepositoryStatusBar(store: store, alignsTrailing: true)
                }
                .clipped()
        }.task(id: "\(store.repositoryToken):\(store.showAllFiles):\(store.showIgnoredFiles):\(store.showAssumeUnchanged)") { if store.showAllFiles || store.showIgnoredFiles || store.showAssumeUnchanged { await store.refreshFileBrowser() } }
        .task(id: store.workingFilesInput) { await store.rebuildWorkingList() }
        .staggeredEntranceTrigger($entered, id: store.repositoryToken)

    }

    @ViewBuilder
    private func workingFileItem(_ file: WorkingFileEntry, showsParentFolder: Bool, isSelected: Bool, selectionActions: WorkingSelectionActions) -> some View {
        if let change = file.change {
            WorkingFileRow(store: store, file: change, showsParentFolder: showsParentFolder, isSelected: isSelected,
                           targetActions: isSelected ? selectionActions : WorkingSelectionActions(targets: [change]))
                .onDrag {
                    // Resolve the selection at drag start to avoid rebuilding it for each row.
                    let paths = store.workingTargets(file.path).map(\.path).sorted()
                    return store.dragProvider(.workingFiles(paths))
                }
        } else {
            BrowserFileRow(store: store, file: file, showsParentFolder: showsParentFolder)
        }
    }
}

struct WorkingSelectionActions {
    let canStage: Bool
    let canUnstage: Bool

    init(targets: [FileChange]) {
        canStage = targets.contains { !$0.isConflicted && $0.isUnstaged }
        canUnstage = targets.contains { !$0.isConflicted && $0.isStaged }
    }
}

/// Branch → upstream, change counts, sorting/visibility options and bulk staging.
private struct WorkingListHeader: View {
    @Bindable var store: RepositoryStore
    let selectionCount: Int
    let selectionActions: WorkingSelectionActions
    @State private var preferences = AppPreferences.shared
    var upstream: String? { store.snapshot?.references.first(where: \.isCurrent)?.upstream.nilIfEmpty }
    var body: some View {
        let unstagedCount = store.unstaged.count, stagedCount = store.staged.count
        let visibleChanges = store.workingList.files.compactMap(\.change)
        let visibleStageCount = visibleChanges.count { $0.isUnstaged && !$0.isConflicted }
        let visibleUnstageCount = visibleChanges.count { $0.isStaged && !$0.isConflicted }
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text("Changes").font(.system(size: 13, weight: .semibold, design: .rounded))
                if !store.changes.isEmpty { Chip(text: "\(store.changes.count)", tint: .accentColor) }
                Spacer(minLength: 4)
                Picker("View", selection: $preferences.workingTreeView) {
                    Image(systemName: "list.bullet").accessibilityLabel("Flat List").tag(false)
                    Image(systemName: "list.bullet.indent").accessibilityLabel("File Tree").tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .controlSize(.small)
                .fixedSize()
                .help("Switch between flat list and folder tree")
                Menu {
                    Picker("Sort By", selection: $store.workingOrderByStatus) { Text("Status").tag(true); Text("File Name").tag(false) }
                    Divider()
                    Picker("View", selection: $preferences.workingTreeView) {
                        Text("Flat List").tag(false)
                        Text("File Tree").tag(true)
                    }
                    if preferences.workingTreeView && store.hasWorkingTreeFolders {
                        Button("Expand All") { store.expandAllWorkingFolders() }.disabled(!store.canExpandAllWorkingFolders)
                        Button("Collapse All") { store.collapseAllWorkingFolders() }.disabled(!store.canCollapseAllWorkingFolders)
                    }
                    Divider()
                    Toggle("Show All Files", isOn: $store.showAllFiles)
                    Toggle("Show Ignored Files", isOn: $store.showIgnoredFiles)
                    Toggle("Show Assume-Unchanged Files", isOn: $store.showAssumeUnchanged)
                    if selectionCount > 1 {
                        Divider()
                        visibleStageButtons(stageCount: visibleStageCount, unstageCount: visibleUnstageCount)
                    }
                } label: { Image(systemName: "line.3.horizontal.decrease.circle") }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("Sort and file visibility")
            }
            HStack(spacing: 6) {
                Image(systemName: "arrow.triangle.branch").imageScale(.small)
                Text(store.snapshot?.branch ?? "—").lineLimit(1)
                Image(systemName: "arrow.right").imageScale(.small).foregroundStyle(.tertiary)
                Text(upstream ?? String(localized: "No upstream")).lineLimit(1).foregroundStyle(upstream == nil ? .tertiary : .secondary)
                Spacer(minLength: 4)
                if stagedCount > 0 { Text("\(stagedCount) staged").foregroundStyle(.tint) }
                if unstagedCount > 0 { Text("\(unstagedCount) unstaged") }
            }.font(.system(size: 11, design: .rounded)).foregroundStyle(.secondary).truncationMode(.middle)
            HStack(spacing: 8) {
                if selectionCount > 1 {
                    Button("Stage") { store.stageSelectedFiles() }
                        .disabled(store.isBusy || !selectionActions.canStage)
                    Button("Unstage") { store.unstageSelectedFiles() }
                        .disabled(store.isBusy || !selectionActions.canUnstage)
                    Spacer(minLength: 0)
                    Text("\(selectionCount) selected").font(.system(size: 11, design: .rounded)).foregroundStyle(.secondary)
                } else {
                    visibleStageButtons(stageCount: visibleStageCount, unstageCount: visibleUnstageCount)
                    Spacer(minLength: 0)
                }
            }
            .controlSize(.small)
            // Changing selection must not change the list's top scroll inset.
            .frame(height: 20)
            if !store.search.isEmpty {
                SearchScopeBar(title: String(localized: "Working copy · file names"), query: store.search) { store.search = "" }
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 9)
    }

    @ViewBuilder private func visibleStageButtons(stageCount: Int, unstageCount: Int) -> some View {
        Button("Stage Visible · \(stageCount)", action: store.stageVisibleFiles)
            .disabled(store.isBusy || stageCount == 0)
            .help("Stage only changed files matching the current file filter.")
        Button("Unstage Visible · \(unstageCount)", action: store.unstageVisibleFiles)
            .disabled(store.isBusy || unstageCount == 0)
            .help("Unstage only files matching the current file filter.")
    }
}

struct WorkingFileRow: View {
    @Environment(\.controlActiveState) private var activeState
    var selectedText: Color { Color(nsColor: activeState == .key ? .alternateSelectedControlTextColor : .unemphasizedSelectedTextColor) }
    @Bindable var store: RepositoryStore
    let file: FileChange
    let showsParentFolder: Bool
    let isSelected: Bool
    let targetActions: WorkingSelectionActions
    var usesContextMenu = true
    @ViewBuilder var body: some View {
        if usesContextMenu { row.contextMenu { menuItems } }
        else { row }
    }
    private var row: some View {
        HStack(spacing: 8) {
            Button { store.toggleWorkingFile(file) } label: {
                Image(systemName: file.isStaged ? (file.isUnstaged ? "minus.square.fill" : "checkmark.square.fill") : "square")
                    .foregroundStyle(isSelected ? selectedText : file.isStaged ? Color.accentColor : Color.secondary)
                    .frame(width: 14)
            }.buttonStyle(.plain).disabled(store.isBusy).help(file.isConflicted ? "Resolve conflict" : file.isStaged && !file.isUnstaged ? "Unstage selected files" : "Stage selected files, including remaining changes")
            .accessibilityLabel(file.isConflicted ? String(localized: "Resolve conflict in \(file.path)") : (file.isStaged && !file.isUnstaged ? String(localized: "Unstage \(file.path)") : String(localized: "Stage \(file.path)")))
            .accessibilityValue(file.isStaged && file.isUnstaged ? "Partially staged" : file.isStaged ? "Staged" : "Unstaged")
            StatusBadge(status: file.displayStatus, selected: isSelected)
            FilePathLabel(path: file.path, selectedText: isSelected ? selectedText : nil, showsParentFolder: showsParentFolder)
            Spacer(minLength: 0)
        }.frame(height: 24).contentShape(Rectangle()).help(file.path + " · " + (file.isStaged && file.isUnstaged ? String(localized: "Staged and unstaged changes") : file.isStaged ? String(localized: "Staged") : localizedFileStatus(file.displayStatus)))
    }
    @ViewBuilder var menuItems: some View {
        LFSFileContextMenu(store: store, path: file.path)
        if file.isConflicted { Button("Resolve Conflict…") { store.selectChange(file, staged: false) } }
        else {
            Button("Stage Selected Files") { store.stageSelectedFiles(file.path) }.disabled(store.isBusy || !targetActions.canStage)
            Button("Unstage Selected Files") { store.unstageSelectedFiles(file.path) }.disabled(store.isBusy || !targetActions.canUnstage)
        }
        Divider()
        Button("Discard Local Changes…") { store.discardSelection(file.path) }.disabled(store.isBusy || file.isConflicted)
        Menu("Save Patch as File") {
            Button("Unstaged Changes…") { store.localChange(.export(.unstaged, store.selectedWorkingFiles.contains(file.path) ? store.selectedWorkingFiles.sorted() : [file.path])) }.disabled(!file.isUnstaged)
            Button("Staged Changes…") { store.localChange(.export(.staged, store.selectedWorkingFiles.contains(file.path) ? store.selectedWorkingFiles.sorted() : [file.path])) }.disabled(!file.isStaged)
        }.disabled(store.isBusy || file.isConflicted)
        Divider()
        Button("Stash This File…") { store.stashAction(.save([file.path], false)) }.disabled(file.isConflicted || store.snapshot?.hasHEAD != true)
        Button("Compare in External Tool…") { store.externalTool(.working(file.path, store.stagedDiff)) }.disabled(file.isConflicted || store.isBusy)
        Button("Show File History…") { store.navigate(.fileHistory(file.path, "HEAD")) }.disabled(store.snapshot?.hasHEAD != true || file.isUntracked)
        Button("Open in Default Editor") { if let root = store.snapshot?.root { NSWorkspace.shared.open(root.appendingPathComponent(file.path)) } }
        Button("Reveal in Finder") { if let root = store.snapshot?.root { NSWorkspace.shared.activateFileViewerSelecting([root.appendingPathComponent(file.path)]) } }
        Button("Copy Path") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(file.path, forType: .string) }
    }
}

/// Geometry constants shared by tree folder rows and indented file rows.
enum WorkingTreeLayout {
    static let indentStep: CGFloat = 14
    static let chevronWidth: CGFloat = 14
    static let chevronSpacing: CGFloat = 4
    static let chevronGutter: CGFloat = chevronWidth + chevronSpacing

    static func folderLeadingInset(depth: Int) -> CGFloat {
        CGFloat(max(0, depth)) * indentStep
    }

    static func fileLeadingInset(depth: Int, hasFolders: Bool) -> CGFloat {
        CGFloat(max(0, depth)) * indentStep + (hasFolders ? chevronGutter : 0)
    }
}

struct WorkingTreeIndentGuides: View {
    @Environment(\.controlActiveState) private var activeState
    let depth: Int
    var isSelected: Bool = false

    private var guideColor: Color {
        if isSelected {
            return activeState == .key
                ? Color(nsColor: .alternateSelectedControlTextColor).opacity(0.18)
                : Color(nsColor: .separatorColor).opacity(0.45)
        }
        return Color(nsColor: .separatorColor).opacity(0.45)
    }

    var body: some View {
        if depth > 0 {
            ZStack(alignment: .leading) {
                ForEach(0..<depth, id: \.self) { level in
                    Rectangle()
                        .fill(guideColor)
                        .frame(width: 0.5)
                        .padding(.leading, CGFloat(level) * WorkingTreeLayout.indentStep + WorkingTreeLayout.chevronWidth / 2)
                }
            }
            .frame(maxHeight: .infinity, alignment: .leading)
            .padding(.vertical, -2)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }
}

struct WorkingFolderRow: View {
    @Bindable var store: RepositoryStore
    let folder: WorkingFileTreeFolder
    let depth: Int
    let isExpanded: Bool
    let showsCheckboxColumn: Bool

    private var revealURL: URL? {
        guard let root = store.snapshot?.root else { return nil }
        let candidate = root.appendingPathComponent(folder.path)
        return FileManager.default.fileExists(atPath: candidate.path) ? candidate : nil
    }

    private var stageSymbol: String {
        switch folder.stageState {
        case .staged: "checkmark.square.fill"
        case .mixed: "minus.square.fill"
        case .conflicted: "exclamationmark.square.fill"
        case .unstaged, .none: "square"
        }
    }

    private var stageColor: Color {
        switch folder.stageState {
        case .staged, .mixed: .accentColor
        case .conflicted: Pico.deletion
        case .unstaged, .none: .secondary
        }
    }

    private var stageHelp: String {
        switch folder.stageState {
        case .staged: String(localized: "Unstage all changes in this folder")
        case .conflicted: String(localized: "Resolve conflict")
        case .mixed, .unstaged, .none: String(localized: "Stage all changes in this folder")
        }
    }

    private var stageAccessibilityLabel: String {
        switch folder.stageState {
        case .staged: String(localized: "Unstage \(folder.path)")
        case .conflicted: String(localized: "Resolve conflict in \(folder.path)")
        case .mixed, .unstaged, .none: String(localized: "Stage \(folder.path)")
        }
    }

    private var stageAccessibilityValue: String {
        switch folder.stageState {
        case .staged: String(localized: "Staged")
        case .mixed: String(localized: "Partially staged")
        case .conflicted: localizedFileStatus("Conflict")
        case .unstaged, .none: String(localized: "Unstaged")
        }
    }

    private func toggleExpansion() {
        let recursive = NSEvent.modifierFlags.contains(.option)
        store.toggleWorkingFolderExpansion(folder.path, recursive: recursive)
    }

    var body: some View {
        HStack(spacing: 0) {
            if depth > 0 {
                Color.clear.frame(width: WorkingTreeLayout.folderLeadingInset(depth: depth), height: 1)
            }
            Button(action: toggleExpansion) {
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .semibold, design: .rounded))
                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
                    .foregroundStyle(.secondary)
                    .frame(width: WorkingTreeLayout.chevronWidth, height: 24)
                    .padding(.trailing, WorkingTreeLayout.chevronSpacing)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(folder.name)
            .accessibilityValue(isExpanded ? String(localized: "Expanded") : String(localized: "Collapsed"))

            if showsCheckboxColumn {
                if folder.hasChanges {
                    Button { store.toggleWorkingFolder(folder.path) } label: {
                        Image(systemName: stageSymbol)
                            .foregroundStyle(stageColor)
                            .frame(width: 14, height: 24)
                            .padding(.trailing, 8)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(store.isBusy)
                    .help(stageHelp)
                    .accessibilityLabel(stageAccessibilityLabel)
                    .accessibilityValue(stageAccessibilityValue)
                } else {
                    Color.clear.frame(width: 22, height: 24)
                }
            }

            Button(action: toggleExpansion) {
                HStack(spacing: 8) {
                    Image(systemName: isExpanded ? "folder.fill" : "folder")
                        .font(.system(size: 12.5, weight: .regular, design: .rounded))
                        .foregroundStyle(.secondary)
                        .frame(width: 17, height: 17)
                    Text(folder.name)
                        .font(.system(size: 12, weight: .medium, design: .rounded))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 4)
                    if folder.changedCount > 0 && folder.changedCount < folder.fileCount {
                        HStack(spacing: 0) {
                            Text("\(folder.changedCount)").foregroundStyle(.tint)
                            Text("/\(folder.fileCount)").foregroundStyle(.tertiary)
                        }
                        .font(.system(size: 10.5, weight: .medium, design: .rounded).monospacedDigit())
                    } else {
                        Text("\(folder.fileCount)")
                            .font(.system(size: 10.5, weight: .medium, design: .rounded).monospacedDigit())
                            .foregroundStyle(.tertiary)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 24, maxHeight: 24, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .frame(height: 24)
        .background(alignment: .leading) {
            WorkingTreeIndentGuides(depth: depth)
        }
        .help(folder.path)
        .itemProvider {
            guard !store.isBusy, folder.nonConflictedChangedCount > 0 else { return nil }
            let paths = store.visibleWorkingChanges(inFolder: folder.path).filter { !$0.isConflicted }.map(\.path).sorted()
            guard !paths.isEmpty else { return nil }
            return store.dragProvider(.workingFiles(paths))
        }
        .contextMenu {
            if folder.hasChanges {
                Button("Stage Folder") { store.stageWorkingFolder(folder.path) }
                    .disabled(store.isBusy || folder.stageableCount == 0)
                Button("Unstage Folder") { store.unstageWorkingFolder(folder.path) }
                    .disabled(store.isBusy || folder.unstageableCount == 0)
                Divider()
                Button("Discard Folder Changes…") { store.discardWorkingFolder(folder.path) }
                    .disabled(store.isBusy || folder.nonConflictedChangedCount == 0)
                Button("Stash Folder Changes…") { store.stashWorkingFolder(folder.path) }
                    .disabled(store.isBusy || folder.nonConflictedChangedCount == 0 || store.snapshot?.hasHEAD != true)
                Divider()
            }
            Button("Expand All") { store.expandAllWorkingFolders() }.disabled(!store.canExpandAllWorkingFolders)
            Button("Collapse All") { store.collapseAllWorkingFolders() }.disabled(!store.canCollapseAllWorkingFolders)
            Divider()
            Button("Reveal in Finder") {
                if let url = revealURL { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            }.disabled(revealURL == nil)
            Button("Copy Path") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(folder.path, forType: .string)
            }
        }
    }
}

/// Bottom-anchored composer: subject, optional description, identity/options and the primary Commit button.
struct CommitComposer: View {
    static let cardCornerRadius: CGFloat = 12
    static let innerPadding: CGFloat = 8
    static let outerHorizontalPadding: CGFloat = 8
    static let outerTopPadding: CGFloat = 6
    static let outerBottomPadding: CGFloat = 6
    static let bodyEditorHeight: CGFloat = 76
    static let bodyVerticalPadding: CGFloat = 4
    static let bodySectionHeight: CGFloat = 1 + bodyEditorHeight + bodyVerticalPadding * 2

    static func bodyAnimation(reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : .spring(duration: 0.26, bounce: 0)
    }

    @Bindable var store: RepositoryStore
    @State private var workflows: CommitWorkflowLibrary
    @State private var insertion: CommitTemplateInsertion?
    @State private var showBody = false
    @State private var ai = AICommitSession()
    @AppStorage("aiCommit.scope") private var aiScope: AICommitScope = .staged
    @FocusState private var subjectFocused: Bool
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @Environment(\.repositoryStatusMotionEnabled) private var motionEnabled
    private var reduceMotion: Bool { systemReduceMotion || !motionEnabled }
    private var isBodyVisible: Bool { showBody || !store.commitBody.isEmpty }
    init(store: RepositoryStore, workflows: CommitWorkflowLibrary = .shared) {
        self.store = store; _workflows = State(initialValue: workflows)
    }
    var commitTitle: String {
        if store.amend { return String(localized: "Amend Commit") }
        let count = store.staged.count
        return count == 0 ? String(localized: "Commit") : String(localized: "Commit \(count) Files")
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(spacing: 0) {
                HStack(spacing: 6) {
                    TextField("Summary", text: $store.commitSubject).textFieldStyle(.plain).font(.system(size: 13, weight: .medium, design: .rounded)).focused($subjectFocused).accessibilityLabel("Commit summary")
                    if !store.commitSubject.isEmpty { Text("\(store.commitSubject.count)").font(.system(size: 10, design: .rounded).monospacedDigit()).foregroundStyle(store.commitSubject.count > 72 ? Pico.warning : Color.secondary.opacity(0.6)).help("Summary length; 50–72 characters reads best in logs") }
                    CommitComposerTools(isGenerating: ai.isGenerating,
                                        canGenerate: store.aiCommitUnavailableReason(scope: aiScope) == nil,
                                        aiHelp: aiHelp, scope: $aiScope, showBody: $showBody,
                                        hasDescription: !store.commitBody.isEmpty, generate: toggleAI)
                }.padding(.leading, 10).padding(.trailing, 6).frame(height: 32)
                AnimatedVerticalDisclosure(progress: isBodyVisible ? 1 : 0, expandedHeight: Self.bodySectionHeight) {
                    VStack(spacing: 0) {
                        Divider().padding(.horizontal, 8)
                        TextEditor(text: $store.commitBody)
                            .font(.system(size: 12, design: .rounded))
                            .frame(height: Self.bodyEditorHeight)
                            .scrollContentBackground(.hidden)
                            .padding(.horizontal, 5)
                            .padding(.vertical, Self.bodyVerticalPadding)
                            .accessibilityLabel("Commit description")
                            .overlay(alignment: .topLeading) {
                                if store.commitBody.isEmpty {
                                    Text("Description")
                                        .font(.system(size: 12, design: .rounded))
                                        .foregroundStyle(.tertiary)
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 4)
                                        .allowsHitTesting(false)
                                }
                            }
                    }
                }
            }
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .strokeBorderOverlay(RoundedRectangle(cornerRadius: 8, style: .continuous), subjectFocused ? Color.accentColor.opacity(0.7) : Color(nsColor: .separatorColor), lineWidth: subjectFocused ? 1.5 : 0.5)
            HStack(spacing: 6) {
                CommitIdentityMenu(store: store, library: workflows).frame(minWidth: 0, maxWidth: 140, alignment: .leading)
                Spacer(minLength: 2)
                Toggle("Amend", isOn: $store.amend).toggleStyle(.checkbox).font(.system(size: 11, design: .rounded)).fixedSize().disabled(store.isBusy || store.snapshot?.hasHEAD != true).help("Replace the last commit with the staged changes")
                Menu {
                    Toggle("Add Signed-off-by Trailer", isOn: $store.signOff)
                    Menu("Insert Template") {
                        ForEach(workflows.templates) { template in
                            Button(template.name) { insertion = CommitTemplateInsertion(name: template.name, text: template.text, root: store.snapshot?.root) }
                        }
                        Button("Repository Git Template…") {
                            guard let repository = store.repository else { return }
                            let root = store.snapshot?.root
                            Task {
                                do { let text = try await repository.configuredCommitTemplate(); guard root == store.snapshot?.root else { return }; insertion = CommitTemplateInsertion(name: String(localized: "Repository Git Template"), text: text, root: root) }
                                catch { store.error = error.localizedDescription }
                            }
                        }
                    }
                    Button("Edit Identity…") { store.navigate(.repositorySettings) }
                } label: { Image(systemName: store.signOff ? "signature" : "ellipsis.circle") }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help(store.signOff ? "Signed-off-by will be added" : "Commit options")
                Button(commitTitle, action: store.commit).buttonStyle(.borderedProminent).disabled(!store.canCommit)
                    .lineLimit(1).fixedSize().layoutPriority(1)
                    .help(store.commitUnavailableReason ?? String(localized: "Commit staged changes (⌘Return)"))
            }.controlSize(.regular)
            if let error = ai.error {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Image(systemName: "sparkles").imageScale(.small)
                    Text(error).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                    Spacer(minLength: 0)
                    AISettingsButton().buttonStyle(.link)
                    Button { ai.error = nil } label: { Image(systemName: "xmark") }.buttonStyle(.plain).help("Dismiss")
                }.font(.system(size: 11, design: .rounded)).foregroundStyle(Pico.warning)
            }
            if let message = statusMessage {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Image(systemName: message.icon).imageScale(.small)
                    Text(message.text).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                    Spacer(minLength: 0)
                    if store.commitWarning != nil { Button("Inspect Reflog") { store.navigate(.reflog) }.buttonStyle(.link) }
                }.font(.system(size: 11, design: .rounded)).foregroundStyle(message.color)
            }
        }
        .padding(Self.innerPadding)
        .background {
            RoundedRectangle(cornerRadius: Self.cardCornerRadius, style: .continuous)
                .fill(Color(nsColor: .underPageBackgroundColor))
                .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.24 : 0.05), radius: 4, y: 1)
        }
        .strokeBorderOverlay(
            RoundedRectangle(cornerRadius: Self.cardCornerRadius, style: .continuous),
            Color(nsColor: .separatorColor).opacity(colorScheme == .dark ? 0.9 : 0.8),
            lineWidth: 0.5
        )
        .padding(.horizontal, Self.outerHorizontalPadding)
        .padding(.top, Self.outerTopPadding)
        .padding(.bottom, Self.outerBottomPadding)
        .animation(Self.bodyAnimation(reduceMotion: reduceMotion), value: isBodyVisible)
        .onChange(of: store.amend) { store.updateAmend() }
        .sheet(item: $insertion) { CommitTemplateInsertionView(store: store, insertion: $0) }
        .onDisappear { ai.cancel() }
        .onChange(of: store.snapshot?.root) { ai.cancel(); ai.error = nil }
        .onChange(of: aiScope) { ai.cancel(); ai.error = nil }
    }
    private func toggleAI() {
        if ai.isGenerating { ai.cancel(); return }
        let settings = AICommitPreferences.shared.value, provider = settings.resolvedProvider
        guard let executable = settings.executable(for: provider) else {
            ai.error = String(localized: "\(provider.title) was not found. Install a supported AI CLI or choose one in Settings → AI Commits.")
            return
        }
        ai.generate(in: store, settings: settings, provider: provider, executable: executable, scope: aiScope)
    }
    var aiHelp: String {
        if ai.isGenerating { return String(localized: "Stop generating") }
        if let reason = store.aiCommitUnavailableReason(scope: aiScope) { return reason }
        let tool = AICommitPreferences.shared.value.resolvedProvider.title
        return store.commitSubject.isEmpty && store.commitBody.isEmpty ? String(localized: "Write the commit message with \(tool)") : String(localized: "Replace the commit message with \(tool)")
    }
    var statusMessage: (text: String, icon: String, color: Color)? {
        if let warning = store.commitWarning { return (warning, "exclamationmark.triangle.fill", Pico.warning) }
        if let feedback = store.commitFeedback { return (feedback, "checkmark.circle.fill", .green) }
        if store.changes.contains(where: \.isConflicted) { return (String(localized: "Select a conflicted file to resolve it."), "exclamationmark.triangle.fill", Pico.warning) }
        if store.amend { return (String(localized: "Amend replaces the HEAD commit."), "info.circle", Pico.warning) }
        if let reason = store.commitUnavailableReason { return (reason, "info.circle", .secondary) }
        return nil
    }
}

struct AnimatedVerticalDisclosure<Content: View>: View, Animatable {
    nonisolated var progress: CGFloat
    let expandedHeight: CGFloat
    @ViewBuilder let content: () -> Content

    nonisolated var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    var body: some View {
        let clamped = min(max(progress, 0), 1)
        let visibleOpacity = Double(min(max((clamped - 0.12) / 0.88, 0), 1))
        ZStack(alignment: .top) {
            if clamped > 0.001 {
                content()
                    .frame(height: expandedHeight, alignment: .top)
                    .opacity(visibleOpacity)
                    .transition(.identity)
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: expandedHeight * clamped, alignment: .top)
        .clipped()
        .allowsHitTesting(clamped > 0.95)
    }
}

/// File name emphasized, parent folder dimmed — long paths stay scannable.
struct FilePathLabel: View {
    let path: String
    var selectedText: Color? = nil
    var showsParentFolder: Bool = true
    var body: some View {
        let folder = showsParentFolder ? (path as NSString).deletingLastPathComponent : ""
        HStack(spacing: 5) {
            Text((path as NSString).lastPathComponent).foregroundStyle(selectedText ?? .primary).layoutPriority(1)
            if !folder.isEmpty { Text(folder).foregroundStyle(selectedText.map { AnyShapeStyle($0.opacity(0.75)) } ?? AnyShapeStyle(.secondary)).truncationMode(.head) }
        }.font(.system(size: 12, design: .rounded)).lineLimit(1)
    }
}

struct WorkingDiffView: View {
    @Bindable var store: RepositoryStore
    var body: some View {
        VStack(spacing: 0) {
            if let file = store.currentChange, file.isConflicted {
                ConflictResolverView(store: store, path: file.path).id(file.path)
            } else if let file = store.currentChange {
                FileTitleBar(path: file.path, subtitle: store.stagedDiff ? String(localized: "HEAD → Index") : String(localized: "Index → Working Copy"), status: file.displayStatus) {
                    Picker("Diff version", selection: $store.stagedDiff) { Text("Unstaged").tag(false).disabled(!file.isUnstaged && !file.isConflicted); Text("Staged").tag(true).disabled(!file.isStaged) }
                        .pickerStyle(.segmented).labelsHidden().fixedSize()
                    DiffLayoutPicker()
                    Menu {
                        Toggle("Ignore Whitespace", isOn: $store.ignoreWhitespace)
                        Picker("Context Lines", selection: $store.diffContext) { ForEach([3, 7, 15, 30], id: \.self) { Text("\($0) lines").tag($0) } }
                    } label: { Image(systemName: store.ignoreWhitespace ? "ellipsis.circle.fill" : "ellipsis.circle") }
                        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                        .help(store.ignoreWhitespace ? "Diff options · whitespace ignored (partial staging is disabled)" : "Diff options")
                }
                if store.ignoreWhitespace {
                    Label("Whitespace changes are hidden, so chunk and line staging is paused.", systemImage: "eye.slash").font(.system(size: 11, design: .rounded)).foregroundStyle(Pico.warning)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 14).frame(height: 26).background(Pico.warning.opacity(0.08))
                }
                if let error = store.diffError {
                    VStack(spacing: 12) { Text(error).foregroundStyle(.secondary).textSelection(.enabled); Button("Retry") { store.selectChange(file, staged: store.stagedDiff) } }.padding().frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let repository = store.repository, BinaryComparisonView.isImageCandidate(file.path) || store.workingPreparedDiff?.isBinary == true {
                    BinaryComparisonView(repository: repository, path: file.path, originalPath: store.stagedDiff ? file.originalPath : nil,
                        left: store.stagedDiff ? (store.snapshot?.hasHEAD == true ? .revision("HEAD") : .empty) : .index,
                        right: store.stagedDiff ? .index : .workingCopy, version: store.lastUpdated).id(store.repositoryToken.uuidString + file.path)
                } else {
                ChunkDiffView(prepared: store.workingPreparedDiff, isLoading: store.isLoadingDiff, chunkAction: store.ignoreWhitespace ? nil : { store.stageChunk($0) }, lineAction: store.ignoreWhitespace ? nil : { store.stageLines($0) }, unstaging: store.stagedDiff, actionTitle: store.stagedDiff ? String(localized: "Unstage Chunk") : String(localized: "Stage Chunk"), leftTitle: store.stagedDiff ? "HEAD" : String(localized: "Index"), rightTitle: store.stagedDiff ? String(localized: "Index") : String(localized: "Working Copy"), disabled: store.isBusy,
                              discardChunk: store.stagedDiff || store.ignoreWhitespace ? nil : { store.localChange(.chunk(file, store.diff, $0, store.diffContext)) },
                              discardLines: store.stagedDiff || store.ignoreWhitespace ? nil : { store.localChange(.lines(file, store.diff, $0, store.diffContext)) },
                              exportLines: store.ignoreWhitespace ? nil : { store.localChange(.exportLines(file, store.diff, $0, store.stagedDiff, store.diffContext)) }).id(store.repositoryToken.uuidString + file.path)
                }
            } else if let path = store.selectedChange, let repository = store.repository {
                WorkingFilePreview(repository: repository, path: path).id(store.repositoryToken.uuidString + path)
            } else { EmptyPane(title: String(localized: "Select a file"), subtitle: store.changes.isEmpty ? String(localized: "There are no local changes to review.") : String(localized: "Pick a changed file to review its diff and stage chunks or single lines."), icon: "doc.text.magnifyingglass") }
        }
        .onChange(of: store.stagedDiff) { _, staged in if let file = store.currentChange { store.selectChange(file, staged: staged) } }
        .onChange(of: store.diffContext) { if let file = store.currentChange { store.selectChange(file, staged: store.stagedDiff) } }
        .onChange(of: store.ignoreWhitespace) { if let file = store.currentChange { store.selectChange(file, staged: store.stagedDiff) } }
    }
}

struct StatusBadge: View {
    let status: String
    var selected = false
    @Environment(\.controlActiveState) private var activeState
    var selectedText: Color { Color(nsColor: activeState == .key ? .alternateSelectedControlTextColor : .unemphasizedSelectedTextColor) }
    var color: Color {
        if status == "Untracked" { return .teal }
        switch status.first { case "A": return Pico.addition; case "D": return Pico.deletion; case "R": return .purple; case "C": return Pico.deletion; case "U": return Pico.addition; default: return Pico.modified }
    }
    var body: some View {
        Text(status == "Conflict" ? "!" : status == "Untracked" ? "?" : String(status.prefix(1)))
            .font(.system(size: 9.5, weight: .heavy, design: .rounded)).foregroundStyle(selected ? selectedText : status == "Conflict" ? .white : color).frame(width: 17, height: 17)
            .background(selected ? AnyShapeStyle(selectedText.opacity(0.18)) : status == "Conflict" ? AnyShapeStyle(color) : AnyShapeStyle(color.opacity(0.16)), in: RoundedRectangle(cornerRadius: 4.5, style: .continuous)).help(localizedFileStatus(status))
    }
}

extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
