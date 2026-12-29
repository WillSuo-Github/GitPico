import Foundation
import GitCore

extension RepositoryStore {
    func startAutomaticRefresh() {
        stopAutomaticRefresh()
        guard let repository else { return }
        let token = repositoryToken
        automaticMonitorTask = Task { [weak self] in
            do {
                let paths = try await repository.observationPaths()
                guard let self, !Task.isCancelled, self.repositoryToken == token else { return }
                self.fileMonitor = RepositoryFileMonitor(paths: paths) { [weak self] in
                    Task { @MainActor in
                        guard let self, self.repositoryToken == token else { return }
                        self.requestAutomaticRefresh()
                    }
                }
                if self.fileMonitor?.isRunning != true { self.automaticRefreshError = String(localized: "File monitoring could not start. Use Refresh to update this repository.") }
                else { self.requestAutomaticRefresh() } // Reconcile edits made while FSEvents was starting.
            } catch { self?.automaticRefreshError = error.localizedDescription }
        }
    }
    func stopAutomaticRefresh() {
        automaticMonitorTask?.cancel(); automaticMonitorTask = nil; fileMonitor = nil
        automaticRefreshTask?.cancel(); automaticRefreshTask = nil
        automaticRefreshPending = false; deferredAutomaticRefresh = false; automaticRefreshEpoch = UUID()
    }
    func fetchInBackground() async {
        _ = await performBackgroundFetch()
    }
    func performBackgroundFetch(allowWhileChoosingRepository: Bool = false) async -> Bool {
        guard !isBusy, !isFetching, !isAutomaticallyRefreshing, (allowWhileChoosingRepository || !isChoosingRepository), let repository, snapshot?.remotes.isEmpty == false, let journal = networkActivity, let reservation = journal.reserveBackgroundFetch() else { return false }
        let token = repositoryToken
        let started = Date()
        lastBackgroundFetch = started; isBackgroundFetching = true
        defer {
            journal.releaseBackgroundFetch(reservation)
            isBackgroundFetching = false
            if token == repositoryToken { requestAutomaticRefresh() }
        }
        var startedNetwork = false
        do {
            let custom = try await GitProcess.run(["config", "--get", "core.sshCommand"], at: repository.root, allowed: [0,1]).text.trimmingCharacters(in: .newlines)
            guard token == repositoryToken else { return false }
            let ssh = ProcessInfo.processInfo.environment["GIT_SSH_COMMAND"] ?? (custom.isEmpty ? "/usr/bin/ssh" : custom)
            let context = authentication.networkContext(
                activity: journal,
                nonInteractive: true,
                sshCommand: ssh,
                backgroundReservation: reservation
            )
            startedNetwork = true
            try await GitNetworkContexts.$current.withValue(context) { try await repository.sync(.fetch, timeout: 120) }
        } catch {
            if !startedNetwork {
                let root = await repository.root
                journal.receive(GitNetworkEvent(id: UUID(), command: "fetch", repository: root.lastPathComponent, repositoryPath: root.path, started: started, phase: .failed, output: String(localized: "Background Fetch could not start. \(GitLogRedaction.clean(error.localizedDescription))"), cancellation: GitNetworkCancellation()))
            }
        }
        return true
    }
    func refreshAfterFetch(expectedToken: UUID) async -> String? {
        for _ in 0..<3 {
            while isBusy {
                guard expectedToken == repositoryToken else { return nil }
                if let pendingTask = operationTask { await pendingTask.value }
                else { try? await Task.sleep(for: .milliseconds(20)) }
            }
            guard expectedToken == repositoryToken, let repository, let previous = snapshot else { return nil }
            let epoch = automaticRefreshEpoch
            do {
                if let ref = destination.ref, (try? await repository.commit(at: ref)) == nil {
                    guard expectedToken == repositoryToken else { return nil }
                    if isBusy || epoch != automaticRefreshEpoch { continue }
                    destination = .history; selectedCommit = nil; commitDetail = nil
                }
                let value = try await repository.observedSnapshot(from: previous)
                let remotes = try await repository.remoteConfigurations()
                let refOrganization = try await repository.referenceOrganization()
                guard expectedToken == repositoryToken else { return nil }
                if isBusy || epoch != automaticRefreshEpoch { continue }
                let historyChanged = value.references != previous.references || value.head != previous.head
                let changesChanged = value.changes != previous.changes
                let metadataChanged = historyChanged || value.remotes != previous.remotes || value.stashes != previous.stashes || value.operation != previous.operation || value.identity.name != previous.identity.name || value.identity.email != previous.identity.email
                snapshot = value
                managedRemotes = remotes
                organization = refOrganization
                metadataDirty.subtract([.remotes, .organization])
                if historyChanged { clearHistoryCache() }
                if metadataChanged {
                    metadataEpoch = UUID(); metadataTask?.cancel(); metadataDirty.formUnion([.worktrees, .submodules, .workflow, .stashes])
                }
                if changesChanged || historyChanged { await rebuildWorkingList() }
                guard expectedToken == repositoryToken else { return nil }
                if isBusy || epoch != automaticRefreshEpoch { continue }
                if let file = currentChange, !file.isConflicted, changesChanged {
                    workingDiffRequest = nil
                    selectChange(file, staged: file.isStaged && (!file.isUnstaged || stagedDiff))
                }
                if isHistoryDestination { requestHistory() }
                requestDeferredMetadata(destination)
                lastUpdated = Date(); automaticRefreshError = nil
                return nil
            } catch {
                guard expectedToken == repositoryToken else { return nil }
                if isBusy || epoch != automaticRefreshEpoch { continue }
                return String(localized: "Repository refresh failed. \(error.localizedDescription)")
            }
        }
        return nil
    }
    func requestAutomaticRefresh(bypassVisibilityDeferral: Bool = false) {
        guard repository != nil else { return }
        if !bypassVisibilityDeferral, workspace?.shouldDeferAutomaticRefresh(for: self) == true {
            deferredAutomaticRefresh = true
            return
        }
        deferredAutomaticRefresh = false
        automaticRefreshPending = true
        guard !isBusy, !isAutomaticallyRefreshing, automaticRefreshTask == nil else { return }
        automaticRefreshTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            guard let self else { return }
            self.automaticRefreshTask = nil
            await self.refreshAutomatically()
        }
    }
    func flushDeferredAutomaticRefreshIfNeeded() {
        guard deferredAutomaticRefresh else { return }
        requestAutomaticRefresh()
    }
    func refreshAutomatically() async {
        guard !isBusy, !isAutomaticallyRefreshing, let repository, let previous = snapshot else { return }
        let token = repositoryToken, epoch = automaticRefreshEpoch
        automaticRefreshPending = false; deferredAutomaticRefresh = false; isAutomaticallyRefreshing = true
        defer {
            isAutomaticallyRefreshing = false
            if automaticRefreshPending { requestAutomaticRefresh() }
        }
        do {
            let value = try await repository.observedSnapshot(from: previous)
            guard !Task.isCancelled, token == repositoryToken, epoch == automaticRefreshEpoch, !isBusy else { return }
            let historyChanged = value.references != previous.references || value.head != previous.head
            let changesChanged = value.changes != previous.changes
            let metadataChanged = historyChanged || value.remotes != previous.remotes || value.stashes != previous.stashes || value.operation != previous.operation || value.identity.name != previous.identity.name || value.identity.email != previous.identity.email
            let snapshotChanged = changesChanged || metadataChanged || value.ahead != previous.ahead || value.behind != previous.behind
            if snapshotChanged { snapshot = value }
            if historyChanged || value.operation != previous.operation {
                let undo = try await repository.undoAvailability()
                let progress = value.operation == .rebase ? try await repository.rebaseProgress() : nil
                let recovery = try await repository.automaticStashRecord()
                guard token == repositoryToken, epoch == automaticRefreshEpoch, !isBusy else { return }
                undoAvailability = undo; rebaseProgress = progress; automaticStash = recovery
            }
            if metadataChanged {
                metadataEpoch = UUID(); metadataTask?.cancel(); metadataDirty.formUnion(DeferredMetadata.allCases)
            } else { metadataDirty.formUnion([.submodules, .workflow]) }
            if historyChanged { clearHistoryCache() }
            var workingFilesChanged = false
            if showAllFiles || showIgnoredFiles || showAssumeUnchanged {
                let files = try await repository.workingFiles(includeIgnored: showIgnoredFiles)
                guard token == repositoryToken, epoch == automaticRefreshEpoch, !isBusy else { return }
                if workingFileEntries != files {
                    workingFileEntries = files
                    workingFilesChanged = true
                }
            }
            if changesChanged || historyChanged || workingFilesChanged { await rebuildWorkingList() }
            guard token == repositoryToken, epoch == automaticRefreshEpoch, !isBusy else { return }
            var refreshedCurrentChange = false
            if let file = currentChange, !file.isConflicted {
                workingDiffRequest = nil
                selectChange(file, staged: file.isStaged && (!file.isUnstaged || stagedDiff))
                refreshedCurrentChange = true
            }
            if historyChanged, isHistoryDestination { requestHistory() }
            if snapshotChanged || metadataChanged || workingFilesChanged || destination == .submodules || destination == .worktrees || destination == .branchesReview {
                requestDeferredMetadata(destination)
            }
            if snapshotChanged || workingFilesChanged || refreshedCurrentChange || automaticRefreshError != nil || lastUpdated == nil {
                lastUpdated = Date()
            }
            automaticRefreshError = nil
        } catch {
            guard token == repositoryToken, epoch == automaticRefreshEpoch else { return }
            automaticRefreshError = error.localizedDescription
        }
    }
}
