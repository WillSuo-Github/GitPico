import GitCore
import SwiftUI

struct WorktreesView: View {
    @Bindable var store: RepositoryStore
    @State private var listEntered = false
    @State private var detailEntered = false
    var entries: [ManagedWorktree] { store.worktrees.filter { store.search.isEmpty || ($0.path + " " + ($0.branch ?? "")).localizedCaseInsensitiveContains(store.search) } }
    var selected: ManagedWorktree? { entries.first { store.selectedWorktreePaths.contains($0.id) } }
    var body: some View {
        PinnedScrollPane { insets in
            PersistentSplitView(name: "worktrees", width: 340) {
                List(entries, selection: $store.selectedWorktreePaths) { entry in
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: entry.locked != nil ? "lock.fill" : entry.prunable != nil ? "exclamationmark.triangle.fill" : "folder.fill")
                            .font(.system(size: 13, design: .rounded)).foregroundStyle(entry.prunable != nil ? Pico.warning : Color.accentColor)
                            .frame(width: 28, height: 28).background((entry.prunable != nil ? Pico.warning : Color.accentColor).opacity(0.12), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 5) {
                                Text(store.worktreeTitle(entry)).font(.system(size: 12.5, weight: .medium, design: .rounded)).lineLimit(1).truncationMode(.middle)
                                if entry.isMain { Chip(text: String(localized: "Main"), tint: .secondary) }
                                if store.snapshot?.root.path == entry.path { Chip(text: String(localized: "Current"), tint: .accentColor) }
                            }
                            Label(store.worktreePresentation.branch(for: entry) ?? (entry.isBare ? String(localized: "Bare repository") : String(localized: "Detached HEAD")), systemImage: "arrow.triangle.branch").font(.system(size: 11, design: .rounded)).foregroundStyle(.secondary)
                            Text(store.worktreePresentation.location(for: entry)).font(.system(size: 11, design: .rounded)).foregroundStyle(.tertiary).lineLimit(1).truncationMode(.middle).help(entry.path)
                        }
                    }.padding(.vertical, 4).tag(entry.id).contentShape(Rectangle()).contextMenu { if store.selectedWorktreePaths.count > 1 { Button("Manage Selected Worktrees…") { store.relatedAdministration(.worktrees(store.worktrees.filter { store.selectedWorktreePaths.contains($0.id) })) }.disabled(store.isBusy); Divider() }; WorktreeContextActions(store: store, entry: entry) }
                }.listStyle(.plain).pinnedScrollInsets(insets)
                .staggeredEntrance(isShowing: listEntered, index: 0, style: .pane)
                .contextMenu(forSelectionType: String.self) { _ in } primaryAction: { ids in
                    if let entry = entries.first(where: { ids.contains($0.id) }), entry.prunable == nil, !entry.isBare {
                        store.openWorktree(entry)
                    }
                }
                .staggeredEntranceTrigger($listEntered, id: store.repositoryToken)
            } trailing: {
                ScrollView {
                    if let entry = selected {
                        VStack(alignment: .leading, spacing: 16) {
                            HStack(spacing: 12) {
                                Image(systemName: "folder.badge.gearshape").font(.system(size: 20, design: .rounded)).foregroundStyle(.tint).frame(width: 44, height: 44).background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(store.worktreeTitle(entry)).font(.system(size: 17, weight: .semibold, design: .rounded))
                                    Text(store.snapshot?.root.path == entry.path ? "This is the current working tree" : entry.isMain ? "Main working tree" : "Linked worktree").font(.system(size: 12, design: .rounded)).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Menu("Manage") { WorktreeContextActions(store: store, entry: entry) }.fixedSize().controlSize(.small).disabled(store.isBusy)
                                Button("Open") { store.openWorktree(entry) }.buttonStyle(.borderedProminent).controlSize(.small).disabled(store.isBusy || entry.prunable != nil || entry.isBare || store.snapshot?.root.path == entry.path)
                            }
                            .staggeredEntrance(isShowing: detailEntered, index: 0, style: .card)
                            if let reason = entry.prunable { Label("Unavailable: \(reason)", systemImage: "exclamationmark.triangle.fill").foregroundStyle(Pico.warning) }
                            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 8) {
                                MetadataRow(label: "Location", value: entry.path)
                                MetadataRow(label: "Branch", value: store.worktreePresentation.branch(for: entry) ?? String(localized: "Detached HEAD"))
                                MetadataRow(label: "HEAD", value: entry.head ?? String(localized: "Unborn / bare"), monospaced: true)
                                if let lock = entry.locked { MetadataRow(label: "Locked", value: lock.isEmpty ? String(localized: "Locked without a reason") : lock) }
                            }.card()
                            .staggeredEntrance(isShowing: detailEntered, index: 1, style: .card)
                            Label("Worktrees share history and branches but keep a separate index and working directory. Removing a clean linked worktree keeps its branch, repository data and a restorable directory backup.", systemImage: "info.circle").font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                            .staggeredEntrance(isShowing: detailEntered, index: 2, style: .card)
                        }.padding(22).frame(maxWidth: .infinity, alignment: .leading)
                        .staggeredEntranceTrigger($detailEntered, id: entry.id)
                    } else { EmptyPane(title: String(localized: "Select a worktree"), subtitle: String(localized: "Worktrees let you check out several branches side by side."), icon: "folder.badge.gearshape").padding(.top, 60) }
                }.pinnedScrollInsets(insets)
            }
        } top: {
            PaneBar(title: "Worktrees", subtitle: String(localized: "\(store.worktrees.count) checked-out directories sharing this repository"), icon: "folder.badge.gearshape") {
                Menu {
                    Section("Selection") {
                        Button("Manage Selected Worktrees…") { store.relatedAdministration(.worktrees(store.worktrees.filter { store.selectedWorktreePaths.contains($0.id) })) }.disabled(store.isBusy || store.selectedWorktreePaths.isEmpty)
                        Button("Select All") { store.selectedWorktreePaths = Set(entries.map(\.id)) }
                    }
                    Section("Maintenance") {
                        Button("Management Backups…") { store.relatedAdministration(.backups) }
                        Button("Move Main Repository…") { store.infrastructure(.move) }
                        Button("Repair Pointers…") { store.infrastructure(.repair) }
                        Button("Migration / Repair History…") { store.infrastructure(.history) }
                    }.disabled(store.isBusy)
                } label: { Image(systemName: "ellipsis.circle") }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("Selection and maintenance")
                Button { store.manageWorktree(.create(nil)) } label: { Label("Add Worktree", systemImage: "plus") }.buttonStyle(.borderedProminent).controlSize(.small).disabled(store.snapshot?.hasHEAD != true || store.isBusy)
            }
        } bottom: {
            if let error = store.worktreeError { Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(Pico.deletion).font(.caption).frame(maxWidth: .infinity, alignment: .leading).padding(12) }
        }
        .onChange(of: entries.map(\.id), initial: true) { updateSelection() }
    }
    private func updateSelection() {
        store.selectedWorktreePaths.formIntersection(entries.map(\.id))
        if store.selectedWorktreePaths.isEmpty { store.selectedWorktreePaths = Set(entries.prefix(1).map(\.id)) }
    }
}

struct WorktreeContextActions: View {
    var store: RepositoryStore
    let entry: ManagedWorktree
    var body: some View {
        Button("Open Worktree") { store.openWorktree(entry) }.disabled(store.isBusy || entry.prunable != nil || entry.isBare)
        if store.workspace != nil {
            Button(String(localized: "Open Worktree") + " · " + String(localized: "New Tab")) { store.openWorktree(entry, inNewTab: true) }
                .disabled(store.isBusy || entry.prunable != nil || entry.isBare)
        }
        if !entry.isMain {
            Button(entry.locked == nil ? "Lock Worktree…" : "Unlock Worktree…") { store.manageWorktree(entry.locked == nil ? .lock(entry) : .unlock(entry)) }.disabled(store.isBusy)
            Button("Move Worktree…") { store.manageWorktree(.move(entry)) }.disabled(store.isBusy || entry.locked != nil || entry.prunable != nil || store.snapshot?.root.path == entry.path)
            Button("Repair Relocated Worktree…") { store.manageWorktree(.repair(entry)) }.disabled(store.isBusy)
            Divider()
            Button("Force Remove (Back Up First)…", role: .destructive) { store.relatedAdministration(.worktrees([entry]), initialWorktreeOperation: entry.locked == nil ? .forceRemove : .forceUnlockRemove) }.disabled(store.isBusy || store.snapshot?.root.path == entry.path)
            Button("Remove Worktree…", role: .destructive) { store.manageWorktree(.remove(entry)) }.disabled(store.isBusy || entry.locked != nil || store.snapshot?.root.path == entry.path)
        }
    }
}

struct SubmodulesView: View {
    @Bindable var store: RepositoryStore
    @State private var selection: Set<String> = []
    @State private var listEntered = false
    @State private var detailEntered = false
    var entries: [ManagedSubmodule] { store.submodules.filter { store.search.isEmpty || ($0.path + " " + $0.name + " " + $0.url).localizedCaseInsensitiveContains(store.search) } }
    var selected: ManagedSubmodule? { entries.first { selection.contains($0.id) } }
    func needsAttention(_ entry: ManagedSubmodule) -> Bool { entry.dirty || entry.diagnostic != nil || entry.conflicted || !entry.initialized }
    var body: some View {
        PinnedScrollPane { insets in
            PersistentSplitView(name: "submodules", width: 340) {
                List(entries, selection: $selection) { entry in
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: "shippingbox.fill").font(.system(size: 13, design: .rounded)).foregroundStyle(needsAttention(entry) ? Pico.warning : Color.accentColor)
                            .frame(width: 28, height: 28).background((needsAttention(entry) ? Pico.warning : Color.accentColor).opacity(0.12), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                        VStack(alignment: .leading, spacing: 3) {
                            Text(entry.path).font(.system(size: 12.5, weight: .medium, design: .rounded)).lineLimit(1).truncationMode(.middle)
                            Text(entry.status).font(.system(size: 11, weight: .medium, design: .rounded)).foregroundStyle(needsAttention(entry) ? Pico.warning : Pico.addition)
                            Text(entry.url).font(.system(size: 11, design: .rounded)).foregroundStyle(.tertiary).lineLimit(1).truncationMode(.middle)
                        }
                    }.padding(.vertical, 4).tag(entry.id).contentShape(Rectangle()).onTapGesture(count: 2) { if entry.initialized { store.openSubmodule(entry) } else { store.manageSubmodule(.manage(entry, .initialize)) } }.contextMenu { if selection.count > 1 { Button("Manage Selected Submodules…") { store.relatedAdministration(.submodules(store.submodules.filter { selection.contains($0.id) })) }.disabled(store.isBusy); Divider() }; SubmoduleContextActions(store: store, entry: entry) }
                }.listStyle(.plain).pinnedScrollInsets(insets)
                .staggeredEntrance(isShowing: listEntered, index: 0, style: .pane)
                .staggeredEntranceTrigger($listEntered, id: store.repositoryToken)
            } trailing: {
                ScrollView {
                    if let entry = selected {
                        VStack(alignment: .leading, spacing: 16) {
                            HStack(spacing: 12) {
                                Image(systemName: "shippingbox").font(.system(size: 20, design: .rounded)).foregroundStyle(.tint).frame(width: 44, height: 44).background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(entry.path).font(.system(size: 17, weight: .semibold, design: .rounded)).lineLimit(1).truncationMode(.middle)
                                    Text(entry.status).font(.system(size: 12, weight: .medium, design: .rounded)).foregroundStyle(needsAttention(entry) ? Pico.warning : Pico.addition)
                                }
                                Spacer()
                                Menu("Manage") { SubmoduleContextActions(store: store, entry: entry) }.fixedSize().controlSize(.small).disabled(store.isBusy)
                                Button(entry.initialized ? "Open" : "Initialize…") { if entry.initialized { store.openSubmodule(entry) } else { store.manageSubmodule(.manage(entry, .initialize)) } }.buttonStyle(.borderedProminent).controlSize(.small).disabled(store.isBusy)
                            }
                            .staggeredEntrance(isShowing: detailEntered, index: 0, style: .card)
                            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 8) {
                                MetadataRow(label: "Name", value: entry.name)
                                MetadataRow(label: "URL", value: entry.url)
                                if let url = entry.configuredURL, url != entry.url { MetadataRow(label: "Local URL", value: url) }
                                MetadataRow(label: "Recorded", value: entry.recordedHash ?? String(localized: "No stage-zero gitlink"), monospaced: true)
                                MetadataRow(label: "Checked out", value: entry.head ?? String(localized: "Not initialized"), monospaced: true)
                                if let branch = entry.branch { MetadataRow(label: "Tracking", value: branch) }
                                if let directory = entry.gitDirectory { MetadataRow(label: "Git storage", value: directory) }
                            }.card()
                            .staggeredEntrance(isShowing: detailEntered, index: 1, style: .card)
                            Label("Updates check out the revision recorded by the parent. After choosing another revision, stage the submodule in the parent's Working Copy to record its gitlink. No parent commit is created automatically.", systemImage: "info.circle").font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                            .staggeredEntrance(isShowing: detailEntered, index: 2, style: .card)
                        }.padding(22).frame(maxWidth: .infinity, alignment: .leading)
                        .staggeredEntranceTrigger($detailEntered, id: entry.id)
                    } else { EmptyPane(title: store.submodules.isEmpty ? String(localized: "No submodules") : String(localized: "Select a submodule"), subtitle: String(localized: "Submodules embed another Git repository at a pinned revision."), icon: "shippingbox").padding(.top, 60) }
                }.pinnedScrollInsets(insets)
            }
        } top: {
            PaneBar(title: "Submodules", subtitle: store.submodules.isEmpty ? String(localized: "No nested repositories") : String(localized: "\(store.submodules.count) nested repositories"), icon: "shippingbox") {
                Menu {
                    Button("Manage Selected Submodules…") { store.relatedAdministration(.submodules(store.submodules.filter { selection.contains($0.id) })) }.disabled(store.isBusy || selection.isEmpty)
                    Button("Select All") { selection = Set(entries.map(\.id)) }
                    Divider()
                    Button("Management Backups…") { store.relatedAdministration(.backups) }.disabled(store.isBusy)
                } label: { Image(systemName: "ellipsis.circle") }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("Selection and maintenance")
                Button { store.manageSubmodule(.add) } label: { Label("Add Submodule", systemImage: "plus") }.buttonStyle(.borderedProminent).controlSize(.small).disabled(store.isBusy)
            }
        } bottom: {
            if let error = store.submoduleError { Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(Pico.deletion).font(.caption).frame(maxWidth: .infinity, alignment: .leading).padding(12) }
        }.onChange(of: entries.map(\.id), initial: true) { selection.formIntersection(entries.map(\.id)); if selection.isEmpty { selection = Set(entries.prefix(1).map(\.id)) } }
    }
}
struct SubmoduleContextActions: View {
    var store: RepositoryStore
    let entry: ManagedSubmodule
    var body: some View {
        Button("Open Submodule") { store.openSubmodule(entry) }.disabled(store.isBusy || !entry.initialized || entry.diagnostic != nil)
        ForEach(SubmoduleOperation.allCases.filter { $0 != .remove && $0 != .deinitialize }, id: \.self) { operation in
            Button(operation.actionTitle) { store.manageSubmodule(.manage(entry, operation)) }.disabled(store.isBusy || ((operation == .fetch || operation == .checkout) && !entry.initialized))
        }
        Divider()
        Button("Deinitialize…") { store.manageSubmodule(.manage(entry, .deinitialize)) }.disabled(store.isBusy || !entry.initialized)
        Button("Remove Submodule…", role: .destructive) { store.manageSubmodule(.manage(entry, .remove)) }.disabled(store.isBusy)
    }
}

@ViewBuilder func relatedField(_ title: LocalizedStringResource, _ value: String) -> some View {
    VStack(alignment: .leading, spacing: 4) { Text(title).font(.caption).foregroundStyle(.secondary); Text(value).textSelection(.enabled).lineLimit(4).truncationMode(.middle) }
}
