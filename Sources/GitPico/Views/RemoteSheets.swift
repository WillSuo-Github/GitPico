import GitCore
import SwiftUI

struct RemoteEditSheet: View {
    enum Action: Sendable { case edit, rename, remove }
    let store: RepositoryStore
    let remote: RemoteConfiguration?
    let action: Action
    @State private var name = ""
    @State private var fetch = ""
    @State private var push = ""
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme

    var title: LocalizedStringResource {
        action == .remove ? "Remove Remote" : action == .rename ? "Rename Remote" : remote == nil ? "Add Remote Repository" : "Edit Remote Repository"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            SheetHeader(
                title,
                icon: action == .remove ? "trash" : nil,
                tint: action == .remove ? Pico.deletion : .accentColor
            )

            if action == .remove, let remote {
                VStack(alignment: .leading, spacing: 8) {
                    SheetInfoRow(label: "Name", value: remote.name, icon: "cloud")
                    Divider().opacity(0.6)
                    Text(remote.fetchURL)
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .sheetSurface(padding: 12)
                Text("Removes the local remote configuration and its tracking references. The server and its branches are unaffected. Configuration and reference recovery records are retained.")
                    .font(.system(size: 11.5, design: .rounded))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 2)
            } else {
                VStack(alignment: .leading, spacing: 12) {
                    VStack(alignment: .leading, spacing: 5) {
                        Text("Name")
                            .font(.system(size: 11.5, weight: .medium, design: .rounded))
                            .foregroundStyle(.secondary)
                        TextField("Name", text: $name)
                            .labelsHidden()
                            .textFieldStyle(.roundedBorder)
                            .disabled(remote != nil && action == .edit)
                    }
                    if action == .edit {
                        VStack(alignment: .leading, spacing: 5) {
                            Text("Fetch URLs")
                                .font(.system(size: 11.5, weight: .medium, design: .rounded))
                                .foregroundStyle(.secondary)
                            roundedEditor($fetch, height: 64)
                        }
                        VStack(alignment: .leading, spacing: 5) {
                            Text("Push URLs (optional)")
                                .font(.system(size: 11.5, weight: .medium, design: .rounded))
                                .foregroundStyle(.secondary)
                            roundedEditor($push, height: 56)
                        }
                        Text("One URL per line. Without push URLs, Git uses the fetch URL. Existing fetch mappings and other remote settings are preserved.")
                            .font(.system(size: 11, design: .rounded))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }

            ManagementFooter(
                title: action == .edit ? (remote == nil ? "Add Remote" : "Save Remote") : title,
                disabled: store.isBusy || store.isFetching || (action != .remove && name.isEmpty) || (action == .edit && fetch.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty),
                destructive: action == .remove
            ) {
                let name = name, fetch = fetch.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }, push = push.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }, remote = remote, action = action
                store.perform("\(title)…") { repository in
                    switch action {
                    case .edit:
                        if let remote { try await repository.editRemote(remote, fetchURLs: fetch, pushURLs: push) }
                        else { try await repository.addRemote(name: name, fetchURLs: fetch, pushURLs: push) }
                    case .rename: if let remote { try await repository.renameRemote(remote, to: name) }
                    case .remove: if let remote { try await repository.removeRemote(remote) }
                    }
                }
                dismiss()
            }
        }
        .padding(.horizontal, 22)
        .padding(.top, 20)
        .padding(.bottom, 18)
        .frame(width: action == .edit ? 480 : 420)
        .onAppear {
            name = remote?.name ?? ""
            fetch = remote?.fetchURLs.joined(separator: "\n") ?? ""
            push = remote?.pushURLs.joined(separator: "\n") ?? ""
        }
    }

    private func roundedEditor(_ text: Binding<String>, height: CGFloat) -> some View {
        TextEditor(text: text)
            .environment(\.layoutDirection, .leftToRight)
            .font(.system(size: 11.5, design: .monospaced))
            .scrollContentBackground(.hidden)
            .padding(6)
            .frame(height: height)
            .background(Color(nsColor: .textBackgroundColor).opacity(colorScheme == .dark ? 0.65 : 0.95), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.primary.opacity(colorScheme == .dark ? 0.16 : 0.12), lineWidth: 0.5))
    }
}

struct RemoteFetchSheet: View {
    let store: RepositoryStore
    @State private var name: String
    @AppStorage("fetch.allRemotes") private var savedAllRemotes = true
    @State private var allRemotesForThisSheet = false
    private let usesSavedScope: Bool
    private let options: FetchOptions
    @Environment(\.dismiss) private var dismiss

    init(store: RepositoryStore, initialRemote: RemoteConfiguration?, mode: FetchReviewMode) {
        self.store = store
        usesSavedScope = initialRemote == nil
        let defaultRemote = store.managedRemotes.first { $0.name == "origin" } ?? store.managedRemotes.first
        _name = State(initialValue: initialRemote?.name ?? defaultRemote?.name ?? "")
        var options = FetchOptions()
        if mode == .largeTransfer { options.tags = .skip }
        self.options = options
    }

    private var selectedRemote: RemoteConfiguration? { store.managedRemotes.first { $0.name == name } }

    var body: some View {
        let scope = usesSavedScope ? $savedAllRemotes : $allRemotesForThisSheet
        let allRemotes = scope.wrappedValue
        VStack(alignment: .leading, spacing: 14) {
            SheetHeader(
                "Fetch Remote Repository",
                subtitle: "Fetch updates remote-tracking references without merging or changing your working files."
            )

            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    Label("Remote", systemImage: "cloud")
                        .font(.system(size: 12, design: .rounded))
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 10)
                    Picker("Remote", selection: $name) {
                        ForEach(store.managedRemotes) { Text($0.name).tag($0.name) }
                    }
                    .labelsHidden()
                    .fixedSize()
                    .disabled(allRemotes)
                }
                Divider().opacity(0.6)
                Toggle("All Remotes", isOn: scope)
                    .toggleStyle(.checkbox)
                    .font(.system(size: 12, design: .rounded))
            }
            .sheetSurface(padding: 12)

            ManagementFooter(title: "Fetch", disabled: !store.canFetch || store.managedRemotes.isEmpty || (!allRemotes && selectedRemote == nil)) {
                store.runRemoteFetch(allRemotes ? nil : selectedRemote, options: options)
                dismiss()
            }
        }
        .padding(.horizontal, 22)
        .padding(.top, 20)
        .padding(.bottom, 18)
        .frame(width: 400)
    }
}

extension RepositoryStore {
    func runRemoteFetch(_ remote: RemoteConfiguration?, options: FetchOptions) {
        guard canFetch, let repository, let snapshot else { return }
        let token = repositoryToken
        let label: String
        if let remote {
            label = String(localized: "Fetching…") + " · " + remote.name
        } else if snapshot.remotes.count == 1, let single = snapshot.remotes.first {
            label = String(localized: "Fetching…") + " · " + single
        } else {
            label = String(localized: "Fetching…")
        }
        isManualFetching = true
        beginFetchFeedback(repository: snapshot.root.path, activity: label)
        fetchTask = Task {
            var fetchError: String?
            do {
                try await repository.fetch(remote, options: options)
            } catch {
                fetchError = error.localizedDescription
            }
            guard token == repositoryToken else { return }
            if let fetchError {
                fetchFeedback?.failure = fetchError
                self.error = fetchError
            } else if remote == nil {
                let commonDirectory = try? await repository.commonDirectory().path
                guard token == repositoryToken else { return }
                workspace?.recordBackgroundFetch(for: snapshot.root.path, commonDirectory: commonDirectory)
            }
            fetchFeedback?.isRefreshing = true
            if let refreshError = await refreshAfterFetch(expectedToken: token) {
                guard token == repositoryToken else { return }
                let combined = [fetchFeedback?.failure, refreshError].compactMap { $0 }.joined(separator: "\n\n")
                fetchFeedback?.failure = combined
                self.error = [self.error, refreshError].compactMap { $0 }.joined(separator: "\n\n")
            }
            guard token == repositoryToken else { return }
            isManualFetching = false
            finishFetchFeedback()
        }
    }

    func runRemoteFetch(_ remote: RemoteConfiguration?, prune: Bool, tags: Bool) {
        var options = FetchOptions()
        options.prune = prune
        if tags { options.tags = .all }
        runRemoteFetch(remote, options: options)
    }

    func runRemotePush(_ preview: RemotePushPreview) {
        guard !isFetching else { return }
        perform(preview.deletes ? "Deleting remote reference…" : "Pushing…", feedback: .push) { [preferences = workspace?.preferences] repository in
            if try await repository.executePush(preview) { await preferences?.recordSuccessfulPush() }
        }
    }

    /// A normal push checks and writes in one operation; it never enables force or deletion.
    func runRemotePush(remote: RemoteConfiguration, source: Reference, destination: String, setUpstream: Bool, pushURL: String) {
        guard !isFetching else { return }
        perform("Pushing…", feedback: .push) { [preferences = workspace?.preferences] repository in
            let checked = try await repository.pushPreview(remote: remote, source: source, destination: destination, setUpstream: setUpstream, pushURL: pushURL)
            if try await repository.executePush(checked) { await preferences?.recordSuccessfulPush() }
        }
    }
}
