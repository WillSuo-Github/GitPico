import Darwin
import Foundation

public enum DiscardScope: String, CaseIterable, Sendable {
    case unstaged, allLocal
    public var title: String { self == .unstaged ? localized("Unstaged Changes Only") : localized("Staged and Unstaged Changes") }
}

struct LocalFileState: Codable, Equatable, Sendable {
    let path: String
    let data: Data?
    let permissions: Int?
    var symbolicLink: String? = nil
    var directory: Bool? = nil
    var digest: String? = nil
}

public struct LocalChangePlan: Sendable, Identifiable {
    public let id: UUID
    public let title: String
    public let paths: [String]
    public let preview: String
    let repository: String
    let head: HeadPosition
    let beforeIndex: Data?
    let afterIndex: Data?
    let before: [LocalFileState]
    let after: [LocalFileState]
    var discardWorkspace: DiscardWorkspace? = nil
}

public struct LocalChangeBackup: Codable, Sendable, Identifiable {
    public let id: UUID
    public let title: String
    public let date: Date
    public var paths: [String] { before.map(\.path) }
    public private(set) var state: String
    let repository: String
    let head: HeadPosition
    let beforeIndex: Data?
    let afterIndex: Data?
    let before: [LocalFileState]
    let after: [LocalFileState]

    let diskBacked: Bool?

    init(_ plan: LocalChangePlan) {
        diskBacked = plan.discardWorkspace == nil ? nil : true
        id = plan.id; title = plan.title; date = Date(); state = "prepared"
        repository = plan.repository; head = plan.head
        beforeIndex = plan.beforeIndex; afterIndex = plan.afterIndex
        before = plan.before; after = plan.after
    }
    mutating func mark(_ value: String) { state = value }
}

extension GitRepository {
    func localIndexURL() async throws -> URL {
        let path = try await GitProcess.run(["rev-parse", "--path-format=absolute", "--git-path", "index"], at: root).text.trimmingCharacters(in: .newlines)
        return URL(fileURLWithPath: path)
    }

    nonisolated func localAttributes(_ url: URL) throws -> [FileAttributeKey: Any]? {
        do { return try FileManager.default.attributesOfItem(atPath: url.path) }
        catch {
            let value = error as NSError
            if value.domain == NSCocoaErrorDomain && [NSFileReadNoSuchFileError, NSFileNoSuchFileError].contains(value.code) { return nil }
            if value.domain == NSPOSIXErrorDomain && value.code == Int(ENOENT) { return nil }
            throw error
        }
    }

    nonisolated func readLocalIndex(_ url: URL) throws -> Data? {
        guard let attributes = try localAttributes(url) else { return nil }
        guard attributes[.type] as? FileAttributeType == .typeRegular,
              (attributes[.size] as? NSNumber)?.intValue ?? Int.max <= 32 * 1024 * 1024 else {
            throw GitFailure("The index is not a regular file or exceeds 32 MB.")
        }
        return try Data(contentsOf: url)
    }

    func validateLocalPath(_ path: String, in directory: URL? = nil, allowLeafLink: Bool = false) throws -> URL {
        try validateInspectionPath(path)
        let components = path.components(separatedBy: "/")
        guard components.allSatisfy({ !$0.isEmpty && $0.precomposedStringWithCanonicalMapping.lowercased().trimmingCharacters(in: .whitespacesAndNewlines) != ".git" }) else {
            throw GitFailure("Patches and recovery cannot change Git administrative paths.")
        }
        let base = directory ?? root
        var url = base
        for (index, component) in components.enumerated() {
            url.appendPathComponent(component)
            if let attributes = try localAttributes(url) {
                let type = attributes[.type] as? FileAttributeType
                guard (type != .typeSymbolicLink || (allowLeafLink && index == components.count - 1)), index == components.count - 1 || type == .typeDirectory else {
                    throw GitFailure("A path contains a symbolic link or a non-directory parent: \(path)")
                }
            }
        }
        return url
    }

    func localFiles(_ paths: [String], in directory: URL? = nil, fingerprints: Bool = false) throws -> [LocalFileState] {
        var total = 0
        return try paths.map { path in
            let url = try validateLocalPath(path, in: directory, allowLeafLink: true)
            guard let attributes = try localAttributes(url) else {
                return LocalFileState(path: path, data: nil, permissions: nil)
            }
            if attributes[.type] as? FileAttributeType == .typeSymbolicLink {
                let target = try FileManager.default.destinationOfSymbolicLink(atPath: url.path)
                guard !target.isEmpty, target.utf8.count <= 4096, !target.utf8.contains(0) else { throw GitFailure("Invalid symbolic-link target: \(path)") }
                return LocalFileState(path: path, data: nil, permissions: nil, symbolicLink: target)
            }
            if attributes[.type] as? FileAttributeType == .typeDirectory { return LocalFileState(path: path, data: nil, permissions: nil, directory: true) }
            guard attributes[.type] as? FileAttributeType == .typeRegular,
                  (attributes[.referenceCount] as? NSNumber)?.intValue ?? 1 <= 1 else {
                throw GitFailure("Local change recovery supports regular files, not directories, links or submodules: \(path)")
            }
            if fingerprints {
                return LocalFileState(path: path, data: nil, permissions: (attributes[.posixPermissions] as? NSNumber)?.intValue, digest: try streamDiscardFile(url))
            }
            let size = (attributes[.size] as? NSNumber)?.intValue ?? Int.max
            guard size <= 16 * 1024 * 1024, total <= 32 * 1024 * 1024 - size else {
                throw GitFailure("Recovery is limited to 16 MB per file and 32 MB per selection. Narrow the selection.")
            }
            let data = try Data(contentsOf: url); total += data.count
            return LocalFileState(path: path, data: data, permissions: (attributes[.posixPermissions] as? NSNumber)?.intValue)
        }
    }

    func writeLocalFile(_ state: LocalFileState, in directory: URL? = nil) throws {
        guard state.digest == nil else { throw GitFailure("Invalid local recovery file records.") }
        let url = try validateLocalPath(state.path, in: directory, allowLeafLink: true)
        guard state.directory != true, try localAttributes(url)?[.type] as? FileAttributeType != .typeDirectory else { throw GitFailure("Patch and recovery operations preserve submodule directories. Update them separately.") }
        if let target = state.symbolicLink {
            guard state.data == nil, !target.isEmpty, target.utf8.count <= 4096, !target.utf8.contains(0) else { throw GitFailure("Invalid symbolic-link recovery record.") }
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let temporary = url.deletingLastPathComponent().appendingPathComponent(".gitpico-link-" + UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: temporary) }
            try FileManager.default.createSymbolicLink(atPath: temporary.path, withDestinationPath: target)
            guard Darwin.rename(temporary.path, url.path) == 0 else { throw GitFailure("Unable to install the symbolic link: \(state.path)") }
            return
        }
        if let data = state.data {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let temporary = url.deletingLastPathComponent().appendingPathComponent(".gitpico-" + UUID().uuidString)
            let descriptor = Darwin.open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
            guard descriptor >= 0 else { throw GitFailure("Unable to prepare a replacement for \(state.path)") }
            let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            defer { try? handle.close(); try? FileManager.default.removeItem(at: temporary) }
            try handle.write(contentsOf: data); try handle.synchronize()
            try FileManager.default.setAttributes([.posixPermissions: state.permissions ?? 0o644], ofItemAtPath: temporary.path)
            guard Darwin.rename(temporary.path, url.path) == 0 else { throw GitFailure("Unable to replace \(state.path)") }
        } else if try localAttributes(url) != nil { try FileManager.default.removeItem(at: url) }
    }

    func validateLocalStates(_ before: [LocalFileState], _ after: [LocalFileState], diskBacked: Bool = false) throws {
        guard !before.isEmpty, before.map(\.path) == after.map(\.path), Set(before.map(\.path)).count == before.count else {
            throw GitFailure("Invalid local recovery file records.")
        }
        for states in [before, after] {
            guard states.allSatisfy({ state in
                (state.symbolicLink == nil || (state.data == nil && state.directory != true && !state.symbolicLink!.isEmpty && state.symbolicLink!.utf8.count <= 4096 && !state.symbolicLink!.utf8.contains(0))) && (state.directory != true || (state.data == nil && state.symbolicLink == nil))
            }) else { throw GitFailure("Invalid structural recovery state.") }
            if diskBacked {
                guard states.allSatisfy({ state in
                    guard state.data == nil, state.directory != true else { return false }
                    guard let digest = state.digest else { return state.permissions == nil }
                    return digest.utf8.count == 64 && digest.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
                        && state.symbolicLink == nil && (0...0o7777).contains(state.permissions ?? -1)
                }) else { throw GitFailure("Invalid local recovery file records.") }
                continue
            }
            guard states.allSatisfy({ $0.digest == nil }) else { throw GitFailure("Invalid local recovery file records.") }
            guard states.allSatisfy({ ($0.data?.count ?? 0) <= 16 * 1024 * 1024 }),
                  states.reduce(0, { $0 + ($1.data?.count ?? 0) }) <= 32 * 1024 * 1024 else { throw GitFailure("Recovery exceeds the 16 MB file or 32 MB selection limit.") }
        }
    }

    // Bound both argument bytes and the number of files materialized per Git invocation.
    private func localPathBatches(_ paths: [String]) -> [ArraySlice<String>] {
        var batches: [ArraySlice<String>] = []
        var start = 0
        var bytes = 0
        for (index, path) in paths.enumerated() {
            let cost = path.utf8.count + 1
            if index > start && (index - start >= 64 || bytes + cost > 32 * 1024) {
                batches.append(paths[start..<index])
                start = index
                bytes = 0
            }
            bytes += cost
        }
        if start < paths.count { batches.append(paths[start...]) }
        return batches
    }

    func requireLocalChangeSupport(_ paths: [String], allowStructural: Bool = false, allowDeletedLinks: Bool = false) async throws {
        let names = Set(paths.map { $0.precomposedStringWithCanonicalMapping.lowercased() })
        guard !paths.isEmpty, names.count == paths.count else {
            throw GitFailure("Choose distinct file paths without case aliases.")
        }
        try await requireIdleManagement()
        for path in paths {
            let url = try validateLocalPath(path, allowLeafLink: allowStructural)
            if !allowStructural, let attributes = try localAttributes(url) {
                guard attributes[.type] as? FileAttributeType == .typeRegular else { throw GitFailure("Choose regular files for this operation: \(path)") }
            }
            let folded = path.precomposedStringWithCanonicalMapping.lowercased()
            for separator in folded.indices where folded[separator] == "/" {
                guard !names.contains(String(folded[..<separator])) else { throw GitFailure("Select paths without nested destinations for patch/recovery operations.") }
            }
        }
        let shared = try await GitProcess.run(["rev-parse", "--shared-index-path"], at: root).text.trimmingCharacters(in: .newlines)
        guard shared.isEmpty else { throw GitFailure("Disable the split index before using local change recovery.") }
        let sparse = try await GitProcess.run(["config", "--bool", "core.sparseCheckout"], at: root, allowed: [0, 1])
        guard sparse.text.trimmingCharacters(in: .newlines) != "true" else { throw GitFailure("Expand the sparse checkout before discarding or importing patches.") }
        for batch in localPathBatches(paths) {
            let entries = try await GitProcess.run(["ls-files", "--stage", "-z", "--"] + batch, at: root).text.components(separatedBy: "\0")
            guard !entries.contains(where: { (!allowStructural && ((!allowDeletedLinks && $0.hasPrefix("120000 ")) || $0.hasPrefix("160000 "))) || (!$0.isEmpty && !$0.components(separatedBy: "\t")[0].hasSuffix(" 0")) }) else {
                throw GitFailure("Resolve conflicts and handle symbolic links or submodules with Git before continuing.")
            }
            let flags = try await GitProcess.run(["ls-files", "-v", "-z", "--"] + batch, at: root).data.split(separator: 0)
            guard flags.allSatisfy({ $0.first == UInt8(ascii: "H") }) else { throw GitFailure("Clear skip-worktree and assume-unchanged flags before continuing.") }
        }
    }

    func scratchIndex(_ data: Data?, in directory: URL) async throws -> URL {
        let url = directory.appendingPathComponent("scratch-index")
        if let data { try data.write(to: url) }
        else { _ = try await GitProcess.run(["read-tree", "--empty"], at: root, indexFile: url) }
        // Recovery must not depend on an expiring shared-index file.
        _ = try await GitProcess.run(["update-index", "--no-split-index"], at: root, indexFile: url)
        return url
    }

    public func previewDiscard(paths selected: [String], scope: DiscardScope) async throws -> LocalChangePlan {
        let changes = GitParser.status(try await GitProcess.run(["status", "--porcelain=v1", "-z", "--untracked-files=all"], at: root).data)
        let selection = Set(selected)
        let selectedChanges = changes.filter { selection.contains($0.path) }
        guard !selection.isEmpty, selection == Set(selectedChanges.map(\.path)), !selectedChanges.contains(where: \.isConflicted) else {
            throw GitFailure("The selection changed. Refresh and select changed files again.")
        }
        let paths = Array(Set(selectedChanges.flatMap { [$0.path, scope == .allLocal ? $0.originalPath : nil].compactMap { $0 } })).sorted()
        try await requireLocalChangeSupport(paths, allowDeletedLinks: true)
        let head = try await headPosition(), index = try readLocalIndex(try await localIndexURL()), before = try localFiles(paths, fingerprints: true)
        let workspace = try DiscardWorkspace(directory: makeLocalScratch())
        let directory = workspace.directory
        let temporaryIndex = try await scratchIndex(index, in: directory)
        let batches = localPathBatches(paths)
        if scope == .allLocal {
            for batch in batches {
                try Task.checkCancellation()
                if let hash = head.hash {
                    let tracked = try await GitProcess.run(["ls-files", "-z", "--"] + batch, at: root, indexFile: temporaryIndex)
                    let committed = try await GitProcess.run(["ls-tree", "-r", "--name-only", "-z", hash, "--"] + batch, at: root)
                    let knownPaths = Set(tracked.text.components(separatedBy: "\0") + committed.text.components(separatedBy: "\0"))
                    let known = batch.filter { knownPaths.contains($0) }
                    if !known.isEmpty { _ = try await GitProcess.run(["restore", "--source=" + hash, "--staged", "--"] + known, at: root, indexFile: temporaryIndex) }
                } else {
                    let input = Data((batch.joined(separator: "\0") + "\0").utf8)
                    _ = try await GitProcess.run(["update-index", "--force-remove", "-z", "--stdin"], at: root, input: input, indexFile: temporaryIndex)
                }
            }
        }
        var after: [LocalFileState] = []
        for batch in batches {
            try Task.checkCancellation()
            let target = try await discardTargetFiles(before[batch.indices], index: temporaryIndex, checkout: workspace.checkout)
            after.append(contentsOf: target)
        }
        let afterIndex = scope == .allLocal ? try readLocalIndex(temporaryIndex) : index
        guard before != after || index != afterIndex else { throw GitFailure("There are no changes in the selected scope.") }
        return LocalChangePlan(id: UUID(), title: scope == .unstaged ? localized("Discard Unstaged Changes") : localized("Discard Local Changes"), paths: paths, preview: paths.joined(separator: "\n"), repository: root.path, head: head, beforeIndex: index, afterIndex: afterIndex, before: before, after: after, discardWorkspace: workspace)
    }

    private func discardTargetFiles(_ files: ArraySlice<LocalFileState>, index: URL, checkout: URL) async throws -> [LocalFileState] {
        let paths = files.map(\.path)
        let entries = try await GitProcess.run(["ls-files", "--stage", "-z", "--"] + paths, at: root, indexFile: index)
        var modes: [String: Substring] = [:]
        for entry in entries.text.split(separator: "\0") {
            let fields = entry.split(separator: "\t", maxSplits: 1)
            guard fields.count == 2, let mode = fields[0].split(separator: " ").first else { throw GitFailure("Invalid local recovery file records.") }
            let path = String(fields[1])
            guard ["100644", "100755", "120000"].contains(mode) else { throw GitFailure("The target is not a regular file: \(path)") }
            modes[path] = mode
        }
        let tracked = paths.filter { modes[$0] != nil }
        // Checkout into private scratch space so Git applies the same smudge and EOL
        // filters as a worktree checkout. The real index and files are untouched.
        if !tracked.isEmpty {
            let input = Data((tracked.joined(separator: "\0") + "\0").utf8)
            _ = try await GitProcess.run(["checkout-index", "--prefix=" + checkout.path + "/", "-z", "--stdin"], at: root, timeout: nil, input: input, indexFile: index, cancellable: true)
        }
        let contents = try localFiles(paths, in: checkout, fingerprints: true)
        return try zip(files, contents).map { file, target in
            guard let mode = modes[file.path] else { return LocalFileState(path: file.path, data: nil, permissions: nil) }
            if mode == "120000", target.symbolicLink != nil { return target }
            guard let digest = target.digest else { throw GitFailure("The target is not a regular file: \(file.path)") }
            let permissions = ((file.permissions ?? 0o644) & ~0o111) | (mode == "100755" ? 0o111 : 0)
            return LocalFileState(path: file.path, data: nil, permissions: permissions, digest: digest)
        }
    }

    func makeLocalScratch() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("GitPico-local-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return directory
    }

    func pinLocalIndex(_ data: Data?, id: UUID, side: String) async throws {
        let directory = try makeLocalScratch(); defer { try? FileManager.default.removeItem(at: directory) }
        let index = try await scratchIndex(data, in: directory)
        let tree = try await GitProcess.run(["write-tree"], at: root, indexFile: index).text.trimmingCharacters(in: .newlines)
        _ = try await GitProcess.run(["update-ref", "refs/gitpico/local-changes/\(id.uuidString.lowercased())/\(side)", tree], at: root)
    }

    func saveLocalBackup(_ record: LocalChangeBackup) async throws {
        let folder = record.diskBacked == true ? "discard-v2" : "local-changes"
        let url = try await gitPicoURL("\(folder)/\(record.id.uuidString).json")
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        let temporary = directory.appendingPathComponent(".pending-" + UUID().uuidString)
        let descriptor = Darwin.open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close(); try? FileManager.default.removeItem(at: temporary) }
        try handle.write(contentsOf: JSONEncoder().encode(record)); try handle.synchronize()
        guard Darwin.rename(temporary.path, url.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    /// The backup is durable before any worktree or real-index write.
    @discardableResult public func applyLocalChange(_ plan: LocalChangePlan) async throws -> LocalChangeBackup {
        guard plan.repository == root.path, try await headPosition() == plan.head else { throw GitFailure("The repository or HEAD changed. Reopen the preview.") }
        let workspace = plan.discardWorkspace
        try validateLocalStates(plan.before, plan.after, diskBacked: workspace != nil)
        guard plan.paths == plan.before.map(\.path) else { throw GitFailure("Invalid local change plan.") }
        try await requireLocalChangeSupport(plan.paths, allowStructural: true)
        let indexURL = try await localIndexURL()
        guard try readLocalIndex(indexURL) == plan.beforeIndex, try localFiles(plan.paths, fingerprints: workspace != nil) == plan.before else {
            throw GitFailure("Files or staging changed after the preview. Reopen it before continuing.")
        }
        let storage = workspace == nil ? nil : try await discardStorage(plan.id)
        defer { storage?.unlock() }
        if let storage, FileManager.default.fileExists(atPath: storage.journal.path) {
            throw GitFailure("The selection changed. Refresh and select changed files again.")
        }
        var journalSaved = false
        defer {
            if !journalSaved { storage?.removeUnpublishedContents(plan.before) }
        }
        let replacements = try workspace.map { workspace in
            try prepareDiscardReplacements(before: plan.before, after: plan.after, sources: workspace.checkout, restoring: false)
        }
        if let storage { try saveDiscardContents(plan.before, after: plan.after, in: storage.directory) }
        try await pinLocalIndex(plan.beforeIndex, id: plan.id, side: "before")
        try await pinLocalIndex(plan.afterIndex, id: plan.id, side: "after")
        var record = LocalChangeBackup(plan)
        try await commitLocalFiles(before: plan.before, after: plan.after, indexURL: indexURL, beforeIndex: plan.beforeIndex, afterIndex: plan.afterIndex, replacements: replacements) {
            guard try await self.headPosition() == plan.head, try await self.currentOperation() == .none else { throw GitFailure("HEAD or the Git operation changed. No local changes were written.") }
            try await self.saveLocalBackup(record)
            journalSaved = true
        }
        record.mark("applied")
        try await saveLocalBackup(record)
        return record
    }

    func commitLocalFiles(before: [LocalFileState], after: [LocalFileState], indexURL: URL, beforeIndex: Data?, afterIndex: Data?, replacements: DiscardReplacements?, beforeWriting: () async throws -> Void) async throws {
        let lockURL = URL(fileURLWithPath: indexURL.path + ".lock")
        let descriptor = Darwin.open(lockURL.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else {
            if errno == EEXIST { throw GitFailure("Git's index is locked. Wait for the other Git operation and retry.") }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        var ownsLock = true
        defer { Darwin.close(descriptor); if ownsLock { try? FileManager.default.removeItem(at: lockURL) } }
        guard try readLocalIndex(indexURL) == beforeIndex, try localFiles(before.map(\.path), fingerprints: replacements != nil) == before else {
            throw GitFailure("Files or staging changed. No local changes were written.")
        }
        if beforeIndex != afterIndex, let afterIndex {
            let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: false)
            try handle.write(contentsOf: afterIndex)
            try handle.synchronize()
        }
        func replace(_ old: LocalFileState, with new: LocalFileState) throws {
            if let replacements {
                try replacements.exchange(at: validateLocalPath(old.path, allowLeafLink: true), from: old, to: new)
            } else {
                try writeLocalFile(new)
            }
        }
        try await beforeWriting()
        var written: [Int] = []
        do {
            for index in after.indices where before[index] != after[index] {
                guard try localFiles([before[index].path], fingerprints: replacements != nil).first == before[index] else { throw GitFailure("A file changed during the operation. Recovery was retained.") }
                try replace(before[index], with: after[index]); written.append(index)
            }
            if beforeIndex != afterIndex {
                if afterIndex != nil {
                    guard Darwin.rename(lockURL.path, indexURL.path) == 0 else { throw GitFailure("Unable to install the updated index. Recovery was retained.") }
                    ownsLock = false
                } else { try FileManager.default.removeItem(at: indexURL) }
            }
        } catch {
            for index in written.reversed() {
                // Never roll back a new external edit.
                if (try? localFiles([after[index].path], fingerprints: replacements != nil).first) == after[index] { try? replace(after[index], with: before[index]) }
            }
            throw error
        }
    }

    public func localChangeBackups() async throws -> [LocalChangeBackup] {
        var records: [LocalChangeBackup] = []
        for folder in ["local-changes", "discard-v2"] {
            let directory = try await gitPicoURL(folder)
            guard FileManager.default.fileExists(atPath: directory.path) else { continue }
            let urls = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            for url in urls where url.pathExtension == "json" {
                guard let value = try await loadRecovery(LocalChangeBackup.self, name: folder + "/" + url.lastPathComponent),
                      value.repository == root.path, (value.diskBacked == true) == (folder == "discard-v2") else { throw GitFailure("An invalid local recovery record was found.") }
                try validateLocalStates(value.before, value.after, diskBacked: value.diskBacked == true)
                records.append(value)
            }
        }
        return records.sorted { $0.date > $1.date }
    }

    // Index stat-cache refreshes are not staging changes. Compare modes, objects,
    // stages, names and entry flags, while ignoring ctime/mtime/inode caches.
    func localIndexSignature(_ data: Data?) async throws -> [Data] {
        let directory = try makeLocalScratch(); defer { try? FileManager.default.removeItem(at: directory) }
        let index = try await scratchIndex(data, in: directory)
        let output = try await GitProcess.run(["ls-files", "--stage", "--debug", "-z"], at: root, indexFile: index).data
        var cursor = output.startIndex, result: [Data] = []
        while cursor < output.endIndex {
            guard let end = output[cursor...].firstIndex(of: 0) else { throw GitFailure("Invalid index metadata.") }
            result.append(Data(output[cursor..<end])); cursor = end + 1
            var metadata = ""
            for _ in 0..<5 {
                guard let newline = output[cursor...].firstIndex(of: 10) else { throw GitFailure("Incomplete index metadata.") }
                metadata = String(decoding: output[cursor..<newline], as: UTF8.self); cursor = newline + 1
            }
            guard let range = metadata.range(of: "\tflags: ") else { throw GitFailure("Unsupported index flag metadata.") }
            result.append(Data(metadata[range.upperBound...].utf8))
        }
        return result
    }

    public func restoreLocalChanges(_ id: UUID) async throws {
        let newJournal = try await gitPicoURL("discard-v2/\(id.uuidString).json")
        let streamed = FileManager.default.fileExists(atPath: newJournal.path)
        let storage = streamed ? try await discardStorage(id) : nil
        defer { storage?.unlock() }
        let folder = streamed ? "discard-v2" : "local-changes"
        guard var record = try await loadRecovery(LocalChangeBackup.self, name: "\(folder)/\(id.uuidString).json"), (record.diskBacked == true) == streamed, record.id == id, record.repository == root.path, record.state != "restored" else {
            throw GitFailure("The recovery record is missing or already restored.")
        }
        try validateLocalStates(record.before, record.after, diskBacked: streamed)
        guard ["prepared", "applied"].contains(record.state) || (streamed && record.state == "restoring") else { throw GitFailure("Invalid local recovery state.") }
        try await requireLocalChangeSupport(record.paths, allowStructural: true)
        guard try await headPosition() == record.head else { throw GitFailure("HEAD changed since this backup. Return to the original branch and commit before restoring.") }
        let indexURL = try await localIndexURL(), index = try readLocalIndex(indexURL), current = try localFiles(record.paths, fingerprints: streamed)
        let interrupted = record.state == "prepared" || record.state == "restoring"
        let matches = interrupted
            ? zip(current.indices, current).allSatisfy { $0.1 == record.before[$0.0] || $0.1 == record.after[$0.0] }
            : current == record.after
        let signature = try await localIndexSignature(index)
        let expectedSignature = try await localIndexSignature(record.afterIndex)
        let beforeSignature = interrupted ? try await localIndexSignature(record.beforeIndex) : nil
        guard matches, signature == expectedSignature || signature == beforeSignature else {
            throw GitFailure("New file or index changes would be overwritten. Commit or move them aside before restoring this backup.")
        }
        guard try await headPosition() == record.head, try await currentOperation() == .none else { throw GitFailure("HEAD or the Git operation changed during recovery.") }
        let replacements = try storage.map { try prepareDiscardReplacements(before: current, after: record.before, sources: $0.directory, restoring: true) }
        try await commitLocalFiles(before: current, after: record.before, indexURL: indexURL, beforeIndex: index,
                                   afterIndex: record.beforeIndex == record.afterIndex ? index : record.beforeIndex, replacements: replacements) {
            guard try await self.headPosition() == record.head, try await self.currentOperation() == .none else {
                throw GitFailure("HEAD or the Git operation changed during recovery.")
            }
            if streamed {
                record.mark("restoring")
                try await self.saveLocalBackup(record)
            }
        }
        record.mark("restored")
        try await saveLocalBackup(record)
    }
}

