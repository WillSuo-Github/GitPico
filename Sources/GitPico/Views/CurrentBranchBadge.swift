import GitCore
import SwiftUI

struct BranchSyncStatus: Equatable {
    let upstream: String
    let ahead: Int
    let behind: Int
    var unavailable = false

    static func current(_ reference: Reference, snapshot: RepositorySnapshot?) -> Self? {
        guard reference.isCurrent, reference.isLocal, let snapshot,
              snapshot.head.branch == reference.fullName,
              let current = snapshot.references.first(where: { $0.isCurrent && $0.fullName == reference.fullName }) else { return nil }
        return Self(upstream: current.upstream, ahead: snapshot.ahead, behind: snapshot.behind, unavailable: snapshot.unresolvedUpstream != nil)
    }

    var text: String {
        if unavailable { return "HEAD | ?" }
        var counts: [String] = []
        if !upstream.isEmpty {
            if ahead > 0 { counts.append("↑\(ahead)") }
            if behind > 0 { counts.append("↓\(behind)") }
        }
        return counts.isEmpty ? "HEAD" : "HEAD | " + counts.joined(separator: " ")
    }

    var help: String {
        if unavailable { return String(localized: "Current branch · \(upstream)\nUpstream unavailable locally. Fetch or select another tracking branch; divergence is unknown.") }
        guard !upstream.isEmpty else { return String(localized: "Current branch. No upstream configured; set a tracking branch to show outgoing and incoming commit counts.") }
        return String(localized: "Current branch · \(upstream)\n\(ahead) outgoing commits · \(behind) incoming commits\nCompared with local upstream refs. Fetch to refresh remote state.")
    }
}

struct CurrentBranchBadge: View {
    let status: BranchSyncStatus
    var isSelected = false
    /// When set, renders a dashed container indicator for a collapsed branch folder or section holding HEAD.
    var containedBranchName: String? = nil
    @Environment(\.self) private var environment
    @Environment(\.colorScheme) private var colorScheme
    private var helpText: String {
        guard let containedBranchName else { return status.help }
        return "\(containedBranchName)\n\(status.help)"
    }
    var body: some View {
        let highlighted = isSelected || environment.backgroundProminence == .increased
        if containedBranchName != nil {
            let tint = Color.accentColor
            let foreground: Color = highlighted ? .primary : tint
            let border: Color = highlighted ? .primary.opacity(0.8) : tint.opacity(colorScheme == .dark ? 0.85 : 0.78)
            let fill: Color = highlighted ? .primary.opacity(0.12) : tint.opacity(colorScheme == .dark ? 0.14 : 0.08)
            Text(status.text)
                .font(.system(size: 9, design: .rounded)).bold().monospacedDigit().fixedSize()
                .textCase(nil)
                .foregroundStyle(foreground)
                .padding(.horizontal, 6).padding(.vertical, 2.5)
                .background(fill, in: Capsule())
                .overlay {
                    Capsule().strokeBorder(
                        border,
                        style: StrokeStyle(lineWidth: 1, lineCap: .round, dash: [3, 2.5])
                    )
                }
                .help(helpText)
                .accessibilityLabel(helpText)
        } else {
            let accent = Color.accentColor.resolve(in: environment)
            let luminance = 0.2126 * accent.linearRed + 0.7152 * accent.linearGreen + 0.0722 * accent.linearBlue
            // Choose the higher-contrast black or white ink for the resolved accent.
            let ink: Color = luminance > 0.179 ? .black : .white
            Text(status.text)
                .font(.system(size: 9, design: .rounded)).bold().monospacedDigit().fixedSize()
                .textCase(nil)
                .foregroundStyle(ink)
                .padding(.horizontal, 6).padding(.vertical, 3)
                .background(Color.accentColor, in: Capsule())
                .overlay { Capsule().strokeBorder(highlighted ? ink : .clear, lineWidth: 1.5) }
                .help(helpText)
                .accessibilityLabel(helpText)
        }
    }
}
