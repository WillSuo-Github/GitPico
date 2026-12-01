import CryptoKit
import Darwin
import Foundation

/// Keeps filtered checkout bytes alive only while a discard preview is in use.
final class DiscardWorkspace: Sendable {
    let directory: URL
    let checkout: URL

    init(directory: URL) throws {
        self.directory = directory
        checkout = directory.appendingPathComponent("checkout")
        try FileManager.default.createDirectory(at: checkout, withIntermediateDirectories: false)
    }

    deinit { try? FileManager.default.removeItem(at: directory) }
}

/// Reads the literal bytes, including for paths with Git clean/smudge filters.
func streamDiscardFile(_ source: URL, to destination: FileHandle? = nil) throws -> String {
    let fd = Darwin.open(source.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
    guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    let input = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { try? input.close() }
    var status = stat()
    guard fstat(fd, &status) == 0, status.st_mode & S_IFMT == S_IFREG, status.st_nlink == 1 else {
        throw GitFailure("Choose regular files for this operation: \(source.lastPathComponent)")
    }
    var digest = SHA256()
    while let block = try input.read(upToCount: 1024 * 1024), !block.isEmpty {
        digest.update(data: block)
        if let destination {
            try block.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
                guard let base = bytes.baseAddress else { return }
                var offset = 0
                while offset < bytes.count {
                    let written = Darwin.write(destination.fileDescriptor, base + offset, bytes.count - offset)
                    if written < 0 && errno == EINTR { continue }
                    guard written > 0 else { throw POSIXError(written == 0 ? .EIO : POSIXErrorCode(rawValue: errno) ?? .EIO) }
                    offset += written
                }
            }
        }
    }
    return digest.finalize().map { String(format: "%02x", $0) }.joined()
}

private func copyDiscardFile(_ source: URL, to destination: URL, matching state: LocalFileState, mode: mode_t) throws {
    let fd = Darwin.open(destination.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
    guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    let output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { try? output.close() }
    guard try streamDiscardFile(source, to: output) == state.digest else {
        throw GitFailure("Files or staging changed after the preview. Reopen it before continuing.")
    }
    guard fchmod(fd, mode) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    try output.synchronize()
}

/// Stage every replacement on its destination volume before the first worktree edit.
/// A swap retains the displaced inode so rollback requires no second content copy.
final class DiscardReplacements {
    private var directories: [dev_t: URL] = [:]
    private var slots: [String: URL] = [:]

    deinit {
        for url in directories.values { try? FileManager.default.removeItem(at: url) }
    }

    func prepare(_ state: LocalFileState, at target: URL, source: URL?) throws {
        let manager = FileManager.default
        var ancestor = target.deletingLastPathComponent()
        while !manager.fileExists(atPath: ancestor.path) { ancestor.deleteLastPathComponent() }
        var metadata = stat()
        guard stat(ancestor.path, &metadata) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let directory: URL
        if let existing = directories[metadata.st_dev] {
            directory = existing
        } else {
            directory = try manager.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: ancestor, create: true)
            directories[metadata.st_dev] = directory
        }
        let slot = directory.appendingPathComponent(UUID().uuidString)
        if let source {
            try copyDiscardFile(source, to: slot, matching: state, mode: mode_t(state.permissions ?? 0o644))
        } else if let link = state.symbolicLink {
            try manager.createSymbolicLink(atPath: slot.path, withDestinationPath: link)
        } else if state.digest != nil {
            throw GitFailure("Invalid local recovery file records.")
        }
        slots[state.path] = slot
    }

    func exchange(at target: URL, from before: LocalFileState, to after: LocalFileState) throws {
        guard let slot = slots[before.path] else { throw GitFailure("Invalid local recovery file records.") }
        let existed = before.digest != nil || before.symbolicLink != nil
        let existsAfter = after.digest != nil || after.symbolicLink != nil
        let result: Int32
        if existed && existsAfter {
            result = renamex_np(slot.path, target.path, UInt32(RENAME_SWAP))
        } else if existsAfter {
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            result = renamex_np(slot.path, target.path, UInt32(RENAME_EXCL))
        } else {
            result = renamex_np(target.path, slot.path, UInt32(RENAME_EXCL))
        }
        guard result == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }
}

extension GitRepository {
    func prepareDiscardReplacements(before: [LocalFileState], after: [LocalFileState], sources: URL, restoring: Bool) throws -> DiscardReplacements {
        let replacements = DiscardReplacements()
        for (old, new) in zip(before, after) where old != new {
            let target = try validateLocalPath(new.path, allowLeafLink: true)
            let source = try new.digest.map { digest in
                restoring ? sources.appendingPathComponent(digest) : try validateLocalPath(new.path, in: sources)
            }
            try replacements.prepare(new, at: target, source: source)
        }
        return replacements
    }

    func saveDiscardContents(_ before: [LocalFileState], after: [LocalFileState], in directory: URL) throws {
        var saved: Set<String> = []
        for (old, new) in zip(before, after) where old != new {
            guard let digest = old.digest, saved.insert(digest).inserted else { continue }
            let source = try validateLocalPath(old.path)
            let destination = directory.appendingPathComponent(digest)
            let temporary = directory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: temporary) }
            try copyDiscardFile(source, to: temporary, matching: old, mode: 0o600)
            guard rename(temporary.path, destination.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
    }
}

/// Serialize a single record across windows and processes, including the journal transitions.
struct DiscardStorage {
    let directory: URL
    let journal: URL
    let descriptor: Int32

    func unlock() { Darwin.close(descriptor) }

    func removeUnpublishedContents(_ states: [LocalFileState]) {
        // Keep the directory inode stable for competing lock acquisitions.
        for digest in Set(states.compactMap(\.digest)) {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(digest))
        }
    }
}

extension GitRepository {
    func discardStorage(_ id: UUID) async throws -> DiscardStorage {
        let directory = try await gitPicoURL("discard-v2/" + id.uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let fd = Darwin.open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            Darwin.close(fd)
            throw GitFailure("Another management operation is running. Wait for it before retrying.")
        }
        return DiscardStorage(directory: directory, journal: directory.deletingLastPathComponent().appendingPathComponent(id.uuidString + ".json"), descriptor: fd)
    }
}
