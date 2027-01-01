import CryptoKit
import Foundation
import ZIPFoundation
import XCTest
@testable import FinancesClone

@MainActor
final class BackupPreferencesTests: XCTestCase {
    private let home = BackupJournal(id: "AAAAAAAA-1111-4111-8111-111111111111", name: "Home")
    private let work = BackupJournal(id: "BBBBBBBB-2222-4222-8222-222222222222", name: "Work")

    private func history() throws -> ScheduledBackupStore.History {
        let json = """
        {"items":[{"id":"one","createdAt":"2026-12-26T09:00:00Z","manifestHash":"h",
         "transactions":3,"receipts":2,"bytes":100,"journalOptions":[
            {"id":"\(home.id)","name":"Home","manifestHash":"j","transactions":3,"receipts":2,"bytes":100}]}],
         "next":"2027-01-02T09:00:00Z","status":"complete","schedule":{"revision":null,"excludedIDs":[]}}
        """
        return try JSONDecoder().decode(ScheduledBackupStore.History.self, from: Data(json.utf8))
    }

    func testSelectionUsesLiveJournalsAndLeavesDownloadsUnchanged() async throws {
        let store = ScheduledBackupStore()
        let current = try history()
        try await store.refresh { current }
        let original = try XCTUnwrap(store.history?.schedule)
        XCTAssertThrowsError(try original.request(excluding: [home.id, work.id], journals: [home, work]))
        let saved = BackupSchedule(revision: "changed", excludedIDs: [home.id])
        try await store.saveSchedule(original, excluding: [home.id], journals: [home, work]) { body in
            XCTAssertFalse(store.canChange)
            XCTAssertEqual(Set(body.keys), ["action", "revision", "excludedIDs", "keepID"])
            XCTAssertEqual(body["action"] as? String, "schedule")
            XCTAssertTrue(body["revision"] is NSNull)
            XCTAssertTrue(JSONSerialization.isValidJSONObject(body))
            XCTAssertEqual(body["keepID"] as? String, work.id)
            XCTAssertEqual(body["excludedIDs"] as? [String], [home.id])
            return saved
        }
        XCTAssertEqual(store.history?.schedule, saved)
        XCTAssertTrue(store.canChange)
        XCTAssertEqual(store.history?.latestJournals, [home])
        XCTAssertEqual(store.history?.items.first?.target(for: home.id)?.transactions, 3)
        XCTAssertNil(store.history?.items.first?.target(for: work.id))
        do {
            try await store.saveSchedule(original, excluding: [], journals: [home, work]) { _ in
                XCTFail("Stale edits must not be submitted")
                return original
            }
            XCTFail("A new revision is required")
        } catch is ScheduledBackupError {}
        let reinclude = try saved.request(excluding: [], journals: [home, work])
        XCTAssertEqual(reinclude["revision"] as? String, "changed")
        XCTAssertEqual(reinclude["excludedIDs"] as? [String], [])
        let partial = try saved.request(excluding: [], journals: [work])
        XCTAssertEqual(partial["excludedIDs"] as? [String], [home.id])
    }

    func testUnconfirmedScheduleAndChangedSessionCannotOverwriteHistory() async throws {
        let store = ScheduledBackupStore()
        let current = try history()
        let original = try XCTUnwrap(current.schedule)
        try await store.refresh { current }
        do {
            try await store.saveSchedule(original, excluding: [work.id], journals: [home, work]) { _ in
                BackupSchedule(revision: "mismatch", excludedIDs: [])
            }
            XCTFail("A different selection must not acknowledge the save")
        } catch is ScheduledBackupError {}
        XCTAssertEqual(store.history?.schedule, original)
        XCTAssertFalse(store.canChange)
        try await store.refresh { current }
        let sessionID = store.sessionID
        do {
            try await store.saveSchedule(original, excluding: [work.id], journals: [home, work]) { _ in
                store.clear()
                return BackupSchedule(revision: "changed", excludedIDs: [work.id])
            }
            XCTFail("The previous account’s response must be discarded")
        } catch is CancellationError {}
        XCTAssertNotEqual(sessionID, store.sessionID)
        XCTAssertNil(store.history)
    }

    func testMissingScheduleLeavesDownloadsAvailableAndPausedJournalsCanResume() async throws {
        var current = try history()
        current.schedule = BackupSchedule(revision: "one", excludedIDs: [work.id])
        XCTAssertEqual(current.scheduleJournals(synced: [home, work]), [home, work])
        XCTAssertEqual(current.scheduleJournals(synced: []).map(\.id), [home.id, work.id])
        XCTAssertEqual(current.latestJournals, [home])
        current.schedule = nil
        let store = ScheduledBackupStore()
        try await store.refresh { current }
        XCTAssertNil(store.history?.schedule)
        XCTAssertEqual(store.history?.items.first?.target(for: home.id)?.receipts, 2)
    }

    func testDropboxAuthorizationUsesTrustedLinkAndCurrentVersion() async throws {
        func settings(_ url: String) throws -> DropboxSettings {
            let json = #"{"version":"pending","busy":false,"targets":[],"url":"\#(url)"}"#
            return try JSONDecoder().decode(DropboxSettings.self, from: Data(json.utf8))
        }
        let info = try settings("https://www.dropbox.com/oauth2/authorize?client_id=test")
        XCTAssertNotNil(info.authorizationURL)
        XCTAssertEqual(try info.request(.begin) as? [String: String], ["action": "dropbox-begin", "version": "pending"])
        XCTAssertEqual(try info.request(.connect("  one-use\n")) as? [String: String],
                       ["action": "dropbox-connect", "version": "pending", "code": "one-use"])
        XCTAssertThrowsError(try info.request(.connect(" ")))
        for url in ["http://www.dropbox.com/oauth2/authorize", "https://www.dropbox.com.example.org/oauth2/authorize",
                    "https://www.dropbox.com/other", "https://user@www.dropbox.com/oauth2/authorize"] {
            let other = try settings(url)
            XCTAssertNil(other.authorizationURL)
            XCTAssertThrowsError(try other.request(.connect("test")))
        }
    }

    private func connected(busy: Bool = false) throws -> DropboxSettings {
        let json = """
        {"version":"current","email":"owner@example.org","busy":\(busy),"targets":[
            {"id":"\(work.id)","folder":"/Business","issue":"Retry"},
            {"id":"past","folder":"/Past","lastCopy":"2026-12-26T09:00:00Z"}]}
        """
        return try JSONDecoder().decode(DropboxSettings.self, from: Data(json.utf8))
    }

    func testDropboxPreservesPausedFoldersAndOnlySendsEnabledPaths() async throws {
        let info = try connected()
        let duplicate = BackupJournal(id: "another", name: "Home")
        let options = info.journals(latest: [home, duplicate], live: [home, work, duplicate])
        XCTAssertEqual(options.map(\.id), [home.id, duplicate.id, work.id, "past"])
        XCTAssertEqual(home.label(in: options), "Home · AAAAAAAA")
        XCTAssertEqual(work.label(in: options), "Work")
        let edits = [home.id: "  /Personal ", work.id: "/Do not apply", "past": " "]
        let body = try info.request(.save(journals: options, edits: edits, excludedIDs: [work.id]))
        XCTAssertEqual(Set(body.keys), ["version", "action", "targets"])
        XCTAssertEqual(body["action"] as? String, "dropbox-save")
        XCTAssertEqual(body["version"] as? String, "current")
        XCTAssertEqual(body["targets"] as? [[String: String]], [
            ["id": home.id, "folder": "/Personal"], ["id": work.id, "folder": "/Business"],
        ])
        for path in ["relative", "/business/", "/Business/nested", "/"] {
            XCTAssertThrowsError(try info.request(.save(journals: options, edits: [home.id: path], excludedIDs: [])))
        }
        XCTAssertEqual(try info.request(.sync) as? [String: String], ["action": "dropbox-sync", "version": "current"])
    }

    func testDropboxDisconnectAllowedDuringCopyWithoutSendingFoldersOrCredentials() async throws {
        let info = try connected(busy: true)
        XCTAssertThrowsError(try info.request(.sync))
        XCTAssertThrowsError(try info.request(.save(journals: [home], edits: [:], excludedIDs: [])))
        XCTAssertEqual(try info.request(.disconnect) as? [String: String],
                       ["action": "dropbox-disconnect", "version": "current"])
    }
}

extension BackupPreferencesTests {
    func testRebuildDropboxZIPChecksManifestAndSharedReceipts() async throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        let journal = Data(#"{"ledgers":[]}"#.utf8)
        let payments = Data("{}".utf8)
        let receipt = Data(repeating: 65, count: BackupArchive.bufferSize + 17)
        func hash(_ data: Data) -> String {
            SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        }
        let snapshot = UUID().uuidString.lowercased()
        let first = UUID(), second = UUID()
        let manifest = try JSONSerialization.data(withJSONObject: [
            "version": 1, "id": snapshot, "journalID": home.id,
            "journalHash": hash(journal), "paymentsHash": hash(payments),
            "assets": [first, second].map { ["id": $0.uuidString, "size": receipt.count, "sha256": hash(receipt)] },
        ])
        let directory = root.appendingPathComponent("Backups/2027-01-02_\(snapshot)_\(hash(manifest))")
        let library = root.appendingPathComponent("Receipts")
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        try files.createDirectory(at: library, withIntermediateDirectories: true)
        try journal.write(to: directory.appendingPathComponent("Journal.json"))
        try payments.write(to: directory.appendingPathComponent("payment-identities.json"))
        XCTAssertTrue(try DropboxBackup.copies(in: root).isEmpty)
        let manifestFile = directory.appendingPathComponent("manifest.json")
        try manifest.write(to: manifestFile)
        let copies = try DropboxBackup.copies(in: root)
        XCTAssertEqual(copies.map(\.date), ["2027-01-02"])
        let copy = try XCTUnwrap(copies.first)
        func rebuild() throws -> URL { try copy.rebuild(in: root, progress: Progress(totalUnitCount: -1)) }
        XCTAssertThrowsError(try rebuild(), "Missing receipts must fail")
        let asset = library.appendingPathComponent(hash(receipt))
        try Data(repeating: 66, count: receipt.count).write(to: asset)
        XCTAssertThrowsError(try rebuild(), "Same-size corruption must fail")
        try receipt.write(to: asset)
        let zip = try rebuild()
        defer { try? files.removeItem(at: zip) }
        let output = root.appendingPathComponent("Output")
        try files.unzipItem(at: zip, to: output)
        XCTAssertEqual(try Data(contentsOf: output.appendingPathComponent("Journal.json")), journal)
        XCTAssertEqual(try Data(contentsOf: output.appendingPathComponent("payment-identities.json")), payments)
        for id in [first, second] {
            XCTAssertEqual(try Data(contentsOf: output.appendingPathComponent("Attachments/attachment_asset_" + id.uuidString)), receipt)
        }
        let stopped = Progress(totalUnitCount: 1)
        stopped.cancel()
        XCTAssertThrowsError(try copy.rebuild(in: root, progress: stopped)) { XCTAssertTrue($0 is CancellationError) }
        try Data("changed".utf8).write(to: manifestFile)
        XCTAssertThrowsError(try rebuild(), "Directory hash must match the manifest")
    }
}
