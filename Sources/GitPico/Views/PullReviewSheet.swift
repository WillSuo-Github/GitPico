import GitCore
import SwiftUI

struct PullReviewRequest: Identifiable {
    let id = UUID()
    let head: HeadPosition
    let upstream: String
    var pushAfter = false
}

struct PullReviewSheet: View {
    let store: RepositoryStore
    let request: PullReviewRequest
    @State private var policy = AppPreferences.shared.pullPolicy
    @State private var remember = false
    @State private var hoveringUpstream = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme

    private var branch: String { store.snapshot?.branch ?? String(localized: "current branch") }
    private var savedPolicy: PullPolicy { AppPreferences.shared.pullPolicy }
    private var upstreamResolved: Bool { store.snapshot?.unresolvedUpstream == nil && !request.upstream.isEmpty }
    private var behind: Int { store.snapshot?.behind ?? 0 }
    private var ahead: Int { store.snapshot?.ahead ?? 0 }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            strategyGrid
            detailSection
            footer
        }
        .padding(.horizontal, 22)
        .padding(.top, 20)
        .padding(.bottom, 18)
        .frame(width: 420)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(request.pushAfter ? "Synchronize Changes" : "Pull Changes")
                    .font(.system(size: 16, weight: .semibold, design: .rounded))
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 8)
                if upstreamResolved {
                    HStack(spacing: 6) {
                        divergenceCounter(count: behind, icon: "arrow.down", help: String(localized: "Incoming commits known locally"))
                        divergenceCounter(count: ahead, icon: "arrow.up", help: String(localized: "Outgoing commits"))
                    }
                    .help("Counts reflect local refs. Fetch may reveal newer remote commits.")
                }
            }
            routeStrip
        }
    }

    /// Upstream → local branch strip; clicking the upstream chip opens Tracking Branch.
    @ViewBuilder private var routeStrip: some View {
        if request.upstream.isEmpty {
            callout("exclamationmark.triangle.fill", String(localized: "No tracking branch"), String(localized: "Choose a tracking branch before pulling."), tint: Pico.warning) {
                Button("Tracking Branch…") {
                    store.trackingAfterPull = true
                    dismiss()
                }
                .controlSize(.small)
            }
        } else {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 7) {
                    Button {
                        store.trackingAfterPull = true
                        dismiss()
                    } label: {
                        HStack(spacing: 4.5) {
                            Image(systemName: "cloud")
                                .font(.system(size: 11, weight: .medium, design: .rounded))
                                .foregroundStyle(.secondary)
                            Text(request.upstream)
                                .font(.system(size: 12, weight: .medium, design: .rounded))
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Image(systemName: "chevron.down")
                                .font(.system(size: 8.5, weight: .semibold, design: .rounded))
                                .foregroundStyle(.tertiary)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(upstreamChipBackground, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                        .strokeBorderOverlay(RoundedRectangle(cornerRadius: 7, style: .continuous), Color.primary.opacity(hoveringUpstream ? 0.18 : 0.10), lineWidth: 0.5)
                        .shadow(color: .black.opacity(colorScheme == .dark ? 0.16 : 0.04), radius: 1, y: 0.5)
                    }
                    .buttonStyle(.plain)
                    .onHover { hoveringUpstream = $0 }
                    .help("Tracking Branch…")
                    .accessibilityLabel("Tracking Branch…")
                    .accessibilityValue(request.upstream)

                    Image(systemName: request.pushAfter ? "arrow.left.arrow.right" : "arrow.forward")
                        .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                        .foregroundStyle(.tertiary)

                    HStack(spacing: 4.5) {
                        Image(systemName: "arrow.triangle.branch")
                            .font(.system(size: 11, weight: .medium, design: .rounded))
                            .foregroundStyle(.secondary)
                        Text(branch)
                            .font(.system(size: 12, weight: .semibold, design: .rounded))
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .help(branch)

                    Spacer(minLength: 4)

                    if !upstreamResolved {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 12, design: .rounded))
                            .foregroundStyle(Pico.warning)
                    }
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 7)
                .background(Color.primary.opacity(colorScheme == .dark ? 0.055 : 0.032), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                .strokeBorderOverlay(RoundedRectangle(cornerRadius: 11, style: .continuous), Color.primary.opacity(colorScheme == .dark ? 0.12 : 0.08), lineWidth: 0.5)

                if !upstreamResolved {
                    Text("The upstream is not available locally. Pull will fetch it; if it was deleted, update the tracking branch.")
                        .font(.system(size: 11, design: .rounded))
                        .foregroundStyle(Pico.warning)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private var upstreamChipBackground: Color {
        if colorScheme == .dark {
            return Color.white.opacity(hoveringUpstream ? 0.13 : 0.09)
        }
        return Color.white.opacity(hoveringUpstream ? 1.0 : 0.90)
    }

    @ViewBuilder private func divergenceCounter(count: Int, icon: String, help: String) -> some View {
        let active = count > 0
        HStack(spacing: 2.5) {
            Image(systemName: icon)
                .font(.system(size: 9.5, weight: .semibold, design: .rounded))
            Text("\(count)")
                .font(.system(size: 11, weight: .medium, design: .rounded))
                .monospacedDigit()
        }
        .foregroundStyle(active ? AnyShapeStyle(.tint) : AnyShapeStyle(.tertiary))
        .padding(.horizontal, active ? 6 : 2)
        .padding(.vertical, active ? 2 : 0)
        .background {
            if active {
                Capsule().fill(Color.accentColor.opacity(0.12))
            }
        }
        .help(help)
    }

    private var strategyGrid: some View {
        HStack(alignment: .top, spacing: 10) {
            ForEach(PullPolicy.allCases, id: \.self) { option in
                PullStrategyCard(
                    option: option,
                    selected: option == policy,
                    isDefault: option == savedPolicy
                ) {
                    policy = option
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var detailSection: some View {
        VStack(alignment: .leading, spacing: 7) {
            if policy == .rebase {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 11, design: .rounded))
                        .foregroundStyle(Pico.warning)
                    Text("Do not rebase commits others already depend on.")
                        .font(.system(size: 11.5, design: .rounded))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                Text(PullPolicy.merge.explanation)
                    .font(.system(size: 11.5, design: .rounded))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if request.pushAfter {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: "arrow.up.circle")
                        .font(.system(size: 11, design: .rounded))
                        .foregroundStyle(.tertiary)
                    Text("After a successful Pull, push the current branch to its configured upstream.")
                        .font(.system(size: 11, design: .rounded))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if policy != savedPolicy {
                Toggle("Make “\(policy.title)” the default Pull strategy", isOn: $remember)
                    .toggleStyle(.checkbox)
                    .controlSize(.small)
                    .font(.system(size: 11.5, design: .rounded))
                    .padding(.top, 2)
            }
        }
        .padding(.horizontal, 2)
        .animation(.easeOut(duration: 0.15), value: policy)
    }

    private func callout<Trailing: View>(_ icon: String, _ title: String, _ message: String, tint: Color, @ViewBuilder trailing: () -> Trailing) -> some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 13, weight: .semibold, design: .rounded))
                .foregroundStyle(tint)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 12, weight: .semibold, design: .rounded))
                Text(message).font(.system(size: 11, design: .rounded)).foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            trailing()
        }
        .padding(11)
        .background(tint.opacity(0.08), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        .strokeBorderOverlay(RoundedRectangle(cornerRadius: 11, style: .continuous), tint.opacity(0.28), lineWidth: 0.5)
    }

    private var footer: some View {
        HStack(spacing: 8) {
            Spacer()
            Button("Cancel") { dismiss() }
                .keyboardShortcut(.cancelAction)
            Button(request.pushAfter ? "Synchronize" : "Pull") {
                if remember && policy != savedPolicy { AppPreferences.shared.pullPolicy = policy }
                store.runPull(request, policy: policy)
                dismiss()
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
            .disabled(request.upstream.isEmpty || !store.canRemoteIntegrate)
        }
        .padding(.top, 2)
    }
}

private struct PullStrategyCard: View {
    let option: PullPolicy
    let selected: Bool
    let isDefault: Bool
    let action: () -> Void

    @State private var hovering = false
    @Environment(\.colorScheme) private var colorScheme

    private var summary: LocalizedStringResource {
        switch option {
        case .merge: "Keep local commit hashes"
        case .rebase: "Replay commits linearly"
        }
    }

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 8) {
                PullStrategyDiagram(option: option, selected: selected)
                    .frame(height: 38)
                    .frame(maxWidth: .infinity)
                    .background(diagramBackground, in: RoundedRectangle(cornerRadius: 8, style: .continuous))

                VStack(alignment: .leading, spacing: 3) {
                    HStack(alignment: .center, spacing: 5) {
                        Text(option.title)
                            .font(.system(size: 13, weight: .semibold, design: .rounded))
                            .foregroundStyle(.primary)
                        Spacer(minLength: 2)
                        if isDefault {
                            Text("Default")
                                .font(.system(size: 9.5, weight: .medium, design: .rounded))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(Color.primary.opacity(colorScheme == .dark ? 0.11 : 0.065), in: Capsule())
                        }
                    }
                    Text(summary)
                        .font(.system(size: 11, design: .rounded))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(11)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(cardBackground, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
            .strokeBorderOverlay(
                RoundedRectangle(cornerRadius: 13, style: .continuous),
                selected ? Color.accentColor : Color.primary.opacity(colorScheme == .dark ? 0.10 : 0.07),
                lineWidth: selected ? 1.5 : 0.5
            )
            .shadow(color: selected ? Color.accentColor.opacity(colorScheme == .dark ? 0.22 : 0.13) : .clear, radius: 4, y: 1)
            .shadow(color: selected ? .black.opacity(colorScheme == .dark ? 0.26 : 0.05) : .clear, radius: 5, y: 2)
            .contentShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityAddTraits(selected ? [.isSelected] : [])
        .animation(.easeOut(duration: 0.14), value: selected)
    }

    private var diagramBackground: Color {
        if selected {
            return Color.accentColor.opacity(colorScheme == .dark ? 0.16 : 0.065)
        }
        return Color.primary.opacity(colorScheme == .dark ? 0.055 : 0.03)
    }

    private var cardBackground: Color {
        if selected {
            return colorScheme == .dark ? Color.white.opacity(0.08) : Color.white
        }
        if hovering {
            return Color.primary.opacity(colorScheme == .dark ? 0.075 : 0.052)
        }
        return Color.primary.opacity(colorScheme == .dark ? 0.042 : 0.030)
    }
}

/// Miniature commit-graph glyph illustrating Merge vs Rebase topology.
private struct PullStrategyDiagram: View {
    let option: PullPolicy
    let selected: Bool
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Canvas { context, size in
            let w: CGFloat = 88
            let h: CGFloat = 26
            let ox = (size.width - w) / 2
            let oy = (size.height - h) / 2
            func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: ox + x, y: oy + y) }

            let baseStroke = colorScheme == .dark ? Color.white.opacity(0.32) : Color.black.opacity(0.24)
            let baseNode = colorScheme == .dark ? Color.white.opacity(0.46) : Color.black.opacity(0.30)
            let accent = selected ? Color.accentColor : (colorScheme == .dark ? Color.white.opacity(0.55) : Color.black.opacity(0.42))
            let ring = selected ? (colorScheme == .dark ? Color(white: 0.18) : Color.white) : (colorScheme == .dark ? Color(white: 0.16) : Color(white: 0.94))

            func drawDot(_ center: CGPoint, radius: CGFloat, fill: Color, halo: Bool = false) {
                if halo {
                    let outer = CGRect(x: center.x - radius - 1.3, y: center.y - radius - 1.3, width: (radius + 1.3) * 2, height: (radius + 1.3) * 2)
                    context.fill(Path(ellipseIn: outer), with: .color(ring))
                }
                let rect = CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
                context.fill(Path(ellipseIn: rect), with: .color(fill))
            }

            switch option {
            case .merge:
                var mainLine = Path()
                mainLine.move(to: pt(12, 19))
                mainLine.addLine(to: pt(74, 19))
                context.stroke(mainLine, with: .color(baseStroke), style: StrokeStyle(lineWidth: 1.6, lineCap: .round))

                var branchArc = Path()
                branchArc.move(to: pt(30, 19))
                branchArc.addCurve(to: pt(46, 7), control1: pt(37, 19), control2: pt(39, 7))
                branchArc.addLine(to: pt(56, 7))
                branchArc.addCurve(to: pt(74, 19), control1: pt(64, 7), control2: pt(66, 19))
                context.stroke(branchArc, with: .color(accent), style: StrokeStyle(lineWidth: 1.65, lineCap: .round))

                drawDot(pt(12, 19), radius: 2.8, fill: baseNode)
                drawDot(pt(30, 19), radius: 2.8, fill: baseNode)
                drawDot(pt(51, 7), radius: 2.9, fill: accent)
                drawDot(pt(74, 19), radius: 3.3, fill: accent, halo: true)

            case .rebase:
                var baseLine = Path()
                baseLine.move(to: pt(14, 13))
                baseLine.addLine(to: pt(34, 13))
                context.stroke(baseLine, with: .color(baseStroke), style: StrokeStyle(lineWidth: 1.6, lineCap: .round))

                var replayLine = Path()
                replayLine.move(to: pt(34, 13))
                replayLine.addLine(to: pt(74, 13))
                context.stroke(replayLine, with: .color(accent), style: StrokeStyle(lineWidth: 1.75, lineCap: .round))

                drawDot(pt(14, 13), radius: 2.8, fill: baseNode)
                drawDot(pt(34, 13), radius: 2.8, fill: baseNode)
                drawDot(pt(54, 13), radius: 2.9, fill: accent)
                drawDot(pt(74, 13), radius: 3.3, fill: accent, halo: true)
            }
        }
        .accessibilityHidden(true)
    }
}

extension RepositoryStore {
    func runPull(_ request: PullReviewRequest, policy: PullPolicy) {
        guard canRemoteIntegrate else { return }
        protectedPerform(request.pushAfter ? "Synchronizing…" : "Pull (\(policy.title))…", refresh: .workingTree, feedback: request.pushAfter ? .synchronize : .pull) { [preferences = workspace?.preferences] repository in
            try await repository.pull(policy: policy, expectedHead: request.head, expectedUpstream: request.upstream)
            if request.pushAfter, try await repository.push() { await preferences?.recordSuccessfulPush() }
        }
    }
    func finishPullReview() {
        if trackingAfterPull { trackingAfterPull = false; reviewTrackingBranch() }
        else { presentPendingAutomaticStash() }
    }
    func reviewTrackingBranch() {
        guard let current = snapshot?.references.first(where: { $0.isCurrent && $0.isLocal }) else { return }
        managementRequest = ManagementRequest(action: .upstream(current))
    }
}

struct UpstreamRecoveryBanner: View {
    let store: RepositoryStore
    var body: some View {
        if let missing = store.snapshot?.unresolvedUpstream {
            NoticeBanner(icon: "exclamationmark.triangle.fill", title: "Upstream unavailable", message: String(localized: "\(missing) is missing locally. Fetch it or select another tracking branch.")) {
                Button("Fetch…") { store.reviewFetch() }.disabled(!store.canFetch)
                Button("Tracking Branch…") { store.reviewTrackingBranch() }.disabled(!store.canUseRepository)
            }
        }
    }
}
