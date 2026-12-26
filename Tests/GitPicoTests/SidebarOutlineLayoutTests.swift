import AppKit
import Foundation
import GitCore
import SwiftUI
import Testing
@testable import GitPico

@Test @MainActor func sidebarSectionsAlwaysShowDisclosureControlsAndIndentNestedBranchesCleanly() async throws {
    let fixture = try await WorkingAppFixture.make(); defer { fixture.clean() }
    let root = await fixture.repository.root
    for name in [
        "backup/pre-merge-2026-08-27",
        "claude/animated-cloud-background-39dab7",
        "claude/button-style-adjustment-e90f2a",
        "claude/cleanup-unused-worktrees-22f023",
        "codex/sidebar-polish"
    ] {
        _ = try await GitProcess.run(["branch", name], at: root)
    }
    let remote = fixture.root.appendingPathComponent("Remote.git")
    _ = try await GitProcess.run(["clone", "--bare", root.path, remote.path], at: fixture.root)
    _ = try await GitProcess.run(["remote", "add", "origin", remote.path], at: root)
    _ = try await GitProcess.run(["fetch", "origin"], at: root)
    try await fixture.sync()

    let workspace = RepositoryWorkspace(library: fixture.store.library)
    await workspace.open(root)
    let windows = NativeRepositoryWindows(workspace: workspace, permitsPresentation: false)
    windows.start()
    defer { windows.stop(); workspace.shutdown() }
    let window = try #require(windows.window(for: workspace.selectedID))
    window.setFrame(NSRect(x: -10000, y: -10000, width: 1200, height: 860), display: false)
    window.appearance = NSAppearance(named: .aqua)
    let content = try #require(window.contentView)

    func findOutline(_ view: NSView) -> NSOutlineView? {
        if let outline = view as? NSOutlineView, outline.convert(outline.bounds, to: nil).minX < 1 { return outline }
        return view.subviews.lazy.compactMap { findOutline($0) }.first
    }
    func expandAllDisclosures(in outline: NSOutlineView) async throws {
        for _ in 0..<4 {
            var clicked = false
            for row in 0..<outline.numberOfRows {
                guard let item = outline.item(atRow: row), outline.isExpandable(item), !outline.isItemExpanded(item),
                      !(outline.delegate?.outlineView?(outline, isGroupItem: item) ?? false),
                      let rowView = outline.rowView(atRow: row, makeIfNecessary: false),
                      let button = rowView.subviews.first(where: { $0 is NSButton }) as? NSButton else { continue }
                button.performClick(nil)
                clicked = true
                break
            }
            if !clicked { break }
            try await Task.sleep(for: .milliseconds(120))
            outline.superview?.layoutSubtreeIfNeeded()
        }
    }

    for _ in 0..<80 {
        content.layoutSubtreeIfNeeded()
        if let outline = findOutline(content), outline.numberOfRows >= 10 { break }
        try await Task.sleep(for: .milliseconds(25))
    }
    let outline = try #require(findOutline(content))
    try await expandAllDisclosures(in: outline)
    content.layoutSubtreeIfNeeded()
    try await Task.sleep(for: .milliseconds(200))
    content.layoutSubtreeIfNeeded()

    var groupRowCount = 0
    var levelOneMinX: CGFloat?
    var levelTwoMinX: CGFloat?
    for row in 0..<outline.numberOfRows {
        let item = outline.item(atRow: row)
        let level = outline.level(forRow: row)
        let isGroup = item.map { outline.delegate?.outlineView?(outline, isGroupItem: $0) ?? false } ?? false
        let rowView = outline.rowView(atRow: row, makeIfNecessary: false)
        let cell = outline.view(atColumn: 0, row: row, makeIfNecessary: false)
        if isGroup {
            groupRowCount += 1
            let hiddenHoverButtons = (rowView?.subviews ?? []).filter { ($0 as? NSButton)?.isHidden == true }
            #expect(hiddenHoverButtons.isEmpty)
        } else if let frame = cell?.frame {
            if level == 1, levelOneMinX == nil { levelOneMinX = frame.minX }
            if level == 2, levelTwoMinX == nil { levelTwoMinX = frame.minX }
        }
    }
    #expect(groupRowCount >= 5)
    let firstIndent = try #require(levelOneMinX)
    let nestedIndent = try #require(levelTwoMinX)
    #expect(nestedIndent > firstIndent && abs((nestedIndent - firstIndent) - outline.indentationPerLevel) < 1)

    let defaultsName = "GitPico-sidebar-outline-" + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: defaultsName))
    defer { defaults.removePersistentDomain(forName: defaultsName) }
    defaults.set(true, forKey: "sidebar.branchesExpanded")
    defaults.set(true, forKey: "sidebar.remotesExpanded")
    defaults.set(true, forKey: "sidebar.tagsExpanded")
    defaults.set(true, forKey: "sidebar.relatedExpanded")
    defaults.set(true, forKey: "sidebar.toolsExpanded")

    func render(_ name: String?, dark: Bool, expandFolders: Bool = true) async throws -> Int {
        let sidebarHost = NSHostingView(rootView: SidebarView(store: workspace.activeStore).defaultAppStorage(defaults).frame(width: 278, height: 860).background(Color(nsColor: .windowBackgroundColor)))
        let panel = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 278, height: 860), styleMask: [.borderless], backing: .buffered, defer: true)
        panel.isReleasedWhenClosed = false
        panel.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        panel.contentView = sidebarHost
        defer { panel.contentView = nil; panel.close() }
        var capturedOutline: NSOutlineView?
        for _ in 0..<80 {
            sidebarHost.layoutSubtreeIfNeeded()
            if let panelOutline = findOutline(sidebarHost), panelOutline.numberOfRows >= 8 {
                capturedOutline = panelOutline
                if expandFolders { try await expandAllDisclosures(in: panelOutline) }
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        try await Task.sleep(for: .milliseconds(200))
        sidebarHost.layoutSubtreeIfNeeded()
        if let name, let path = ProcessInfo.processInfo.environment["GITPICO_SIDEBAR_OUTLINE_CAPTURE"] {
            let folder = URL(fileURLWithPath: path)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let image = try #require(sidebarHost.bitmapImageRepForCachingDisplay(in: sidebarHost.bounds))
            sidebarHost.cacheDisplay(in: sidebarHost.bounds, to: image)
            try #require(image.representation(using: .png, properties: [:])).write(to: folder.appendingPathComponent(name + ".png"))
        }
        return capturedOutline?.numberOfRows ?? 0
    }

    let expandedRows = try await render("sidebar-expanded-light", dark: false)
    _ = try await render("sidebar-expanded-dark", dark: true)
    defaults.set(false, forKey: "sidebar.remotesExpanded")
    defaults.set(false, forKey: "sidebar.tagsExpanded")
    let collapsedRows = try await render("sidebar-collapsed-sections", dark: false, expandFolders: false)
    #expect(collapsedRows < expandedRows && collapsedRows >= 10)
    #expect(!NSApp.isActive && NSApp.windows.filter(\.isVisible).isEmpty)
}

@Test @MainActor func collapsedBranchFoldersAndSectionShowHeadBadgeOnlyWhileCollapsed() async throws {
    let fixture = try await WorkingAppFixture.make(); defer { fixture.clean() }
    let root = await fixture.repository.root
    let origin = fixture.root.appendingPathComponent("FolderHeadOrigin.git")
    _ = try await GitProcess.run(["init", "--bare", origin.path], at: fixture.root)
    _ = try await GitProcess.run(["remote", "add", "origin", origin.path], at: root)
    _ = try await GitProcess.run(["checkout", "-b", "feature/auth/oauth"], at: root)
    _ = try await GitProcess.run(["push", "-u", "origin", "feature/auth/oauth"], at: root)
    _ = try await GitProcess.run(["commit", "--allow-empty", "-m", "Ahead commit"], at: root)
    _ = try await GitProcess.run(["branch", "feature/auth/session"], at: root)
    _ = try await GitProcess.run(["branch", "feature/billing"], at: root)
    try await fixture.sync()

    let refs = try #require(fixture.store.snapshot?.references)
    let model = SidebarOutline.make(SidebarOutlineInput(references: refs, remotes: ["origin"], pinned: [], archived: [], filter: ""))
    let featureNode = try #require(model.branches.first { $0.name == "feature" })
    #expect(featureNode.currentReference?.name == "feature/auth/oauth")
    let authNode = try #require(featureNode.children?.first { $0.name == "auth" })
    #expect(authNode.currentReference?.name == "feature/auth/oauth")
    let billingNode = try #require(featureNode.children?.first { $0.name == "billing" })
    #expect(billingNode.currentReference == nil)
    #expect(model.currentInBranches?.name == "feature/auth/oauth")
    #expect(model.currentInArchived == nil)

    let defaultsName = "GitPico-folder-head-" + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: defaultsName))
    defer { defaults.removePersistentDomain(forName: defaultsName) }
    defaults.set(true, forKey: "sidebar.branchesExpanded")
    defaults.set(false, forKey: "sidebar.remotesExpanded")
    defaults.set(false, forKey: "sidebar.tagsExpanded")
    defaults.set(false, forKey: "sidebar.relatedExpanded")
    defaults.set(false, forKey: "sidebar.toolsExpanded")

    let host = NSHostingView(rootView: SidebarView(store: fixture.store).defaultAppStorage(defaults).frame(width: 278, height: 520).background(Color(nsColor: .windowBackgroundColor)))
    let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 278, height: 520), styleMask: [.borderless], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.appearance = NSAppearance(named: .aqua)
    window.contentView = host
    defer { window.contentView = nil; window.close() }

    func findOutline(_ view: NSView) -> NSOutlineView? {
        if let outline = view as? NSOutlineView { return outline }
        return view.subviews.lazy.compactMap { findOutline($0) }.first
    }
    func settle(sourceLocation: SourceLocation = #_sourceLocation, until condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(4)
        while ContinuousClock.now < deadline {
            host.layoutSubtreeIfNeeded()
            if condition() { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(condition(), "Sidebar outline state did not settle", sourceLocation: sourceLocation)
    }
    func isGroupRow(_ row: Int, in outline: NSOutlineView) -> Bool {
        guard let item = outline.item(atRow: row) else { return false }
        return outline.delegate?.outlineView?(outline, isGroupItem: item) ?? false
    }
    func expandableRows(atLevel level: Int, in outline: NSOutlineView) -> [Int] {
        (0..<outline.numberOfRows).filter { row in
            guard let item = outline.item(atRow: row) else { return false }
            return !isGroupRow(row, in: outline) && outline.level(forRow: row) == level && outline.isExpandable(item)
        }
    }
    func toggleDisclosure(at row: Int, in outline: NSOutlineView) async throws {
        let rowView = try #require(outline.rowView(atRow: row, makeIfNecessary: true))
        let button = try #require(rowView.subviews.first { $0 is NSButton } as? NSButton)
        button.performClick(nil)
        try await Task.sleep(for: .milliseconds(320))
        host.layoutSubtreeIfNeeded()
    }
    func renderBitmap(_ captureName: String? = nil) throws -> NSBitmapImageRep {
        host.layoutSubtreeIfNeeded()
        let image = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: image)
        if let captureName, let path = ProcessInfo.processInfo.environment["GITPICO_FOLDER_HEAD_CAPTURE"] {
            let folder = URL(fileURLWithPath: path)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try #require(image.representation(using: .png, properties: [:])).write(to: folder.appendingPathComponent(captureName + ".png"))
        }
        return image
    }
    /// Count chroma-saturated accent pixels in the trailing badge area of an outline row.
    func trailingBadgePixels(row: Int, in outline: NSOutlineView, bitmap: NSBitmapImageRep) -> Int {
        let rect = outline.convert(outline.rect(ofRow: row), to: host)
        let scale = CGFloat(bitmap.pixelsWide) / host.bounds.width
        let xStart = max(0, Int(floor((rect.maxX - 110) * scale)))
        let xEnd = min(bitmap.pixelsWide, Int(ceil((rect.maxX - 10) * scale)))
        let topPt = host.isFlipped ? rect.minY : (host.bounds.height - rect.maxY)
        let bottomPt = host.isFlipped ? rect.maxY : (host.bounds.height - rect.minY)
        let yTop = max(0, Int(floor(topPt * scale)))
        let yBottom = min(bitmap.pixelsHigh, Int(ceil(bottomPt * scale)))
        var count = 0
        for y in yTop..<yBottom {
            for x in xStart..<xEnd {
                guard let c = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                let chroma = max(c.redComponent, c.greenComponent, c.blueComponent) - min(c.redComponent, c.greenComponent, c.blueComponent)
                if chroma > 0.18 { count += 1 }
            }
        }
        return count
    }

    try await settle { findOutline(host).map { expandableRows(atLevel: 1, in: $0).count >= 2 } == true }
    let outline = try #require(findOutline(host))
    let initialRows = outline.numberOfRows
    let branchesHeaderRow = try #require((0..<outline.numberOfRows).filter { isGroupRow($0, in: outline) }.dropFirst().first)
    let featureRow = try #require(expandableRows(atLevel: 1, in: outline).first)

    // 1. Collapsed top-level folder `feature` shows the dashed HEAD badge; section header does not.
    let img1 = try renderBitmap("1-folder-collapsed-light")
    let featureCollapsedPixels = trailingBadgePixels(row: featureRow, in: outline, bitmap: img1)
    #expect(featureCollapsedPixels > 40)
    #expect(trailingBadgePixels(row: branchesHeaderRow, in: outline, bitmap: img1) == 0)

    // 2. Expanding `feature` removes the badge from `feature` and moves it to collapsed child folder `auth`.
    try await toggleDisclosure(at: featureRow, in: outline)
    try await settle { outline.numberOfRows == initialRows + 2 && expandableRows(atLevel: 2, in: outline).count == 1 }
    let authRow = try #require(expandableRows(atLevel: 2, in: outline).first)
    let img2 = try renderBitmap("2-subfolder-collapsed-light")
    let authCollapsedPixels = trailingBadgePixels(row: authRow, in: outline, bitmap: img2)
    #expect(trailingBadgePixels(row: featureRow, in: outline, bitmap: img2) == 0)
    #expect(authCollapsedPixels > 40)

    // 3. Expanding `auth` removes the badge from both folders and shows the solid HEAD badge on leaf `oauth`.
    try await toggleDisclosure(at: authRow, in: outline)
    try await settle { outline.numberOfRows == initialRows + 4 }
    try await Task.sleep(for: .milliseconds(320))
    host.layoutSubtreeIfNeeded()
    let oauthRow = authRow + 1
    let img3 = try renderBitmap("3-leaf-expanded-light")
    let oauthSolidPixels = trailingBadgePixels(row: oauthRow, in: outline, bitmap: img3)
    #expect(trailingBadgePixels(row: featureRow, in: outline, bitmap: img3) == 0)
    #expect(trailingBadgePixels(row: authRow, in: outline, bitmap: img3) == 0)
    // Solid capsule fills far more saturated accent pixels than the hollow dashed badge.
    #expect(oauthSolidPixels > featureCollapsedPixels * 2)

    // 4. Collapsing `auth` restores the dashed HEAD badge on `auth` (verified in Dark appearance too).
    try await toggleDisclosure(at: authRow, in: outline)
    try await settle { outline.numberOfRows == initialRows + 2 }
    window.appearance = NSAppearance(named: .darkAqua)
    host.needsDisplay = true
    try await Task.sleep(for: .milliseconds(80))
    let img4 = try renderBitmap("4-subfolder-collapsed-dark")
    #expect(trailingBadgePixels(row: featureRow, in: outline, bitmap: img4) == 0)
    #expect(trailingBadgePixels(row: authRow, in: outline, bitmap: img4) > 40)

    // 5. Collapsing the Branches section header moves the dashed HEAD badge onto the Branches header.
    defaults.set(false, forKey: "sidebar.branchesExpanded")
    try await settle { outline.numberOfRows < initialRows }
    try await Task.sleep(for: .milliseconds(220))
    let img5Dark = try renderBitmap("5-section-collapsed-dark")
    #expect(trailingBadgePixels(row: branchesHeaderRow, in: outline, bitmap: img5Dark) > 40)
    window.appearance = NSAppearance(named: .aqua)
    host.needsDisplay = true
    try await Task.sleep(for: .milliseconds(80))
    let img5Light = try renderBitmap("5-section-collapsed-light")
    #expect(trailingBadgePixels(row: branchesHeaderRow, in: outline, bitmap: img5Light) > 40)
    #expect(!NSApp.isActive && NSApp.windows.filter(\.isVisible).isEmpty)
}

@Test @MainActor func sidebarSectionCollapseAndExpandAnimateRows() async throws {
    let fixture = try await WorkingAppFixture.make(); defer { fixture.clean() }
    let root = await fixture.repository.root
    for name in ["alpha", "beta", "gamma", "feature/one", "feature/two"] {
        _ = try await GitProcess.run(["branch", name], at: root)
    }
    try await fixture.sync()

    let defaultsName = "GitPico-section-anim-" + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: defaultsName))
    defer { defaults.removePersistentDomain(forName: defaultsName) }
    defaults.set(true, forKey: "sidebar.branchesExpanded")
    defaults.set(false, forKey: "sidebar.remotesExpanded")
    defaults.set(false, forKey: "sidebar.tagsExpanded")
    defaults.set(false, forKey: "sidebar.relatedExpanded")
    defaults.set(false, forKey: "sidebar.toolsExpanded")

    let host = NSHostingView(rootView: SidebarView(store: fixture.store).defaultAppStorage(defaults).frame(width: 278, height: 520))
    let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 278, height: 520), styleMask: [.borderless], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = host
    defer { window.contentView = nil; window.close() }

    func findOutline(_ view: NSView) -> NSOutlineView? {
        if let outline = view as? NSOutlineView { return outline }
        return view.subviews.lazy.compactMap { findOutline($0) }.first
    }
    func isGroupRow(_ row: Int, in outline: NSOutlineView) -> Bool {
        guard let item = outline.item(atRow: row) else { return false }
        return outline.delegate?.outlineView?(outline, isGroupItem: item) ?? false
    }
    func settle(sourceLocation: SourceLocation = #_sourceLocation, until condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(4)
        while ContinuousClock.now < deadline {
            host.layoutSubtreeIfNeeded()
            if condition() { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(condition(), "Sidebar outline state did not settle", sourceLocation: sourceLocation)
    }

    try await settle { findOutline(host).map { $0.numberOfRows >= 12 } == true }
    let outline = try #require(findOutline(host))
    let scroll = try #require(outline.enclosingScrollView)
    #expect(scroll.scrollerStyle == .overlay)
    let initialRows = outline.numberOfRows
    let groupRows = (0..<outline.numberOfRows).filter { isGroupRow($0, in: outline) }
    #expect(groupRows.count >= 5)

    OutlineAnimSpy.startRecording(for: outline)
    defer { OutlineAnimSpy.stopRecording(for: outline) }

    // Collapse Branches section and verify NSOutlineView receives an animated removal (not anim=0 / dur=0).
    defaults.set(false, forKey: "sidebar.branchesExpanded")
    try await settle { outline.numberOfRows < initialRows }
    let collapseEvents = OutlineAnimSpy.takeEvents(for: outline)
    #expect(collapseEvents.contains { $0.kind == .remove && $0.count > 0 && !$0.animation.isEmpty && $0.duration > 0 })

    // Expand Branches section again and verify NSOutlineView receives an animated insertion.
    defaults.set(true, forKey: "sidebar.branchesExpanded")
    try await settle { outline.numberOfRows == initialRows }
    let expandEvents = OutlineAnimSpy.takeEvents(for: outline)
    #expect(expandEvents.contains { $0.kind == .insert && $0.count > 0 && !$0.animation.isEmpty && $0.duration > 0 })

    #expect(!NSApp.isActive && NSApp.windows.filter(\.isVisible).isEmpty)
}

@Test @MainActor func sidebarFoldersAndRemotesToggleFromFullRowLabel() async throws {
    let fixture = try await WorkingAppFixture.make(); defer { fixture.clean() }
    let root = await fixture.repository.root
    _ = try await GitProcess.run(["branch", "feature/auth/oauth"], at: root)
    _ = try await GitProcess.run(["branch", "feature/billing"], at: root)
    _ = try await GitProcess.run(["tag", "release/v1.0"], at: root)
    let origin = fixture.root.appendingPathComponent("FullRowOrigin.git")
    _ = try await GitProcess.run(["clone", "--bare", root.path, origin.path], at: fixture.root)
    _ = try await GitProcess.run(["remote", "add", "origin", origin.path], at: root)
    _ = try await GitProcess.run(["fetch", "origin"], at: root)
    try await fixture.sync()

    let defaultsName = "GitPico-full-row-toggle-" + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: defaultsName))
    defer { defaults.removePersistentDomain(forName: defaultsName) }
    defaults.set(true, forKey: "sidebar.branchesExpanded")
    defaults.set(true, forKey: "sidebar.remotesExpanded")
    defaults.set(true, forKey: "sidebar.tagsExpanded")
    defaults.set(false, forKey: "sidebar.relatedExpanded")
    defaults.set(false, forKey: "sidebar.toolsExpanded")

    let host = NSHostingView(rootView: SidebarView(store: fixture.store).defaultAppStorage(defaults).frame(width: 278, height: 640).background(Color(nsColor: .windowBackgroundColor)))
    let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 278, height: 640), styleMask: [.borderless], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.appearance = NSAppearance(named: .aqua)
    window.contentView = host
    defer { window.orderOut(nil); window.contentView = nil; window.close() }

    func findOutline(_ view: NSView) -> NSOutlineView? {
        if let outline = view as? NSOutlineView { return outline }
        return view.subviews.lazy.compactMap { findOutline($0) }.first
    }
    func isGroupRow(_ row: Int, in outline: NSOutlineView) -> Bool {
        guard let item = outline.item(atRow: row) else { return false }
        return outline.delegate?.outlineView?(outline, isGroupItem: item) ?? false
    }
    func settle(sourceLocation: SourceLocation = #_sourceLocation, until condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(4)
        while ContinuousClock.now < deadline {
            host.layoutSubtreeIfNeeded()
            if condition() { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(condition(), "Sidebar outline state did not settle", sourceLocation: sourceLocation)
    }
    func clickRowLabel(at row: Int, xFraction: CGFloat = 0.65, in outline: NSOutlineView) throws {
        let rowRect = outline.rect(ofRow: row)
        let disclosure = outline.frameOfOutlineCell(atRow: row)
        let labelMinX = max(rowRect.minX, disclosure.maxX + 4)
        let labelWidth = max(1, rowRect.maxX - labelMinX)
        let pointInOutline = NSPoint(x: labelMinX + labelWidth * xFraction, y: rowRect.midY)
        let pointInWindow = outline.convert(pointInOutline, to: nil)
        let timestamp = ProcessInfo.processInfo.systemUptime
        let down = try #require(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: pointInWindow,
            modifierFlags: [],
            timestamp: timestamp,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 1,
            clickCount: 1,
            pressure: 1
        ))
        let up = try #require(NSEvent.mouseEvent(
            with: .leftMouseUp,
            location: pointInWindow,
            modifierFlags: [],
            timestamp: timestamp + 0.01,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 2,
            clickCount: 1,
            pressure: 0
        ))
        // Order offscreen synchronously only during sendEvent so SwiftUI gestures dispatch without leaking visible windows across awaits.
        window.orderBack(nil)
        defer { window.orderOut(nil) }
        window.sendEvent(down)
        window.sendEvent(up)
    }
    func capture(_ name: String) throws {
        guard let path = ProcessInfo.processInfo.environment["GITPICO_FULL_ROW_CAPTURE"] else { return }
        host.layoutSubtreeIfNeeded()
        let folder = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let image = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: image)
        try #require(image.representation(using: .png, properties: [:])).write(to: folder.appendingPathComponent(name + ".png"))
    }
    func expandableNonGroupRows(in outline: NSOutlineView) -> [Int] {
        (0..<outline.numberOfRows).filter { row in
            guard let item = outline.item(atRow: row) else { return false }
            return !isGroupRow(row, in: outline) && outline.isExpandable(item)
        }
    }

    // Wait until Branches (`feature`, `preview`), Remotes (`origin`), and Tags (`release`) are present.
    try await settle { findOutline(host).map { expandableNonGroupRows(in: $0).count >= 4 } == true }
    let outline = try #require(findOutline(host))
    let initialExpandable = expandableNonGroupRows(in: outline)

    OutlineAnimSpy.startRecording(for: outline)
    defer { OutlineAnimSpy.stopRecording(for: outline) }

    // Clicking anywhere on each expandable row's label area (branch folder, remote root, tag folder)
    // should expand it with animation, and clicking the trailing empty area should collapse it with animation.
    for row in initialExpandable {
        let item = try #require(outline.item(atRow: row))
        #expect(!outline.isItemExpanded(item))

        _ = OutlineAnimSpy.takeEvents(for: outline)
        try clickRowLabel(at: row, xFraction: 0.45, in: outline)
        try await settle { outline.isItemExpanded(item) }
        let expandEvents = OutlineAnimSpy.takeEvents(for: outline)
        #expect(expandEvents.contains { $0.kind == .insert && $0.count > 0 && !$0.animation.isEmpty && $0.duration > 0 })

        try clickRowLabel(at: row, xFraction: 0.85, in: outline)
        try await settle { !outline.isItemExpanded(item) }
        let collapseEvents = OutlineAnimSpy.takeEvents(for: outline)
        #expect(collapseEvents.contains { $0.kind == .remove && $0.count > 0 && !$0.animation.isEmpty && $0.duration > 0 })
    }

    // Expand `feature`, then expand its nested `auth` folder via full-row click, and verify disclosure triangle still toggles cleanly once.
    let featureRow = try #require(initialExpandable.first)
    let featureItem = try #require(outline.item(atRow: featureRow))
    try clickRowLabel(at: featureRow, xFraction: 0.5, in: outline)
    try await settle { outline.isItemExpanded(featureItem) }
    // Allow AppKit's 0.22s slide-down animation on newly inserted child rows to finish before clicking the child cell.
    try await Task.sleep(for: .milliseconds(360))
    host.layoutSubtreeIfNeeded()
    let nestedAuthRow = try #require((0..<outline.numberOfRows).first { row in
        guard let item = outline.item(atRow: row) else { return false }
        return !isGroupRow(row, in: outline) && outline.level(forRow: row) == 2 && outline.isExpandable(item)
    })
    let nestedAuthItem = try #require(outline.item(atRow: nestedAuthRow))
    try clickRowLabel(at: nestedAuthRow, xFraction: 0.5, in: outline)
    try await settle { outline.isItemExpanded(nestedAuthItem) }
    try await Task.sleep(for: .milliseconds(260))
    try capture("full-row-nested-expanded-light")

    // Clicking the native disclosure triangle still collapses `feature` cleanly without double-toggling.
    let featureRowView = try #require(outline.rowView(atRow: featureRow, makeIfNecessary: true))
    let disclosureButton = try #require(featureRowView.subviews.first { $0 is NSButton } as? NSButton)
    disclosureButton.performClick(nil)
    try await settle { !outline.isItemExpanded(featureItem) }

    #expect(!NSApp.isActive && NSApp.windows.filter(\.isVisible).isEmpty)
}

@Test @MainActor func sidebarRapidRemotesToggleWithSelectedNestedRemoteBranchNeverFloatsSelectionOrCrashes() async throws {
    let fixture = try await WorkingAppFixture.make(); defer { fixture.clean() }
    let root = await fixture.repository.root
    _ = try await GitProcess.run(["branch", "feature/auth/oauth"], at: root)
    _ = try await GitProcess.run(["branch", "feature/billing"], at: root)
    let origin = fixture.root.appendingPathComponent("RapidToggleOrigin.git")
    _ = try await GitProcess.run(["clone", "--bare", root.path, origin.path], at: fixture.root)
    _ = try await GitProcess.run(["remote", "add", "origin", origin.path], at: root)
    _ = try await GitProcess.run(["fetch", "origin"], at: root)
    try await fixture.sync()

    let defaultsName = "GitPico-rapid-remotes-" + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: defaultsName))
    defer { defaults.removePersistentDomain(forName: defaultsName) }
    defaults.set(false, forKey: "sidebar.branchesExpanded")
    defaults.set(true, forKey: "sidebar.remotesExpanded")
    defaults.set(false, forKey: "sidebar.tagsExpanded")
    defaults.set(false, forKey: "sidebar.relatedExpanded")
    defaults.set(false, forKey: "sidebar.toolsExpanded")

    let host = NSHostingView(rootView: SidebarView(store: fixture.store).defaultAppStorage(defaults).frame(width: 278, height: 640))
    let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 278, height: 640), styleMask: [.borderless], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = host
    defer { window.orderOut(nil); window.contentView = nil; window.close() }

    func findOutline(_ view: NSView) -> NSOutlineView? {
        if let outline = view as? NSOutlineView { return outline }
        return view.subviews.lazy.compactMap { findOutline($0) }.first
    }
    func isGroupRow(_ row: Int, in outline: NSOutlineView) -> Bool {
        guard let item = outline.item(atRow: row) else { return false }
        return outline.delegate?.outlineView?(outline, isGroupItem: item) ?? false
    }
    func settle(until condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(4)
        while ContinuousClock.now < deadline {
            host.layoutSubtreeIfNeeded()
            if condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(condition(), "Sidebar outline state did not settle")
    }
    func clickRow(_ row: Int, in outline: NSOutlineView) throws {
        let rect = outline.rect(ofRow: row)
        let pointInWindow = outline.convert(NSPoint(x: rect.midX, y: rect.midY), to: nil)
        let timestamp = ProcessInfo.processInfo.systemUptime
        let down = try #require(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: pointInWindow,
            modifierFlags: [],
            timestamp: timestamp,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 1,
            clickCount: 1,
            pressure: 1
        ))
        let up = try #require(NSEvent.mouseEvent(
            with: .leftMouseUp,
            location: pointInWindow,
            modifierFlags: [],
            timestamp: timestamp + 0.01,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 2,
            clickCount: 1,
            pressure: 0
        ))
        window.orderBack(nil)
        defer { window.orderOut(nil) }
        window.sendEvent(down)
        window.sendEvent(up)
    }

    // Wait for `origin` row AND its fetched children to appear under Remotes.
    try await settle {
        guard let outline = findOutline(host) else { return false }
        return (0..<outline.numberOfRows).contains { row in
            guard let item = outline.item(atRow: row) else { return false }
            return !isGroupRow(row, in: outline) && outline.isExpandable(item) && outline.numberOfChildren(ofItem: item) > 0
        }
    }
    let outline = try #require(findOutline(host))

    // Expand origin -> feature -> auth by clicking full rows.
    for targetLevel in [1, 2, 3] {
        let row = try #require((0..<outline.numberOfRows).first { row in
            guard let item = outline.item(atRow: row) else { return false }
            return !isGroupRow(row, in: outline) && outline.level(forRow: row) == targetLevel && outline.isExpandable(item) && !outline.isItemExpanded(item)
        })
        let item = try #require(outline.item(atRow: row))
        try clickRow(row, in: outline)
        try await settle { outline.isItemExpanded(item) }
    }

    // Select the deeply nested remote branch `refs/remotes/origin/feature/auth/oauth`.
    let targetRemoteRef = "refs/remotes/origin/feature/auth/oauth"
    fixture.store.navigate(.reference(targetRemoteRef))
    try await settle { outline.selectedRow >= 0 && outline.level(forRow: outline.selectedRow) == 4 }
    let expandedRowCount = outline.numberOfRows
    let selectedNestedRow = outline.selectedRow

    // Locate the Remotes group row (3rd group row: Workspace, Branches, Remotes).
    let groupRows = (0..<outline.numberOfRows).filter { isGroupRow($0, in: outline) }
    let remotesHeaderRow = try #require(groupRows.dropFirst(2).first)

    // Rapidly collapse and expand Remotes 20 times in a row.
    for _ in 0..<20 {
        try clickRow(remotesHeaderRow, in: outline)
        #expect(outline.numberOfRows < expandedRowCount)
        #expect(outline.selectedRowIndexes.isEmpty, "Selection must never float while parent section is collapsed")
        #expect(fixture.store.destination == .reference(targetRemoteRef))

        try clickRow(remotesHeaderRow, in: outline)
        #expect(outline.numberOfRows == expandedRowCount)
        #expect(outline.selectedRowIndexes == IndexSet(integer: selectedNestedRow))
        #expect(fixture.store.destination == .reference(targetRemoteRef))
    }

    #expect(!NSApp.isActive && NSApp.windows.filter(\.isVisible).isEmpty)
}

@Test @MainActor func sidebarSingleWorktreeSelectionAndCollapsedSectionRefUpdateStayConsistent() async throws {
    let fixture = try await WorkingAppFixture.make(); defer { fixture.clean() }
    let root = await fixture.repository.root
    try await fixture.sync()

    let defaultsName = "GitPico-audit-consistency-" + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: defaultsName))
    defer { defaults.removePersistentDomain(forName: defaultsName) }
    defaults.set(true, forKey: "sidebar.branchesExpanded")
    defaults.set(false, forKey: "sidebar.remotesExpanded")
    defaults.set(false, forKey: "sidebar.tagsExpanded")
    defaults.set(true, forKey: "sidebar.relatedExpanded")
    defaults.set(false, forKey: "sidebar.toolsExpanded")

    let host = NSHostingView(rootView: SidebarView(store: fixture.store).defaultAppStorage(defaults).frame(width: 278, height: 640))
    let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 278, height: 640), styleMask: [.borderless], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = host
    defer { window.contentView = nil; window.close() }

    func findOutline(_ view: NSView) -> NSOutlineView? {
        if let outline = view as? NSOutlineView { return outline }
        return view.subviews.lazy.compactMap { findOutline($0) }.first
    }
    func settle(sourceLocation: SourceLocation = #_sourceLocation, until condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(4)
        while ContinuousClock.now < deadline {
            host.layoutSubtreeIfNeeded()
            if condition() { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(condition(), "Sidebar state did not settle", sourceLocation: sourceLocation)
    }

    try await settle { findOutline(host).map { $0.numberOfRows >= 8 } == true }
    let outline = try #require(findOutline(host))

    // 1. Selecting `Worktrees` in a single-worktree repository must keep `Worktrees` selected (not clear selection).
    let worktreesRow = try #require((0..<outline.numberOfRows).first { row in
        (outline.item(atRow: row) as? SidebarOutlineNode)?.destination == .worktrees
    })
    outline.selectRowIndexes(IndexSet(integer: worktreesRow), byExtendingSelection: false)
    try await settle { fixture.store.destination == .worktrees }
    try await Task.sleep(for: .milliseconds(150))
    host.layoutSubtreeIfNeeded()
    #expect(outline.selectedRowIndexes == IndexSet(integer: worktreesRow))

    // 2. Adding a branch while `Branches` is collapsed must refresh cached children and display it upon expand.
    let rowsBeforeCollapse = outline.numberOfRows
    defaults.set(false, forKey: "sidebar.branchesExpanded")
    try await settle { outline.numberOfRows < rowsBeforeCollapse }
    try await Task.sleep(for: .milliseconds(300))

    _ = try await GitProcess.run(["branch", "created-while-collapsed"], at: root)
    try await fixture.sync()
    try await Task.sleep(for: .milliseconds(150))
    host.layoutSubtreeIfNeeded()

    defaults.set(true, forKey: "sidebar.branchesExpanded")
    try await settle { outline.numberOfRows == rowsBeforeCollapse + 1 }
    let createdRow = (0..<outline.numberOfRows).first { row in
        (outline.item(atRow: row) as? SidebarOutlineNode)?.destination == .reference("refs/heads/created-while-collapsed")
    }
    #expect(createdRow != nil)
    #expect(!NSApp.isActive && NSApp.windows.filter(\.isVisible).isEmpty)
}

@MainActor private enum OutlineAnimSpy {
    struct Event {
        enum Kind { case insert, remove }
        let kind: Kind
        let count: Int
        let animation: NSTableView.AnimationOptions
        let duration: TimeInterval
    }

    private static var installed = false
    private static var eventsByOutline: [ObjectIdentifier: [Event]] = [:]

    static func startRecording(for outline: NSOutlineView) {
        if !installed {
            installed = true
            let pairs: [(Selector, Selector)] = [
                (#selector(NSTableView.insertRows(at:withAnimation:)), #selector(NSTableView.spy_insertRows(at:withAnimation:))),
                (#selector(NSTableView.removeRows(at:withAnimation:)), #selector(NSTableView.spy_removeRows(at:withAnimation:))),
            ]
            for (original, replacement) in pairs {
                if let m1 = class_getInstanceMethod(NSTableView.self, original),
                   let m2 = class_getInstanceMethod(NSTableView.self, replacement) {
                    method_exchangeImplementations(m1, m2)
                }
            }
        }
        eventsByOutline[ObjectIdentifier(outline)] = []
    }

    static func takeEvents(for outline: NSOutlineView) -> [Event] {
        let id = ObjectIdentifier(outline)
        let events = eventsByOutline[id] ?? []
        eventsByOutline[id] = []
        return events
    }

    static func stopRecording(for outline: NSOutlineView) {
        eventsByOutline.removeValue(forKey: ObjectIdentifier(outline))
    }

    static func record(_ kind: Event.Kind, outline: NSOutlineView, count: Int, animation: NSTableView.AnimationOptions, duration: TimeInterval) {
        let id = ObjectIdentifier(outline)
        guard eventsByOutline[id] != nil else { return }
        eventsByOutline[id, default: []].append(Event(kind: kind, count: count, animation: animation, duration: duration))
    }
}

private extension NSTableView {
    @objc func spy_insertRows(at indexes: IndexSet, withAnimation options: NSTableView.AnimationOptions) {
        if let outline = self as? NSOutlineView, !indexes.isEmpty {
            OutlineAnimSpy.record(.insert, outline: outline, count: indexes.count, animation: options, duration: NSAnimationContext.current.duration)
        }
        spy_insertRows(at: indexes, withAnimation: options)
    }

    @objc func spy_removeRows(at indexes: IndexSet, withAnimation options: NSTableView.AnimationOptions) {
        if let outline = self as? NSOutlineView, !indexes.isEmpty {
            OutlineAnimSpy.record(.remove, outline: outline, count: indexes.count, animation: options, duration: NSAnimationContext.current.duration)
        }
        spy_removeRows(at: indexes, withAnimation: options)
    }
}
