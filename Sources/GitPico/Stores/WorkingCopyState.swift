import Foundation
import GitCore

protocol WorkingDiffReading: Sendable {
    func diff(_ change: FileChange, staged: Bool, context: Int, ignoreWhitespace: Bool, in repository: GitRepository) async throws -> String
}
struct GitWorkingDiffReader: WorkingDiffReading {
    func diff(_ change: FileChange, staged: Bool, context: Int, ignoreWhitespace: Bool, in repository: GitRepository) async throws -> String {
        try await repository.diff(change, staged: staged, context: context, ignoreWhitespace: ignoreWhitespace, cancellable: true)
    }
}
struct WorkingDiffRequest: Equatable { let path: String; let staged: Bool; let context: Int; let whitespace: Bool }

struct WorkingFilesInput: Equatable, Sendable {
    let changes: [FileChange]
    let browser: [WorkingFileEntry]
    let all: Bool
    let ignored: Bool
    let assumed: Bool
    let query: String
    let conflictsOnly: Bool
    let orderByStatus: Bool
}
struct WorkingFilesPresentation: Equatable, Sendable {
    var files: [WorkingFileEntry] = []
    var paths: Set<String> = []
    var tree: WorkingFileTree = .empty
    static let empty = Self()
    nonisolated static func visible(_ input: WorkingFilesInput) -> [WorkingFileEntry] {
        let changes = Dictionary(input.changes.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
        var entries = (input.all || input.ignored || input.assumed) ? input.browser : []
        let known = Set(entries.map(\.path))
        entries += input.changes.filter { !known.contains($0.path) }.map { WorkingFileEntry(path: $0.path, change: $0, isTracked: !$0.isUntracked, isIgnored: false, assumeUnchanged: false, skipWorktree: false) }
        return entries.compactMap { entry in
            let change = changes[entry.path]
            guard (input.ignored || !entry.isIgnored), (input.all || change != nil || entry.isIgnored || (input.assumed && entry.assumeUnchanged)), (input.assumed || !entry.assumeUnchanged) else { return nil }
            return WorkingFileEntry(path: entry.path, change: change, isTracked: entry.isTracked, isIgnored: entry.isIgnored, assumeUnchanged: entry.assumeUnchanged, skipWorktree: entry.skipWorktree)
        }
    }
    nonisolated static func make(_ input: WorkingFilesInput) -> Self {
        let files = visible(input).filter { (!input.conflictsOnly || $0.change?.isConflicted == true) && (input.query.isEmpty || $0.path.localizedCaseInsensitiveContains(input.query)) }.sorted {
            if input.orderByStatus, $0.status != $1.status { return $0.status.localizedStandardCompare($1.status) == .orderedAscending }
            return $0.path.localizedStandardCompare($1.path) == .orderedAscending
        }
        let tree = WorkingFileTree.build(files: files, orderByStatus: input.orderByStatus)
        return Self(files: files, paths: Set(files.map(\.path)), tree: tree)
    }
}

extension RepositoryStore {
    var workingFilesInput: WorkingFilesInput { WorkingFilesInput(changes: changes, browser: workingFileEntries, all: showAllFiles, ignored: showIgnoredFiles, assumed: showAssumeUnchanged, query: destination == .workingCopy ? search : "", conflictsOnly: workingOnlyConflicts, orderByStatus: workingOrderByStatus) }
    func rebuildWorkingList() async {
        let input = workingFilesInput, token = repositoryToken, generation = UUID()
        workingListGeneration = generation; isLoadingWorkingFiles = true
        let value = await Task.detached(priority: .userInitiated) { WorkingFilesPresentation.make(input) }.value
        guard repositoryToken == token, workingListGeneration == generation else { return }
        guard !Task.isCancelled else { isLoadingWorkingFiles = false; return }
        if workingList != value { workingList = value }
        isLoadingWorkingFiles = false
        reconcileWorkingSelection()
    }
    func setWorkingSelection(_ paths: Set<String>, keepingActiveFile: Bool = false) {
        let next = paths.intersection(workingList.paths)
        let previous = selectedWorkingFiles
        if next != previous { selectedWorkingFiles = next }
        if keepingActiveFile, let selectedChange, next.contains(selectedChange) { return }
        let added = next.subtracting(previous)
        let path = workingList.files.first { added.contains($0.path) }?.path
            ?? (selectedChange.flatMap { next.contains($0) ? $0 : nil })
            ?? workingList.files.first { next.contains($0.path) }?.path
        if let path, let file = workingList.files.first(where: { $0.path == path }) {
            if selectedChange != path { selectBrowserFile(file) }
        } else { clearBrowserSelection() }
    }
    func reconcileWorkingSelection() {
        let availableSelection = selectedWorkingFiles.intersection(workingList.paths)
        if selectedWorkingFiles != availableSelection { selectedWorkingFiles = availableSelection }
        guard destination == .workingCopy else { return }
        if let path = selectedChange, workingList.paths.contains(path) { return }
        if let first = workingList.files.first(where: { selectedWorkingFiles.contains($0.path) }) { selectBrowserFile(first) }
        else { clearBrowserSelection() }
    }
    func workingTargets(_ context: String? = nil) -> [FileChange] {
        let paths = context.map { selectedWorkingFiles.contains($0) ? selectedWorkingFiles : [$0] } ?? selectedWorkingFiles
        return changes.filter { paths.contains($0.path) }
    }
    func toggleWorkingFile(_ file: FileChange) {
        if !selectedWorkingFiles.contains(file.path) { setWorkingSelection([file.path]) }
        if file.isConflicted { selectChange(file, staged: false) }
        else if file.isStaged && !file.isUnstaged { unstageSelectedFiles(file.path) }
        else { stageSelectedFiles(file.path) }
    }
    func stageSelectedFiles(_ context: String? = nil) { stage(workingTargets(context).filter { !$0.isConflicted && $0.isUnstaged }) }
    func unstageSelectedFiles(_ context: String? = nil) { unstage(workingTargets(context).filter { !$0.isConflicted && $0.isStaged }) }
    // Resolve from the current filter instead of the asynchronously published list.
    // Clicking immediately after typing must never include a now-hidden file.
    var visibleWorkingChanges: [FileChange] {
        let input = workingFilesInput
        return WorkingFilesPresentation.visible(input).compactMap { entry in
            guard !input.conflictsOnly || entry.change?.isConflicted == true,
                  input.query.isEmpty || entry.path.localizedCaseInsensitiveContains(input.query) else { return nil }
            return entry.change
        }
    }
    var visibleStageTargets: [FileChange] { visibleWorkingChanges.filter { $0.isUnstaged && !$0.isConflicted } }
    var visibleUnstageTargets: [FileChange] { visibleWorkingChanges.filter { $0.isStaged && !$0.isConflicted } }
    func stageVisibleFiles() { stage(visibleStageTargets) }
    func unstageVisibleFiles() { unstage(visibleUnstageTargets) }
    var usesWorkingTreeFilterExpansion: Bool { (destination == .workingCopy && !search.isEmpty) || workingOnlyConflicts }
    var activeCollapsedWorkingFolders: Set<String> { usesWorkingTreeFilterExpansion ? searchCollapsedWorkingFolders : collapsedWorkingFolders }
    var visibleWorkingTreeRows: [WorkingTreeRow] { workingList.tree.flattenedRows(collapsed: activeCollapsedWorkingFolders) }
    var hasWorkingTreeFolders: Bool { workingList.tree.hasFolders }
    var canExpandAllWorkingFolders: Bool { !activeCollapsedWorkingFolders.intersection(workingList.tree.folderPaths).isEmpty }
    var canCollapseAllWorkingFolders: Bool { !workingList.tree.folderPaths.subtracting(activeCollapsedWorkingFolders).isEmpty }
    func toggleWorkingFolderExpansion(_ folderPath: String, recursive: Bool = false) {
        var target = activeCollapsedWorkingFolders
        let descendants = workingList.tree.descendantFolders[folderPath] ?? []
        if target.contains(folderPath) {
            target.remove(folderPath)
            if recursive { target.subtract(descendants) }
        } else {
            target.insert(folderPath)
            if recursive { target.formUnion(descendants) }
        }
        if usesWorkingTreeFilterExpansion { searchCollapsedWorkingFolders = target }
        else { collapsedWorkingFolders = target }
    }
    func expandAllWorkingFolders() {
        if usesWorkingTreeFilterExpansion { searchCollapsedWorkingFolders = [] }
        else { collapsedWorkingFolders = [] }
    }
    func collapseAllWorkingFolders() {
        let folders = workingList.tree.folderPaths
        if usesWorkingTreeFilterExpansion { searchCollapsedWorkingFolders = folders }
        else { collapsedWorkingFolders = folders }
    }
    func expandWorkingFolderAncestors(of filePath: String) {
        let ancestors = workingList.tree.ancestorFolders(of: filePath)
        guard !ancestors.isEmpty else { return }
        collapsedWorkingFolders.subtract(ancestors)
        searchCollapsedWorkingFolders.subtract(ancestors)
    }
    func visibleWorkingChanges(inFolder folderPath: String) -> [FileChange] {
        let prefix = folderPath + "/"
        return visibleWorkingChanges.filter { $0.path.hasPrefix(prefix) }
    }
    func stageWorkingFolder(_ folderPath: String) {
        stage(visibleWorkingChanges(inFolder: folderPath).filter { !$0.isConflicted && $0.isUnstaged })
    }
    func unstageWorkingFolder(_ folderPath: String) {
        unstage(visibleWorkingChanges(inFolder: folderPath).filter { !$0.isConflicted && $0.isStaged })
    }
    func toggleWorkingFolder(_ folderPath: String) {
        let folderChanges = visibleWorkingChanges(inFolder: folderPath)
        let stageable = folderChanges.filter { !$0.isConflicted && $0.isUnstaged }
        let unstageable = folderChanges.filter { !$0.isConflicted && $0.isStaged }
        if !stageable.isEmpty {
            stage(stageable)
        } else if !unstageable.isEmpty {
            unstage(unstageable)
        } else if let conflict = folderChanges.first(where: \.isConflicted) {
            expandWorkingFolderAncestors(of: conflict.path)
            setWorkingSelection([conflict.path])
            selectChange(conflict, staged: false)
        }
    }
    func discardWorkingFolder(_ folderPath: String) {
        let paths = visibleWorkingChanges(inFolder: folderPath).filter { !$0.isConflicted }.map(\.path).sorted()
        if !paths.isEmpty { localChange(.discard(paths)) }
    }
    func stashWorkingFolder(_ folderPath: String) {
        let paths = visibleWorkingChanges(inFolder: folderPath).filter { !$0.isConflicted }.map(\.path).sorted()
        if !paths.isEmpty { stashAction(.save(paths, false)) }
    }
    var commitUnavailableReason: String? {
        guard snapshot != nil, !isChoosingRepository else { return String(localized: "Open a repository to commit.") }
        if isBusy || isOpeningRepository { return String(localized: "Wait for the current operation.") }
        if snapshot?.operation != RepositoryOperation.none { return String(localized: "Finish or abort the current Git operation.") }
        if changes.contains(where: \.isConflicted) { return String(localized: "Resolve conflicts before committing.") }
        if staged.isEmpty && !(amend && snapshot?.hasHEAD == true) { return String(localized: "Stage changes to include in the commit.") }
        if commitSubject.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return String(localized: "Enter a commit subject.") }
        return nil
    }
}
