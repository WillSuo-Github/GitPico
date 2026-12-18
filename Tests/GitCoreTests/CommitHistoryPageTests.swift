import Foundation
import Testing
@testable import GitCore

@Test func historyPageUsesImmutableTipAndBoundedPagination() async throws {
    let f = try await Fixture.make(); defer { f.clean() }
    for i in 1...4 { try await f.git(["commit", "--allow-empty", "-m", "Message \(i)"]) }
    let revision = try await f.repo.resolveHistory("refs/heads/main")
    try await f.git(["commit", "--allow-empty", "-m", "After resolution"])
    var options = HistoryOptions(); options.limit = 2
    let page = try await f.repo.historyPage(at: revision, options: options)
    #expect(page.commits.map(\.subject) == ["Message 4", "Message 3"])
    #expect(page.hasMore && page.totalCount == nil)
    options.limit = 20
    let complete = try await f.repo.historyPage(at: revision, options: options)
    #expect(complete.commits.count == 5 && !complete.hasMore && complete.totalCount == 5)
    options.query = "message 3"
    #expect(try await f.repo.historyPage(at: revision, options: options).commits.map(\.subject) == ["Message 3"])
}
@Test func historyPageAllReferencesAndFirstParentHandleMergeAndAnnotatedTag() async throws {
    let f = try await Fixture.make(); defer { f.clean() }
    try await f.git(["checkout", "-b", "topic"])
    try await f.git(["commit", "--allow-empty", "-m", "Topic change"])
    try await f.git(["tag", "-a", "v1", "-m", "Tag"])
    try await f.git(["checkout", "main"])
    try await f.git(["commit", "--allow-empty", "-m", "Main change"])
    try await f.git(["merge", "--no-ff", "topic", "-m", "Merge topic"])
    let all = try await f.repo.resolveHistory(nil)
    #expect(try await f.repo.historyPage(at: all).commits.count == 4)
    let revision = try await f.repo.resolveHistory("refs/heads/main")
    var options = HistoryOptions(); options.firstParent = true; options.sortByDate = true
    #expect(try await f.repo.historyPage(at: revision, options: options).commits.map(\.subject) == ["Merge topic", "Main change", "Initial | commit"])
    let tag = try await f.repo.resolveHistory("refs/tags/v1")
    #expect(try await f.repo.historyPage(at: tag).commits.first?.subject == "Topic change")
}
@Test func historyPageUnbornAndInvalidInputs() async throws {
    let f = try await Fixture.make(initialCommit: false); defer { f.clean() }
    let revision = try await f.repo.resolveHistory(nil)
    #expect(try await f.repo.historyPage(at: revision).totalCount == 0)
    await #expect(throws: GitFailure.self) { try await f.repo.resolveHistory("--all") }
    await #expect(throws: GitFailure.self) { try await f.repo.historyPage(at: .reference("bad", hash: "--all")) }
    var options = HistoryOptions(); options.limit = 20_001
    await #expect(throws: GitFailure.self) { try await f.repo.historyPage(at: revision, options: options) }
}
@Test func localBranchHistoryIncludesIncomingCommitsFromItsConfiguredUpstream() async throws {
    let f = try await Fixture.make(); defer { f.clean() }
    let local = "refs/heads/main", upstream = "refs/remotes/team/releases/current"
    try await f.git(["remote", "add", "team", f.url.path])
    try await f.git(["config", "branch.main.remote", "team"])
    try await f.git(["config", "branch.main.merge", "refs/heads/releases/current"])
    try await f.git(["checkout", "--detach"])
    try await f.git(["commit", "--allow-empty", "-m", "Incoming one"])
    try await f.git(["commit", "--allow-empty", "-m", "Incoming two"])
    try await f.git(["update-ref", upstream, "HEAD"])
    try await f.git(["checkout", "main"])
    let revision = try await f.repo.resolveHistory(local)
    let page = try await f.repo.historyPage(at: revision)
    #expect(page.commits.map(\.subject) == ["Incoming two", "Incoming one", "Initial | commit"])
    #expect(page.incomingHashes == Set(page.commits.prefix(2).map(\.hash)))
    #expect(page.commits.first?.decorations.contains("team/releases/current") == true)
    #expect(page.commits.last?.decorations.contains("HEAD -> main") == true)
    let snapshot = try await f.repo.snapshot(ref: local)
    #expect(snapshot.behind == 2)
    #expect(snapshot.commits.map(\.hash) == page.commits.map(\.hash))
    var options = HistoryOptions()
    options.limit = 2
    let limited = try await f.repo.historyPage(at: revision, options: options)
    #expect(limited.hasMore && limited.incomingHashes == page.incomingHashes)
    options.query = "hash:" + (try #require(page.commits.first)).shortHash
    let matching = try await f.repo.historyPage(at: revision, options: options)
    #expect(matching.commits.map(\.subject) == ["Incoming two"])
    #expect(matching.incomingHashes == Set(matching.commits.map(\.hash)))
    #expect(matching.outgoingHashes.isEmpty)

    try await f.git(["commit", "--allow-empty", "-m", "Outgoing one"])
    try await f.git(["commit", "--allow-empty", "-m", "Outgoing two"])
    let diverged = try await f.repo.resolveHistory(local)
    let divergedPage = try await f.repo.historyPage(at: diverged)
    #expect(divergedPage.incomingHashes == page.incomingHashes)
    let outgoing = divergedPage.commits.filter { $0.subject.hasPrefix("Outgoing ") }
    #expect(outgoing.count == 2 && divergedPage.outgoingHashes == Set(outgoing.map(\.hash)))
    options.query = "hash:" + (try #require(outgoing.first)).shortHash
    let outgoingMatch = try await f.repo.historyPage(at: diverged, options: options)
    #expect(outgoingMatch.outgoingHashes == Set(outgoing.prefix(1).map(\.hash)))
    #expect(outgoingMatch.incomingHashes.isEmpty)
    let remotePage = try await f.repo.historyPage(at: f.repo.resolveHistory(upstream))
    #expect(remotePage.outgoingHashes.isEmpty && remotePage.incomingHashes.isEmpty)

    // In All Branches, mark only the current branch's incoming/outgoing commits without
    // graying out unrelated local branches or other remote refs.
    try await f.git(["checkout", "-b", "topic", "HEAD~2"])
    try await f.git(["commit", "--allow-empty", "-m", "Topic only"])
    try await f.git(["checkout", "--detach", "HEAD~1"])
    try await f.git(["commit", "--allow-empty", "-m", "Other remote"])
    try await f.git(["update-ref", "refs/remotes/team/other", "HEAD"])
    try await f.git(["checkout", "main"])
    let allRevision = try await f.repo.resolveHistory(nil)
    let allPage = try await f.repo.historyPage(at: allRevision)
    #expect(allPage.incomingHashes == page.incomingHashes)
    #expect(allPage.outgoingHashes == Set(outgoing.map(\.hash)))
    let topicCommit = try #require(allPage.commits.first { $0.subject == "Topic only" })
    let otherRemoteCommit = try #require(allPage.commits.first { $0.subject == "Other remote" })
    #expect(!allPage.incomingHashes.contains(topicCommit.hash) && !allPage.outgoingHashes.contains(topicCommit.hash))
    #expect(!allPage.incomingHashes.contains(otherRemoteCommit.hash) && !allPage.outgoingHashes.contains(otherRemoteCommit.hash))

    // Detached HEAD has no active tracking branch in All Branches.
    try await f.git(["checkout", "--detach"])
    let detachedAllPage = try await f.repo.historyPage(at: f.repo.resolveHistory(nil))
    #expect(detachedAllPage.incomingHashes.isEmpty && detachedAllPage.outgoingHashes.isEmpty)
    try await f.git(["checkout", "main"])

    try await f.git(["update-ref", "-d", upstream])
    let gone = try await f.repo.resolveHistory(local)
    #expect(gone.identity != diverged.identity)
    let gonePage = try await f.repo.historyPage(at: gone)
    #expect(gonePage.commits.map(\.subject) == ["Outgoing two", "Outgoing one", "Initial | commit"])
    #expect(gonePage.outgoingHashes.isEmpty && gonePage.incomingHashes.isEmpty)
    let goneAll = try await f.repo.resolveHistory(nil)
    #expect(goneAll.identity != allRevision.identity)
    let goneAllPage = try await f.repo.historyPage(at: goneAll)
    #expect(goneAllPage.outgoingHashes.isEmpty && goneAllPage.incomingHashes.isEmpty)
}
@Test func historyReadHonorsCancellationBeforeLaunching() async throws {
    let f = try await Fixture.make(); defer { f.clean() }
    let task = Task {
        withUnsafeCurrentTask { $0?.cancel() }
        return try await GitProcess.run(["rev-parse", "HEAD"], at: f.url, cancellable: true)
    }
    await #expect(throws: CancellationError.self) { try await task.value }
}
