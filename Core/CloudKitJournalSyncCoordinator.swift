import CryptoKit
import Foundation

extension Notification.Name {
    static let financesCloudKitRemoteChange = Notification.Name("FinancesCloudKitRemoteChange")
    static let financesCloudKitPushRegistrationSucceeded = Notification.Name("FinancesCloudKitPushRegistrationSucceeded")
    static let financesCloudKitPushRegistrationFailed = Notification.Name("FinancesCloudKitPushRegistrationFailed")
}

struct CloudKitSyncDependencies: Sendable {
    var configuration: @Sendable () -> CloudKitSyncConfiguration?
    var makeClient: @Sendable (CloudKitSyncConfiguration) throws -> any CloudKitSyncTransport
    var automaticTriggersEnabled = true
    var now: @Sendable () -> Date = { Date() }
    /// Shorter than iOS's background execution allowance; injectable for deterministic tests.
    var backgroundRefreshDeadline: @Sendable () async throws -> Void = { try await Task.sleep(for: .seconds(20)) }
    /// Waits out a failed pass's pause before the one scheduled retry.
    var waitForRetry: @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }

    /// Optional instrumentation runs after a database operation is admitted.
    var beforeDatabaseOperation: (@Sendable () -> Void)? = nil

    static let live = Self(
        configuration: { CloudKitSyncConfiguration.availableConfiguration() },
        makeClient: { try CloudKitSyncClient(configuration: $0) }
    )
}

enum CloudKitBackgroundRefreshOutcome: Equatable, Sendable {
    case newData, noData, failed
}

/// Registration success is acknowledged by the platform delegate, not by the request call.
struct CloudKitPushRegistrationState: Equatable {
    enum Phase: Equatable { case idle, requesting, registered, retryAfter(Date) }
    private(set) var phase: Phase = .idle
    private var failures = 0
    mutating func beginIfNeeded(at now: Date) -> Bool {
        switch phase {
        case .requesting, .registered: return false
        case .retryAfter(let deadline) where now < deadline: return false
        case .idle, .retryAfter: phase = .requesting; return true
        }
    }
    mutating func succeeded() {
        // APNs callbacks have no attempt ID. A success while the current
        // registration intent is enabled also supersedes a stale failure.
        guard phase != .idle else { return }
        phase = .registered; failures = 0
    }
    mutating func failed(at now: Date) {
        guard phase == .requesting else { return }
        failures = min(failures + 1, 5)
        phase = .retryAfter(now.addingTimeInterval(min(30 * pow(2, Double(failures - 1)), 300)))
    }
    @discardableResult mutating func stop() -> Bool {
        let requested = phase != .idle
        phase = .idle; failures = 0
        return requested
    }
}

/// Closing admission never waits for SQLite. An already admitted atomic operation
/// finishes, while queued operations are rejected. Explicit Off additionally drains
/// admitted work before the host persists its disabled setting.
final class CloudKitPersistenceGate: @unchecked Sendable {
    private let stateLock = NSLock()
    private let workLock = NSRecursiveLock()
    private var closed = false

    func closeAdmission() { stateLock.lock(); closed = true; stateLock.unlock() }
    func waitForAdmittedWork() { workLock.lock(); workLock.unlock() }
    func checkCancellation() throws {
        try Task.checkCancellation()
        stateLock.lock(); let canceled = closed; stateLock.unlock()
        if canceled { throw CancellationError() }
    }
    func whileActive<T>(_ body: () throws -> T) throws -> T {
        workLock.lock(); defer { workLock.unlock() }
        // This check is the admission point; cancellation after it permits only
        // this atomic operation to finish, without admitting its queued successor.
        try checkCancellation()
        return try body()
    }
}

@MainActor
private final class CloudKitBackgroundRefreshRequest {
    let id = UUID()
    var passID: UUID
    var waitsForFollowUp: Bool
    let initialRemoteChangeGeneration: UInt64
    var deadlineTask: Task<Void, Never>?
    private var outcome: CloudKitBackgroundRefreshOutcome?
    private var continuation: CheckedContinuation<CloudKitBackgroundRefreshOutcome, Never>?
    init(passID: UUID, waitsForFollowUp: Bool, generation: UInt64) {
        self.passID = passID; self.waitsForFollowUp = waitsForFollowUp; initialRemoteChangeGeneration = generation
    }
    func value() async -> CloudKitBackgroundRefreshOutcome {
        if let outcome { return outcome }
        return await withCheckedContinuation { continuation = $0 }
    }
    func finish(_ value: CloudKitBackgroundRefreshOutcome) {
        guard outcome == nil else { return }
        outcome = value; deadlineTask?.cancel(); deadlineTask = nil
        continuation?.resume(returning: value); continuation = nil
    }
}

/// Both app targets commit through their own local-save queue. No suspension is
/// permitted between reading the current journal, validation, and this commit.
@MainActor
protocol CloudKitJournalSyncHost: AnyObject {
    var cloudKitJournalData: JournalData { get }
    var cloudKitSQLiteStore: SQLiteJournalStore { get }
    func finishDeferredRecurrenceProjection()
    func cloudKitFlushLocalChanges() throws
    /// Same durability as `cloudKitFlushLocalChanges`, but the pass may suspend
    /// while the host's serial writer works instead of blocking the UI actor.
    func cloudKitFlushLocalChangesAsync() async throws
    func cloudKitValidate(_ candidate: JournalData) throws
    func cloudKitCommitRemote(_ records: [CloudKitSyncRecord], data: JournalData, contextKey: String, changeToken: Data?, receiptInstallationID: UUID?) throws
    func cloudKitCommitConflictResolution(id: String, keepLocal: Bool, data: JournalData, contextKey: String, receiptInstallationID: UUID?) throws
    func cloudKitCommitConflictResolutions(_ choices: [CloudKitConflictResolution], data: JournalData, contextKey: String, verifiedRemote: [String: CloudKitSyncRecord], receiptInstallationID: UUID?) throws
    func cloudKitAttachmentURL(for asset: AttachmentAsset) throws -> URL
    func cloudKitSyncDidUpdate(_ progress: CloudSyncProgress)
    func cloudKitSyncDidFail(_ message: String)
    func cloudKitSyncDidFinish(at date: Date) throws
    /// Same outcome as `cloudKitSyncDidFinish`, but the pass may suspend while
    /// the host's serial writer records the timestamp instead of blocking the
    /// UI actor at the end of every pass.
    func cloudKitSyncDidFinishAsync(at date: Date) async throws
}

extension CloudKitJournalSyncHost {
    func finishDeferredRecurrenceProjection() {}

    func cloudKitFlushLocalChangesAsync() async throws { try cloudKitFlushLocalChanges() }
    func cloudKitSyncDidFinishAsync(at date: Date) async throws { try cloudKitSyncDidFinish(at: date) }
}

/// Value-only journal snapshots cross the database queue without sharing mutable
/// model references. The models contain Foundation value types and arrays.
private struct CloudKitJournalSnapshot: @unchecked Sendable {
    let data: JournalData
}

@MainActor
final class CloudKitJournalSyncCoordinator {
    private weak var host: (any CloudKitJournalSyncHost)?
    private let dependencies: CloudKitSyncDependencies
    private var activeID: UUID?
    private var tasks: [UUID: Task<Void, Never>] = [:]
    private var client: (any CloudKitSyncTransport)?
    private var backupClients: [UUID: (client: any CloudKitSyncTransport, progress: Progress)] = [:]
    private var gate: CloudKitPersistenceGate?
    private var persistenceGates: [UUID: CloudKitPersistenceGate] = [:]
    private var reportsProgress = false
    private var needsFollowUp = false
    private var activePassIsBackgroundOwned = false
    private var backgroundRequests: [UUID: CloudKitBackgroundRefreshRequest] = [:]
    private var remoteChangeGeneration: UInt64 = 0
    /// A pause iCloud asked for. Always honored, even by a manual sync.
    private var serverPauseUntil: Date?
    /// Our own backoff after a transient failure. A manual sync, a restored
    /// network, or returning to the app clears it.
    private var localBackoffUntil: Date?
    private var failureCount = 0
    private var retryTask: Task<Void, Never>?
    private nonisolated static let databaseQueue = DispatchQueue(label: "Finances.CloudKit.database", qos: .utility)

    init(host: any CloudKitJournalSyncHost, dependencies: CloudKitSyncDependencies = .live) {
        self.host = host
        self.dependencies = dependencies
    }

    var isSyncing: Bool { activeID != nil }

    func synchronize(reportProgress: Bool = true, requireFollowUpIfBusy: Bool = true) {
        guard let host, host.cloudKitJournalData.syncEnabled else { return }
        if activeID != nil {
            // Manual, local-edit, and foreground work must survive a push deadline.
            activePassIsBackgroundOwned = false
            reportsProgress = reportsProgress || reportProgress
            needsFollowUp = needsFollowUp || requireFollowUpIfBusy
            return
        }
        _ = startPass(reportProgress: reportProgress, backgroundOwned: false)
    }

    @discardableResult
    private func startPass(reportProgress: Bool, backgroundOwned: Bool) -> UUID? {
        guard activeID == nil, let host, host.cloudKitJournalData.syncEnabled else { return nil }
        if let serverPauseUntil, serverPauseUntil > dependencies.now() {
            if reportProgress {
                host.cloudKitSyncDidUpdate(.failed(message: "Waiting for iCloud", detail: "iCloud requested a pause. Your changes remain saved on this device."))
            }
            return nil
        }
        if reportProgress { localBackoffUntil = nil }
        if let localBackoffUntil, localBackoffUntil > dependencies.now() { return nil }
        guard let configuration = dependencies.configuration() else {
            if reportProgress {
                let message = CloudKitSyncConfiguration().validationErrorForCurrentApplication()
                    ?? "CloudKit is not configured for this build."
                host.cloudKitSyncDidUpdate(.failed(message: "iCloud unavailable", detail: message))
                host.cloudKitSyncDidFail(message)
            }
            return nil
        }
        retryTask?.cancel(); retryTask = nil
        let id = UUID()
        let gate = CloudKitPersistenceGate()
        activeID = id
        activePassIsBackgroundOwned = backgroundOwned
        self.gate = gate
        persistenceGates[id] = gate
        reportsProgress = reportProgress
        tasks[id] = Task { [weak self] in
            guard let self else { return }
            await self.run(id: id, gate: gate, configuration: configuration)
        }
        return id
    }

    /// The network or the user is back, so an earlier transient failure says
    /// nothing about the next attempt.
    func clearLocalBackoff() { localBackoffUntil = nil }

    private func scheduleRetry() {
        retryTask?.cancel(); retryTask = nil
        guard dependencies.automaticTriggersEnabled, !activePassIsBackgroundOwned,
              let deadline = [serverPauseUntil, localBackoffUntil].compactMap({ $0 }).max() else { return }
        let delay = max(0, deadline.timeIntervalSince(dependencies.now())) + 0.5
        let wait = dependencies.waitForRetry
        retryTask = Task { [weak self] in
            do { try await wait(delay) } catch { return }
            guard !Task.isCancelled, let self else { return }
            self.retryTask = nil
            self.synchronize(reportProgress: false)
        }
    }

    /// Returns on its own deadline even if a joined manual transport ignores cancellation.
    /// Only a still-owned exact pass with no remaining push watchers may be canceled.
    func backgroundRefresh(isForeground: Bool = false) async -> CloudKitBackgroundRefreshOutcome {
        guard !Task.isCancelled, let host, host.cloudKitJournalData.syncEnabled else { return .noData }
        guard let request = registerBackgroundRequest(isForeground: isForeground) else { return .failed }
        let id = request.id
        return await withTaskCancellationHandler {
            await request.value()
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.finishBackgroundRequest(id, outcome: .noData, mayCancelOwnedPass: true)
            }
        }
    }

    /// Joins the active pass or starts one, bounded by the background deadline.
    private func registerBackgroundRequest(isForeground: Bool, followsActivePass: Bool = true) -> CloudKitBackgroundRefreshRequest? {
        let passID: UUID
        let waitsForFollowUp: Bool
        if let current = activeID {
            if isForeground {
                activePassIsBackgroundOwned = false
                // The foreground still needs the post-checkpoint fetch even if
                // the APNs completion budget expires before this pass ends.
                needsFollowUp = true
            }
            passID = current; waitsForFollowUp = followsActivePass
        } else if let started = startPass(reportProgress: false, backgroundOwned: !isForeground) {
            passID = started; waitsForFollowUp = false
        } else { return nil }
        let request = CloudKitBackgroundRefreshRequest(passID: passID, waitsForFollowUp: waitsForFollowUp, generation: remoteChangeGeneration)
        backgroundRequests[request.id] = request
        let waitForDeadline = dependencies.backgroundRefreshDeadline
        request.deadlineTask = Task { [weak self, weak request] in
            do { try await waitForDeadline() } catch { return }
            guard !Task.isCancelled, let self, let request else { return }
            self.finishBackgroundRequest(request.id, outcome: .failed, mayCancelOwnedPass: true)
        }
        return request
    }

    /// The app is leaving with work to send. Give the pass the same bounded
    /// lease a push gets instead of canceling it, and report when it is over so
    /// the host can release its background time. Returns false, having
    /// suspended as usual, when no pass can run.
    func finishBeforeSuspension(hasUnsentChanges: Bool, completion: @escaping @MainActor () -> Void) -> Bool {
        guard host?.cloudKitJournalData.syncEnabled == true,
              let request = registerBackgroundRequest(isForeground: false, followsActivePass: hasUnsentChanges) else {
            suspendForegroundWork()
            return false
        }
        suspendForegroundWork()
        Task { _ = await request.value(); completion() }
        return true
    }

    /// A scene leaving the foreground has no open-ended execution allowance.
    /// Preserve only work covered by a still-live APNs completion lease.
    func suspendForegroundWork() {
        retryTask?.cancel(); retryTask = nil
        guard let id = activeID, !activePassIsBackgroundOwned else { return }
        needsFollowUp = false; reportsProgress = false
        if backgroundRequests.values.contains(where: { $0.passID == id }) {
            activePassIsBackgroundOwned = true
        } else {
            retireActivePass(waitForDatabase: false)
            host?.cloudKitSyncDidUpdate(.idle)
        }
    }

    private func finishBackgroundRequest(_ id: UUID, outcome: CloudKitBackgroundRefreshOutcome, mayCancelOwnedPass: Bool = false) {
        guard let request = backgroundRequests.removeValue(forKey: id) else { return }
        let disabled = host?.cloudKitJournalData.syncEnabled != true
        let result: CloudKitBackgroundRefreshOutcome
        if disabled || outcome == .noData { result = .noData }
        else if remoteChangeGeneration != request.initialRemoteChangeGeneration { result = .newData }
        else { result = outcome }
        request.finish(result)
        guard mayCancelOwnedPass, activeID == request.passID, activePassIsBackgroundOwned,
              !backgroundRequests.values.contains(where: { $0.passID == request.passID }) else { return }
        retireActivePass(waitForDatabase: false)
        if !disabled, outcome == .failed {
            host?.cloudKitSyncDidUpdate(.failed(message: "Background sync paused", detail: "The background time allowance ended. Local changes remain saved for the next sync."))
        } else { host?.cloudKitSyncDidUpdate(.idle) }
    }

    private func finishPass(_ id: UUID, succeeded: Bool, canceled: Bool) {
        tasks.removeValue(forKey: id)
        persistenceGates.removeValue(forKey: id)
        guard activeID == id else { return }
        let watching = backgroundRequests.values.filter { $0.passID == id }
        let followUpWatchers = watching.filter(\.waitsForFollowUp)
        let ordinaryFollowUp = needsFollowUp
        let continueSync = succeeded && !Task.isCancelled && host?.cloudKitJournalData.syncEnabled == true
        activeID = nil; client = nil; gate = nil
        activePassIsBackgroundOwned = false; reportsProgress = false; needsFollowUp = false
        let nextID = continueSync && (ordinaryFollowUp || !followUpWatchers.isEmpty)
            ? startPass(reportProgress: false, backgroundOwned: !ordinaryFollowUp) : nil
        for request in watching {
            if request.waitsForFollowUp, let nextID {
                request.passID = nextID; request.waitsForFollowUp = false
            } else {
                let outcome: CloudKitBackgroundRefreshOutcome
                if canceled || host?.cloudKitJournalData.syncEnabled != true { outcome = .noData }
                else if remoteChangeGeneration != request.initialRemoteChangeGeneration { outcome = .newData }
                else { outcome = succeeded && (!request.waitsForFollowUp || nextID != nil) ? .noData : .failed }
                finishBackgroundRequest(request.id, outcome: outcome)
            }
        }
    }

    /// Retire ownership first. Late callbacks cannot finish, report errors, or
    /// erase the state of a replacement pass started by a rapid Off/On toggle.
    func cancel() {
        retryTask?.cancel(); retryTask = nil
        for request in backupClients.values { request.progress.cancel(); request.client.cancel() }
        backupClients.removeAll()
        retireActivePass()
        let requests = Array(backgroundRequests.keys)
        for id in requests { finishBackgroundRequest(id, outcome: .noData) }
        host?.cloudKitSyncDidUpdate(.idle)
    }

    private func retireActivePass(waitForDatabase: Bool = true) {
        let task = activeID.flatMap { tasks[$0] }
        let oldClient = client, oldGate = gate
        activeID = nil; client = nil; gate = nil
        activePassIsBackgroundOwned = false
        needsFollowUp = false; reportsProgress = false
        if waitForDatabase {
            // Include a pass retired by a deadline: Off must still wait for any
            // admitted write from that pass before changing local persistence.
            let ownedGates = Array(persistenceGates.values)
            for gate in ownedGates { gate.closeAdmission() }
            for gate in ownedGates { gate.waitForAdmittedWork() }
        } else { oldGate?.closeAdmission() }
        oldClient?.cancel(); task?.cancel()
    }

    /// Resolve missing receipt bytes for a frozen export without changing live metadata or sync checkpoints.
    func prepareBackupAttachments(_ snapshot: JournalData, workspace: URL, progress: Progress,
                                  attachmentURL: (AttachmentAsset) -> URL) async throws -> JournalData {
        var missing: [UUID: (asset: AttachmentAsset, parent: UUID)] = [:]
        for row in snapshot.transactions {
            guard let container = row.attachment else { continue }
            for asset in container.assets where !FileManager.default.fileExists(atPath: attachmentURL(asset).path) {
                if let previous = missing[asset.id], previous.asset != asset || previous.parent != container.id {
                    throw CloudKitSyncError.invalidData("A backup attachment has inconsistent references.")
                }
                missing[asset.id] = (asset, container.id)
            }
        }
        try Task.checkCancellation()
        guard !progress.isCancelled else { throw CancellationError() }
        guard !missing.isEmpty else { progress.completedUnitCount = progress.totalUnitCount; return snapshot }
        guard let host, let context = try host.cloudKitSQLiteStore.cloudKitBoundContextKey(),
              let configuration = dependencies.configuration() else {
            throw CloudKitSyncError.unavailable("Some backup attachments are missing on this device. Sign in to the journal's iCloud account to download them.")
        }
        guard [configuration.containerIdentifier, configuration.environment, configuration.zoneName].joined(separator: "|") == context else {
            throw CloudKitSyncError.unavailable("The missing backup attachments belong to a different iCloud environment.")
        }
        let id = UUID(), client = try dependencies.makeClient(configuration)
        backupClients[id] = (client, progress)
        let watcher = Task {
            while !Task.isCancelled {
                if progress.isCancelled { client.cancel(); return }
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
            }
        }
        defer { watcher.cancel(); backupClients.removeValue(forKey: id); client.cancel() }
        func check() throws {
            try Task.checkCancellation()
            guard !progress.isCancelled, backupClients[id] != nil,
                  try host.cloudKitSQLiteStore.cloudKitBoundContextKey() == context else { throw CancellationError() }
        }
        return try await withTaskCancellationHandler {
            let account = try await client.accountIdentifier()
            try check()
            _ = try host.cloudKitSQLiteStore.bindCloudKitAccount(contextKey: context, accountID: account)
            progress.totalUnitCount = Int64(missing.count)
            var paths: [UUID: URL] = [:]
            for (assetID, reference) in missing.sorted(by: { $0.key.uuidString < $1.key.uuidString }) {
                try check()
                progress.localizedDescription = "Downloading backup attachment \(paths.count + 1) of \(missing.count)…"
                do {
                    let known = try host.cloudKitSQLiteStore.knownCloudKitRecord(forKey: "attachment_asset:\(assetID.uuidString)", contextKey: context)
                    let remote = try await client.fetchRecord(recordType: "attachment_asset", recordID: assetID.uuidString)
                    try check()
                    guard remote.recordType == "attachment_asset", UUID(uuidString: remote.recordID) == assetID,
                          remote.operation == "upsert", UUID(uuidString: remote.parentRecordID ?? "") == reference.parent,
                          let payload = remote.payloadJSON?.data(using: .utf8),
                          let asset = try? JSONDecoder.appDecoder.decode(AttachmentAsset.self, from: payload),
                          asset.id == assetID, asset.originalFilename == reference.asset.originalFilename,
                          asset.mimeType == reference.asset.mimeType, asset.sizeBytes == reference.asset.sizeBytes,
                          known?.assetSHA256 == nil || known?.assetSHA256?.lowercased() == remote.assetSHA256?.lowercased() else {
                        throw CloudKitSyncError.invalidData("The iCloud attachment differs from this backup's version. Sync and try again.")
                    }
                    let url = try await Task.detached(priority: .userInitiated) {
                        try Self.stageBackupAttachment(remote, asset: reference.asset, workspace: workspace, progress: progress)
                    }.value
                    try check()
                    paths[assetID] = url
                    progress.completedUnitCount += 1
                } catch {
                    if error is CancellationError || progress.isCancelled { throw CancellationError() }
                    throw CloudKitSyncError.unavailable("Could not download backup attachment \(reference.asset.originalFilename): \(error.localizedDescription)")
                }
            }
            let finalAccount = try await client.accountIdentifier()
            try check()
            guard finalAccount == account else { throw CloudKitSyncError.accountUnavailable }
            var result = snapshot
            for row in result.transactions.indices {
                guard var container = result.transactions[row].attachment else { continue }
                for index in container.assets.indices {
                    if let url = paths[container.assets[index].id] { container.assets[index].storedPath = url.path }
                }
                result.transactions[row].attachment = container
            }
            return result
        } onCancel: {
            progress.cancel()
            client.cancel()
        }
    }

    private nonisolated static func stageBackupAttachment(_ record: CloudKitSyncRecord, asset: AttachmentAsset,
                                                         workspace: URL, progress: Progress) throws -> URL {
        guard let source = record.assetFileURL, source.isFileURL, let checksum = record.assetSHA256?.lowercased(),
              checksum.count == 64 else { throw CloudKitSyncError.invalidData("The receipt download is incomplete.") }
        let values = try source.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true,
              Int64(values.fileSize ?? -1) == asset.sizeBytes else { throw CloudKitSyncError.invalidData("The receipt size does not match its metadata.") }
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        let target = workspace.appendingPathComponent(asset.id.uuidString)
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        guard FileManager.default.createFile(atPath: target.path, contents: nil) else { throw CloudKitSyncError.invalidData("Could not prepare the receipt for backup.") }
        let output = try FileHandle(forWritingTo: target)
        defer { try? output.close() }
        var hash = SHA256(), total: Int64 = 0
        while true {
            guard !progress.isCancelled else { throw CancellationError() }
            let bytes = try autoreleasepool { try input.read(upToCount: 256 * 1024) ?? Data() }
            if bytes.isEmpty { break }
            total += Int64(bytes.count)
            guard total <= asset.sizeBytes else { throw CloudKitSyncError.invalidData("The receipt changed while downloading.") }
            hash.update(data: bytes)
            try output.write(contentsOf: bytes)
        }
        guard total == asset.sizeBytes, hash.finalize().map({ String(format: "%02x", $0) }).joined() == checksum else {
            throw CloudKitSyncError.invalidData("The receipt checksum does not match its file.")
        }
        return target
    }

    func waitUntilIdle() async {
        while !tasks.isEmpty {
            for task in Array(tasks.values) { await task.value }
        }
    }

    func waitForRetiredPasses() async {
        let current = activeID
        for (id, task) in Array(tasks) where id != current { await task.value }
    }

    func conflicts() throws -> [CloudKitSyncConflict] {
        guard let host, let context = try host.cloudKitSQLiteStore.cloudKitBoundContextKey() else { return [] }
        return try host.cloudKitSQLiteStore.unresolvedCloudKitConflicts(contextKey: context)
    }

    /// Resolves one reviewed batch, then schedules exactly one ordinary sync pass.
    func resolveConflicts(_ choices: [CloudKitConflictResolution]) async throws {
        guard !choices.isEmpty else { return }
        cancel()
        guard let host, let context = try host.cloudKitSQLiteStore.cloudKitBoundContextKey() else {
            throw CloudKitSyncError.unavailable("The journal is not connected to iCloud.")
        }
        let passID = UUID(), gate = CloudKitPersistenceGate()
        activeID = passID; self.gate = gate; persistenceGates[passID] = gate; reportsProgress = true
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                tasks[passID] = Task { [self] in
                    do {
                        try await applyConflictBatch(choices, context: context, id: passID, gate: gate)
                        finishPass(passID, succeeded: true, canceled: false)
                        continuation.resume()
                        if host.cloudKitJournalData.syncEnabled { synchronize(requireFollowUpIfBusy: false) }
                    } catch {
                        if activeID == passID {
                            host.cloudKitSyncDidUpdate(error is CancellationError ? .idle : .failed(message: "Choices were not applied", detail: error.localizedDescription))
                        }
                        finishPass(passID, succeeded: false, canceled: error is CancellationError)
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: { gate.closeAdmission() }
    }

    private func applyConflictBatch(_ choices: [CloudKitConflictResolution], context: String, id: UUID, gate: CloudKitPersistenceGate) async throws {
        try check(id, gate: gate)
        guard let host else { throw CancellationError() }
        try await host.cloudKitFlushLocalChangesAsync()
        try check(id, gate: gate)
        let pending = try host.cloudKitSQLiteStore.pendingCloudKitRecords(contextKey: context)
        for choice in choices {
            if let local = pending[choice.conflict.local.key], !CloudKitJournalMerger.sameValue(local, choice.conflict.local) {
                _ = try Self.persistConflict(local: local, remote: choice.conflict.remote, context: context, store: host.cloudKitSQLiteStore, trackChange: false)
                throw CloudKitSyncError.service("An item changed on this device. Your other choices are retained; review the updated item.")
            }
        }
        let current = try host.cloudKitSQLiteStore.unresolvedCloudKitConflicts(contextKey: context)
        guard choices.allSatisfy({ current.contains($0.conflict) }) else {
            throw CloudKitSyncError.service("A selected conflict changed. Review the latest versions before applying.")
        }
        var remoteRecords = choices.filter { !$0.keepLocal }.map { $0.conflict.remote }
        var verifiedRemote: [String: CloudKitSyncRecord] = [:]
        var batchClient: (any CloudKitSyncTransport)?
        defer { batchClient?.cancel() }
        if host.cloudKitJournalData.syncEnabled {
            guard let configuration = dependencies.configuration(),
                  [configuration.containerIdentifier, configuration.environment, configuration.zoneName].joined(separator: "|") == context else {
                throw CloudKitSyncError.unavailable("This build cannot verify the journal's iCloud environment.")
            }
            let transport = try dependencies.makeClient(configuration)
            batchClient = transport; client = transport
            let account = try await transport.accountIdentifier()
            try check(id, gate: gate)
            _ = try await database(gate: gate) { try $0.bindCloudKitAccount(contextKey: context, accountID: account) }
            remoteRecords = []
            for (index, choice) in choices.enumerated() {
                progress(id, "Checking selected versions", phase: .downloading, detail: "\(index + 1) of \(choices.count)")
                let fresh = try await transport.fetchRecord(recordType: choice.conflict.remote.recordType, recordID: choice.conflict.remote.recordID)
                try check(id, gate: gate)
                guard CloudKitJournalMerger.sameValue(fresh, choice.conflict.remote) else {
                    _ = try Self.persistConflict(local: choice.conflict.local, remote: fresh, context: context, store: host.cloudKitSQLiteStore, trackChange: false)
                    throw CloudKitSyncError.service("An iCloud item changed during review. Your other choices are retained; review the updated item.")
                }
                verifiedRemote[fresh.key] = fresh
                if !choice.keepLocal { remoteRecords.append(fresh) }
            }
        } else if remoteRecords.contains(where: { $0.recordType == "attachment_asset" && $0.operation != "delete" }) {
            throw CloudKitSyncError.unavailable("Turn on iCloud Sync to download selected receipts.")
        }
        try host.cloudKitFlushLocalChanges()
        try check(id, gate: gate)
        let candidate = try CloudKitJournalMerger.applying(remoteRecords, to: host.cloudKitJournalData)
        try host.cloudKitValidate(candidate)
        let retained = candidate.transactions.flatMap { $0.attachment?.assets ?? [] }
        try withInstalledReceipts(remoteRecords, retainedAssets: retained, knownRecords: [:], gate: gate) { installationID in
            try check(id, gate: gate)
            try host.cloudKitCommitConflictResolutions(choices, data: candidate, contextKey: context, verifiedRemote: verifiedRemote, receiptInstallationID: installationID)
        }
        host.cloudKitSyncDidUpdate(.succeeded(message: "\(choices.count) choices applied", detail: "Your choices are saved on this device."))
    }

    func resolveConflict(id: String, keepLocal: Bool) throws {
        cancel()
        guard let host, let context = try host.cloudKitSQLiteStore.cloudKitBoundContextKey(),
              let conflict = try host.cloudKitSQLiteStore.unresolvedCloudKitConflicts(contextKey: context).first(where: { $0.id == id }) else { return }
        try host.cloudKitFlushLocalChanges()
        if !keepLocal, conflict.remote.recordType == "attachment_asset", conflict.remote.operation != "delete" {
            guard host.cloudKitJournalData.syncEnabled else {
                throw CloudKitSyncError.unavailable("Turn on iCloud Sync to download the selected receipt version.")
            }
            guard let configuration = dependencies.configuration() else {
                throw CloudKitSyncError.unavailable("A signed iCloud-enabled build is required to download this receipt.")
            }
            guard [configuration.containerIdentifier, configuration.environment, configuration.zoneName].joined(separator: "|") == context else {
                throw CloudKitSyncError.unavailable("This build uses a different iCloud environment. The original journal binding was preserved.")
            }
            let passID = UUID()
            let gate = CloudKitPersistenceGate()
            activeID = passID
            self.gate = gate
            persistenceGates[passID] = gate
            reportsProgress = true
            tasks[passID] = Task { [weak self] in
                guard let self else { return }
                await self.resolveRemoteReceipt(conflict, context: context, configuration: configuration, id: passID, gate: gate)
            }
            return
        }
        // Keep Local means the latest on-device value, including any edit made
        // after the conflict was first presented. Remote choice is revalidated
        // against the exact pending version inside the SQLite transaction.
        let candidate = keepLocal ? host.cloudKitJournalData
            : try CloudKitJournalMerger.applying([conflict.remote], to: host.cloudKitJournalData)
        try host.cloudKitValidate(candidate)
        try host.cloudKitCommitConflictResolution(id: id, keepLocal: keepLocal, data: candidate, contextKey: context, receiptInstallationID: nil)
        if host.cloudKitJournalData.syncEnabled { synchronize() }
    }

    private func resolveRemoteReceipt(_ conflict: CloudKitSyncConflict, context: String, configuration: CloudKitSyncConfiguration, id: UUID, gate: CloudKitPersistenceGate) async {
        var remoteClient: (any CloudKitSyncTransport)?
        var resolved = false
        defer {
            remoteClient?.cancel()
            if activeID == id, resolved { needsFollowUp = true }
            finishPass(id, succeeded: resolved, canceled: Task.isCancelled)
        }
        do {
            try check(id, gate: gate)
            guard let host else { throw CancellationError() }
            let client = try dependencies.makeClient(configuration)
            remoteClient = client
            self.client = client
            let account = try await client.accountIdentifier()
            try check(id, gate: gate)
            _ = try await database(gate: gate) { try $0.bindCloudKitAccount(contextKey: context, accountID: account) }
            try check(id, gate: gate)
            progress(id, "Downloading the selected iCloud receipt", phase: .downloading)
            let remote = try await client.fetchRecord(recordType: conflict.remote.recordType, recordID: conflict.remote.recordID)
            try check(id, gate: gate)
            guard CloudKitJournalMerger.sameValue(remote, conflict.remote) else {
                if try Self.persistConflict(local: conflict.local, remote: remote, context: context, store: host.cloudKitSQLiteStore, trackChange: !backgroundRequests.isEmpty) {
                    remoteChangeGeneration &+= 1
                }
                throw CloudKitSyncError.service("The iCloud receipt changed again. Review its latest version before choosing.")
            }
            try host.cloudKitFlushLocalChanges()
            let candidate = try CloudKitJournalMerger.applying([remote], to: host.cloudKitJournalData)
            try host.cloudKitValidate(candidate)
            let retained = candidate.transactions.flatMap { $0.attachment?.assets ?? [] }
            try withInstalledReceipts([remote], retainedAssets: retained, knownRecords: [:], gate: gate) { installationID in
                try check(id, gate: gate)
                try host.cloudKitCommitConflictResolution(id: conflict.id, keepLocal: false, data: candidate, contextKey: context, receiptInstallationID: installationID)
            }
            if !backgroundRequests.isEmpty { remoteChangeGeneration &+= 1 }
            host.cloudKitSyncDidUpdate(.succeeded(message: "iCloud version restored"))
            resolved = true
        } catch {
            guard activeID == id else { return }
            if error is CancellationError || host?.cloudKitJournalData.syncEnabled != true {
                host?.cloudKitSyncDidUpdate(.idle)
            } else {
                host?.cloudKitSyncDidUpdate(.failed(message: "Receipt could not be restored", detail: error.localizedDescription))
                host?.cloudKitSyncDidFail(error.localizedDescription)
            }
        }
    }

    private func check(_ id: UUID, gate: CloudKitPersistenceGate) throws {
        try gate.checkCancellation()
        guard activeID == id, host?.cloudKitJournalData.syncEnabled == true else { throw CancellationError() }
    }

    private func progress(_ id: UUID, _ message: String, phase: CloudSyncProgress.Phase = .preparing, detail: String? = nil, fraction: Double? = nil) {
        guard activeID == id, reportsProgress else { return }
        host?.cloudKitSyncDidUpdate(.running(message: message, detail: detail, fractionCompleted: fraction, phase: phase))
    }

    private func database<T: Sendable>(gate: CloudKitPersistenceGate, _ operation: @escaping @Sendable (SQLiteJournalStore) throws -> T) async throws -> T {
        guard let host else { throw CancellationError() }
        let url = host.cloudKitSQLiteStore.databaseURL
        let beforeOperation = dependencies.beforeDatabaseOperation
        try gate.checkCancellation()
        let result: T = try await withCheckedThrowingContinuation { continuation in
            Self.databaseQueue.async {
                do {
                    let value = try gate.whileActive {
                        beforeOperation?()
                        return try operation(SQLiteJournalStore(databaseURL: url))
                    }
                    continuation.resume(returning: value)
                } catch { continuation.resume(throwing: error) }
            }
        }
        try gate.checkCancellation()
        return result
    }

    private func run(id: UUID, gate: CloudKitPersistenceGate, configuration: CloudKitSyncConfiguration) async {
        var succeeded = false
        var canceled = false
        var passClient: (any CloudKitSyncTransport)?
        defer {
            passClient?.cancel() // Release owned temporary receipt files.
            finishPass(id, succeeded: succeeded, canceled: canceled)
        }
        do {
            try check(id, gate: gate)
            guard let host else { throw CancellationError() }
            try await host.cloudKitFlushLocalChangesAsync()
            try check(id, gate: gate)
            let client = try dependencies.makeClient(configuration)
            self.client = client
            passClient = client
            progress(id, "Checking iCloud account")
            let account = try await client.accountIdentifier()
            try check(id, gate: gate)
            let context = [configuration.containerIdentifier, configuration.environment, configuration.zoneName].joined(separator: "|")
            _ = try await database(gate: gate) { try $0.bindCloudKitAccount(contextKey: context, accountID: account) }
            try check(id, gate: gate)
            let startingToken = try await database(gate: gate) { try $0.cloudKitChangeToken(contextKey: context) }
            let hasKnownRecords = try await database(gate: gate) { try $0.hasKnownCloudKitRecords(contextKey: context) }
            try check(id, gate: gate)
            if startingToken == nil && !hasKnownRecords {
                try await client.prepareZone()
                try check(id, gate: gate)
            }
            // Protect a populated Cloudflare-era journal before merging its
            // first iCloud download. A fresh empty device downloads first.
            if !host.cloudKitJournalData.ledgers.isEmpty {
                let snapshot = CloudKitJournalSnapshot(data: host.cloudKitJournalData)
                _ = try await database(gate: gate) { try $0.prepareInitialCloudKitSnapshot(snapshot.data, contextKey: context) }
                try check(id, gate: gate)
            }
            progress(id, "Downloading iCloud changes", phase: .downloading)
            var token = startingToken
            var fetched: [String: CloudKitSyncRecord] = [:]
            var retriedExpiredToken = false
            while true {
                let page: CloudKitSyncPage
                do { page = try await client.fetchChanges(since: token) }
                catch CloudKitSyncError.changeTokenExpired where !retriedExpiredToken {
                    try check(id, gate: gate)
                    // Do not erase the durable checkpoint until the complete
                    // replacement fetch has been validated and committed.
                    token = nil
                    fetched.removeAll()
                    progress(id, "Downloading iCloud changes", phase: .downloading)
                    retriedExpiredToken = true
                    continue
                }
                try check(id, gate: gate)
                for record in page.records { fetched[record.key] = record }
                // CloudKit supplies pages without an overall record/byte total.
                progress(id, "Downloading iCloud changes", phase: .downloading,
                         detail: "\(fetched.count) changes received")
                if page.moreComing && (page.changeToken == nil || page.changeToken == token) {
                    throw CloudKitSyncError.invalidData("iCloud returned a non-advancing page. No journal checkpoint was changed.")
                }
                token = page.changeToken
                if !page.moreComing { break }
            }
            try check(id, gate: gate)
            try await commitFetched(Array(fetched.values), token: token, startingToken: startingToken, context: context, id: id, gate: gate)
            try check(id, gate: gate)
            host.finishDeferredRecurrenceProjection()
            let snapshot = CloudKitJournalSnapshot(data: host.cloudKitJournalData)
            _ = try await database(gate: gate) { try $0.prepareInitialCloudKitSnapshot(snapshot.data, contextKey: context) }
            try check(id, gate: gate)

            var uploaded = 0
            var retriedTransactionKeys = Set<String>()
            while true {
                try check(id, gate: gate)
                try await host.cloudKitFlushLocalChangesAsync()
                try check(id, gate: gate)
                let (batch, remaining) = try await database(gate: gate) { store in
                    let batch = try store.claimCloudKitChanges(contextKey: context, limit: 50)
                    return (batch, try store.remainingCloudKitChangeCount(contextKey: context))
                }
                var pending = batch
                try check(id, gate: gate)
                if pending.isEmpty { break }
                for index in pending.indices where pending[index].recordType == "attachment_asset" && pending[index].operation != "delete" {
                    guard let bytes = pending[index].payloadJSON?.data(using: .utf8) else { throw CloudKitSyncError.invalidData("A queued receipt is missing its metadata.") }
                    let asset = try JSONDecoder.appDecoder.decode(AttachmentAsset.self, from: bytes)
                    let url = try host.cloudKitAttachmentURL(for: asset)
                    guard FileManager.default.fileExists(atPath: url.path) else { throw CloudKitSyncError.invalidData("A receipt is missing on this device. Restore it before syncing: \(asset.originalFilename)") }
                    pending[index].assetFileURL = url
                    pending[index].assetFilename = asset.originalFilename
                    pending[index].assetMIMEType = asset.mimeType
                    // The transport freezes/checks the bytes before handing the
                    // CKAsset to CloudKit; JSON hash and blob hash stay distinct.
                }
                // Recount after each flush so edits made during sync join the total.
                // This measures acknowledged changes, not receipt byte transfer.
                let total = uploaded + remaining
                progress(id, "Uploading changes to iCloud", phase: .uploading,
                         detail: "\(uploaded) of \(total) changes uploaded",
                         fraction: total > 0 ? Double(uploaded) / Double(total) : nil)
                let submitted = pending
                let response = try await client.modifyRecords(submitted)
                try check(id, gate: gate)
                let submittedByKey = Dictionary(uniqueKeysWithValues: submitted.map { ($0.key, $0) })
                let accepted = response.saved
                var transactionRaces: [CloudKitSyncRecord] = []
                var equivalent: [CloudKitSyncRecord] = []
                var conflicts: [(CloudKitSyncRecord, CloudKitSyncRecord)] = []
                for remote in response.conflicts {
                    guard let local = submittedByKey[remote.key] else { throw CloudKitSyncError.invalidData("iCloud returned an unrelated conflict.") }
                    if CloudKitJournalMerger.sameValue(local, remote) { equivalent.append(remote) }
                    else if remote.recordType == "transaction" { transactionRaces.append(remote) }
                    else { conflicts.append((local, remote)) }
                }
                if !accepted.isEmpty {
                    let values = accepted
                    _ = try await database(gate: gate) { try $0.acknowledgeCloudKitRecords(values, submitted: submitted, contextKey: context) }
                    try check(id, gate: gate)
                    uploaded += accepted.count
                }
                if !equivalent.isEmpty {
                    let values = equivalent
                    _ = try await database(gate: gate) { try $0.acknowledgeCloudKitEquivalentRecords(values, submitted: submitted, contextKey: context) }
                    try check(id, gate: gate)
                    uploaded += equivalent.count
                }
                if !conflicts.isEmpty {
                    let pairs = conflicts
                    let changed = try await database(gate: gate) { try $0.saveCloudKitConflicts(pairs, contextKey: context) }
                    try check(id, gate: gate)
                    if changed { remoteChangeGeneration &+= 1 }
                }
                if !transactionRaces.isEmpty {
                    // A conditional save saw a newer server record after the pull.
                    // Reuse pull reconciliation without advancing the zone token.
                    let keys = Set(transactionRaces.map(\.key))
                    guard retriedTransactionKeys.isDisjoint(with: keys) else {
                        throw CloudKitSyncError.retryable("The iCloud transactions changed again. Local edits remain queued.", nil)
                    }
                    retriedTransactionKeys.formUnion(keys)
                    try await commitFetched(transactionRaces, token: token, startingToken: token, context: context, id: id, gate: gate)
                    try check(id, gate: gate)
                }
                if !conflicts.isEmpty { throw CloudKitSyncError.reviewRequired(try host.cloudKitSQLiteStore.unresolvedCloudKitConflicts(contextKey: context).count) }
                if let message = response.failureMessage {
                    throw CloudKitSyncError.retryable(message, response.retryAfter)
                }
                if let delay = response.retryAfter { throw CloudKitSyncError.retryable("iCloud requested a pause. Local changes remain queued.", delay) }
                guard !accepted.isEmpty || !equivalent.isEmpty || !transactionRaces.isEmpty else { throw CloudKitSyncError.invalidData("iCloud did not acknowledge the upload. Its original retry IDs remain queued.") }
            }
            try check(id, gate: gate)
            let unresolved = try await database(gate: gate) { try $0.unresolvedCloudKitConflicts(contextKey: context) }
            try check(id, gate: gate)
            guard unresolved.isEmpty else {
                throw CloudKitSyncError.reviewRequired(unresolved.count)
            }
            try await host.cloudKitSyncDidFinishAsync(at: dependencies.now())
            try check(id, gate: gate)
            failureCount = 0
            serverPauseUntil = nil
            localBackoffUntil = nil
            succeeded = true
            host.cloudKitSyncDidUpdate(.succeeded(message: "Synced with iCloud", detail: fetched.isEmpty && uploaded == 0 ? "Everything is up to date." : "Downloaded \(fetched.count) changes and uploaded \(uploaded) changes."))
        } catch {
            guard activeID == id else { return }
            if error is CancellationError || host?.cloudKitJournalData.syncEnabled != true {
                canceled = true
                host?.cloudKitSyncDidUpdate(.idle)
                return
            }
            if case CloudKitSyncError.reviewRequired(let count) = error {
                host?.cloudKitSyncDidUpdate(.needsReview(count: count))
                return
            }
            if case CloudKitSyncError.retryable(_, let delay) = error {
                failureCount = min(failureCount + 1, 6)
                let now = dependencies.now()
                serverPauseUntil = delay.map { now.addingTimeInterval($0) }
                localBackoffUntil = now.addingTimeInterval(min(30 * pow(2, Double(failureCount - 1)), 900))
                scheduleRetry()
            }
            host?.cloudKitSyncDidUpdate(.failed(message: "iCloud sync paused", detail: error.localizedDescription))
            if reportsProgress { host?.cloudKitSyncDidFail(error.localizedDescription) }
        }
    }

    /// Classification reads run on the database queue; only the final merge,
    /// validation, and commit stay on the UI actor. A journal edit that lands
    /// while the reads are suspended restarts them against the new outbox.
    private func commitFetched(_ records: [CloudKitSyncRecord], token: Data?, startingToken: Data?, context: String, id: UUID, gate: CloudKitPersistenceGate) async throws {
        try check(id, gate: gate)
        guard host != nil else { throw CancellationError() }
        if records.isEmpty {
            // An idle pull has nothing to merge: no outbox read, no mirror scan,
            // no graph republish. Only the checkpoint moves, and it moves on the
            // database queue so the UI actor never waits on SQLite for it.
            if token != startingToken {
                try await database(gate: gate) { try $0.bindCloudKitChangeToken(token, contextKey: context) }
            }
            return
        }
        var attempt = 0
        while true {
            attempt += 1
            guard let host else { throw CancellationError() }
            try await host.cloudKitFlushLocalChangesAsync()
            try check(id, gate: gate)
            let flushed = CloudKitJournalSnapshot(data: host.cloudKitJournalData)
            let fetched = records
            let classification = try await database(gate: gate) { try $0.classifyCloudKitPull(fetched, contextKey: context) }
            guard let current = self.host else { throw CancellationError() }
            // The outbox read above must describe the journal that is about to
            // be merged. A bounded retry keeps a busy editor from starving the
            // pass; the SQLite candidate guard still rejects a stale merge.
            if attempt < 3, !flushed.data.hasIdenticalContent(to: current.cloudKitJournalData) { continue }
            try await commitClassified(records, classification: classification, token: token, context: context, id: id, gate: gate)
            return
        }
    }

    private func commitClassified(_ records: [CloudKitSyncRecord], classification: CloudKitPullClassification, token: Data?, context: String, id: UUID, gate: CloudKitPersistenceGate) async throws {
        try check(id, gate: gate)
        guard let host else { throw CancellationError() }
        let pending = classification.pendingRecords
        let known = classification.knownRecords
        let versions = classification.pendingVersions
        var applicable: [CloudKitSyncRecord] = []
        var containsNewContent = false
        var changedReceiptIDs: Set<UUID> = []
        var discoveredConflicts: [(local: CloudKitSyncRecord, remote: CloudKitSyncRecord)] = []
        var reconciledTransactions: [CloudKitSyncRecord] = []
        for remote in records {
            // Earlier, already-accepted mutations can be replayed by a pull.
            // They must not replace a newer accepted value, even when no local
            // edit is pending. A reset can rebuild absent CAS metadata safely.
            let hasKnownOrPending = known[remote.key] != nil || pending[remote.key] != nil
            let acknowledgedEcho = hasKnownOrPending && classification.acknowledgedKeys.contains(remote.key)
            if let current = known[remote.key], acknowledgedEcho,
               !CloudKitJournalMerger.sameValue(current, remote) { continue }
            if let local = pending[remote.key], !CloudKitJournalMerger.sameValue(local, remote) {
                let isBaseReplay = known[remote.key].map { CloudKitJournalMerger.sameValue($0, remote) } ?? false
                let isEarlierEcho = remote.recordType != "attachment_asset" && (versions[remote.key]?.inFlightVersions.contains {
                    $0.operation == remote.operation && ($0.operation == "delete" || $0.contentHash == remote.contentHash)
                } ?? false)
                let receiptEcho = remote.recordType == "attachment_asset" && classification.receiptEchoKeys.contains(remote.key)
                if isBaseReplay || isEarlierEcho || receiptEcho || acknowledgedEcho { continue }
                switch classification.transactionMerges[remote.key] ?? .conflict {
                case .useCloud: reconciledTransactions.append(remote)
                case .keepLocal:
                    reconciledTransactions.append(remote)
                    continue
                case .conflict:
                    discoveredConflicts.append((local: local, remote: remote))
                    continue
                }
            }
            if remote.recordType == "ledger", remote.operation == "delete",
               classification.ledgerDeletionsWithPendingDescendants.contains(remote.recordID) {
                throw CloudKitSyncError.service("iCloud deleted a journal that still contains unsynced local edits. Your local journal has been preserved.")
            }
            let equivalentLocal = pending[remote.key].map { CloudKitJournalMerger.sameValue($0, remote) } ?? false
            let equivalentKnown = known[remote.key].map { CloudKitJournalMerger.sameValue($0, remote) } ?? false
            if equivalentLocal, remote.recordType == "transaction" { reconciledTransactions.append(remote) }
            let newContent = !acknowledgedEcho && !equivalentLocal && !equivalentKnown
            containsNewContent = containsNewContent || newContent
            if newContent, remote.recordType == "attachment_asset", remote.operation == "upsert", let id = UUID(uuidString: remote.recordID) {
                changedReceiptIDs.insert(id)
            }
            applicable.append(remote)
        }
        if !discoveredConflicts.isEmpty {
            let pairs = discoveredConflicts
            let reconciled = reconciledTransactions
            let result = try await database(gate: gate) { store in
                let changed = try store.saveCloudKitConflicts(pairs, contextKey: context, reconciledTransactions: reconciled)
                return (changed, try store.unresolvedCloudKitConflicts(contextKey: context).count)
            }
            if result.0 { remoteChangeGeneration &+= 1 }
            throw CloudKitSyncError.reviewRequired(result.1)
        }
        let previous = host.cloudKitJournalData
        var candidate = try CloudKitJournalMerger.applying(applicable, to: previous)
        if CloudKitJournalMerger.mayDropReferences(applicable, pending: pending) {
            candidate = try CloudKitJournalMerger.keepingReferencedRecords(candidate, applying: applicable, to: previous) {
                try host.cloudKitSQLiteStore.knownCloudKitRecord(forKey: $0, contextKey: context)
            }
        }
        try host.cloudKitValidate(candidate)
        let retainedAssets = candidate.transactions.flatMap { $0.attachment?.assets ?? [] }
        let retained = Set(retainedAssets.map(\.id))
        try withInstalledReceipts(applicable, retainedAssets: retainedAssets, knownRecords: known, gate: gate) { installationID in
            try check(id, gate: gate)
            try host.cloudKitCommitRemote(records, data: candidate, contextKey: context, changeToken: token, receiptInstallationID: installationID)
        }
        if !backgroundRequests.isEmpty, containsNewContent,
           !changedReceiptIDs.isDisjoint(with: retained) || Self.domainContentDiffers(previous, candidate) { remoteChangeGeneration &+= 1 }
    }

    private nonisolated static func persistConflict(local: CloudKitSyncRecord, remote: CloudKitSyncRecord, context: String,
                                                     store: SQLiteJournalStore, trackChange: Bool) throws -> Bool {
        let unchanged = try !trackChange || store.unresolvedCloudKitConflicts(contextKey: context).contains {
            CloudKitJournalMerger.sameValue($0.local, local) && CloudKitJournalMerger.sameValue($0.remote, remote)
        }
        try store.saveCloudKitConflict(local: local, remote: remote, contextKey: context)
        return !unchanged
    }

    private static func domainContentDiffers(_ lhs: JournalData, _ rhs: JournalData) -> Bool {
        lhs.ledgers != rhs.ledgers || lhs.commodities != rhs.commodities || lhs.accounts != rhs.accounts
            || lhs.transactions != rhs.transactions || lhs.sources != rhs.sources || lhs.transactionTemplates != rhs.transactionTemplates
            || SQLiteSyncedJournalMetadata(data: lhs) != SQLiteSyncedJournalMetadata(data: rhs)
    }

    private func withInstalledReceipts(_ records: [CloudKitSyncRecord], retainedAssets: [AttachmentAsset], knownRecords: [String: CloudKitSyncRecord], gate: CloudKitPersistenceGate, commit: (UUID?) throws -> Void) throws {
        guard let host else { throw CancellationError() }
        let store = host.cloudKitSQLiteStore
        let directory = store.databaseURL.deletingLastPathComponent()
        // Finish any earlier interrupted rollback before changing the same paths.
        try CloudKitReceiptFileTransaction.recoverPending(in: directory,
            isCommitted: { try store.isReceiptInstallationCommitted($0) },
            removeCommit: { try store.removeReceiptInstallationCommit($0) })
        let retainedAssetIDs = Set(retainedAssets.map(\.id))
        let hasDeletions = records.contains { $0.recordType == "attachment_asset" && $0.operation == "delete" }
        var retainedFilePaths = Set<String>()
        if hasDeletions {
            let queuedAssets = try store.attachmentFileRetention().pendingAssets
            retainedFilePaths = Set(try (retainedAssets + queuedAssets).map {
                try host.cloudKitAttachmentURL(for: $0).resolvingSymlinksInPath().standardizedFileURL.path
            })
        }
        let localAssets = host.cloudKitJournalData.transactions.flatMap { $0.attachment?.assets ?? [] }
            .reduce(into: [UUID: AttachmentAsset]()) { $0[$1.id] = $1 }
        var changes: [CloudKitReceiptFileTransaction.Change] = []
        for record in records where record.recordType == "attachment_asset" && record.operation == "delete" {
            guard let id = UUID(uuidString: record.recordID), !retainedAssetIDs.contains(id) else { continue }
            let knownAsset = knownRecords[record.key]?.payloadJSON?.data(using: .utf8)
                .flatMap { try? JSONDecoder.appDecoder.decode(AttachmentAsset.self, from: $0) }
            guard let asset = localAssets[id] ?? knownAsset else { continue }
            let destination = try host.cloudKitAttachmentURL(for: asset)
            guard FileManager.default.fileExists(atPath: destination.path),
                  !retainedFilePaths.contains(destination.resolvingSymlinksInPath().standardizedFileURL.path) else { continue }
            changes.append(.init(destination: destination, source: nil))
        }
        for record in records where record.recordType == "attachment_asset" && record.operation != "delete" {
            guard let payload = record.payloadJSON?.data(using: .utf8) else { throw CloudKitSyncError.invalidData("An iCloud receipt is missing metadata.") }
            let asset = try JSONDecoder.appDecoder.decode(AttachmentAsset.self, from: payload)
            let destination = try host.cloudKitAttachmentURL(for: asset)
            if let source = record.assetFileURL {
                changes.append(.init(destination: destination, source: source))
            } else if !FileManager.default.fileExists(atPath: destination.path) {
                throw CloudKitSyncError.invalidData("An iCloud receipt has not downloaded yet. The journal checkpoint was preserved.")
            }
        }
        guard !changes.isEmpty else {
            try gate.whileActive { try commit(nil) }
            return
        }
        let installation = try gate.whileActive { try CloudKitReceiptFileTransaction.prepare(changes, in: directory) }
        do {
            try gate.whileActive { try installation.install() }
            try gate.whileActive { try commit(installation.id) }
        } catch {
            // An exception after SQLite COMMIT must never undo its receipt files.
            // If the marker cannot be read, preserve the manifest and all backups
            // for startup recovery rather than guessing which side committed.
            let committed = try store.isReceiptInstallationCommitted(installation.id)
            try installation.finish(committed: committed)
            if committed { try store.removeReceiptInstallationCommit(installation.id) }
            throw error
        }
        // Cleanup is safe to retry after a crash. Retain the marker until every
        // backup and the manifest have been removed; current receipts stay live.
        do {
            try installation.finish(committed: true)
            try store.removeReceiptInstallationCommit(installation.id)
        } catch { /* Startup/next sync finishes committed cleanup. */ }
    }

}

enum CloudKitJournalMerger {
    enum TransactionMerge: Sendable { case useCloud, keepLocal, conflict }
    private enum CursorComparison { case unchanged, atOrBefore, atOrAfter }

    /// A durable outbox entry can be an undo or an automatic schedule extension.
    /// Compare with the last acknowledged record to distinguish those from edits.
    static func transactionMerge(local: CloudKitSyncRecord, base: CloudKitSyncRecord?, remote: CloudKitSyncRecord) -> TransactionMerge {
        guard local.recordType == "transaction", local.key == remote.key else { return .conflict }
        if sameValue(local, remote) { return .useCloud }
        guard let base else { return transaction(local, matches: remote, cursor: .unchanged) ? .useCloud : .conflict }
        if sameValue(local, base) { return .useCloud }
        if sameValue(remote, base) { return .keepLocal }
        // Equal user edits converge even if one device generated more occurrences.
        if transaction(local, matches: remote, cursor: .atOrBefore) { return .useCloud }
        if transaction(remote, matches: local, cursor: .atOrBefore) { return .keepLocal }
        if transaction(local, matches: base, cursor: .atOrAfter) { return .useCloud }
        if transaction(remote, matches: base, cursor: .atOrAfter) { return .keepLocal }
        return .conflict
    }

    private static func transaction(_ version: CloudKitSyncRecord, matches original: CloudKitSyncRecord,
                                    cursor comparison: CursorComparison) -> Bool {
        guard version.key == original.key, version.operation == "upsert", original.operation == "upsert",
              version.parentRecordID == original.parentRecordID,
              let bytes = version.payloadJSON?.data(using: .utf8), let source = original.payloadJSON?.data(using: .utf8),
              var expected = try? JSONDecoder.appDecoder.decode(LedgerTransaction.self, from: source),
              let updated = try? JSONDecoder.appDecoder.decode(LedgerTransaction.self, from: bytes) else { return false }
        if comparison != .unchanged, var cursor = expected.recurrenceRule?.continuation, let next = updated.recurrenceRule?.continuation {
            let (earlier, later) = comparison == .atOrAfter ? (cursor, next) : (next, cursor)
            if earlier.nextOccurrenceIndex <= later.nextOccurrenceIndex, earlier.consumedOccurrences <= later.consumedOccurrences,
               earlier.lastScheduledDay <= later.lastScheduledDay {
                cursor.nextOccurrenceIndex = next.nextOccurrenceIndex
                cursor.consumedOccurrences = next.consumedOccurrences
                cursor.lastScheduledDay = next.lastScheduledDay
                expected.recurrenceRule?.continuation = cursor
            }
        }
        // Typed equality preserves exact posting amounts. Also check the full
        // JSON so an unrecognized field in the discarded version forces review.
        guard expected == updated, let encoded = try? JSONEncoder.appEncoder.encode(expected) else { return false }
        if bytes == encoded { return true }
        guard let actualFields = (try? JSONSerialization.jsonObject(with: bytes)) as? NSDictionary,
              let expectedFields = (try? JSONSerialization.jsonObject(with: encoded)) as? NSDictionary else { return false }
        return actualFields == expectedFields
    }

    static func sameValue(_ lhs: CloudKitSyncRecord, _ rhs: CloudKitSyncRecord) -> Bool {
        guard lhs.key == rhs.key, lhs.operation == rhs.operation else { return false }
        if lhs.operation == "delete" { return true }
        guard let hash = lhs.contentHash, hash == rhs.contentHash,
              lhs.payloadJSON == rhs.payloadJSON, lhs.parentRecordID == rhs.parentRecordID else { return false }
        if lhs.recordType == "attachment_asset" {
            guard let left = lhs.assetSHA256?.lowercased(), let right = rhs.assetSHA256?.lowercased(),
                  left.count == 64, right.count == 64 else { return false }
            return left == right && lhs.assetFilename == rhs.assetFilename
                && (lhs.assetMIMEType ?? "application/octet-stream") == (rhs.assetMIMEType ?? "application/octet-stream")
        }
        return true
    }

    static func applying(_ records: [CloudKitSyncRecord], to current: JournalData) throws -> JournalData {
        var candidate = current
        func decode<T: Decodable>(_ record: CloudKitSyncRecord, as type: T.Type) throws -> T {
            guard let payload = record.payloadJSON?.data(using: .utf8) else { throw CloudKitSyncError.invalidData("An iCloud \(record.recordType) record has no payload.") }
            return try JSONDecoder.appDecoder.decode(type, from: payload)
        }
        func identified<T: Decodable & Identifiable>(_ record: CloudKitSyncRecord, as type: T.Type) throws -> T where T.ID == UUID {
            let value: T = try decode(record, as: type)
            guard value.id == UUID(uuidString: record.recordID) else {
                throw CloudKitSyncError.invalidData("An iCloud payload does not match its record identity.")
            }
            return value
        }
        func requireParent(_ record: CloudKitSyncRecord, _ expected: UUID?) throws {
            guard record.parentRecordID.flatMap(UUID.init(uuidString:)) == expected else {
                throw CloudKitSyncError.invalidData("An iCloud record does not match its journal or parent.")
            }
        }
        // An unchanged value (most often this device's own upload coming back)
        // is not written, so untouched families keep sharing storage with the
        // live journal and later identity checks stay constant time.
        func replace<T: Identifiable & Equatable>(_ value: T, in values: inout [T]) where T.ID == UUID {
            if let index = values.firstIndex(where: { $0.id == value.id }) {
                if values[index] != value { values[index] = value }
            } else { values.append(value) }
        }
        func remove<T>(from values: inout [T], where matches: (T) -> Bool) {
            guard values.contains(where: matches) else { return }
            values.removeAll(where: matches)
        }
        // Large pulls look rows up by ID instead of scanning once per record.
        var transactionPositions: [UUID: Int]?
        if records.lazy.filter({ $0.recordType == "transaction" }).prefix(9).count > 8 {
            transactionPositions = Dictionary(candidate.transactions.enumerated().map { ($0.element.id, $0.offset) },
                                              uniquingKeysWith: { first, _ in first })
        }
        for record in records where record.operation != "delete" {
            switch record.recordType {
            case "journal_metadata":
                guard UUID(uuidString: record.recordID) == SQLiteSyncedJournalMetadata.recordID else { throw CloudKitSyncError.invalidData("The iCloud preferences identity is invalid.") }
                try decode(record, as: SQLiteSyncedJournalMetadata.self).apply(to: &candidate)
            case "ledger":
                let value = try identified(record, as: Ledger.self)
                try requireParent(record, nil)
                replace(value, in: &candidate.ledgers)
            case "commodity":
                let value = try identified(record, as: Commodity.self)
                try requireParent(record, value.ledgerID)
                replace(value, in: &candidate.commodities)
            case "account":
                let value = try identified(record, as: Account.self)
                try requireParent(record, value.parentID ?? value.ledgerID)
                replace(value, in: &candidate.accounts)
            case "source":
                let value = try identified(record, as: TransactionSource.self)
                try requireParent(record, value.ledgerID)
                replace(value, in: &candidate.sources)
            case "transaction":
                let value = try identified(record, as: LedgerTransaction.self)
                try requireParent(record, value.ledgerID)
                if transactionPositions == nil { replace(value, in: &candidate.transactions) }
                else if let index = transactionPositions?[value.id] {
                    if candidate.transactions[index] != value { candidate.transactions[index] = value }
                } else {
                    transactionPositions?[value.id] = candidate.transactions.count
                    candidate.transactions.append(value)
                }
            case "transaction_template":
                let value = try identified(record, as: TransactionTemplate.self)
                try requireParent(record, value.ledgerID)
                replace(value, in: &candidate.transactionTemplates)
            case "attachment_asset":
                let _: AttachmentAsset = try identified(record, as: AttachmentAsset.self)
            default: throw CloudKitSyncError.invalidData("An iCloud record uses an unsupported schema. Update the app before syncing.")
            }
        }
        let receipts = records.filter { $0.recordType == "attachment_asset" && $0.operation != "delete" }
        var receiptOwners: [UUID: [Int]] = [:]
        if !receipts.isEmpty {
            let wanted = Set(receipts.compactMap { UUID(uuidString: $0.recordID) })
            for index in candidate.transactions.indices {
                for id in Set(candidate.transactions[index].attachment?.assets.map(\.id) ?? []) where wanted.contains(id) {
                    receiptOwners[id, default: []].append(index)
                }
            }
        }
        for record in receipts {
            let asset = try identified(record, as: AttachmentAsset.self)
            for index in receiptOwners[asset.id] ?? [] {
                guard var container = candidate.transactions[index].attachment,
                      let assetIndex = container.assets.firstIndex(where: { $0.id == asset.id }) else { continue }
                try requireParent(record, container.id)
                guard container.assets[assetIndex] != asset else { continue }
                container.assets[assetIndex] = asset
                candidate.transactions[index].attachment = container
            }
        }
        var deletedTransactions = Set<UUID>(), deletedReceipts = Set<UUID>()
        for record in records where record.operation == "delete" {
            guard let id = UUID(uuidString: record.recordID) else { throw CloudKitSyncError.invalidData("An iCloud deletion has an invalid identity.") }
            switch record.recordType {
            case "ledger":
                remove(from: &candidate.ledgers) { $0.id == id }
                remove(from: &candidate.commodities) { $0.ledgerID == id }
                remove(from: &candidate.accounts) { $0.ledgerID == id }
                remove(from: &candidate.sources) { $0.ledgerID == id }
                remove(from: &candidate.transactions) { $0.ledgerID == id }
                remove(from: &candidate.transactionTemplates) { $0.ledgerID == id }
            case "commodity": remove(from: &candidate.commodities) { $0.id == id }
            case "account": remove(from: &candidate.accounts) { $0.id == id }
            case "source":
                remove(from: &candidate.sources) { $0.id == id }
                for index in candidate.transactions.indices where candidate.transactions[index].sourceID == id { candidate.transactions[index].sourceID = nil }
            case "transaction": deletedTransactions.insert(id)
            case "transaction_template": remove(from: &candidate.transactionTemplates) { $0.id == id }
            case "attachment_asset": deletedReceipts.insert(id)
            case "journal_metadata": break
            default: throw CloudKitSyncError.invalidData("An iCloud deletion uses an unsupported schema.")
            }
        }
        if !deletedTransactions.isEmpty { remove(from: &candidate.transactions) { deletedTransactions.contains($0.id) } }
        if !deletedReceipts.isEmpty {
            for index in candidate.transactions.indices
            where candidate.transactions[index].attachment?.assets.contains(where: { deletedReceipts.contains($0.id) }) == true {
                candidate.transactions[index].attachment?.assets.removeAll { deletedReceipts.contains($0.id) }
            }
        }
        if candidate.selectedLedgerID == nil || !candidate.ledgers.contains(where: { $0.id == candidate.selectedLedgerID }) {
            candidate.selectedLedgerID = candidate.ledgers.first?.id
        }
        return candidate
    }

    /// Only a deleted account or currency, here or in iCloud, can leave another
    /// device's entry pointing at nothing.
    static func mayDropReferences(_ records: [CloudKitSyncRecord], pending: [String: CloudKitSyncRecord]) -> Bool {
        func isReferenced(_ record: CloudKitSyncRecord) -> Bool {
            record.operation == "delete" && ["account", "commodity"].contains(record.recordType)
        }
        return records.contains(where: isReferenced) || pending.values.contains(where: isReferenced)
    }

    /// One device can delete an account while another, still offline, uses it.
    /// Applying both leaves an entry without its account, which validation
    /// rejects on every later pass, so nothing syncs again. The entry wins: an
    /// account or currency that something still uses survives its deletion, and
    /// the store queues it so every device gets it back.
    static func keepingReferencedRecords(_ merged: JournalData, applying records: [CloudKitSyncRecord], to current: JournalData,
                                         known: (String) throws -> CloudKitSyncRecord?) throws -> JournalData {
        var candidate = merged
        var kept = Set<String>()
        var restoredAccounts: [Account] = [], restoredCurrencies: [Commodity] = []
        while true {
            let missing = missingReferences(in: candidate).filter { !kept.contains($0) }
            guard !missing.isEmpty else { return candidate }
            var progressed = false
            for key in missing {
                kept.insert(key)
                if records.contains(where: { $0.key == key && $0.operation == "delete" }) { progressed = true; continue }
                guard let record = try known(key), record.operation == "upsert", let payload = record.payloadJSON?.data(using: .utf8) else { continue }
                if record.recordType == "account" { restoredAccounts.append(try JSONDecoder.appDecoder.decode(Account.self, from: payload)) }
                else { restoredCurrencies.append(try JSONDecoder.appDecoder.decode(Commodity.self, from: payload)) }
                progressed = true
            }
            // Anything else missing is a genuinely incomplete page; validation
            // reports it as before.
            guard progressed else { return candidate }
            // Reapplying without the kept deletions leaves rows in place.
            candidate = try applying(records.filter { $0.operation != "delete" || !kept.contains($0.key) }, to: current)
            let accountIDs = Set(candidate.accounts.map(\.id)), currencyIDs = Set(candidate.commodities.map(\.id))
            candidate.commodities.append(contentsOf: restoredCurrencies.filter { !currencyIDs.contains($0.id) })
            candidate.accounts.append(contentsOf: restoredAccounts.filter { !accountIDs.contains($0.id) })
        }
    }

    /// Keys of accounts and currencies used by a surviving journal's rows but absent from it.
    private static func missingReferences(in data: JournalData) -> Set<String> {
        let ledgers = Set(data.ledgers.map(\.id)), accounts = Set(data.accounts.map(\.id)), currencies = Set(data.commodities.map(\.id))
        var missing = Set<String>()
        func account(_ id: UUID?) { if let id, !accounts.contains(id) { missing.insert("account:\(id.uuidString)") } }
        func currency(_ id: UUID?) { if let id, !currencies.contains(id) { missing.insert("commodity:\(id.uuidString)") } }
        for row in data.accounts where ledgers.contains(row.ledgerID) { account(row.parentID); currency(row.commodityID) }
        for row in data.transactions where ledgers.contains(row.ledgerID) {
            for posting in row.postings { account(posting.accountID); currency(posting.commodityID) }
        }
        for row in data.transactionTemplates where ledgers.contains(row.ledgerID) {
            for posting in row.postings { account(posting.accountID) }
        }
        return missing
    }

    /// Accounts and currencies used by the pulled rows, including their groups.
    static func references(from records: [CloudKitSyncRecord], in data: JournalData) -> Set<String> {
        let pulled = Set(records.lazy.filter { $0.operation == "upsert" }.map(\.key))
        let accounts = Dictionary(data.accounts.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var keys = Set<String>()
        func currency(_ id: UUID?) { if let id { keys.insert("commodity:\(id.uuidString)") } }
        func account(_ id: UUID?) {
            var next = id
            while let id = next, keys.insert("account:\(id.uuidString)").inserted {
                currency(accounts[id]?.commodityID); next = accounts[id]?.parentID
            }
        }
        for row in data.accounts where pulled.contains("account:\(row.id.uuidString)") { account(row.id) }
        for row in data.transactions where pulled.contains("transaction:\(row.id.uuidString)") {
            for posting in row.postings { account(posting.accountID); currency(posting.commodityID) }
        }
        for row in data.transactionTemplates where pulled.contains("transaction_template:\(row.id.uuidString)") {
            for posting in row.postings { account(posting.accountID) }
        }
        return keys
    }
}
