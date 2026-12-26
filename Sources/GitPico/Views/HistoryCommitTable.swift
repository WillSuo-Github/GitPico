import AppKit
import GitCore
import SwiftUI
import UniformTypeIdentifiers

/// Fixed row heights avoid measuring SwiftUI cells again on every branch change.
/// The store owns history and selection; the coordinator only indexes visible rows.
struct HistoryCommitTable: NSViewRepresentable {
    let store: RepositoryStore
    let presentation: HistoryPresentation
    let grouped: Bool
    let compact: Bool
    let showGraph: Bool
    let canModifyHistory: Bool
    let selection: String?
    let reveal: HistoryReveal?
    var insets = EdgeInsets()
    var animateInsertions = true

    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> NSScrollView { context.coordinator.makeView() }
    func updateNSView(_ view: NSScrollView, context: Context) {
        context.coordinator.update(self)
    }
    static func dismantleNSView(_ nsView: NSScrollView, coordinator: Coordinator) {
        coordinator.detach()
    }

    @MainActor final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        let table = HistoryTableView()
        private var input: HistoryCommitTable?
        private weak var registeredStore: RepositoryStore?
        private let providerToken = UUID()
        private var rows: [Row] = []
        private var commitRows: [String: Int] = [:]
        private var updating = false
        private var lastReveal: UUID?

        private struct Scope: Equatable {
            let repository: UUID
            let destination: Destination
            let options: HistoryOptions
        }
        private var displayedScope: Scope?

        private enum Row {
            case month(id: String, title: String), commit(Commit)
            var id: String {
                switch self { case .month(let id, _): "month:" + id; case .commit(let commit): commit.hash }
            }
        }

        func makeView() -> NSScrollView {
            let scroll = HistoryCommitScrollView()
            scroll.automaticallyAdjustsContentInsets = false
            scroll.hasVerticalScroller = true
            scroll.autohidesScrollers = true
            // The SwiftUI history pane supplies the window surface behind the table.
            scroll.drawsBackground = false
            scroll.onLayout = { [weak self] in self?.applyPendingRevealIfNeeded() }
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("history"))
            table.addTableColumn(column)
            table.headerView = nil
            table.style = .plain
            table.backgroundColor = .clear
            table.intercellSpacing = .zero
            table.usesAutomaticRowHeights = false
            table.floatsGroupRows = false
            table.allowsEmptySelection = true
            table.allowsMultipleSelection = true
            table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
            table.autoresizingMask = [.width]
            table.dataSource = self
            table.delegate = self
            table.setDraggingSourceOperationMask(.copy, forLocal: true)
            table.setDraggingSourceOperationMask([], forLocal: false)
            table.rowMenu = { [weak self] row in
                guard let self, let input = self.input, self.rows.indices.contains(row), case .commit(let commit) = self.rows[row] else { return nil }
                if !self.table.selectedRowIndexes.contains(row) {
                    self.table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
                }
                return NSHostingMenu(rootView: HistoryCommitActions(store: input.store, commit: commit, canModifyHistory: input.canModifyHistory))
            }
            table.setAccessibilityLabel(String(localized: "Commit history"))
            scroll.documentView = table
            return scroll
        }

        private func attach(to store: RepositoryStore) {
            guard registeredStore !== store else { return }
            detach()
            registeredStore = store
            store.historyScrollOffsetProvider = (providerToken, { [weak self] presentationID, revealID in
                self?.currentScrollOffset(for: presentationID, revealID: revealID)
            })
        }

        func detach() {
            if registeredStore?.historyScrollOffsetProvider?.id == providerToken {
                registeredStore?.historyScrollOffsetProvider = nil
            }
            registeredStore = nil
        }

        func currentScrollOffset(for presentationID: UUID, revealID: UUID?) -> CGFloat? {
            guard let input,
                  input.presentation.id == presentationID,
                  !rows.isEmpty,
                  let scroll = table.enclosingScrollView,
                  scroll.contentView.bounds.height > 0 else { return nil }
            if let revealID, lastReveal != revealID { return nil }
            let offset = scroll.contentView.bounds.minY + scroll.contentView.contentInsets.top
            return offset.isFinite ? max(0, offset) : nil
        }

        func update(_ value: HistoryCommitTable) {
            let old = input
            input = value
            attach(to: value.store)
            updating = true
            defer { updating = false }
            let replaced = old?.presentation.id != value.presentation.id || old?.grouped != value.grouped || old?.store !== value.store
            let restyled = old?.compact != value.compact || old?.showGraph != value.showGraph
            let previousIDs = replaced ? rows.map(\.id) : []
            let scroll = table.enclosingScrollView
            let previousTopInset = scroll?.contentView.contentInsets.top ?? 0
            let previousOffsetFromTop = scroll.map { $0.contentView.bounds.minY + previousTopInset } ?? 0
            let wasAtTop = previousOffsetFromTop <= 1
            let insetsChanged = old?.insets != value.insets
            let topInsetChanged = old != nil && old?.insets.top != value.insets.top
            if let scroll, insetsChanged {
                scroll.automaticallyAdjustsContentInsets = false
                let insets = NSEdgeInsets(top: value.insets.top, left: 0, bottom: value.insets.bottom, right: 0)
                scroll.contentInsets = insets
                scroll.scrollerInsets = insets
            }
            let scope = Scope(repository: value.store.repositoryToken, destination: value.store.destination, options: value.store.historyOptions)
            let refreshing = replaced && displayedScope == scope && old?.grouped == value.grouped && old?.compact == value.compact
            let previousCommitRows = refreshing ? commitRows : [:]
            let anchor = refreshing && !wasAtTop ? scrollAnchor(at: previousOffsetFromTop) : nil
            if replaced {
                displayedScope = scope
                rows = []
                commitRows = [:]
                if value.grouped {
                    for group in value.presentation.groups {
                        rows.append(.month(id: group.id, title: group.title))
                        append(group.commits)
                    }
                } else { append(value.presentation.page.commits) }
            }
            if old == nil || restyled { table.reloadData() }
            else if replaced {
                // Retain shared rows instead of tearing down the whole table.
                let difference = rows.map(\.id).difference(from: previousIDs)
                var removed = IndexSet(), inserted = IndexSet()
                for change in difference {
                    switch change {
                    case .remove(let offset, _, _): removed.insert(offset)
                    case .insert(let offset, _, _): inserted.insert(offset)
                    }
                }
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0; context.allowsImplicitAnimation = false
                    table.beginUpdates()
                    table.removeRows(at: removed, withAnimation: [])
                    table.insertRows(at: inserted, withAnimation: [])
                    table.endUpdates()
                }
            }
            let selectedRow = value.selection.flatMap { commitRows[$0] } ?? -1
            let previousRow = table.selectedRow
            let hashes = value.selection.map { value.store.selectedHistoryHashes.contains($0) ? value.store.selectedHistoryHashes : [$0] } ?? []
            let selectedRows = IndexSet(hashes.compactMap { commitRows[$0] })
            if selectedRows != table.selectedRowIndexes {
                if !selectedRows.isEmpty { table.selectRowIndexes(selectedRows, byExtendingSelection: false) }
                else { table.deselectAll(nil) }
                let changed = IndexSet([previousRow, selectedRow].filter { rows.indices.contains($0) })
                if !changed.isEmpty { table.reloadData(forRowIndexes: changed, columnIndexes: IndexSet(integer: 0)) }
            }
            if old == nil || restyled || replaced {
                table.tile()
            }
            // AppKit can anchor an inserted block to the old top row. At the
            // top of the list, keep the new tips visible without changing selection.
            if let scroll {
                let revealed = applyRevealIfNeeded(in: scroll)
                if !revealed {
                    if wasAtTop, replaced || insetsChanged {
                        scrollDocument(scroll, to: -scroll.contentView.contentInsets.top)
                    } else if let anchor, let row = commitRows[anchor.hash] {
                        scrollDocument(scroll, to: table.rect(ofRow: row).minY + anchor.offset - scroll.contentView.contentInsets.top)
                    } else if topInsetChanged {
                        scrollDocument(scroll, to: previousOffsetFromTop - scroll.contentView.contentInsets.top)
                    }
                }
            }
            if replaced && old != nil && !restyled {
                let visible = table.rows(in: table.visibleRect)
                if visible.location != NSNotFound, visible.length > 0, visible.location < rows.count {
                    table.reloadData(forRowIndexes: IndexSet(integersIn: visible.location..<min(rows.count, NSMaxRange(visible))), columnIndexes: IndexSet(integer: 0))
                }
            }
            if refreshing, !previousCommitRows.isEmpty {
                updateVisibleEntrances(previousRows: previousCommitRows, animated: value.animateInsertions)
            }
        }

        private func scrollAnchor(at y: CGFloat) -> (hash: String, offset: CGFloat)? {
            let row = table.row(at: NSPoint(x: 0, y: y))
            guard rows.indices.contains(row) else { return nil }
            let commitRow = if case .month = rows[row] { row + 1 } else { row }
            guard rows.indices.contains(commitRow), case .commit(let commit) = rows[commitRow] else { return nil }
            return (commit.hash, y - table.rect(ofRow: commitRow).minY)
        }

        private func updateVisibleEntrances(previousRows: [String: Int], animated: Bool) {
            let visible = table.rows(in: table.visibleRect)
            guard visible.length > 0, visible.location < rows.count else { return }
            let animation = CAAnimationGroup()
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0
            fade.toValue = 1
            let slide = CABasicAnimation(keyPath: "transform.translation.y")
            slide.fromValue = table.isFlipped ? -8 : 8
            slide.toValue = 0
            animation.duration = 0.24
            fade.duration = animation.duration
            slide.duration = animation.duration
            animation.animations = [fade, slide]
            animation.timingFunction = CAMediaTimingFunction(name: .easeOut)
            for row in visible.location..<min(NSMaxRange(visible), rows.count) {
                guard animated, case .commit(let commit) = rows[row], previousRows[commit.hash] == nil else {
                    table.rowView(atRow: row, makeIfNecessary: false)?.layer?.removeAnimation(forKey: "historyCommitEntrance")
                    continue
                }
                guard let view = table.rowView(atRow: row, makeIfNecessary: true) else { continue }
                view.wantsLayer = true
                view.layer?.add(animation, forKey: "historyCommitEntrance")
            }
        }

        func tableView(_ tableView: NSTableView, didRemove rowView: NSTableRowView, forRow row: Int) {
            rowView.layer?.removeAnimation(forKey: "historyCommitEntrance")
        }

        private func applyPendingRevealIfNeeded() {
            guard !updating, let scroll = table.enclosingScrollView else { return }
            updating = true
            defer { updating = false }
            _ = applyRevealIfNeeded(in: scroll)
        }

        @discardableResult
        private func applyRevealIfNeeded(in scroll: NSScrollView) -> Bool {
            guard let value = input,
                  let reveal = value.reveal,
                  reveal.id != lastReveal,
                  let row = commitRows[reveal.hash],
                  scroll.contentView.bounds.height > 0 else { return false }
            lastReveal = reveal.id
            let insets = scroll.contentView.contentInsets
            let targetY: CGFloat
            if let scrollOffset = reveal.scrollOffset {
                targetY = scrollOffset - insets.top
            } else {
                let rect = table.rect(ofRow: row)
                let height = max(0, scroll.contentView.bounds.height - insets.top - insets.bottom)
                let topY: CGFloat = if row == 1, rows.indices.contains(0), case .month = rows[0] { 0 } else { rect.minY }
                targetY = (reveal.atTop ? topY : rect.midY - height / 2) - insets.top
            }
            scrollDocument(scroll, to: targetY)
            return true
        }

        private func scrollDocument(_ scroll: NSScrollView, to y: CGFloat) {
            let clip = scroll.contentView
            var bounds = clip.bounds
            bounds.origin.y = y
            clip.scroll(to: clip.constrainBoundsRect(bounds).origin)
            scroll.reflectScrolledClipView(clip)
        }

        private func append(_ commits: [Commit]) {
            for commit in commits {
                commitRows[commit.hash] = rows.count
                rows.append(.commit(commit))
            }
        }

        func numberOfRows(in tableView: NSTableView) -> Int { rows.count }
        func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
            switch rows[row] { case .month: 26; case .commit: input?.compact == true ? 32 : 50 }
        }
        func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
            guard input != nil else { return false }
            if case .commit = rows[row] { return true }
            return false
        }
        func tableView(_ tableView: NSTableView, isGroupRow row: Int) -> Bool {
            if case .month = rows[row] { return true }
            return false
        }
        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !updating, let input else { return }
            input.store.selectedHistoryHashes = Set(table.selectedRowIndexes.compactMap { index in
                if rows.indices.contains(index), case .commit(let item) = rows[index] { return item.hash }; return nil
            })
            guard rows.indices.contains(table.selectedRow), case .commit(let commit) = rows[table.selectedRow] else {
                input.store.detailTask?.cancel(); input.store.detailToken = UUID()
                input.store.selectedCommit = nil; input.store.commitDetail = nil; input.store.selectedCommitPath = nil
                input.store.diff = ""; input.store.isLoadingDiff = false
                return
            }
            input.store.selectCommit(commit)
        }
        func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> (any NSPasteboardWriting)? {
            guard let input, !input.store.isBusy, rows.indices.contains(row), case .commit(let commit) = rows[row], let data = try? JSONEncoder().encode(input.store.makeDragToken(.commit(commit))) else { return nil }
            let item = NSPasteboardItem()
            item.setData(data, forType: NSPasteboard.PasteboardType(UTType.picoDrag.identifier))
            return item
        }
        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard let input else { return nil }
            switch rows[row] {
            case .month(_, let title):
                let id = NSUserInterfaceItemIdentifier("month")
                let cell = tableView.makeView(withIdentifier: id, owner: nil) as? NSTableCellView ?? NSTableCellView()
                if cell.textField == nil {
                    let label = NSTextField(labelWithString: "")
                    label.font = .picoRounded(ofSize: 10, weight: .semibold)
                    label.textColor = .secondaryLabelColor
                    label.frame = NSRect(x: 12, y: 5, width: 260, height: 16)
                    label.autoresizingMask = [.width]
                    cell.addSubview(label); cell.textField = label; cell.identifier = id
                }
                cell.textField?.stringValue = title
                return cell
            case .commit(let commit):
                let page = input.presentation.page
                let sync: HistoryCommitSync? = page.incomingHashes.contains(commit.hash) ? .incoming :
                    page.outgoingHashes.contains(commit.hash) ? .outgoing : nil
                let content = HistoryCommitAppearance(commit: commit, graph: input.presentation.graph[commit.hash], graphWidth: CGFloat(input.presentation.graphWidth), compact: input.compact, showGraph: input.showGraph,
                                                      sync: sync)
                let cell = tableView.makeView(withIdentifier: HistoryCommitCell.reuseID, owner: nil) as? HistoryCommitCell ?? HistoryCommitCell()
                cell.configure(content, store: input.store)
                return cell
            }
        }
    }
}

final class HistoryTableView: NSTableView {
    var rowMenu: ((Int) -> NSMenu?)?
    override func menu(for event: NSEvent) -> NSMenu? {
        rowMenu?(row(at: convert(event.locationInWindow, from: nil)))
    }
}

private final class HistoryCommitScrollView: NSScrollView {
    var onLayout: (() -> Void)?
    override func layout() {
        super.layout()
        onLayout?()
    }
}

private enum HistoryCommitSync {
    case incoming, outgoing

    var symbol: String { self == .incoming ? "arrow.down" : "arrow.up" }
    var status: String { self == .incoming ? String(localized: "Pending Pull") : String(localized: "Pending Push") }
}

private struct HistoryCommitAppearance {
    let commit: Commit
    let graph: GraphRow?
    let graphWidth: CGFloat
    let compact: Bool
    let showGraph: Bool
    let sync: HistoryCommitSync?
    var isIncoming: Bool { sync == .incoming }
}

/// Lightweight drawing keeps cached branch changes out of SwiftUI cell layout.
private final class HistoryCommitCell: NSTableCellView {
    static let reuseID = NSUserInterfaceItemIdentifier("commit")
    private var content: HistoryCommitAppearance?
    private let drop = NativePicoDropView(frame: .zero)
    override var isFlipped: Bool { true }
    private let subjectLabel = HistoryCommitCell.label(size: 12.5, weight: .medium)
    private let authorLabel = HistoryCommitCell.label(size: 11)
    private let hashLabel = HistoryCommitCell.label(size: 10.5, monospaced: true)
    private let dateLabel = HistoryCommitCell.label(size: 11, alignment: .right)
    private let badgeLabel = HistoryCommitCell.label(size: 9.5, weight: .semibold)
    private var labels: [NSTextField] { [subjectLabel, authorLabel, hashLabel, dateLabel, badgeLabel] }
    override var backgroundStyle: NSView.BackgroundStyle {
        didSet { updateTextColors(); needsDisplay = true }
    }
    private static func label(size: CGFloat, weight: NSFont.Weight = .regular, monospaced: Bool = false, alignment: NSTextAlignment = .left) -> NSTextField {
        let field = NSTextField(labelWithString: "")
        field.font = monospaced ? .monospacedSystemFont(ofSize: size, weight: weight) : .picoRounded(ofSize: size, weight: weight)
        field.alignment = alignment
        field.lineBreakMode = .byTruncatingTail
        field.maximumNumberOfLines = 1
        field.cell?.usesSingleLineMode = true
        field.setAccessibilityElement(false)
        return field
    }
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        identifier = Self.reuseID
        drop.frame = bounds
        drop.autoresizingMask = [.width, .height]
        // Text fields retain their own display lifecycle when AppKit reuses or
        // partially invalidates a row. Only the graph and avatar are custom drawn.
        for label in labels { addSubview(label) }
        addSubview(drop)
        setAccessibilityElement(true)
    }
    required init?(coder: NSCoder) { nil }
    func configure(_ content: HistoryCommitAppearance, store: RepositoryStore) {
        self.content = content
        subjectLabel.stringValue = content.commit.subject
        authorLabel.stringValue = content.commit.author
        hashLabel.stringValue = " · " + content.commit.shortHash
        dateLabel.stringValue = content.commit.date.picoRelative
        let badge = CommitDecorationBadge(content.commit.decorations)
        badgeLabel.stringValue = badge.inlineLabel
        updateTextColors()
        needsLayout = true
        needsDisplay = true
        let target = PicoDropTarget.commit(content.commit, .squash)
        drop.validate = { [weak store] in store?.canAcceptDrop($0, on: target) == true }
        drop.accept = { [weak store] in store?.acceptDrop($0, on: target, point: $1, height: $2) == true }
        let decorations = content.commit.decorations
        let refs = decorations.joined(separator: ", ")
        let status = content.sync?.status ?? ""
        setAccessibilityLabel([content.commit.subject, status, content.commit.author, content.commit.shortHash, refs].filter { !$0.isEmpty }.joined(separator: ", "))
        let referenceLines = decorations.isEmpty ? [] : ["", String(localized: "References")] + decorations
        toolTip = ([content.commit.subject, status, content.commit.author + " · " + content.commit.date.formatted(date: .complete, time: .shortened)].filter { !$0.isEmpty } + referenceLines).joined(separator: "\n")
    }
    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        needsLayout = true
        needsDisplay = true
    }
    private var emphasized: Bool { backgroundStyle == .emphasized }
    private func updateTextColors() {
        // AppKit supplies the actual row highlight state, including focus changes.
        // A key-window check can disagree with the selection background.
        let secondary: NSColor = emphasized ? .alternateSelectedControlTextColor : .secondaryLabelColor
        subjectLabel.textColor = emphasized || content?.isIncoming == true ? secondary : .labelColor
        for label in [authorLabel, hashLabel, dateLabel] { label.textColor = secondary }
        if let content {
            let badge = CommitDecorationBadge(content.commit.decorations)
            badgeLabel.textColor = emphasized ? .alternateSelectedControlTextColor : badge.isHead ? .white : badgeTint(badge)
        }
    }
    private var textOrigin: CGFloat {
        guard let content else { return 12 }
        var x: CGFloat = 12
        if content.showGraph, let graph = content.graph {
            x = 4 + min(content.graphWidth, CGFloat(max(1, graph.laneCount)) * 13 + 16, 110) + 9
        }
        return x + (content.compact ? 20 : 26) + 9
    }
    private func textWidth(_ label: NSTextField) -> CGFloat {
        // Single-line text cells need their drawing insets in addition to the
        // intrinsic glyph width, otherwise even an exact-fit hash is ellipsized.
        ceil(label.intrinsicContentSize.width) + 4
    }
    override func layout() {
        super.layout()
        guard let content else { return }
        let x = textOrigin
        let top = content.compact ? (bounds.height - 16) / 2 : 7.0
        let pending = syncIndicatorRect(y: top)
        let badge = badgeRect(content.commit.decorations, y: top, before: pending)
        let firstBadge = !badge.isEmpty ? badge : pending
        let reserve = firstBadge.isEmpty ? 0 : bounds.width - firstBadge.minX - 12 + 6
        subjectLabel.frame = NSRect(x: x, y: top, width: max(0, bounds.width - 12 - x - reserve), height: 17)
        badgeLabel.isHidden = badge.isEmpty
        // NSTextField draws from the top of its frame and reserves descender space below the baseline;
        // offset by 2pt so cap-height glyphs align visually with the 15pt capsule and badge icon.
        badgeLabel.frame = NSRect(x: badge.minX + 16, y: badge.minY + 2, width: max(0, badge.width - 19), height: 12)
        for label in [authorLabel, hashLabel, dateLabel] { label.isHidden = content.compact }
        if !content.compact {
            let available = max(0, bounds.width - 12 - x)
            let dateWidth = min(130, textWidth(dateLabel), max(0, available * 0.45))
            dateLabel.frame = NSRect(x: bounds.width - 12 - dateWidth, y: 28, width: dateWidth, height: 15)
            let metadataWidth = max(0, dateLabel.frame.minX - x - 9)
            let hashWidth = min(textWidth(hashLabel), metadataWidth)
            let authorWidth = max(0, min(textWidth(authorLabel), metadataWidth - hashWidth))
            authorLabel.frame = NSRect(x: x, y: 28, width: authorWidth, height: 15)
            hashLabel.frame = NSRect(x: x + authorWidth, y: 28, width: hashWidth, height: 15)
        }
    }
    override func draw(_ dirtyRect: NSRect) {
        guard let content else { return }
        let commit = content.commit, compact = content.compact
        var x: CGFloat = 12
        if content.showGraph, let graph = content.graph {
            let width = min(content.graphWidth, CGFloat(max(1, graph.laneCount)) * 13 + 16, 110)
            drawGraph(graph, in: NSRect(x: 4, y: 2, width: width, height: bounds.height - 4), muted: content.isIncoming)
            x = 4 + width + 9
        }
        let size: CGFloat = compact ? 20 : 26
        let avatar = NSRect(x: x, y: (bounds.height - size) / 2, width: size, height: size)
        let circle = NSBezierPath(ovalIn: avatar)
        if content.isIncoming {
            NSColor.quaternaryLabelColor.setFill()
            circle.fill()
        } else {
            let tint = NSColor(Pico.tint(for: commit.author))
            NSGradient(starting: tint.withAlphaComponent(0.85), ending: tint)?.draw(in: circle, angle: 90)
            NSColor.white.withAlphaComponent(0.18).setStroke(); circle.lineWidth = 0.5; circle.stroke()
        }
        let initialsColor: NSColor = content.isIncoming ? (emphasized ? .alternateSelectedControlTextColor : .secondaryLabelColor) : .white
        drawText(Pico.monogram(commit.author), in: avatar.insetBy(dx: 1, dy: size * 0.23), font: .picoRounded(ofSize: size * 0.38, weight: .semibold), color: initialsColor, alignment: .center)
        let top = compact ? (bounds.height - 16) / 2 : 7.0
        let pending = syncIndicatorRect(y: top)
        drawBadge(commit.decorations, in: badgeRect(commit.decorations, y: top, before: pending))
        if let sync = content.sync, !pending.isEmpty {
            let ink: NSColor = emphasized ? .alternateSelectedControlTextColor : .labelColor
            drawSyncSymbol(sync.symbol, in: pending, color: ink)
        }
    }

    private func drawText(_ text: String, in rect: NSRect, font: NSFont, color: NSColor, alignment: NSTextAlignment = .left) {
        guard rect.width > 0 else { return }
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail; style.alignment = alignment
        (text as NSString).draw(in: rect, withAttributes: [.font: font, .foregroundColor: color, .paragraphStyle: style])
    }

    private func badgeTint(_ badge: CommitDecorationBadge) -> NSColor {
        if badge.isHead { return .controlAccentColor }
        return content?.isIncoming == true ? .secondaryLabelColor : NSColor(badge.isTag ? Pico.warning : Pico.modified)
    }
    private func syncIndicatorRect(y: CGFloat) -> NSRect {
        guard content?.sync != nil else { return .zero }
        return NSRect(x: bounds.width - 28, y: y + 1, width: 16, height: 15)
    }
    private func badgeRect(_ decorations: [String], y: CGFloat, before pending: NSRect) -> NSRect {
        guard !decorations.isEmpty else { return .zero }
        let right = pending.isEmpty ? bounds.width - 12 : pending.minX - 5
        // Leave room for the subject even when the table is narrow or the graph is wide.
        let subjectAllowance: CGFloat = pending.isEmpty ? 106 : 76
        let maxBadgeWidth: CGFloat = decorations.count > 1 ? 165 : 108
        let width = min(maxBadgeWidth, textWidth(badgeLabel) + 22, right - textOrigin - subjectAllowance)
        guard width >= 22 else { return .zero }
        return NSRect(x: right - width, y: y + 1, width: width, height: 15)
    }
    private func drawBadge(_ decorations: [String], in rect: NSRect) {
        guard !rect.isEmpty else { return }
        let badge = CommitDecorationBadge(decorations)
        let tint = badgeTint(badge)
        let selectedText = NSColor.alternateSelectedControlTextColor
        (emphasized ? selectedText.withAlphaComponent(0.2) : badge.isHead ? tint : tint.withAlphaComponent(0.15)).setFill()
        NSBezierPath(roundedRect: rect, xRadius: 7.5, yRadius: 7.5).fill()
        let ink: NSColor = emphasized ? selectedText : badge.isHead ? .white : tint
        drawBadgeSymbol(badge.isTag ? "tag.fill" : badge.isHead ? "smallcircle.filled.circle" : "arrow.triangle.branch", in: rect, color: ink)
    }
    private func drawBadgeSymbol(_ symbol: String, in rect: NSRect, color: NSColor) {
        let configuration = NSImage.SymbolConfiguration(pointSize: 9.5, weight: .semibold, scale: .small)
            .applying(.init(paletteColors: [color]))
        guard let image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(configuration) else { return }
        let size = image.size
        let glyph = NSRect(
            x: round((rect.minX + 8.5 - size.width / 2) * 2) / 2,
            y: round((rect.midY - size.height / 2) * 2) / 2,
            width: size.width,
            height: size.height
        )
        image.draw(in: glyph, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
    }

    private func drawSyncSymbol(_ symbol: String, in rect: NSRect, color: NSColor) {
        let size: CGFloat = 12
        let configuration = NSImage.SymbolConfiguration(pointSize: size, weight: .heavy)
            .applying(.init(paletteColors: [color]))
        let glyph = NSRect(x: rect.midX - size / 2, y: rect.midY - size / 2, width: size, height: size)
        NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(configuration)?
            .draw(in: glyph, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
    }

    private func drawGraph(_ row: GraphRow, in rect: NSRect, muted: Bool) {
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSBezierPath(rect: rect).addClip()
        let mid = rect.midY
        func x(_ lane: Int) -> CGFloat { rect.minX + CGFloat(lane) * 13 + 10 }
        func stroke(_ path: NSBezierPath, color: Int) {
            let tint: NSColor = muted ? .secondaryLabelColor : NSColor(Pico.laneColors[color % Pico.laneColors.count])
            tint.setStroke()
            path.lineWidth = 1.6; path.stroke()
        }
        let node = NSBezierPath(ovalIn: NSRect(x: x(row.lane) - 3.5, y: mid - 3.5, width: 7, height: 7))
        let connections = NSBezierPath(rect: rect)
        connections.append(node)
        connections.windingRule = .evenOdd
        NSGraphicsContext.saveGraphicsState()
        connections.addClip()
        for edge in row.incoming {
            let path = NSBezierPath(); path.move(to: NSPoint(x: x(edge.from), y: rect.minY)); path.line(to: NSPoint(x: x(edge.to), y: mid)); stroke(path, color: edge.color)
        }
        for edge in row.outgoing {
            let path = NSBezierPath(); path.move(to: NSPoint(x: x(edge.from), y: mid))
            path.curve(to: NSPoint(x: x(edge.to), y: rect.maxY), controlPoint1: NSPoint(x: x(edge.from), y: mid + 16), controlPoint2: NSPoint(x: x(edge.to), y: rect.maxY - 16)); stroke(path, color: edge.color)
        }
        NSGraphicsContext.restoreGraphicsState()
        stroke(node, color: row.color)
    }
}
