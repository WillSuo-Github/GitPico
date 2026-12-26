import GitCore
import SwiftUI

struct SidebarWorktreeRow: View {
    let store: RepositoryStore
    let entry: ManagedWorktree
    var isCurrent: Bool { entry.path == store.snapshot?.root.path }
    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: entry.locked != nil ? "lock" : "folder.badge.gearshape")
                .font(.system(size: 12.5, weight: .regular, design: .rounded))
                .foregroundStyle(.secondary)
                .frame(width: 15, height: 16, alignment: .center)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(store.worktreeTitle(entry)).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 0)
                    if entry.isMain { Chip(text: String(localized: "Main"), tint: .secondary) }
                    if isCurrent { Chip(text: String(localized: "Current"), tint: .accentColor) }
                }
                Text(store.worktreePresentation.location(for: entry)).font(.system(size: 10, design: .rounded))
                    .foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
        }
        .padding(.leading, 12).padding(.vertical, 2).contentShape(Rectangle())
        .disabled(entry.prunable != nil)
        .help(entry.path + "\n" + (store.worktreePresentation.branch(for: entry) ?? String(localized: "Detached HEAD")))
    }
}
