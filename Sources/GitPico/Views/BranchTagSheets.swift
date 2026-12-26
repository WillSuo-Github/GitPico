import GitCore
import SwiftUI

struct BranchCreateSheet: View {
    let store: RepositoryStore
    @State var revision: String
    let upstream: String?
    @State private var name = ""
    @State private var checkout = true
    @State private var tracking = ""
    @State private var commit: Commit?
    @State private var error: String?
    @Environment(\.dismiss) private var dismiss
    private var nameIsTaken: Bool { store.snapshot?.references.contains { $0.isLocal && $0.name == name } == true }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            SheetHeader("Create New Branch", subtitle: "Creates a local branch at the selected revision.")

            Form {
                TextField("Name", text: $name)
                    .textFieldStyle(.roundedBorder)
                LabeledContent("Revision") {
                    RevisionField(store: store, value: $revision)
                }
                if let commit {
                    LabeledContent("") {
                        HStack(spacing: 5) {
                            Text(commit.shortHash)
                                .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                                .foregroundStyle(.secondary)
                            Text("·")
                                .foregroundStyle(.tertiary)
                            Text(commit.subject)
                                .font(.system(size: 11, design: .rounded))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                Picker("Track upstream", selection: $tracking) {
                    Text("No Tracking").tag("")
                    ForEach((store.snapshot?.references ?? []).filter { !$0.isTag && !$0.name.hasSuffix("/HEAD") }) { Text($0.name).tag($0.fullName) }
                }
                LabeledContent("") {
                    Toggle("Check Out New Branch", isOn: $checkout)
                        .toggleStyle(.checkbox)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, 2)
                }
            }
            .font(.system(size: 12, design: .rounded))

            if let error {
                Text(error).foregroundStyle(Pico.deletion).font(.system(size: 11.5, design: .rounded))
            }
            if nameIsTaken {
                SheetNoticeRow(icon: "exclamationmark.triangle.fill", text: String(localized: "A local branch with this name already exists. Choose a different name."), tint: .primary, iconColor: Pico.warning)
            }

            ManagementFooter(title: "Create Branch", disabled: name.isEmpty || nameIsTaken || commit == nil || store.isBusy) {
                guard let hash = commit?.hash else { return }
                let value = name, checkout = checkout, upstream = tracking.isEmpty ? nil : tracking
                store.protectedPerform("Creating branch…", protect: checkout, refresh: checkout ? .workingTree : .full) {
                    try await $0.createBranch(value, at: hash, checkout: checkout, upstream: upstream)
                }
                dismiss()
            }
        }
        .padding(.horizontal, 22)
        .padding(.top, 20)
        .padding(.bottom, 18)
        .frame(width: 450)
        .onAppear {
            tracking = upstream ?? ""
            if let upstream {
                name = upstream.replacingOccurrences(of: "refs/remotes/", with: "").split(separator: "/").dropFirst().joined(separator: "/")
            }
        }
        .task(id: revision) {
            commit = nil; error = nil
            do {
                let value = try await store.repository?.commit(at: revision)
                guard !Task.isCancelled else { return }
                commit = value
            } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
    }
}

struct TagCreateSheet: View {
    let store: RepositoryStore
    @State var revision: String
    @State private var name = ""
    @State private var message = ""
    @State private var annotated = false
    @State private var sign = false
    @State private var key = ""
    @State private var commit: Commit?
    @State private var error: String?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            SheetHeader("Create New Tag", subtitle: "Creates a local tag pointing at the selected revision.")

            Form {
                TextField("Name", text: $name)
                    .textFieldStyle(.roundedBorder)
                LabeledContent("Revision") {
                    RevisionField(store: store, value: $revision)
                }
                if let commit {
                    LabeledContent("") {
                        HStack(spacing: 5) {
                            Text(commit.shortHash)
                                .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                                .foregroundStyle(.secondary)
                            Text("·")
                                .foregroundStyle(.tertiary)
                            Text(commit.subject)
                                .font(.system(size: 11, design: .rounded))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                LabeledContent("") {
                    VStack(alignment: .leading, spacing: 8) {
                        Toggle("Annotated Tag", isOn: $annotated)
                            .toggleStyle(.checkbox)
                        if annotated || sign || !message.isEmpty {
                            TextField("Message", text: $message, axis: .vertical)
                                .lineLimit(3...5)
                                .textFieldStyle(.roundedBorder)
                        }
                        Toggle("Sign Tag", isOn: $sign)
                            .toggleStyle(.checkbox)
                        if sign {
                            TextField("Signing Key (optional)", text: $key)
                                .textFieldStyle(.roundedBorder)
                            Text("Uses your existing Git GPG or SSH signing setup.")
                                .font(.system(size: 11, design: .rounded))
                                .foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 2)
                }
            }
            .font(.system(size: 12, design: .rounded))
            .animation(.easeOut(duration: 0.15), value: annotated)
            .animation(.easeOut(duration: 0.15), value: sign)

            if let error {
                Text(error).foregroundStyle(Pico.deletion).font(.system(size: 11.5, design: .rounded))
            }

            ManagementFooter(title: "Create Tag", disabled: name.isEmpty || commit == nil || store.isBusy) {
                guard let hash = commit?.hash else { return }
                let name = name, message = message, annotated = annotated, sign = sign, key = key
                store.perform("Creating tag…") {
                    try await $0.createTag(name, at: hash, message: message, annotated: annotated, sign: sign, signingKey: key)
                }
                dismiss()
            }
        }
        .padding(.horizontal, 22)
        .padding(.top, 20)
        .padding(.bottom, 18)
        .frame(width: 450)
        .task(id: revision) {
            commit = nil; error = nil
            do {
                let value = try await store.repository?.commit(at: revision)
                guard !Task.isCancelled else { return }
                commit = value
            } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
    }
}

struct ReferenceEditSheet: View {
    enum Action { case rename, delete, upstream }
    let store: RepositoryStore
    let reference: Reference
    let action: Action
    @State private var name = ""
    @State private var force = false
    @Environment(\.dismiss) private var dismiss

    var noun: LocalizedStringResource { reference.isTag ? "Tag" : "Branch" }
    var title: LocalizedStringResource {
        switch action {
        case .upstream: "Track Upstream Branch"
        case .rename: reference.isTag ? "Rename Tag" : "Rename Branch"
        default: reference.isTag ? "Delete Tag" : "Delete Branch"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            SheetHeader(
                title: title,
                icon: action == .delete ? "trash" : nil,
                tint: action == .delete ? Pico.deletion : .accentColor
            ) {
                if action == .upstream {
                    SheetHashBadge(hash: reference.hash)
                }
            }

            if action == .upstream {
                VStack(alignment: .leading, spacing: 10) {
                    SheetInfoRow(label: noun, value: reference.name, icon: "arrow.triangle.branch")
                    Divider().opacity(0.6)
                    HStack(spacing: 10) {
                        Text("Track")
                            .font(.system(size: 12, design: .rounded))
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 10)
                        Picker("Track", selection: $name) {
                            Text("No Tracking").tag("")
                            ForEach((store.snapshot?.references ?? []).filter { !$0.isTag && $0.id != reference.id && !$0.name.hasSuffix("/HEAD") }) {
                                Text($0.name).tag($0.fullName)
                            }
                        }
                        .labelsHidden()
                        .fixedSize()
                    }
                }
                .sheetSurface(padding: 12)
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    SheetInfoRow(label: noun, value: reference.name, icon: reference.isTag ? "tag" : "arrow.triangle.branch")
                    Divider().opacity(0.6)
                    SheetInfoRow(label: "Object", value: String(reference.hash.prefix(12)), monospaced: true)
                }
                .sheetSurface(padding: 12)

                if action == .rename {
                    TextField("New name", text: $name)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12.5, design: .rounded))
                    if reference.isTag {
                        Text("Preserves the tag object, annotation and signature. An annotated tag's embedded name is unchanged.")
                            .font(.system(size: 11, design: .rounded))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                } else {
                    Text("The local reference will be removed. Its object is retained in Recover Deleted Items. Remote references are unaffected.")
                        .font(.system(size: 11.5, design: .rounded))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 2)
                    if reference.isLocal {
                        Toggle("Allow Deleting an Unmerged Branch", isOn: $force)
                            .toggleStyle(.checkbox)
                            .font(.system(size: 12, design: .rounded))
                            .padding(.horizontal, 2)
                    }
                }
            }

            ManagementFooter(title: action == .upstream ? "Set Tracking" : title, disabled: store.isBusy || (action == .rename && (name.isEmpty || name == reference.name)), destructive: action == .delete) {
                let name = name, force = force, ref = reference, action = action
                store.perform("\(title)…") { repository in
                    switch action {
                    case .rename: if ref.isTag { try await repository.renameTag(ref, to: name) } else { try await repository.renameBranch(ref, to: name) }
                    case .delete: if ref.isTag { try await repository.deleteTag(ref) } else { try await repository.deleteBranch(ref, force: force) }
                    case .upstream: try await repository.setUpstream(ref, to: name.isEmpty ? nil : name)
                    }
                }
                dismiss()
            }
        }
        .padding(.horizontal, 22)
        .padding(.top, 20)
        .padding(.bottom, 18)
        .frame(width: 420)
        .onAppear {
            if action == .rename { name = reference.name }
            else if action == .upstream { name = store.snapshot?.references.first(where: { $0.name == reference.upstream })?.fullName ?? "" }
        }
    }
}

struct TagInformationSheet: View {
    let store: RepositoryStore
    let reference: Reference
    @State private var text = ""
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            SheetHeader(title: "\(reference.name)", icon: "tag") {
                SheetHashBadge(hash: reference.hash, length: 12)
            }
            if let repository = store.repository { SignatureVerificationView(repository: repository, revision: reference.hash, tag: true) }
            ScrollView {
                Text(text)
                    .font(.system(size: 12, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .sheetSurface(padding: 12)
            HStack { Spacer(); Button("Close") { dismiss() }.keyboardShortcut(.cancelAction) }
        }
        .padding(.horizontal, 22)
        .padding(.top, 20)
        .padding(.bottom, 18)
        .frame(width: 640, height: 440)
        .task {
            guard let repository = store.repository else { return }
            do { text = try await GitProcess.run(["cat-file", "-p", reference.hash], at: repository.root).text }
            catch { text = error.localizedDescription }
        }
    }
}
