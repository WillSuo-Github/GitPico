import AppKit
import SwiftUI

struct RepositoryPickerRow: View {
    let entry: SavedRepository
    let isOpen: Bool
    let isSelected: Bool
    var isEmphasized = true
    var folderState: RepositoryFolderState = .available
    var open: () -> Void
    @Environment(\.controlActiveState) private var activeState

    private var selectedText: Color {
        Color(nsColor: isEmphasized && activeState == .key ? .alternateSelectedControlTextColor : .unemphasizedSelectedTextColor)
    }
    var body: some View {
        HStack(spacing: 12) {
            RepositoryGlyph(name: entry.name, size: 34)
                .opacity(folderState.warning == nil ? 1 : 0.5)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(entry.name).font(.system(size: 13, weight: .semibold, design: .rounded))
                        .foregroundStyle(isSelected ? selectedText : .primary)
                    if entry.favorite {
                        Image(systemName: "star.fill").font(.system(size: 10, design: .rounded))
                            .foregroundStyle(isSelected ? selectedText : .yellow)
                    }
                    RepositoryFolderWarning(state: folderState, isSelected: isSelected, selectedText: selectedText)
                    if isOpen && folderState.canOpen {
                        Text("Open").font(.system(size: 10, weight: .semibold, design: .rounded))
                            .foregroundStyle(isSelected ? selectedText : Color.accentColor)
                            .padding(.horizontal, 7).padding(.vertical, 3)
                            .background(isSelected ? selectedText.opacity(0.18) : Color.accentColor.opacity(0.12), in: Capsule())
                            .overlay(Capsule().strokeBorder(isSelected ? selectedText.opacity(0.35) : .clear, lineWidth: 0.5))
                    }
                }
                Text(Pico.abbreviated(entry.path)).font(.system(size: 11, design: .rounded))
                    .foregroundStyle(isSelected ? selectedText.opacity(0.9) : .secondary)
                    .lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 8)
            if let opened = entry.lastOpened {
                Text(opened.picoRelative).font(.system(size: 11, design: .rounded))
                    .foregroundStyle(isSelected ? selectedText.opacity(0.85) : .secondary)
            }
            if folderState.canOpen {
                Button(action: open) {
                    Image(systemName: "arrow.right.circle.fill").font(.system(size: 18, design: .rounded))
                        .foregroundStyle(isSelected ? selectedText : Color.accentColor)
                        .frame(width: 26, height: 26).contentShape(Rectangle())
                }
                .buttonStyle(.plain).help("Open \(entry.name)").accessibilityLabel("Open \(entry.name)")
            } else if folderState == .checking {
                ProgressView().controlSize(.small).frame(width: 26, height: 26)
            } else {
                Image(systemName: "folder.badge.questionmark").font(.system(size: 18, design: .rounded))
                    .foregroundStyle(isSelected ? selectedText : .secondary)
                    .frame(width: 26, height: 26)
                    .accessibilityLabel(Text(folderState.warning ?? ""))
            }
        }
        .padding(.vertical, 7).padding(.horizontal, 4)
    }
}
