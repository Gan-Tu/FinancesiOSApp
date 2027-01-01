import Foundation
import Observation

struct ScheduledBackupError: Error { let message: String }

struct BackupJournal: Identifiable, Equatable, Sendable {
    let id, name: String

    func label(in journals: [Self]) -> String {
        journals.contains { $0.name == name && $0.id != id } ? name + " · " + id.prefix(8) : name
    }
}

struct BackupSchedule: Decodable, Equatable, Sendable {
    let revision: String?
    let excludedIDs: Set<String>

    func request(excluding draft: Set<String>, journals: [BackupJournal]) throws -> [String: Any] {
        guard let kept = journals.first(where: { !draft.contains($0.id) }) else {
            throw ScheduledBackupError(message: "Keep at least one journal selected.")
        }
        // An offline device may not know every journal. Only edit the IDs it showed.
        let ids = Set(journals.map(\.id))
        let excluded = excludedIDs.subtracting(ids).union(draft.intersection(ids))
        return [
            "action": "schedule", "revision": revision as Any? ?? NSNull(),
            "excludedIDs": excluded.sorted(), "keepID": kept.id,
        ]
    }
}

// Session-only summaries. Signed links and receipt data never enter this store.
@MainActor @Observable
final class ScheduledBackupStore {
    struct JournalOption: Decodable, Identifiable, Sendable {
        let id, name, manifestHash: String
        let receipts, transactions: Int
        let bytes: Int64
    }

    struct Snapshot: Decodable, Identifiable, Sendable {
        let id, createdAt, manifestHash: String
        let receipts, transactions: Int
        let bytes: Int64
        let journalOptions: [JournalOption]?
        var expiresAt: String?

        struct Target {
            let journal: JournalOption?
            let transactions, receipts: Int
            let bytes: Int64
        }

        // Never substitute the full account archive when a journal is missing.
        func target(for id: String?) -> Target? {
            guard let id else {
                return Target(journal: nil, transactions: transactions, receipts: receipts, bytes: bytes)
            }
            guard let journal = journalOptions?.first(where: { $0.id == id }) else { return nil }
            return Target(journal: journal, transactions: journal.transactions, receipts: journal.receipts, bytes: journal.bytes)
        }
    }

    struct History: Decodable, Sendable {
        var items: [Snapshot]
        let next, status: String
        var schedule: BackupSchedule?

        var latestJournals: [BackupJournal] {
            (items.first?.journalOptions ?? []).map { BackupJournal(id: $0.id, name: $0.name) }
        }

        // With sync off, local journals may belong to a completely different
        // workspace. Still let the owner resume previously excluded journals.
        func scheduleJournals(synced: [BackupJournal]) -> [BackupJournal] {
            if !synced.isEmpty { return synced }
            var options = latestJournals
            let known = journals
            for id in (schedule?.excludedIDs ?? []).sorted() where !options.contains(where: { $0.id == id }) {
                let name = known.first { $0.id == id }?.name ?? "Previous journal · " + id.prefix(8)
                options.append(BackupJournal(id: id, name: name))
            }
            return options
        }

        // Snapshots are newest first. Keep older journals reachable.
        var journals: [JournalOption] {
            var seen = Set<String>()
            return items.flatMap { $0.journalOptions ?? [] }.filter { seen.insert($0.id).inserted }
        }
    }

    struct Deletion: Identifiable, Equatable, Sendable {
        let id, createdAt: String
        let confirmLast: Bool

        var request: [String: Any] {
            ["action": "delete", "id": id, "confirmLast": confirmLast]
        }
    }

    struct Deleted: Decodable, Sendable { let deleted: String }
    enum Status { case idle, refreshing, ready, failed, deleting, saving }
    private(set) var history: History?
    private(set) var status: Status = .idle
    private var revision = 0
    private(set) var sessionID = UUID()

    var canChange: Bool { status == .ready && history?.status != "running" }

    static func date(_ value: String) -> Date? {
        let parser = ISO8601DateFormatter()
        if value.contains(".") { parser.formatOptions.insert(.withFractionalSeconds) }
        return parser.date(from: value)
    }

    func clear() {
        revision += 1
        sessionID = UUID()
        history = nil
        status = .failed
    }

    func refresh(load: () async throws -> History) async throws {
        guard status != .deleting, status != .saving else { throw CancellationError() }
        revision += 1
        let stamp = revision
        status = .refreshing
        let now = Date()
        history?.items.removeAll { item in
            guard let expiry = item.expiresAt else { return false }
            return (Self.date(expiry) ?? .distantPast) <= now
        }
        do {
            let updated = try await load()
            try Task.checkCancellation()
            guard revision == stamp else { throw CancellationError() }
            history = updated
            status = .ready
        } catch {
            if revision == stamp { status = .failed }
            throw error
        }
    }

    func saveSchedule(_ original: BackupSchedule, excluding draft: Set<String>, journals: [BackupJournal],
                      send: ([String: Any]) async throws -> BackupSchedule) async throws {
        guard canChange, history?.schedule == original else {
            throw ScheduledBackupError(message: "Backup settings changed. Refresh and try again.")
        }
        let request = try original.request(excluding: draft, journals: journals)
        let stamp = revision
        status = .saving
        do {
            let saved = try await send(request)
            guard revision == stamp else { throw CancellationError() }
            guard let version = saved.revision, !version.isEmpty, version != original.revision,
                  saved.excludedIDs.sorted() == request["excludedIDs"] as? [String] else {
                throw ScheduledBackupError(message: "Couldn’t confirm the new selection. Refresh backups to check it.")
            }
            history?.schedule = saved
            status = .ready
        } catch {
            if revision == stamp { status = .failed }
            throw error
        }
    }

    func deletion(for snapshot: Snapshot) -> Deletion? {
        guard canChange, let history, history.items.contains(where: { $0.id == snapshot.id }) else { return nil }
        return Deletion(id: snapshot.id, createdAt: snapshot.createdAt, confirmLast: history.items.count == 1)
    }

    func delete(_ confirmation: Deletion, send: (Deletion) async throws -> Deleted) async throws {
        guard let item = history?.items.first(where: { $0.id == confirmation.id }),
              deletion(for: item) == confirmation else { throw URLError(.badServerResponse) }
        let stamp = revision
        status = .deleting
        do {
            let result = try await send(confirmation)
            guard revision == stamp else { throw CancellationError() }
            guard result.deleted == confirmation.id else { throw URLError(.cannotDecodeContentData) }
            history?.items.removeAll { $0.id == result.deleted }
            status = .ready
        } catch {
            if revision == stamp { status = .failed }
            throw error
        }
    }
}

/// The server holds Dropbox credentials and copies snapshots. Only the settings
/// screen needs this response, including the temporary authorization link.
struct DropboxSettings: Decodable, Sendable {
    struct Target: Decodable, Sendable {
        let id, folder: String
        let lastCopy, issue: String?
    }

    let version: String
    let email: String?
    let busy: Bool
    let checked, error, warning: String?
    let targets: [Target]
    let queued: Bool?
    private let url: String?

    var authorizationURL: URL? {
        guard let url, let link = URL(string: url), link.scheme == "https",
              link.host == "www.dropbox.com", link.path == "/oauth2/authorize",
              link.user == nil, link.password == nil, link.port == nil, link.fragment == nil
        else { return nil }
        return link
    }

    func journals(latest: [BackupJournal], live: [BackupJournal]) -> [BackupJournal] {
        // Only the newest snapshot can seed a new destination. Older destinations
        // must still be sent on save, even if their journal has since disappeared.
        latest + targets.compactMap { target in
            guard !latest.contains(where: { $0.id == target.id }) else { return nil }
            return live.first { $0.id == target.id }
                ?? BackupJournal(id: target.id, name: "Previous journal · " + target.id.prefix(8))
        }
    }

    func folder(for id: String, edits: [String: String], excluding paused: Set<String>) -> String {
        if !paused.contains(id), let edit = edits[id] { return edit }
        return targets.first { $0.id == id }?.folder ?? ""
    }

    enum Action {
        case begin, connect(String), disconnect, sync
        case save(journals: [BackupJournal], edits: [String: String], excludedIDs: Set<String>)
    }

    func request(_ action: Action) throws -> [String: Any] {
        var body: [String: Any] = ["version": version]
        // Disconnect is explicitly supported while a copy is running.
        if busy {
            guard case .disconnect = action else {
                throw ScheduledBackupError(message: "A copy is running. Refresh and try again.")
            }
        }
        switch action {
        case .begin:
            body["action"] = "dropbox-begin"
        case .connect(let input):
            let code = input.trimmingCharacters(in: .whitespacesAndNewlines)
            guard authorizationURL != nil, !code.isEmpty else {
                throw ScheduledBackupError(message: "Start Dropbox authorization again.")
            }
            body["action"] = "dropbox-connect"
            body["code"] = code
        case .sync:
            body["action"] = "dropbox-sync"
        case .save(let journals, let edits, let excludedIDs):
            var paths = [String]()
            let destinations: [[String: String]] = try journals.compactMap { journal in
                let path = folder(for: journal.id, edits: edits, excluding: excludedIDs)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if path.isEmpty { return nil }
                guard path.hasPrefix("/"), path.count > 1 else {
                    throw ScheduledBackupError(message: "Start each Dropbox folder with /, for example /Finances/Travel.")
                }
                let prefix = path.lowercased() + (path.hasSuffix("/") ? "" : "/")
                guard !paths.contains(where: { prefix.hasPrefix($0) || $0.hasPrefix(prefix) }) else {
                    throw ScheduledBackupError(message: "Use separate Dropbox folders. One journal’s folder can’t be inside another.")
                }
                paths.append(prefix)
                return ["id": journal.id, "folder": path]
            }
            body["action"] = "dropbox-save"
            body["targets"] = destinations
        case .disconnect:
            body["action"] = "dropbox-disconnect"
        }
        return body
    }
}
