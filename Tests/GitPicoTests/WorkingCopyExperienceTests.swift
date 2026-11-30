import AppKit
import Foundation
import GitCore
import SwiftUI
import Testing
@testable import GitPico

@MainActor struct WorkingAppFixture {
    let root: URL
    let repository: GitRepository
    let store: RepositoryStore
    static func make(reader: any WorkingDiffReading = GitWorkingDiffReader()) async throws -> Self {
        let f = try await PreviewFixture.make(commits: 1, branches: 1)
        let url = await f.repository.root
        for name in ["a.txt", "b.txt", "c.txt"] { try Data("original\n".utf8).write(to: url.appendingPathComponent(name)) }
        _ = try await GitProcess.run(["add", "."], at: url)
        _ = try await GitProcess.run(["commit", "-m", "Files"], at: url)
        let store = RepositoryStore(library: RepositoryLibrary(file: f.root.appendingPathComponent("working-library.json"), legacy: []), workingDiffReader: reader)
        store.toolPreferences = ExternalToolPreferences(file: f.root.appendingPathComponent("tools.json"))
        store.repository = f.repository; store.snapshot = try await f.repository.snapshot()
        await store.rebuildWorkingList()
        return Self(root: f.root, repository: f.repository, store: store)
    }
    func write(_ name: String, _ text: String) async throws { try Data(text.utf8).write(to: await repository.root.appendingPathComponent(name)) }
    func sync() async throws { store.snapshot = try await repository.snapshot(); await store.rebuildWorkingList() }
    func finish() async { await store.operationTask?.value; await store.fetchTask?.value; await store.detailTask?.value }
    func clean() { store.cancelPreviewWork(); try? FileManager.default.removeItem(at: root) }
}

@Test @MainActor func workingMultiselectionStagesOnlyTargetsAndKeepsActiveFile() async throws {
    let f = try await WorkingAppFixture.make(); defer { f.clean() }
    for name in ["a.txt", "b.txt", "c.txt"] { try await f.write(name, "edited " + name + "\n") }
    try await f.sync()
    f.store.setWorkingSelection(["b.txt"])
    f.store.setWorkingSelection(["a.txt", "b.txt"])
    #expect(f.store.selectedChange == "a.txt")
    f.store.setWorkingSelection(["a.txt", "b.txt", "c.txt"])
    #expect(f.store.selectedChange == "c.txt")
    f.store.setWorkingSelection(["a.txt", "c.txt"])
    #expect(f.store.selectedChange == "c.txt")
    f.store.stageSelectedFiles("a.txt"); await f.finish()
    #expect(Set(f.store.staged.map(\.path)) == ["a.txt", "c.txt"])
    #expect(f.store.selectedChange == "c.txt" && f.store.stagedDiff)
    f.store.unstageSelectedFiles("a.txt"); await f.finish()
    #expect(f.store.staged.isEmpty && f.store.selectedChange == "c.txt" && !f.store.stagedDiff)
    f.store.setWorkingSelection([])
    #expect(f.store.selectedChange == nil && f.store.diff.isEmpty && !f.store.isLoadingDiff)
}

@Test @MainActor func partialCheckboxStagesRemainingChangesAndCommitKeepsUnstagedContent() async throws {
    let f = try await WorkingAppFixture.make(); defer { f.clean() }
    try await f.write("a.txt", "staged\n")
    try await f.sync(); f.store.stage([try #require(f.store.changes.first)]); await f.finish()
    try await f.write("a.txt", "remaining\n")
    try await f.sync()
    f.store.setWorkingSelection(["a.txt"]); await f.store.detailTask?.value
    let partial = try #require(f.store.currentChange)
    #expect(partial.isStaged && partial.isUnstaged && !f.store.stagedDiff)
    f.store.toggleWorkingFile(partial); await f.finish()
    #expect(f.store.currentChange?.isStaged == true && f.store.currentChange?.isUnstaged == false)
    try await f.write("a.txt", "keep after commit\n")
    try await f.sync(); f.store.selectChange(try #require(f.store.currentChange), staged: false)
    f.store.commitSubject = "Commit staged text"; f.store.commitBody = "With a body"
    #expect(f.store.canCommit)
    f.store.commit(); await f.finish()
    #expect(f.store.error == nil && f.store.commitFeedback == "Commit created.")
    #expect(f.store.commitSubject.isEmpty && f.store.commitBody.isEmpty)
    #expect(f.store.selectedChange == "a.txt" && f.store.selectedWorkingFiles == ["a.txt"])
    #expect(f.store.currentChange?.isUnstaged == true && !f.store.stagedDiff)
    #expect(f.store.diff.contains("keep after commit"))
    #expect(try await GitProcess.run(["show", "HEAD:a.txt"], at: f.repository.root).text == "remaining\n")
    #expect(try await GitProcess.run(["show", ":a.txt"], at: f.repository.root).text == "remaining\n")
    #expect(try String(contentsOf: await f.repository.root.appendingPathComponent("a.txt"), encoding: .utf8) == "keep after commit\n")
}

@Test @MainActor func rejectedCommitKeepsDraftStagingAndHead() async throws {
    let f = try await WorkingAppFixture.make(); defer { f.clean() }
    try await f.write("a.txt", "edited\n"); try await f.sync()
    f.store.stage(f.store.changes); await f.finish()
    let url = await f.repository.root, head = try await f.repository.headPosition()
    let hooks = f.root.appendingPathComponent("hooks")
    try FileManager.default.createDirectory(at: hooks, withIntermediateDirectories: true)
    let hook = hooks.appendingPathComponent("pre-commit")
    try Data("#!/bin/sh\nexit 1\n".utf8).write(to: hook)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hook.path)
    _ = try await GitProcess.run(["config", "core.hooksPath", hooks.path], at: url)
    f.store.commitSubject = "Keep this draft"; f.store.commitBody = "Keep this description"
    f.store.commit(); await f.finish()
    #expect(f.store.error != nil && f.store.commitFeedback == nil)
    #expect(f.store.commitSubject == "Keep this draft" && f.store.commitBody == "Keep this description")
    #expect(f.store.staged.map(\.path) == ["a.txt"])
    #expect(try await f.repository.headPosition() == head)
}

@Test @MainActor func fileFilterPrunesSelectionAndDoesNotStageIgnoredFiles() async throws {
    let f = try await WorkingAppFixture.make(); defer { f.clean() }
    try await f.write("a.txt", "edited\n"); try await f.write(".gitignore", "*.log\n"); try await f.write("private.log", "private\n")
    try await f.sync(); f.store.setWorkingSelection(["a.txt"])
    f.store.search = "no matches"; await f.store.rebuildWorkingList()
    #expect(f.store.workingList.files.isEmpty && f.store.selectedWorkingFiles.isEmpty && f.store.diff.isEmpty)
    f.store.search = "private"; f.store.showIgnoredFiles = true; await f.store.refreshFileBrowser()
    f.store.setWorkingSelection(["private.log"])
    f.store.stageSelectedFiles(); await f.finish()
    #expect(f.store.staged.isEmpty && f.store.workingTargets().isEmpty)
    #expect(f.store.selectedChange == "private.log")
}

actor RecordingWorkingReader: WorkingDiffReading {
    var reads = 0
    var failures = 0
    func failOnce() { failures = 1 }
    var blocked = false
    var waiting = false
    var continuation: CheckedContinuation<Void,Never>?
    func block() { blocked = true; waiting = false }
    func release() { blocked = false; continuation?.resume(); continuation = nil }
    func diff(_ change: FileChange, staged: Bool, context: Int, ignoreWhitespace: Bool, in repository: GitRepository) async throws -> String {
        reads += 1
        if failures > 0 { failures -= 1; throw GitFailure("Temporary diff read failure") }
        let value = try await repository.diff(change, staged: staged, context: context, ignoreWhitespace: ignoreWhitespace)
        if blocked && change.path == "a.txt" { waiting = true; await withCheckedContinuation { continuation = $0 } }
        return value
    }
}
@Test @MainActor func workingDiffDeduplicatesSelectionAndRejectsLateFileResults() async throws {
    let reader = RecordingWorkingReader()
    let f = try await WorkingAppFixture.make(reader: reader); defer { f.clean() }
    try await f.write("a.txt", "AAA\n"); try await f.write("b.txt", "BBB\n"); try await f.sync()
    await reader.block(); f.store.setWorkingSelection(["a.txt"])
    let previous = f.store.detailTask
    let deadline = Date().addingTimeInterval(5)
    while !(await reader.waiting) && Date() < deadline { try await Task.sleep(for: .milliseconds(5)) }
    #expect(await reader.waiting)
    f.store.selectChange(try #require(f.store.currentChange), staged: false)
    #expect(await reader.reads == 1)
    f.store.setWorkingSelection(["b.txt"]); await f.store.detailTask?.value
    await reader.release(); await previous?.value
    #expect(f.store.diff.contains("BBB") && !f.store.diff.contains("AAA"))
    #expect(f.store.workingPreparedDiff?.source == f.store.diff)
    f.store.selectChange(try #require(f.store.currentChange), staged: false); await f.store.detailTask?.value
    #expect(await reader.reads == 2)
    f.store.diffContext = 3; f.store.selectChange(try #require(f.store.currentChange), staged: false); await f.store.detailTask?.value
    #expect(await reader.reads == 3)
}

@Test @MainActor func stagingAndUnstagingKeepPreparedPreviewUntilReplacementIsReady() async throws {
    let reader = RecordingWorkingReader()
    let f = try await WorkingAppFixture.make(reader: reader); defer { f.clean() }
    try await f.write("a.txt", "edited\n"); try await f.sync()
    f.store.setWorkingSelection(["a.txt"]); await f.store.detailTask?.value
    let original = f.store.diff
    #expect(!original.isEmpty && f.store.workingPreparedDiff?.source == original)
    for staged in [true, false] {
        await reader.block()
        f.store.toggleWorkingFile(try #require(f.store.currentChange))
        await f.store.operationTask?.value
        let deadline = Date().addingTimeInterval(5)
        while !(await reader.waiting) && Date() < deadline { try await Task.sleep(for: .milliseconds(5)) }
        let waiting = await reader.waiting
        #expect(waiting)
        #expect(f.store.stagedDiff == staged && f.store.isLoadingDiff)
        #expect(f.store.diff == original && f.store.workingPreparedDiff?.source == original)
        // A delayed read must not allow an action against the retained patch.
        let operation = f.store.operationTask
        f.store.stageChunk(0)
        #expect(!f.store.isBusy)
        await operation?.value
        await reader.release(); await f.store.detailTask?.value
        #expect(!f.store.isLoadingDiff && f.store.diffError == nil)
        #expect(f.store.workingPreparedDiff?.source == f.store.diff && f.store.diff.contains("+edited"))
        #expect(try await GitProcess.run(["show", ":a.txt"], at: f.repository.root).text == (staged ? "edited\n" : "original\n"))
    }
    #expect(await reader.reads == 3)
}

@Test @MainActor func partialStagingPublishesPreparedRemainingDiffWithoutBlankingPreview() async throws {
    let reader = RecordingWorkingReader()
    let f = try await WorkingAppFixture.make(reader: reader); defer { f.clean() }
    try await f.write("a.txt", "first\nsecond\n"); try await f.sync()
    f.store.setWorkingSelection(["a.txt"]); await f.store.detailTask?.value
    let original = f.store.diff, prepared = try #require(f.store.workingPreparedDiff)
    let ids = Set(prepared.previews.flatMap { preview in preview.lines.compactMap { line -> PatchLineID? in
        line.kind == .deletion || line.text == "+first" ? PatchLineID(hunk: preview.id, line: line.id) : nil
    } })
    await reader.block(); f.store.stageLines(ids); await f.store.operationTask?.value
    #expect(f.store.isLoadingDiff && f.store.diff == original && f.store.workingPreparedDiff?.source == original)
    await reader.release(); await f.store.detailTask?.value
    #expect(f.store.error == nil && !f.store.isLoadingDiff && !f.store.stagedDiff)
    #expect(f.store.diff != original && f.store.diff.contains("+second"))
    #expect(f.store.workingPreparedDiff?.source == f.store.diff)
    #expect(try await GitProcess.run(["show", ":a.txt"], at: f.repository.root).text == "first\n")
}

@Test @MainActor func automaticDiffRefreshKeepsPreviewAndDetectsEditsWithUnchangedStatus() async throws {
    let reader = RecordingWorkingReader()
    let f = try await WorkingAppFixture.make(reader: reader); defer { f.clean() }
    try await f.write("a.txt", "first edit\n"); try await f.sync()
    f.store.setWorkingSelection(["a.txt"]); await f.store.detailTask?.value
    let original = f.store.diff, status = f.store.changes
    try await f.write("a.txt", "second edit\n")
    await reader.block(); await f.store.refreshAutomatically()
    #expect(f.store.changes == status)
    #expect(f.store.isLoadingDiff && f.store.diff == original && f.store.workingPreparedDiff?.source == original)
    await reader.release(); await f.store.detailTask?.value
    #expect(!f.store.isLoadingDiff && f.store.diff.contains("+second edit"))
    #expect(f.store.workingPreparedDiff?.source == f.store.diff)
    f.store.setWorkingSelection([])
    #expect(f.store.diff.isEmpty && f.store.workingPreparedDiff == nil)
}

@Test func preparedPatchSelectionUsesOnlyVisibleChangedLines() {
    let source = "diff --git a/a b/a\n--- a/a\n+++ b/a\n@@ -1,3 +1,3 @@\n-one\n+ONE\n unchanged\n-two\n+TWO\n"
    let value = PreparedPatch.make(source)
    #expect(value.selectableOrder.count == 4)
    var selection = PatchLineSelection()
    selection.toggle(value.selectableOrder[0], extending: false, order: value.selectableOrder)
    selection.toggle(value.selectableOrder[3], extending: true, order: value.selectableOrder)
    #expect(selection.ids.count == 4)
    selection.clear(); #expect(selection.ids.isEmpty && selection.anchor == nil)
    let large = PreparedPatch.make("diff --git a/a b/a\n--- a/a\n+++ b/a\n@@ -0,0 +1,9000 @@\n" + String(repeating: "+line\n", count: 9000))
    #expect(large.previews.first?.isTruncated == true && large.selectableOrder.isEmpty)
}

@Test @MainActor func failedWorkingDiffCanRetryWithoutLosingFileSelection() async throws {
    let reader = RecordingWorkingReader()
    let f = try await WorkingAppFixture.make(reader: reader); defer { f.clean() }
    try await f.write("a.txt", "edited\n"); try await f.sync()
    await reader.failOnce(); f.store.setWorkingSelection(["a.txt"]); await f.store.detailTask?.value
    #expect(f.store.diffError == "Temporary diff read failure" && f.store.error == nil)
    #expect(f.store.selectedChange == "a.txt")
    f.store.selectChange(try #require(f.store.currentChange), staged: false); await f.store.detailTask?.value
    #expect(f.store.diffError == nil && f.store.diff.contains("edited"))
    #expect(await reader.reads == 2)
}

@Test @MainActor func workingSelectedLinesStageAndUnstageAcrossDiffSides() async throws {
    let f = try await WorkingAppFixture.make(); defer { f.clean() }
    try await f.write("a.txt", "first\nsecond\n"); try await f.sync()
    f.store.setWorkingSelection(["a.txt"]); await f.store.detailTask?.value
    let prepared = PreparedPatch.make(f.store.diff)
    let ids = Set(prepared.previews.flatMap { preview in preview.lines.compactMap { line -> PatchLineID? in
        line.kind == .deletion || line.text == "+first" ? PatchLineID(hunk: preview.id, line: line.id) : nil
    } })
    f.store.stageLines(ids); await f.finish()
    #expect(f.store.error == nil && f.store.currentChange?.isStaged == true && f.store.currentChange?.isUnstaged == true)
    #expect(try await GitProcess.run(["show", ":a.txt"], at: f.repository.root).text == "first\n")
    f.store.selectChange(try #require(f.store.currentChange), staged: true); await f.store.detailTask?.value
    let staged = PreparedPatch.make(f.store.diff)
    f.store.stageLines(Set(staged.selectableOrder)); await f.finish()
    #expect(f.store.error == nil && f.store.currentChange?.isStaged == false && !f.store.stagedDiff)
    #expect(try await GitProcess.run(["show", ":a.txt"], at: f.repository.root).text == "original\n")
    #expect(try String(contentsOf: await f.repository.root.appendingPathComponent("a.txt"), encoding: .utf8) == "first\nsecond\n")
}

@Test @MainActor func successfulCommitWithUndoFailureClearsDraftAndReportsWarning() async throws {
    let f = try await WorkingAppFixture.make(); defer { f.clean() }
    try await f.write("a.txt", "committed\n"); try await f.sync()
    f.store.stage(f.store.changes); await f.finish()
    let journal = await f.repository.root.appendingPathComponent(".git/gitpico/undo.json")
    try FileManager.default.createDirectory(at: journal, withIntermediateDirectories: true)
    f.store.commitSubject = "Created once"; f.store.commitBody = "Complete draft"
    f.store.commit(); await f.finish()
    #expect(f.store.error == nil && f.store.commitFeedback == "Commit created.")
    #expect(f.store.commitWarning?.contains("Undo record") == true)
    #expect(f.store.operationFeedback?.phase == .succeeded && f.store.operationFeedback?.warning != nil)
    #expect(f.store.operationFeedback?.isVisible == true && f.store.operationFeedback?.title.contains("Action required") == true)
    #expect(f.store.commitSubject.isEmpty && f.store.commitBody.isEmpty && !f.store.canCommit)
    #expect(f.store.undoAvailability == nil && f.store.staged.isEmpty)
    #expect(try await GitProcess.run(["log", "-1", "--format=%s"], at: f.repository.root).text == "Created once\n")
}

@Test @MainActor func commitComposerKeepsSingleLineActionsAtMinimumWidth() async throws {
    let fixture = try await WorkingAppFixture.make(); defer { fixture.clean() }
    for index in 1...12 {
        try await fixture.write("file-\(index).txt", "edited \(index)\n")
    }
    try await fixture.sync()
    func measureComposerHeight(width: CGFloat) -> CGFloat {
        let host = NSHostingView(rootView: CommitComposer(store: fixture.store).frame(width: width))
        host.layoutSubtreeIfNeeded()
        return host.fittingSize.height
    }

    fixture.store.stage(fixture.store.changes); await fixture.finish()
    fixture.store.commitSubject = "Align composer card"
    let wideStagedHeight = measureComposerHeight(width: 340)
    let narrowStagedHeight = measureComposerHeight(width: 270)
    #expect(abs(narrowStagedHeight - wideStagedHeight) <= 1)
    #expect(!NSApplication.shared.isActive && NSApplication.shared.windows.filter(\.isVisible).isEmpty)
}

@Test @MainActor func workingCopyStatusBarStaysInsideDiffAndComposerReachesBottom() async throws {
    let fixture = try await WorkingAppFixture.make()
    defer { fixture.clean() }
    try await fixture.write("a.txt", "Updated working copy line\n")
    for index in 1...24 {
        try await fixture.write("file-\(index).txt", "New file \(index)\n")
    }
    let root = await fixture.repository.root
    _ = try await GitProcess.run(["add", "file-1.txt"], at: root)
    let workspace = RepositoryWorkspace(library: fixture.store.library, preferences: AppPreferences(file: fixture.root.appendingPathComponent("preferences.json")))
    await workspace.open(root)
    let store = workspace.activeStore
    await store.rebuildWorkingList()
    store.setWorkingSelection(["a.txt"])
    await store.detailTask?.value

    let windows = NativeRepositoryWindows(workspace: workspace, permitsPresentation: false)
    windows.start()
    defer { windows.stop(); workspace.shutdown() }
    let window = try #require(windows.window(for: workspace.selectedID))
    window.appearance = NSAppearance(named: .aqua)
    let content = try #require(window.contentView)

    func descendants(of view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { descendants(of: $0) }
    }

    func workingScrollViews() -> (list: NSScrollView, diff: NSScrollView)? {
        let views = descendants(of: content)
        let diff = views.compactMap { $0 as? DiffScrollView }.first
        let list = views.compactMap { view -> NSScrollView? in
            guard let table = view as? NSTableView,
                  !(table is DiffTableView),
                  table.numberOfRows >= 24 else { return nil }
            return table.enclosingScrollView
        }.first
        guard let list, let diff else { return nil }
        return (list, diff)
    }

    let statusBackdropHeight = RepositoryStatusBar.height + RepositoryStatusBarBackground.featherHeight
    func statusBackdrops() -> [CGRect] {
        let bottom = content.convert(content.bounds, to: nil).minY
        return descendants(of: content).compactMap { view in
            guard let blur = view as? VariableBlurNSView else { return nil }
            let frame = blur.convert(blur.bounds, to: nil)
            guard abs(frame.minY - bottom) < 1,
                  abs(frame.height - statusBackdropHeight) < 1 else { return nil }
            return frame
        }
    }

    for width: CGFloat in [1080, 1440] {
        window.setContentSize(NSSize(width: width, height: 720))
        let settledAfter = ContinuousClock.now + .milliseconds(650)
        for _ in 0..<60 {
            content.layoutSubtreeIfNeeded()
            if ContinuousClock.now >= settledAfter, let views = workingScrollViews(),
               views.list.contentView.contentInsets.bottom > 0,
               views.diff.contentView.contentInsets.bottom == RepositoryStatusBar.height { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let views = try #require(workingScrollViews())
        let listFrame = views.list.convert(views.list.bounds, to: nil)
        let diffFrame = views.diff.convert(views.diff.bounds, to: nil)
        let contentFrame = content.convert(content.bounds, to: nil)
        let composer = NSHostingView(rootView: CommitComposer(store: store).frame(width: listFrame.width))
        composer.layoutSubtreeIfNeeded()
        #expect(abs(listFrame.minY - contentFrame.minY) < 1)
        #expect(abs(views.list.contentView.contentInsets.bottom - composer.fittingSize.height) < 1)
        #expect(abs(diffFrame.minY - contentFrame.minY) < 1)
        #expect(views.diff.contentView.contentInsets.bottom == RepositoryStatusBar.height)

        if !NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency {
            let backdrops = statusBackdrops()
            let footer = try #require(backdrops.first)
            #expect(backdrops.count == 1)
            #expect(abs(footer.minX - diffFrame.minX) < 1)
            #expect(abs(footer.maxX - diffFrame.maxX) < 1)
            #expect(footer.minX >= listFrame.maxX)
        }

        if let capturePath = ProcessInfo.processInfo.environment["GITPICO_WORKING_FOOTER_CAPTURE"] {
            let folder = URL(fileURLWithPath: capturePath, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let bitmap = try #require(content.bitmapImageRepForCachingDisplay(in: content.bounds))
            content.cacheDisplay(in: content.bounds, to: bitmap)
            let png = try #require(bitmap.representation(using: .png, properties: [:]))
            try png.write(to: folder.appendingPathComponent("working-copy-\(Int(width)).png"))
        }
    }

    let diff = try #require(workingScrollViews()?.diff)
    let diffLeft = diff.convert(diff.bounds, to: nil).minX
    store.navigate(.history)
    func historyScroll() -> NSScrollView? {
        descendants(of: content).compactMap { ($0 as? HistoryTableView)?.enclosingScrollView }.first
    }
    for _ in 0..<60 {
        content.layoutSubtreeIfNeeded()
        if historyScroll()?.contentView.contentInsets.bottom == RepositoryStatusBar.height { break }
        try await Task.sleep(for: .milliseconds(20))
    }
    #expect(historyScroll()?.contentView.contentInsets.bottom == RepositoryStatusBar.height)
    if !NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency {
        let backdrops = statusBackdrops()
        let footer = try #require(backdrops.first)
        #expect(backdrops.count == 1)
        #expect(footer.minX < diffLeft)
        #expect(abs(footer.maxX - content.convert(content.bounds, to: nil).maxX) < 1)
    }
    #expect(!NSApp.isActive && NSApp.windows.filter(\.isVisible).isEmpty)
}

@Test @MainActor func commitComposerDescriptionDisclosureInterpolatesHeightAndRespectsReduceMotion() async throws {
    #expect(CommitComposer.bodyAnimation(reduceMotion: false) != nil)
    #expect(CommitComposer.bodyAnimation(reduceMotion: true) == nil)

    func measureDisclosure(progress: CGFloat) -> CGFloat {
        let view = AnimatedVerticalDisclosure(progress: progress, expandedHeight: CommitComposer.bodySectionHeight) {
            Color.clear.frame(height: CommitComposer.bodySectionHeight)
        }
        .frame(width: 300)
        let host = NSHostingView(rootView: view)
        host.layoutSubtreeIfNeeded()
        return host.fittingSize.height
    }

    #expect(abs(measureDisclosure(progress: 0) - 0) <= 0.5)
    #expect(abs(measureDisclosure(progress: 0.5) - CommitComposer.bodySectionHeight * 0.5) <= 0.5)
    #expect(abs(measureDisclosure(progress: 1) - CommitComposer.bodySectionHeight) <= 0.5)

    let fixture = try await WorkingAppFixture.make(); defer { fixture.clean() }
    try await fixture.write("a.txt", "hello\n"); try await fixture.sync()
    fixture.store.stage(fixture.store.changes); await fixture.finish()
    fixture.store.commitSubject = "Animate description height"

    func measureComposer() -> CGFloat {
        let host = NSHostingView(rootView: CommitComposer(store: fixture.store).frame(width: 340))
        host.layoutSubtreeIfNeeded()
        return host.fittingSize.height
    }

    let collapsedHeight = measureComposer()
    fixture.store.commitBody = "Body content"
    let expandedHeight = measureComposer()
    #expect(abs((expandedHeight - collapsedHeight) - CommitComposer.bodySectionHeight) <= 1)
    #expect(!NSApplication.shared.isActive && NSApplication.shared.windows.filter(\.isVisible).isEmpty)
}
