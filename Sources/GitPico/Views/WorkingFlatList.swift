import AppKit
import GitCore
import SwiftUI
import UniformTypeIdentifiers

struct WorkingFlatList: NSViewRepresentable {
    let store: RepositoryStore
    let files: [WorkingFileEntry]
    let selection: Set<String>
    let insets: EdgeInsets

    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> NSScrollView { context.coordinator.makeView() }
    func updateNSView(_ view: NSScrollView, context: Context) {
        context.coordinator.update(self, scroll: view, direction: context.environment.layoutDirection)
    }

    @MainActor final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        private let table = WorkingFlatTableView()
        private var input: WorkingFlatList?
        private var rowsByPath: [String: Int] = [:]
        private var direction: LayoutDirection = .leftToRight
        private var applyingUpdate = false

        func makeView() -> NSScrollView {
            let scroll = NSScrollView()
            scroll.automaticallyAdjustsContentInsets = false
            scroll.hasVerticalScroller = true
            scroll.autohidesScrollers = true
            scroll.drawsBackground = false
            table.addTableColumn(NSTableColumn(identifier: NSUserInterfaceItemIdentifier("working-files")))
            table.headerView = nil
            table.style = .plain
            table.backgroundColor = .clear
            table.rowHeight = 28
            table.intercellSpacing = .zero
            table.usesAutomaticRowHeights = false
            table.gridStyleMask = .solidHorizontalGridLineMask
            table.gridColor = .separatorColor
            table.allowsEmptySelection = true
            table.allowsMultipleSelection = true
            table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
            table.autoresizingMask = [.width]
            table.dataSource = self
            table.delegate = self
            table.setAccessibilityLabel(String(localized: "Changes"))
            table.setDraggingSourceOperationMask(.copy, forLocal: true)
            table.setDraggingSourceOperationMask([], forLocal: false)
            table.rowMenu = { [weak self] in self?.menu(for: $0) }
            scroll.documentView = table
            return scroll
        }

        func update(_ value: WorkingFlatList, scroll: NSScrollView, direction: LayoutDirection) {
            let old = input
            input = value
            let rowsChanged = old?.store !== value.store || old?.files != value.files
            let directionChanged = direction != self.direction
            self.direction = direction
            let insetsChanged = old?.insets != value.insets
            let clip = scroll.contentView
            let topOffset = clip.bounds.minY + clip.contentInsets.top
            applyingUpdate = true
            defer { applyingUpdate = false }

            if insetsChanged {
                let insets = NSEdgeInsets(top: value.insets.top, left: 0, bottom: value.insets.bottom, right: 0)
                scroll.contentInsets = insets
                scroll.scrollerInsets = insets
            }
            if rowsChanged {
                rowsByPath = Dictionary(value.files.enumerated().map { ($0.element.path, $0.offset) }, uniquingKeysWith: { first, _ in first })
            }
            if rowsChanged || directionChanged {
                table.reloadData()
                table.tile()
            }
            if rowsChanged || old?.selection != value.selection {
                let indexes = IndexSet(value.selection.compactMap { rowsByPath[$0] })
                if indexes != table.selectedRowIndexes { table.selectRowIndexes(indexes, byExtendingSelection: false) }
            }
            if old != nil && (rowsChanged || insetsChanged) {
                var bounds = clip.bounds
                bounds.origin.y = topOffset - clip.contentInsets.top
                let origin = clip.constrainBoundsRect(bounds).origin
                if origin != clip.bounds.origin {
                    clip.scroll(to: origin)
                    scroll.reflectScrolledClipView(clip)
                }
            }
            updateRealizedSelection()
        }

        func numberOfRows(in tableView: NSTableView) -> Int { input?.files.count ?? 0 }

        func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
            guard let input, input.files.indices.contains(row) else { return nil }
            let cell = tableView.makeView(withIdentifier: WorkingFlatFileCell.reuseID, owner: nil) as? WorkingFlatFileCell ?? WorkingFlatFileCell()
            cell.configure(file: input.files[row], store: input.store, direction: direction, selected: table.selectedRowIndexes.contains(row))
            return cell
        }

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !applyingUpdate, let input else { return }
            let paths = Set(table.selectedRowIndexes.compactMap { input.files.indices.contains($0) ? input.files[$0].path : nil })
            input.store.setWorkingSelection(paths, keepingActiveFile: true)
        }

        private func updateRealizedSelection() {
            let selected = table.selectedRowIndexes
            table.enumerateAvailableRowViews { _, row in
                guard row >= 0 else { return }
                let cell = self.table.view(atColumn: 0, row: row, makeIfNecessary: false) as? WorkingFlatFileCell
                cell?.setSelected(selected.contains(row))
            }
        }

        private func menu(for row: Int) -> NSMenu? {
            guard let input, input.files.indices.contains(row) else { return nil }
            let file = input.files[row]
            if let change = file.change {
                let targets = WorkingSelectionActions(targets: input.store.workingTargets(file.path))
                return NSHostingMenu(rootView: WorkingFileRow(store: input.store, file: change, showsParentFolder: true,
                                                             isSelected: table.selectedRowIndexes.contains(row), targetActions: targets).menuItems)
            }
            return NSHostingMenu(rootView: BrowserFileRow(store: input.store, file: file).menuItems)
        }

        func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> (any NSPasteboardWriting)? {
            guard let input, input.files.indices.contains(row), input.files[row].change != nil else { return nil }
            // The drop handler consumes one working-files token for the whole selection.
            if table.selectedRowIndexes.contains(row),
               table.selectedRowIndexes.first(where: { input.files.indices.contains($0) && input.files[$0].change != nil }) != row { return nil }
            let paths = input.store.workingTargets(input.files[row].path).map(\.path).sorted()
            guard !paths.isEmpty, let data = try? JSONEncoder().encode(input.store.makeDragToken(.workingFiles(paths))) else { return nil }
            let item = NSPasteboardItem()
            item.setData(data, forType: NSPasteboard.PasteboardType(UTType.picoDrag.identifier))
            return item
        }
    }
}

private final class WorkingFlatTableView: NSTableView {
    var rowMenu: ((Int) -> NSMenu?)?

    override func menu(for event: NSEvent) -> NSMenu? {
        rowMenu?(row(at: convert(event.locationInWindow, from: nil)))
    }

    override func keyDown(with event: NSEvent) {
        if event.modifierFlags.intersection([.command, .shift, .option, .control]) == .command,
           event.charactersIgnoringModifiers?.lowercased() == "a" {
            selectAll(nil)
        } else {
            super.keyDown(with: event)
        }
    }

    override func selectAll(_ sender: Any?) {
        // Update only the selection. In particular, do not reveal either end of the range.
        guard numberOfSelectedRows != numberOfRows else { return }
        selectRowIndexes(IndexSet(integersIn: 0..<numberOfRows), byExtendingSelection: false)
    }
}

@MainActor @Observable private final class WorkingFlatRowSelection {
    var selected = false
}

private struct WorkingFlatRowContent: View {
    let file: WorkingFileEntry
    let store: RepositoryStore
    let selection: WorkingFlatRowSelection
    let direction: LayoutDirection

    var body: some View {
        Group {
            if let change = file.change {
                WorkingFileRow(store: store, file: change, showsParentFolder: true, isSelected: selection.selected,
                               targetActions: WorkingSelectionActions(targets: []), usesContextMenu: false)
            } else {
                BrowserFileRow(store: store, file: file, usesContextMenu: false)
            }
        }
        .padding(.horizontal, 8)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .environment(\.layoutDirection, direction)
    }
}

private final class WorkingFlatFileCell: NSTableCellView {
    static let reuseID = NSUserInterfaceItemIdentifier("working-file")
    private let selection = WorkingFlatRowSelection()
    private var host: NSHostingView<WorkingFlatRowContent>?

    func configure(file: WorkingFileEntry, store: RepositoryStore, direction: LayoutDirection, selected: Bool) {
        identifier = Self.reuseID
        setSelected(selected)
        let content = WorkingFlatRowContent(file: file, store: store, selection: selection, direction: direction)
        if let host { host.rootView = content }
        else {
            let host = NSHostingView(rootView: content)
            host.frame = bounds
            host.autoresizingMask = [.width, .height]
            addSubview(host)
            self.host = host
        }
    }

    func setSelected(_ selected: Bool) {
        if selection.selected != selected { selection.selected = selected }
    }
}
