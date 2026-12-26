import GitCore
import SwiftUI

struct RemotePushSheet: View {
    let store: RepositoryStore
    let source: Reference?
    let remoteName: String?
    let destination: String?
    let force: Bool
    @State private var sourceID = ""
    @State private var remoteID = ""
    @State private var destinationName = ""
    @State private var urls: [String] = []
    @State private var pushURL = ""
    @State private var tracking = false
    @State private var lease = false
    @State private var advanced = false
    @State private var confirmation: RemotePushPreview?
    @State private var checking = false
    @State private var failure: String?
    @State private var confirmationTask: Task<Void, Never>?
    @Environment(\.dismiss) private var dismiss

    private var deleting: Bool { source == nil && destination != nil }
    private var selectedSource: Reference? { source ?? refs.first { $0.id == sourceID } }
    private var selectedRemote: RemoteConfiguration? { store.managedRemotes.first { $0.name == remoteID } }
    private var refs: [Reference] { (store.snapshot?.references ?? []).filter { $0.isLocal || $0.isTag } }
    private var revision: String { deleting ? destinationName : (selectedSource?.isTag == true ? "refs/tags/" : "refs/heads/") + destinationName }
    private var title: LocalizedStringResource {
        if deleting { return "Delete Remote Reference" }
        if lease { return "Force Push with Lease" }
        if selectedSource?.isTag == true { return "Push Tag" }
        return selectedSource?.upstream.isEmpty == true ? "Publish Branch" : "Push"
    }
    private var submitDisabled: Bool {
        store.isBusy || store.isFetching || checking || selectedRemote == nil || pushURL.isEmpty || destinationName.isEmpty || (!deleting && selectedSource == nil)
    }
    private var actionTitle: LocalizedStringResource {
        deleting || lease ? "Continue" : selectedSource?.isLocal == true && selectedSource?.upstream.isEmpty == true ? "Publish" : "Push"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let confirmation {
                RemotePushConfirmation(preview: confirmation, busy: store.isBusy || store.isFetching,
                                       back: { self.confirmation = nil },
                                       push: { store.runRemotePush(confirmation); dismiss() })
            } else {
                VStack(alignment: .leading, spacing: 14) {
                    SheetHeader(title: title, icon: deleting ? "trash" : nil, tint: deleting ? Pico.deletion : .accentColor) {
                        if !deleting, let selectedSource, source != nil {
                            HStack(spacing: 4.5) {
                                Image(systemName: selectedSource.isTag ? "tag" : "arrow.triangle.branch")
                                    .font(.system(size: 10.5, weight: .medium, design: .rounded))
                                    .foregroundStyle(.secondary)
                                Text(selectedSource.name)
                                    .font(.system(size: 11.5, weight: .medium, design: .rounded))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Color.primary.opacity(0.06), in: Capsule())
                            .help(selectedSource.name)
                        }
                    }
                    fields.disabled(checking || store.isBusy || store.isFetching)
                    if deleting {
                        Text("Deletes only this reference on the selected server. Existing local commits and references are retained.")
                            .font(.system(size: 11.5, design: .rounded)).foregroundStyle(.secondary)
                    }
                    if let failure { Text(failure).font(.system(size: 11.5, design: .rounded)).foregroundStyle(Pico.deletion).textSelection(.enabled) }
                    HStack(spacing: 8) {
                        if checking {
                            ProgressView().controlSize(.small)
                            Text("Checking destination…").font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                        Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                        Button(actionTitle, action: submit).buttonStyle(.borderedProminent)
                            .keyboardShortcut(.defaultAction).disabled(submitDisabled)
                    }
                    .padding(.top, 2)
                }
                .padding(.horizontal, 22)
                .padding(.top, 20)
                .padding(.bottom, 18)
            }
        }
        .frame(width: 440)
        .onAppear(perform: configure)
        .task(id: remoteID) {
            urls = []; pushURL = ""; failure = nil
            guard let remote = selectedRemote, let repo = store.repository else { return }
            do {
                let value = try await repo.effectivePushURLs(remote)
                guard !Task.isCancelled else { return }
                urls = value; pushURL = value.first ?? ""
            } catch { if !Task.isCancelled { failure = error.localizedDescription } }
        }
        .onChange(of: store.repositoryToken) { confirmationTask?.cancel(); dismiss() }
        .onDisappear { confirmationTask?.cancel() }
    }

    private var fields: some View {
        VStack(alignment: .leading, spacing: 16) {
            Form {
                Picker("Remote", selection: $remoteID) {
                    ForEach(store.managedRemotes) { Text($0.name).tag($0.name) }
                }
                if urls.count == 1 {
                    LabeledContent("") {
                        Text(pushURL).font(.system(size: 10, design: .rounded)).foregroundStyle(.secondary)
                            .lineLimit(1).truncationMode(.middle).textSelection(.enabled).help(pushURL)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                if !deleting {
                    if source == nil {
                        Picker("Local reference", selection: Binding(get: { sourceID }, set: { sourceID = $0; configureSource() })) {
                            ForEach(refs) { Text($0.isTag ? String(localized: "Tag · \($0.name)") : String(localized: "Branch · \($0.name)")).tag($0.id) }
                        }
                    }
                    TextField(selectedSource?.isTag == true ? "Remote tag" : "Remote branch", text: $destinationName)
                        .textFieldStyle(.roundedBorder)
                } else {
                    LabeledContent("Destination") {
                        TextField("Remote Reference (refs/heads/… or refs/tags/…)", text: $destinationName).labelsHidden().textFieldStyle(.roundedBorder)
                    }
                }
                if urls.count > 1 {
                    Picker("Push URL", selection: $pushURL) { ForEach(urls, id: \.self) { Text($0).tag($0) } }
                }
                if !deleting && selectedSource?.isLocal == true {
                    LabeledContent("") {
                        Toggle("Set Upstream Tracking", isOn: $tracking).controlSize(.small)
                            .frame(maxWidth: .infinity, alignment: .leading).padding(.top, 8)
                    }
                }
            }.font(.system(size: 12, design: .rounded)).frame(maxWidth: .infinity, alignment: .leading)
            if urls.count > 1 {
                Text("Pushes only to the selected URL.").font(.caption).foregroundStyle(.secondary)
            }
            if !deleting {
                DisclosureGroup("Advanced", isExpanded: $advanced) {
                    Toggle("Force Push with Lease", isOn: $lease).font(.system(size: 12, design: .rounded)).controlSize(.small)
                        .foregroundStyle(.primary).frame(maxWidth: .infinity, alignment: .leading).padding(.top, 6)
                }.font(.system(size: 12, design: .rounded)).foregroundStyle(.secondary)
            }
        }
    }

    private func configure() {
        sourceID = source?.id ?? refs.first(where: \.isCurrent)?.id ?? refs.first?.id ?? ""
        let trackedRemote = store.managedRemotes.sorted { $0.name.count > $1.name.count }.first { selectedSource?.upstream.hasPrefix($0.name + "/") == true }
        remoteID = remoteName ?? trackedRemote?.name ?? store.managedRemotes.first(where: { $0.name == "origin" })?.name ?? store.managedRemotes.first?.name ?? ""
        lease = force; advanced = force
        configureSource()
        if let destination { destinationName = destination }
    }

    private func configureSource() {
        guard !deleting else { return }
        let upstream = selectedSource?.upstream ?? "", prefix = remoteID + "/"
        destinationName = upstream.hasPrefix(prefix) ? String(upstream.dropFirst(prefix.count)) : selectedSource?.name ?? ""
        tracking = selectedSource?.isLocal == true && upstream.isEmpty
    }

    private func submit() {
        guard !submitDisabled, let remote = selectedRemote, let repo = store.repository else { return }
        if !deleting && !lease, let source = selectedSource {
            store.runRemotePush(remote: remote, source: source, destination: revision, setUpstream: tracking, pushURL: pushURL)
            dismiss()
            return
        }
        // Only destructive operations require a second user decision. Freeze their checked target.
        let source = deleting ? nil : selectedSource, destination = revision, lease = lease, tracking = tracking, url = pushURL
        let token = store.repositoryToken
        checking = true; failure = nil
        confirmationTask = Task {
            defer { checking = false }
            do {
                let checked = try await repo.pushPreview(remote: remote, source: source, destination: destination, forceWithLease: lease, setUpstream: tracking, pushURL: url)
                guard !Task.isCancelled, token == store.repositoryToken, !store.isBusy else { return }
                confirmation = checked
            } catch { if !Task.isCancelled { failure = error.localizedDescription } }
        }
    }
}

struct RemotePushConfirmation: View {
    let preview: RemotePushPreview
    let busy: Bool
    let back: () -> Void
    let push: () -> Void
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            SheetHeader(
                preview.deletes ? "Delete Remote Reference" : "Force Push with Lease",
                subtitleText: preview.remote.name + "/" + shortDestination,
                icon: preview.deletes ? "trash" : "exclamationmark.triangle.fill",
                tint: preview.deletes ? Pico.deletion : Pico.warning
            )
            SheetNoticeRow(
                icon: "exclamationmark.triangle.fill",
                text: preview.deletes ? String(localized: "Deletes only this reference on the selected server. Existing local commits and references are retained.") : String(localized: "Replaces the remote reference. Other users may still depend on its current history."),
                tint: .primary,
                iconColor: Pico.warning
            )
            .sheetSurface(padding: 11)
            SheetNoticeRow(
                icon: "lock.shield",
                text: String(localized: "The operation is rejected if the remote reference changes while you confirm.")
            )
            .padding(.horizontal, 2)
            DisclosureGroup("Details") {
                Grid(alignment: .leading, verticalSpacing: 6) {
                    GridRow { Text("Push URL").foregroundStyle(.secondary); Text(preview.pushURL).textSelection(.enabled) }
                    GridRow { Text("Destination").foregroundStyle(.secondary); Text(preview.destination).textSelection(.enabled) }
                    GridRow { Text("Server object").foregroundStyle(.secondary); Text(preview.remoteHash.map { String($0.prefix(12)) } ?? String(localized: "Does not exist yet")) }
                    if let source = preview.source {
                        GridRow { Text("New object").foregroundStyle(.secondary); Text(String(source.hash.prefix(12))) }
                    }
                }
                .font(.system(size: 11, design: .monospaced))
                .padding(.top, 6)
            }
            .font(.system(size: 12, design: .rounded))
            HStack(spacing: 8) {
                Button("Back", action: back).disabled(busy)
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(preview.deletes ? LocalizedStringResource("Delete") : LocalizedStringResource("Force Push"), role: .destructive, action: push)
                    .buttonStyle(.borderedProminent).tint(Pico.deletion).keyboardShortcut(.defaultAction).disabled(busy)
            }
            .padding(.top, 2)
        }
        .padding(.horizontal, 22)
        .padding(.top, 20)
        .padding(.bottom, 18)
    }
    private var shortDestination: String {
        for prefix in ["refs/heads/", "refs/tags/"] where preview.destination.hasPrefix(prefix) {
            return String(preview.destination.dropFirst(prefix.count))
        }
        return preview.destination
    }
}
