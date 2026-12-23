import CryptoKit
import Foundation
import SwiftUI
import UIKit
import XCTest
@testable import FinancesClone

@MainActor
final class CloudKitJournalSyncTests: XCTestCase {
    private let context = "iCloud.dev.gan.FinanceApp|Development|FinancesJournal_v1"

    func testDismissingCloudSyncPresentationKeepsRealTransfersRunningAndOffCancels() async throws {
        let server = try CKJournalTestServer()
        let network = CKJournalNetwork(server: server, automatic: true)
        network.hold = { $0.kind == .fetch || $0.kind == .modify }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("SyncSheet-" + UUID().uuidString)
        let store = MobileLedgerStore(supportDirectory: directory, initialData: CKTestData.make(), cloudKitSyncDependencies: .init(configuration: { CloudKitSyncConfiguration() }, makeClient: { _ in network.makeClient() }, automaticTriggersEnabled: false))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousWindow = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        // The presentation host has no scene lifecycle of its own. App-shell
        // dismissal gestures are covered by the separate UI automation test.
        let root = UIViewController()
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer {
            store.setSyncEnabled(false)
            network.abort()
            window.isHidden = true
            window.rootViewController = nil
            previousWindow?.makeKeyAndVisible()
            try? FileManager.default.removeItem(at: directory)
        }

        store.setSyncEnabled(true)
        for kind in [CKJournalCall.Kind.fetch, .modify] {
            let ready = network.nextExpectation()
            guard await XCTWaiter.fulfillment(of: [ready], timeout: observationTimeout) == .completed else {
                XCTFail("Transfer did not start: \(store.cloudSyncProgress)"); return
            }
            let call = try XCTUnwrap(network.takeNext())
            XCTAssertEqual(call.kind, kind)
            let sheet = UIHostingController(rootView: MobileCloudSyncSheet().environmentObject(store))
            sheet.modalPresentationStyle = .pageSheet
            await withCheckedContinuation { continuation in root.present(sheet, animated: false) { continuation.resume() } }
            XCTAssertTrue(store.cloudSyncProgress.isRunning)
            await withCheckedContinuation { continuation in root.dismiss(animated: false) { continuation.resume() } }
            XCTAssertNil(root.presentedViewController)
            XCTAssertTrue(store.cloudSyncProgress.isRunning, "Dismissing the sync UI must not cancel the store-owned transfer")
            XCTAssertFalse(network.canceledSessions.contains(call.session))
            network.reply(call, try server.answer(call))
        }
        await store.waitForCloudKitSyncIdle()
        XCTAssertEqual(store.cloudSyncProgress.state, .succeeded)

        store.synchronizeNow()
        let ready = network.nextExpectation()
        guard await XCTWaiter.fulfillment(of: [ready], timeout: observationTimeout) == .completed else {
            XCTFail("Second sync did not start"); return
        }
        let held = try XCTUnwrap(network.takeNext())
        store.setSyncEnabled(false)
        XCTAssertTrue(network.canceledSessions.contains(held.session))
        network.reply(held, try server.answer(held))
        await store.waitForCloudKitSyncIdle()
        XCTAssertFalse(store.data.syncEnabled)
        XCTAssertEqual(store.cloudSyncProgress, .idle, "A late transfer response must not restart disabled sync")
    }

    func testUploadProgressAdvancesAfterAcknowledgmentAndIncludesConcurrentEdits() async throws {
        let fixture = try fixture(transactionCount: 120)
        fixture.network.hold = { $0.kind == .modify }
        fixture.enable()
        let first = try await next(fixture, .modify)
        let total = try fixture.host.sqlite.remainingCloudKitChangeCount(contextKey: context)
        XCTAssertEqual(first.records.count, 50)
        XCTAssertEqual(fixture.host.progress.phase, .uploading)
        XCTAssertEqual(fixture.host.progress.fractionCompleted, 0)
        XCTAssertEqual(fixture.host.progress.detail, "0 of \(total) changes uploaded")

        fixture.host.data.transactions[0].note = "An edit during the upload"
        try fixture.host.cloudKitFlushLocalChanges()
        fixture.network.reply(first, try fixture.server.answer(first))
        let second = try await next(fixture, .modify)
        let remaining = try fixture.host.sqlite.remainingCloudKitChangeCount(contextKey: context)
        XCTAssertEqual(fixture.host.progress.detail, "50 of \(50 + remaining) changes uploaded")
        XCTAssertEqual(try XCTUnwrap(fixture.host.progress.fractionCompleted), 50.0 / Double(50 + remaining), accuracy: 0.0001)
        XCTAssertGreaterThan(remaining, 0)

        fixture.network.hold = nil
        fixture.network.reply(second, try fixture.server.answer(second))
        try await settled(fixture)
        XCTAssertEqual(fixture.host.progress.state, .succeeded, fixture.host.failure ?? "")
        XCTAssertEqual(try fixture.host.sqlite.remainingCloudKitChangeCount(contextKey: context), 0)
        XCTAssertFalse(fixture.host.progress.isRunning)
    }

    func testDownloadProgressCountsPagesWithoutInventingATotalAndClearsOnCancel() async throws {
        let fixture = try fixture(empty: true, controlled: true)
        fixture.enable()
        try await completeInitialHandshake(fixture)
        let first = try await next(fixture, .fetch)
        XCTAssertEqual(fixture.host.progress.phase, .downloading)
        XCTAssertNil(fixture.host.progress.fractionCompleted)
        let records = try CKTestData.records(CKTestData.make())
        fixture.network.reply(first, .page(CloudKitSyncPage(records: records, changeToken: Data("progress-page".utf8), moreComing: true)))
        let second = try await next(fixture, .fetch)
        XCTAssertEqual(fixture.host.progress.detail, "\(records.count) changes received")
        XCTAssertNil(fixture.host.progress.fractionCompleted)
        try fixture.disable()
        fixture.network.reply(second, .page(CloudKitSyncPage(records: [], changeToken: Data("done".utf8), moreComing: false)))
        try await settled(fixture)
        XCTAssertEqual(fixture.host.progress, .idle)
    }

    func testActualMobileStoresExchangeReceiptEditAndDeletionThroughSharedProtocol() async throws {
        let server = try CKJournalTestServer()
        let networkA = CKJournalNetwork(server: server, automatic: true)
        let networkB = CKJournalNetwork(server: server, automatic: true)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("MobilePeers-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let a = MobileLedgerStore(supportDirectory: directory.appendingPathComponent("A"), initialData: CKTestData.make(), cloudKitSyncDependencies: .init(configuration: { CloudKitSyncConfiguration() }, makeClient: { _ in networkA.makeClient() }, automaticTriggersEnabled: false))
        let b = MobileLedgerStore(supportDirectory: directory.appendingPathComponent("B"), initialData: JournalData(), cloudKitSyncDependencies: .init(configuration: { CloudKitSyncConfiguration() }, makeClient: { _ in networkB.makeClient() }, automaticTriggersEnabled: false))
        let source = directory.appendingPathComponent("synthetic-receipt.txt")
        let receiptBytes = Data("Companion receipt 25.00".utf8)
        try receiptBytes.write(to: source)
        let row = try XCTUnwrap(a.data.transactions.first)
        var draft = a.draft(for: row)
        draft.attachments = [try a.importAttachment(from: source)]
        a.saveTransaction(draft)
        XCTAssertNil(a.validationError)
        a.setSyncEnabled(true); await a.waitForCloudKitSyncIdle()
        XCTAssertEqual(a.cloudSyncProgress.state, .succeeded)
        b.setSyncEnabled(true); await b.waitForCloudKitSyncIdle()
        XCTAssertEqual(b.cloudSyncProgress.state, .succeeded)
        let downloaded = try XCTUnwrap(b.transaction(row.id))
        let asset = try XCTUnwrap(downloaded.attachment?.assets.first)
        XCTAssertEqual(try Data(contentsOf: b.attachmentURL(for: asset)), receiptBytes)
        b.setSyncEnabled(false)
        var edited = b.draft(for: downloaded); edited.note = "Edited offline on mobile B"
        b.saveTransaction(edited)
        b.setSyncEnabled(true); await b.waitForCloudKitSyncIdle()
        a.synchronizeNow(); await a.waitForCloudKitSyncIdle()
        XCTAssertEqual(a.transaction(row.id)?.note, "Edited offline on mobile B")
        b.deleteTransaction(row.id, scope: .occurrence)
        b.synchronizeNow(); await b.waitForCloudKitSyncIdle()
        a.synchronizeNow(); await a.waitForCloudKitSyncIdle()
        XCTAssertNil(a.transaction(row.id))
        XCTAssertTrue(a.cloudKitSyncConflicts().isEmpty)
        a.setSyncEnabled(false); b.setSyncEnabled(false)
        let reopened = MobileLedgerStore(supportDirectory: directory.appendingPathComponent("A"), initialData: JournalData())
        XCTAssertNil(reopened.transaction(row.id))
    }

    func testRemoteReceiptDeletionPreservesAFileSharedByAnotherAsset() async throws {
        let fixture = try fixture(receipt: true)
        let first = try XCTUnwrap(fixture.host.data.transactions[0].attachment?.assets.first)
        var second = first
        second.id = UUID()
        fixture.host.data.transactions[0].attachment?.assets.append(second)
        let file = fixture.directory.appendingPathComponent(first.storedPath)
        let bytes = try Data(contentsOf: file)
        fixture.enable(); try await settled(fixture)
        XCTAssertEqual(fixture.host.progress.state, .succeeded, fixture.host.failure ?? "")
        var deletion = try XCTUnwrap(fixture.server.records["attachment_asset:\(first.id.uuidString)"])
        deletion.operation = "delete"
        deletion.clientChangeID = UUID().uuidString
        deletion.payloadJSON = nil
        deletion.contentHash = nil
        deletion.assetSHA256 = nil
        deletion.assetFileURL = nil
        try fixture.server.inject(deletion)
        fixture.coordinator.synchronize(); try await settled(fixture)
        XCTAssertEqual(fixture.host.progress.state, .succeeded, fixture.host.failure ?? "")
        let remaining = fixture.host.data.transactions.flatMap { $0.attachment?.assets ?? [] }
        XCTAssertFalse(remaining.contains { $0.id == first.id })
        XCTAssertTrue(remaining.contains { $0.id == second.id })
        XCTAssertEqual(try Data(contentsOf: file), bytes)
        let persisted = try XCTUnwrap(fixture.host.sqlite.loadData()).transactions.flatMap { $0.attachment?.assets ?? [] }
        XCTAssertTrue(persisted.contains { $0.id == second.id })
        XCTAssertEqual(try Data(contentsOf: fixture.directory.appendingPathComponent(second.storedPath)), bytes)
    }

    func testOffDuringAccountRejectsLateResultAndRemainsOffAfterReopen() async throws {
        let fixture = try fixture(controlled: true)
        fixture.enable()
        let account = try await next(fixture, .account)
        fixture.coordinator.synchronize()
        fixture.coordinator.synchronize()
        try fixture.disable()
        fixture.network.reply(account, .account("same-apple-account"))
        try await settled(fixture)
        XCTAssertEqual(fixture.network.calls.map(\.kind), [.account])
        XCTAssertEqual(fixture.network.clientCount, 1, "Canceled coalesced follow-ups must not start")
        XCTAssertTrue(fixture.network.canceledSessions.contains(account.session))
        XCTAssertFalse(try XCTUnwrap(fixture.host.sqlite.loadData()).syncEnabled)
        XCTAssertNil(try fixture.host.sqlite.cloudKitBoundContextKey())
        XCTAssertNil(fixture.host.data.lastSyncedAt)
        XCTAssertEqual(fixture.host.progress.state, .idle)
    }

    func testOffDuringZonePreparationStartsNoFetch() async throws {
        let fixture = try fixture(controlled: true)
        fixture.enable()
        fixture.network.reply(try await next(fixture, .account), .account("same-apple-account"))
        let prepare = try await next(fixture, .prepare)
        try fixture.disable()
        fixture.network.reply(prepare, .prepared)
        try await settled(fixture)
        XCTAssertEqual(fixture.network.calls.map(\.kind), [.account, .prepare])
        XCTAssertNil(try fixture.host.sqlite.cloudKitChangeToken(contextKey: context))
        XCTAssertFalse(fixture.host.data.syncEnabled)
    }

    func testPartialPagesDoNotPublishGraphOrAdvanceTokenWhenCanceled() async throws {
        let fixture = try fixture(empty: true, controlled: true)
        let source = CKTestData.make()
        let records = try CKTestData.records(source)
        fixture.enable()
        try await completeInitialHandshake(fixture)
        let first = try await next(fixture, .fetch)
        let transaction = try XCTUnwrap(records.first { $0.recordType == "transaction" })
        fixture.network.reply(first, .page(CloudKitSyncPage(records: [transaction], changeToken: Data("page-1".utf8), moreComing: true)))
        let second = try await next(fixture, .fetch)
        XCTAssertEqual(second.since, Data("page-1".utf8))
        XCTAssertTrue(fixture.host.data.ledgers.isEmpty)
        XCTAssertTrue(try XCTUnwrap(fixture.host.sqlite.loadData()).transactions.isEmpty)
        XCTAssertNil(try fixture.host.sqlite.cloudKitChangeToken(contextKey: context))
        try fixture.disable()
        fixture.network.reply(second, .page(CloudKitSyncPage(records: records.filter { $0.key != transaction.key }, changeToken: Data("page-2".utf8), moreComing: false)))
        try await settled(fixture)
        XCTAssertTrue(fixture.host.data.ledgers.isEmpty)
        XCTAssertNil(try fixture.host.sqlite.cloudKitChangeToken(contextKey: context))
        XCTAssertFalse(fixture.network.calls.contains { $0.kind == .modify })
    }

    func testLateReceiptPageAfterOffDoesNotInstallFileOrTransaction() async throws {
        let fixture = try fixture(controlled: true)
        var incoming = fixture.host.data
        let bytes = Data("late receipt".utf8)
        let asset = AttachmentAsset(originalFilename: "late.txt", storedPath: "Attachments/late.txt", mimeType: "text/plain", sizeBytes: Int64(bytes.count))
        incoming.transactions[0].attachment = AttachmentContainer(assets: [asset])
        var records = try CKTestData.records(incoming).filter { ["transaction", "attachment_asset"].contains($0.recordType) }
        let temporary = fixture.directory.appendingPathComponent("late-network-file")
        try bytes.write(to: temporary)
        let index = try XCTUnwrap(records.firstIndex { $0.recordType == "attachment_asset" })
        records[index].assetFileURL = temporary; records[index].assetSHA256 = ckJournalHash(bytes)
        fixture.enable()
        try await completeInitialHandshake(fixture)
        let page = try await next(fixture, .fetch)
        try fixture.disable()
        fixture.network.reply(page, .page(CloudKitSyncPage(records: records, changeToken: Data("late".utf8), moreComing: false)))
        try await settled(fixture)
        XCTAssertNil(fixture.host.data.transactions.first?.attachment)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.directory.appendingPathComponent(asset.storedPath).path))
        XCTAssertNil(try fixture.host.sqlite.cloudKitChangeToken(contextKey: context))
    }

    func testAcceptedLateBatchEchoResumesWithoutNewMutationIDsOrRepush() async throws {
        let server = try CKJournalTestServer()
        let fixture = try fixture(server: server, transactionCount: 1)
        fixture.network.hold = { $0.kind == .modify }
        fixture.enable()
        let upload = try await next(fixture, .modify)
        let ids = Set(upload.records.compactMap(\.clientChangeID))
        XCTAssertFalse(ids.isEmpty)
        let accepted = try server.answer(upload)
        try fixture.disable()
        fixture.network.reply(upload, accepted)
        try await settled(fixture)
        XCTAssertEqual(Set(try fixture.host.sqlite.pendingCloudKitRecords(contextKey: context).values.compactMap(\.clientChangeID)), ids)
        XCTAssertNil(fixture.host.data.lastSyncedAt)
        fixture.network.hold = nil
        fixture.enable()
        try await settled(fixture)
        XCTAssertTrue(try fixture.host.sqlite.pendingCloudKitRecords(contextKey: context).isEmpty)
        XCTAssertEqual(fixture.network.calls.filter { $0.kind == .modify }.count, 1)
        XCTAssertEqual(server.savedMutationIDs.count, ids.count)
        XCTAssertNil(fixture.host.failure)
        XCTAssertNotNil(fixture.host.data.lastSyncedAt)
    }

    func testBackgroundConflictAndQuotaPublishFailedStatusWithoutModalAlert() async throws {
        for producesConflict in [true, false] {
            let fixture = try fixture()
            fixture.enable()
            try await settled(fixture)
            let dateBefore = fixture.host.data.lastSyncedAt
            var remoteTransaction = fixture.host.data.transactions[0]
            fixture.host.data.transactions[0].note = "Unsynced background local edit"
            try fixture.host.cloudKitFlushLocalChanges()
            if producesConflict {
                remoteTransaction.note = "Conflicting background remote edit"
                let remote = try CKTestData.record(remoteTransaction, type: "transaction", parent: remoteTransaction.ledgerID)
                try fixture.server.inject(remote)
            } else {
                fixture.network.override = { call in
                    call.kind == .modify ? .failure(CloudKitSyncError.quotaExceeded) : nil
                }
            }
            fixture.coordinator.synchronize(reportProgress: false)
            try await settled(fixture)
            XCTAssertEqual(fixture.host.progress.state, producesConflict ? .needsReview : .failed, producesConflict ? "Background conflict" : "Background quota")
            XCTAssertFalse(fixture.host.progress.detail?.isEmpty ?? true)
            XCTAssertNil(fixture.host.failure, "Background errors should not invoke the modal failure callback")
            XCTAssertEqual(fixture.host.modalFailureCount, 0)
            XCTAssertEqual(fixture.host.data.lastSyncedAt, dateBefore)
            XCTAssertEqual(fixture.host.data.transactions[0].note, "Unsynced background local edit")
            XCTAssertFalse(try fixture.host.sqlite.pendingCloudKitRecords(contextKey: context).isEmpty)
        }
    }

    func testCanceledReceiptUploadEchoPreservesNewerLocalDeletion() async throws {
        let fixture = try fixture(receipt: true)
        let asset = try XCTUnwrap(fixture.host.data.transactions[0].attachment?.assets.first)
        let source = fixture.directory.appendingPathComponent(asset.storedPath)
        fixture.network.hold = { $0.kind == .modify }
        fixture.enable()
        let upload = try await next(fixture, .modify)
        let uploadedReceipt = try XCTUnwrap(upload.records.first { $0.recordType == "attachment_asset" && $0.recordID == asset.id.uuidString })
        let acceptedWhileCanceling = try fixture.server.answer(upload)
        try fixture.disable()
        fixture.host.data.transactions[0].attachment = nil
        try fixture.host.cloudKitFlushLocalChanges()
        try FileManager.default.removeItem(at: source)
        fixture.network.reply(upload, acceptedWhileCanceling)
        try await settled(fixture)
        let deletion = try XCTUnwrap(fixture.host.sqlite.pendingCloudKitRecords(contextKey: context)[uploadedReceipt.key])
        XCTAssertEqual(deletion.operation, "delete")
        XCTAssertNotEqual(deletion.clientChangeID, uploadedReceipt.clientChangeID)

        fixture.network.hold = nil
        fixture.enable()
        try await settled(fixture)
        XCTAssertNil(fixture.host.failure)
        XCTAssertTrue(try fixture.coordinator.conflicts().isEmpty)
        XCTAssertNil(fixture.host.data.transactions[0].attachment)
        XCTAssertNil(try fixture.host.sqlite.loadData()?.transactions.first?.attachment)
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path), "An old upload echo must not reinstall a deleted receipt")
        XCTAssertTrue(try fixture.host.sqlite.pendingCloudKitRecords(contextKey: context).isEmpty)
        XCTAssertEqual(fixture.server.records[uploadedReceipt.key]?.operation, "delete")
        let laterReceiptChanges = fixture.network.calls.filter { $0.kind == .modify && $0.id != upload.id }.flatMap(\.records).filter { $0.key == uploadedReceipt.key }
        XCTAssertFalse(laterReceiptChanges.isEmpty)
        XCTAssertTrue(laterReceiptChanges.allSatisfy { $0.operation == "delete" })
        XCTAssertEqual(laterReceiptChanges.first?.clientChangeID, deletion.clientChangeID)
        XCTAssertNotNil(fixture.host.data.lastSyncedAt)
    }

    func testRapidOffOnRetiredPassCannotClearReplacementOwnership() async throws {
        let fixture = try fixture(controlled: true)
        fixture.enable()
        let first = try await next(fixture, .account)
        try fixture.disable()
        fixture.enable()
        let replacement = try await next(fixture, .account)
        XCTAssertNotEqual(first.session, replacement.session)
        fixture.network.reply(first, .account("obsolete-account"))
        try await settled(fixture, retiredOnly: true)
        XCTAssertTrue(fixture.coordinator.isSyncing)
        XCTAssertNil(try fixture.host.sqlite.cloudKitBoundContextKey())
        fixture.network.automatic = true
        fixture.network.reply(replacement, .account("same-apple-account"))
        try await settled(fixture)
        XCTAssertEqual(fixture.network.clientCount, 2)
        XCTAssertEqual(fixture.host.progress.state, .succeeded)
        XCTAssertTrue(fixture.host.data.syncEnabled)
        XCTAssertNil(fixture.host.failure)
    }

    func testCloudflareAcceptedJournalMigratesInBoundedBatchesWithoutDataLoss() async throws {
        let server = try CKJournalTestServer()
        let fixture = try fixture(server: server, transactionCount: 61, legacyAccepted: true)
        XCTAssertTrue(try fixture.host.sqlite.pendingSyncChanges(limit: 1_000).isEmpty)
        let originalIDs = Set(fixture.host.data.transactions.map(\.id))
        fixture.enable()
        try await settled(fixture)
        let batches = fixture.network.calls.filter { $0.kind == .modify }
        XCTAssertGreaterThan(batches.count, 1)
        XCTAssertTrue(batches.allSatisfy { !$0.records.isEmpty && $0.records.count <= 50 })
        let submitted = batches.flatMap(\.records)
        XCTAssertEqual(Set(submitted.map(\.key)).count, submitted.count)
        XCTAssertEqual(Set(server.records.values.filter { $0.recordType == "transaction" }.map(\.recordID)), Set(originalIDs.map(\.uuidString)))
        XCTAssertTrue(try fixture.host.sqlite.pendingCloudKitRecords(contextKey: context).isEmpty)
        XCTAssertEqual(Set(try XCTUnwrap(fixture.host.sqlite.loadData()).transactions.map(\.id)), originalIDs)
        XCTAssertNil(fixture.host.failure)
    }

    func testEmptySecondDeviceDownloadsThenExchangesDeltasTombstonesAndReceipt() async throws {
        let server = try CKJournalTestServer(pageSize: 3)
        let first = try fixture(server: server)
        first.host.data.preservesImportedRecurringMaterializations = true
        first.enable()
        try await settled(first)
        let second = try fixture(server: server, empty: true)
        second.enable()
        try await settled(second)
        XCTAssertEqual(second.host.data.transactions, first.host.data.transactions)
        XCTAssertEqual(second.host.data.accounts.sorted { $0.id.uuidString < $1.id.uuidString }, first.host.data.accounts.sorted { $0.id.uuidString < $1.id.uuidString })
        XCTAssertTrue(second.host.data.preservesImportedRecurringMaterializations)
        XCTAssertFalse(second.network.calls.contains { $0.kind == .modify }, "Initial pull must not echo the complete journal back")
        XCTAssertNil(second.host.failure)

        let bytes = Data("multi-device receipt".utf8)
        let asset = AttachmentAsset(originalFilename: "shared.txt", storedPath: "Attachments/shared.txt", mimeType: "text/plain", sizeBytes: Int64(bytes.count))
        let file = first.directory.appendingPathComponent(asset.storedPath)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try bytes.write(to: file)
        first.host.data.transactions[0].note = "Edit from first Mac"
        first.host.data.transactions[0].attachment = AttachmentContainer(assets: [asset])
        try first.host.cloudKitFlushLocalChanges()
        first.coordinator.synchronize()
        try await settled(first)
        second.coordinator.synchronize()
        try await settled(second)
        XCTAssertEqual(second.host.data.transactions.first?.note, "Edit from first Mac")
        XCTAssertEqual(try Data(contentsOf: second.directory.appendingPathComponent(asset.storedPath)), bytes)
        XCTAssertFalse(second.network.calls.contains { $0.kind == .modify }, "Downloaded records must stay acknowledged")

        let deletedID = try XCTUnwrap(second.host.data.transactions.first?.id)
        second.host.data.transactions.removeAll { $0.id == deletedID }
        try second.host.cloudKitFlushLocalChanges()
        second.coordinator.synchronize()
        try await settled(second)
        XCTAssertEqual(server.records["transaction:\(deletedID.uuidString)"]?.operation, "delete")
        first.coordinator.synchronize()
        try await settled(first)
        XCTAssertFalse(first.host.data.transactions.contains { $0.id == deletedID })
        XCTAssertFalse(try XCTUnwrap(first.host.sqlite.loadData()).transactions.contains { $0.id == deletedID })
        XCTAssertNil(first.host.failure)
    }

    /// Two synced devices that share an account and a currency nothing uses yet.
    private func devicesSharingUnusedRecords() async throws -> (CKJournalFixture, CKJournalFixture, Account, Commodity) {
        let server = try CKJournalTestServer()
        let first = try fixture(server: server)
        let ledger = first.host.data.ledgers[0]
        let group = first.host.data.accounts[1]
        let currency = Commodity(ledgerID: ledger.id, symbol: "EUR", name: "Euro")
        let account = Account(ledgerID: ledger.id, parentID: group.id, commodityID: currency.id, name: "Travel", kind: .expense)
        first.host.data.commodities.append(currency); first.host.data.accounts.append(account)
        try first.host.cloudKitFlushLocalChanges()
        first.enable(); try await settled(first)
        let second = try fixture(server: server, empty: true)
        second.enable(); try await settled(second)
        XCTAssertTrue(second.host.data.accounts.contains { $0.id == account.id })
        return (first, second, account, currency)
    }
    private func purchase(using account: Account, currency: Commodity, in data: JournalData) -> LedgerTransaction {
        LedgerTransaction(ledgerID: account.ledgerID, date: Date(timeIntervalSince1970: 1_600_100_000), payee: "Offline purchase", note: "", number: "", cleared: true,
            postings: [Posting(accountID: data.accounts.first { $0.name == "Checking" }!.id, commodityID: currency.id, amount: -5),
                       Posting(accountID: account.id, commodityID: currency.id, amount: 5, listIndex: 1)])
    }

    func testAccountDeletedElsewhereSurvivesWhileAnOfflineEntryUsesIt() async throws {
        let (first, second, account, currency) = try await devicesSharingUnusedRecords()
        first.host.data.accounts.removeAll { $0.id == account.id }
        first.host.data.commodities.removeAll { $0.id == currency.id }
        try first.host.cloudKitFlushLocalChanges()
        first.coordinator.synchronize(); try await settled(first)
        XCTAssertEqual(first.server.records["account:\(account.id.uuidString)"]?.operation, "delete")
        let entry = purchase(using: account, currency: currency, in: second.host.data)
        second.host.data.transactions.append(entry)
        try second.host.cloudKitFlushLocalChanges()
        second.coordinator.synchronize(); try await settled(second)
        XCTAssertNil(second.host.failure)
        XCTAssertEqual(second.host.progress.state, .succeeded)
        XCTAssertTrue(try second.host.sqlite.pendingCloudKitRecords(contextKey: context).isEmpty)
        XCTAssertEqual(first.server.records["account:\(account.id.uuidString)"]?.operation, "upsert")
        XCTAssertEqual(first.server.records["commodity:\(currency.id.uuidString)"]?.operation, "upsert")
        first.coordinator.synchronize(); try await settled(first)
        XCTAssertNil(first.host.failure)
        for data in [first.host.data, second.host.data, try XCTUnwrap(first.host.sqlite.loadData()), try XCTUnwrap(second.host.sqlite.loadData())] {
            XCTAssertEqual(data.transactions.first { $0.id == entry.id }, entry)
            XCTAssertEqual(data.accounts.first { $0.id == account.id }, account)
            XCTAssertEqual(data.commodities.first { $0.id == currency.id }, currency)
        }
    }

    func testAccountDeletedHereReturnsWhenAnotherDeviceAlreadyUsedIt() async throws {
        let (first, second, account, currency) = try await devicesSharingUnusedRecords()
        let entry = purchase(using: account, currency: currency, in: second.host.data)
        second.host.data.transactions.append(entry)
        try second.host.cloudKitFlushLocalChanges()
        second.coordinator.synchronize(); try await settled(second)
        first.host.data.accounts.removeAll { $0.id == account.id }
        first.host.data.commodities.removeAll { $0.id == currency.id }
        try first.host.cloudKitFlushLocalChanges()
        first.coordinator.synchronize(); try await settled(first)
        XCTAssertNil(first.host.failure)
        XCTAssertEqual(first.host.progress.state, .succeeded)
        XCTAssertEqual(first.server.records["account:\(account.id.uuidString)"]?.operation, "upsert", "The local deletion must not reach iCloud")
        XCTAssertEqual(first.server.records["commodity:\(currency.id.uuidString)"]?.operation, "upsert")
        XCTAssertTrue(try first.host.sqlite.pendingCloudKitRecords(contextKey: context).isEmpty)
        let saved = try XCTUnwrap(first.host.sqlite.loadData())
        XCTAssertEqual(saved.accounts.first { $0.id == account.id }, account)
        XCTAssertEqual(saved.commodities.first { $0.id == currency.id }, currency)
        XCTAssertEqual(saved.transactions.first { $0.id == entry.id }, entry)
    }

    func testUnusedAccountDeletionStillReachesEveryDevice() async throws {
        let (first, second, account, currency) = try await devicesSharingUnusedRecords()
        first.host.data.accounts.removeAll { $0.id == account.id }
        try first.host.cloudKitFlushLocalChanges()
        first.coordinator.synchronize(); try await settled(first)
        second.host.data.transactions[0].note = "Unrelated offline edit"
        try second.host.cloudKitFlushLocalChanges()
        second.coordinator.synchronize(); try await settled(second)
        XCTAssertNil(second.host.failure)
        XCTAssertFalse(second.host.data.accounts.contains { $0.id == account.id })
        XCTAssertTrue(second.host.data.commodities.contains { $0.id == currency.id })
        XCTAssertEqual(first.server.records["account:\(account.id.uuidString)"]?.operation, "delete")
    }

    func testLargePullMatchesApplyingEachRecordAlone() throws {
        var data = CKTestData.make(transactionCount: 30)
        for index in stride(from: 0, to: 30, by: 3) {
            data.transactions[index].attachment = AttachmentContainer(assets: [AttachmentAsset(originalFilename: "r\(index).txt", storedPath: "Attachments/r\(index).txt", sizeBytes: 1)])
        }
        var records: [CloudKitSyncRecord] = []
        for index in 0..<12 {
            var row = data.transactions[index]; row.note = "Remote \(index)"
            records.append(try CKTestData.record(row, type: "transaction", parent: row.ledgerID))
        }
        for index in 0..<6 {
            var row = data.transactions[index]; row.id = UUID(); row.payee = "New \(index)"; row.attachment = nil
            records.append(try CKTestData.record(row, type: "transaction", parent: row.ledgerID))
        }
        for index in [3, 15, 18] {
            let container = try XCTUnwrap(data.transactions[index].attachment)
            var asset = container.assets[0]; asset.originalFilename = "Renamed \(index).txt"
            records.append(try CKTestData.record(asset, type: "attachment_asset", parent: container.id))
        }
        for index in [20, 25] {
            records.append(CloudKitSyncRecord(recordType: "transaction", recordID: data.transactions[index].id.uuidString, operation: "delete"))
        }
        records.append(CloudKitSyncRecord(recordType: "attachment_asset", recordID: data.transactions[21].attachment!.assets[0].id.uuidString, operation: "delete"))
        let batched = try CloudKitJournalMerger.applying(records, to: data)
        let single = try records.reduce(data) { try CloudKitJournalMerger.applying([$1], to: $0) }
        XCTAssertEqual(batched.transactions, single.transactions)
        XCTAssertEqual(batched.transactions.count, 34)
        XCTAssertEqual(batched.transactions[15].attachment?.assets[0].originalFilename, "Renamed 15.txt")
        XCTAssertEqual(batched.transactions.first { $0.id == data.transactions[21].id }?.attachment?.assets.count, 0)
    }

    func testManualSyncAndReconnectSkipOwnBackoffButHonorAServerPause() async throws {
        let now = CKJournalLocked(Date(timeIntervalSince1970: 1_800_000_000))
        let fixture = try fixture(now: { now.value })
        fixture.enable(); try await settled(fixture)
        func fail(after delay: TimeInterval?) async throws {
            fixture.network.override = { $0.kind == .account ? .failure(CloudKitSyncError.retryable("Temporarily unavailable", delay)) : nil }
            fixture.coordinator.synchronize(reportProgress: true)
            try await settled(fixture)
            fixture.network.override = nil
        }
        func calls() -> Int { fixture.network.calls.count }
        try await fail(after: nil)
        var before = calls()
        fixture.coordinator.synchronize(reportProgress: false); try await settled(fixture)
        XCTAssertEqual(calls(), before, "Automatic triggers still wait out the backoff")
        fixture.coordinator.clearLocalBackoff()
        fixture.coordinator.synchronize(reportProgress: false); try await settled(fixture)
        XCTAssertEqual(fixture.host.progress.state, .succeeded)
        try await fail(after: nil)
        fixture.coordinator.synchronize(reportProgress: true); try await settled(fixture)
        XCTAssertEqual(fixture.host.progress.state, .succeeded, "Tapping Sync must try again at once")
        try await fail(after: 120)
        before = calls()
        fixture.coordinator.clearLocalBackoff()
        fixture.coordinator.synchronize(reportProgress: true); try await settled(fixture)
        XCTAssertEqual(calls(), before, "A pause requested by iCloud is always honored")
        now.change { $0 = $0.addingTimeInterval(121) }
        fixture.coordinator.synchronize(reportProgress: true); try await settled(fixture)
        XCTAssertEqual(fixture.host.progress.state, .succeeded)
    }

    func testTransientFailureRetriesByItselfOnceItsPauseEnds() async throws {
        let now = CKJournalLocked(Date(timeIntervalSince1970: 1_800_000_000))
        let retry = ControlledRefreshDeadline(), delays = CKJournalLocked<[TimeInterval]>([])
        let fixture = try fixture(now: { now.value }) {
            $0.automaticTriggersEnabled = true
            $0.waitForRetry = { delay in delays.change { $0.append(delay) }; try await retry.wait() }
        }
        fixture.network.override = { $0.kind == .account ? .failure(CloudKitSyncError.retryable("Temporarily unavailable", nil)) : nil }
        fixture.enable(); try await settled(fixture)
        XCTAssertEqual(fixture.host.progress.state, .failed)
        try await retry.waitUntilRegistered()
        XCTAssertEqual(delays.value, [30.5])
        fixture.network.override = nil
        now.change { $0 = $0.addingTimeInterval(31) }
        XCTAssertTrue(retry.fireNext())
        for _ in 0..<500 where fixture.host.progress.state != .succeeded { try await Task.sleep(for: .milliseconds(10)) }
        try await settled(fixture)
        XCTAssertEqual(fixture.host.progress.state, .succeeded)
        XCTAssertEqual(delays.value.count, 1)
    }

    func testLeavingWithUnsentChangesFinishesThemOnABoundedLease() async throws {
        for expires in [false, true] {
            let deadline = ControlledRefreshDeadline()
            let fixture = try fixture(deadline: deadline)
            fixture.enable(); try await settled(fixture)
            fixture.host.data.transactions[0].note = "Saved just before leaving"
            try fixture.host.cloudKitFlushLocalChanges()
            fixture.network.hold = { $0.kind == .modify }
            let released = XCTestExpectation(description: "background time returned")
            XCTAssertTrue(fixture.coordinator.finishBeforeSuspension(hasUnsentChanges: true) { released.fulfill() })
            XCTAssertTrue(fixture.coordinator.isSyncing)
            try await deadline.waitUntilRegistered()
            let upload = try await next(fixture, .modify)
            if expires { XCTAssertTrue(deadline.fireNext()) }
            else { fixture.network.hold = nil; fixture.network.reply(upload, try fixture.server.answer(upload)) }
            let outcome = await XCTWaiter.fulfillment(of: [released], timeout: 5)
            XCTAssertEqual(outcome, .completed)
            if expires {
                XCTAssertTrue(fixture.network.canceledSessions.contains(upload.session))
                fixture.network.hold = nil
                fixture.network.reply(upload, .failure(CancellationError()))
            }
            try await settled(fixture)
            XCTAssertEqual(try fixture.host.sqlite.pendingCloudKitRecords(contextKey: context).isEmpty, !expires)
            XCTAssertFalse(fixture.coordinator.isSyncing)
        }
    }

    func testMissingReceiptDoesNotHoldBackOtherChangesAndIsStillReported() async throws {
        let fixture = try fixture(receipt: true)
        fixture.enable(); try await settled(fixture)
        let bytes = Data("new receipt".utf8)
        let asset = AttachmentAsset(originalFilename: "new.txt", storedPath: "Attachments/new.txt", mimeType: "text/plain", sizeBytes: Int64(bytes.count))
        let file = fixture.directory.appendingPathComponent(asset.storedPath)
        try bytes.write(to: file)
        fixture.host.data.transactions[0].attachment?.assets.append(asset)
        try fixture.host.cloudKitFlushLocalChanges()
        try FileManager.default.removeItem(at: file)
        fixture.host.data.accounts[0].note = "Unrelated change"
        try fixture.host.cloudKitFlushLocalChanges()
        fixture.coordinator.synchronize(); try await settled(fixture)
        XCTAssertEqual(fixture.host.progress.state, .failed)
        XCTAssertTrue(fixture.host.failure?.contains("receipt") == true)
        XCTAssertEqual(try fixture.host.sqlite.pendingCloudKitRecords(contextKey: context).values.map(\.recordID), [asset.id.uuidString])
        XCTAssertTrue(fixture.server.records["account:\(fixture.host.data.accounts[0].id.uuidString)"]?.payloadJSON?.contains("Unrelated change") == true)
        try bytes.write(to: file)
        fixture.coordinator.synchronize(); try await settled(fixture)
        XCTAssertEqual(fixture.host.progress.state, .succeeded)
        XCTAssertNotNil(fixture.server.records["attachment_asset:\(asset.id.uuidString)"])
    }

    func testUploadBatchesStayUnderTheirByteLimitAndSendParentsFirst() async throws {
        let fixture = try fixture()
        let size = 9 * 1024 * 1024
        var assets: [AttachmentAsset] = []
        for index in 0..<3 {
            let asset = AttachmentAsset(originalFilename: "\(index).bin", storedPath: "Attachments/\(index).bin", mimeType: "application/octet-stream", sizeBytes: Int64(size))
            let file = fixture.directory.appendingPathComponent(asset.storedPath)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(repeating: UInt8(index), count: size).write(to: file)
            assets.append(asset)
        }
        var entry = fixture.host.data.transactions[0]
        entry.id = UUID(); entry.attachment = AttachmentContainer(assets: assets)
        for index in entry.postings.indices { entry.postings[index].id = UUID() }
        fixture.host.data.transactions.append(entry)
        try fixture.host.cloudKitFlushLocalChanges()
        fixture.enable(); try await settled(fixture)
        XCTAssertEqual(fixture.host.progress.state, .succeeded)
        let batches = fixture.network.calls.filter { $0.kind == .modify }.map(\.records)
        XCTAssertEqual(batches.map { $0.filter { $0.recordType == "attachment_asset" }.count }.max(), 1, "Two 9 MB receipts exceed one batch")
        let order = batches.flatMap { $0 }.map(\.recordType)
        XCTAssertLessThan(try XCTUnwrap(order.lastIndex(of: "ledger")), try XCTUnwrap(order.firstIndex(of: "account")))
        XCTAssertLessThan(try XCTUnwrap(order.lastIndex(of: "account")), try XCTUnwrap(order.firstIndex(of: "transaction")))
        let entryPosition = try XCTUnwrap(batches.flatMap { $0 }.firstIndex { $0.recordID == entry.id.uuidString })
        XCTAssertLessThan(try XCTUnwrap(order.lastIndex(of: "attachment_asset")), entryPosition)
    }

    func testReviewCollectsAllConflictsAndAppliesMixedBatchWithOneFollowUpPass() async throws {
        let server = try CKJournalTestServer()
        let first = try fixture(server: server, transactionCount: 2)
        first.enable(); try await settled(first)
        let second = try fixture(server: server, empty: true)
        second.enable(); try await settled(second)
        for index in 0..<2 {
            first.host.data.transactions[index].note = "Cloud \(index)"
            second.host.data.transactions[index].note = "Device \(index)"
        }
        try first.host.cloudKitFlushLocalChanges(); try second.host.cloudKitFlushLocalChanges()
        first.coordinator.synchronize(); try await settled(first)
        let checkpoint = try second.host.sqlite.cloudKitChangeToken(contextKey: context)
        second.coordinator.synchronize(); try await settled(second)
        let conflicts = try second.coordinator.conflicts()
        XCTAssertEqual(conflicts.count, 2)
        XCTAssertEqual(second.host.progress.state, .needsReview)
        XCTAssertEqual(second.host.modalFailureCount, 0)
        XCTAssertEqual(try second.host.sqlite.cloudKitChangeToken(contextKey: context), checkpoint)
        let remoteID = second.host.data.transactions[0].id.uuidString
        let localID = second.host.data.transactions[1].id
        let expectedRemote = try JSONDecoder.appDecoder.decode(LedgerTransaction.self, from: Data(try XCTUnwrap(conflicts.first { $0.local.recordID == remoteID }?.remote.payloadJSON).utf8)).note
        let choices = conflicts.map { CloudKitConflictResolution(conflict: $0, keepLocal: $0.local.recordID != remoteID) }
        let fetches = second.network.calls.filter { $0.kind == .fetch }.count
        try await second.coordinator.resolveConflicts(choices)
        try await settled(second)
        XCTAssertTrue(try second.coordinator.conflicts().isEmpty)
        XCTAssertEqual(second.host.data.transactions.first { $0.id.uuidString == remoteID }?.note, expectedRemote)
        XCTAssertEqual(second.host.data.transactions.first { $0.id == localID }?.note, "Device 1")
        XCTAssertEqual(second.host.progress.state, .succeeded)
        XCTAssertEqual(second.network.calls.filter { $0.kind == .fetch }.count, fetches + choices.count + 1, "Fixture transports revalidate each choice through their value-only fetch fallback, followed by one ordinary sync pass")
    }

    func testStaleTransactionsTakeCloudEditsOnPullAndDuringConditionalSave() async throws {
        for raceDuringUpload in [false, true] {
            let server = try CKJournalTestServer()
            let writer = try fixture(server: server, transactionCount: 3)
            let dates = (0..<3).map { Date(timeIntervalSince1970: 2_000_000_000 + Double($0 * 86_400)) }
            let cursor = RecurrenceContinuation(anchorDate: dates[0], calendar: Calendar(identifier: .gregorian))
            let rule = RecurrenceRule(frequency: .daily, continuation: cursor)
            for index in 0..<3 {
                writer.host.data.transactions[index].date = dates[index]
                if index < 2 { writer.host.data.transactions[index].recurrenceRule = rule }
            }
            writer.enable(); try await settled(writer)
            let reader = try fixture(server: server, empty: true)
            reader.enable(); try await settled(reader)
            let ids = writer.host.data.transactions.map(\.id)
            let recurringIndex = try XCTUnwrap(reader.host.data.transactions.firstIndex { $0.id == ids[0] })
            let ordinaryIndex = try XCTUnwrap(reader.host.data.transactions.firstIndex { $0.id == ids[2] })

            // A local top-up and an edit followed by undo both leave outbox rows.
            var advanced = cursor
            advanced.nextOccurrenceIndex += 1
            advanced.consumedOccurrences += 1
            advanced.lastScheduledDay = dates[1]
            reader.host.data.transactions[recurringIndex].recurrenceRule?.continuation = advanced
            let originalNote = reader.host.data.transactions[ordinaryIndex].note
            reader.host.data.transactions[ordinaryIndex].note = "Temporary offline edit"
            try reader.host.cloudKitFlushLocalChanges()
            reader.host.data.transactions[ordinaryIndex].note = originalNote
            try reader.host.cloudKitFlushLocalChanges()
            let pending = try reader.host.sqlite.pendingCloudKitRecords(contextKey: context)
            XCTAssertEqual(pending.count, 2)

            var upload: CKJournalCall?
            if raceDuringUpload {
                reader.network.hold = { $0.kind == .modify }
                reader.coordinator.synchronize()
                upload = try await next(reader, .modify)
            }
            writer.host.data.transactions[0].note = "New paycheck terms"
            let template = RecurrenceTransactionTemplate(transaction: writer.host.data.transactions[0])
            writer.host.data.transactions[0].recurrenceRule?.templateHistory = RecurrenceTemplateHistory(baseTemplate: template)
            writer.host.data.transactions[2].note = "Revised one-off"
            writer.coordinator.synchronize(); try await settled(writer)
            let saved = server.savedMutationIDs

            if let upload {
                reader.network.hold = nil
                reader.network.reply(upload, try server.answer(upload))
            } else {
                // Existing installations may already have saved these false conflicts.
                for local in pending.values {
                    let remote = try XCTUnwrap(server.records[local.key])
                    try reader.host.sqlite.saveCloudKitConflict(local: local, remote: remote, contextKey: context)
                }
                reader.coordinator.synchronize()
            }
            try await settled(reader)
            XCTAssertEqual(reader.host.progress.state, .succeeded)
            XCTAssertTrue(try reader.coordinator.conflicts().isEmpty)
            XCTAssertTrue(try reader.host.sqlite.pendingCloudKitRecords(contextKey: context).isEmpty)
            let reopened = try XCTUnwrap(SQLiteJournalStore(databaseURL: reader.host.sqlite.databaseURL).loadData())
            for expected in writer.host.data.transactions {
                XCTAssertEqual(reopened.transactions.first { $0.id == expected.id }, expected)
            }
            reader.coordinator.synchronize(); try await settled(reader)
            XCTAssertEqual(server.savedMutationIDs, saved, "The stale replica must never re-upload its old terms")
        }
    }

    func testConcurrentEditsPreserveLocalAndStoreRemoteConflict() async throws {
        let server = try CKJournalTestServer()
        let first = try fixture(server: server)
        first.enable(); try await settled(first)
        let second = try fixture(server: server, empty: true)
        second.enable(); try await settled(second)
        first.host.data.transactions[0].note = "First Mac edit"
        second.host.data.transactions[0].note = "Second Mac edit"
        try first.host.cloudKitFlushLocalChanges(); try second.host.cloudKitFlushLocalChanges()
        first.coordinator.synchronize(); try await settled(first)
        let tokenBefore = try second.host.sqlite.cloudKitChangeToken(contextKey: context)
        second.coordinator.synchronize(); try await settled(second)
        XCTAssertEqual(second.host.data.transactions[0].note, "Second Mac edit")
        XCTAssertEqual(try second.host.sqlite.cloudKitChangeToken(contextKey: context), tokenBefore)
        let conflicts = try second.coordinator.conflicts()
        XCTAssertEqual(conflicts.count, 1)
        XCTAssertEqual(try JSONDecoder.appDecoder.decode(LedgerTransaction.self, from: Data(try XCTUnwrap(conflicts.first?.remote.payloadJSON).utf8)).note, "First Mac edit")
        XCTAssertFalse(try second.host.sqlite.pendingCloudKitRecords(contextKey: context).isEmpty)
        XCTAssertEqual(second.host.progress.state, .needsReview)
        XCTAssertNil(second.host.failure)
    }

    func testExpiredTokenRetriesOnceFromNilAndCommitsCompleteReplacement() async throws {
        let fixture = try fixture()
        fixture.enable(); try await settled(fixture)
        let before = try fixture.host.sqlite.cloudKitChangeToken(contextKey: context)
        let failures = CKJournalLocked(0)
        fixture.network.override = { call in
            guard call.kind == .fetch else { return nil }
            return failures.change { count in
                count += 1
                return count == 1 ? .failure(CloudKitSyncError.changeTokenExpired) : nil
            }
        }
        let offset = fixture.network.calls.count
        fixture.coordinator.synchronize(); try await settled(fixture)
        let fetches = fixture.network.calls.dropFirst(offset).filter { $0.kind == .fetch }
        XCTAssertEqual(fetches.count, 2)
        XCTAssertEqual(fetches[0].since, before)
        XCTAssertNil(fetches[1].since)
        XCTAssertEqual(try fixture.host.sqlite.cloudKitChangeToken(contextKey: context), fixture.server.token)
        XCTAssertNil(fixture.host.failure)
        XCTAssertEqual(fixture.host.progress.state, .succeeded)
    }

    func testIdlePullAdvancesCheckpointWithoutCommittingOrRepublishingTheJournal() async throws {
        let fixture = try fixture()
        fixture.enable(); try await settled(fixture)
        XCTAssertEqual(fixture.host.remoteCommitCount, 0, "The first pull of an empty zone has nothing to merge")
        XCTAssertNotNil(try fixture.host.sqlite.cloudKitChangeToken(contextKey: context), "An idle page still records its checkpoint")
        XCTAssertNotNil(fixture.host.data.lastSyncedAt)
        let uploaded = fixture.host.data.transactions
        fixture.coordinator.synchronize(); try await settled(fixture)
        XCTAssertEqual(fixture.host.remoteCommitCount, 1, "Echoes of this device's upload still update sync bookkeeping")
        XCTAssertEqual(fixture.host.data.transactions, uploaded)
        XCTAssertEqual(try fixture.host.sqlite.cloudKitChangeToken(contextKey: context), fixture.server.token)
        fixture.coordinator.synchronize(); try await settled(fixture)
        XCTAssertEqual(fixture.host.remoteCommitCount, 1, "A page without records never reaches the host commit")
        XCTAssertEqual(try fixture.host.sqlite.cloudKitChangeToken(contextKey: context), fixture.server.token)
        XCTAssertNil(fixture.host.failure)
        XCTAssertEqual(fixture.host.progress.state, .succeeded)
    }

    func testNonAdvancingPageLeavesJournalAndCheckpointUntouched() async throws {
        let fixture = try fixture()
        fixture.enable(); try await settled(fixture)
        let before = try fixture.host.sqlite.cloudKitChangeToken(contextKey: context)
        let original = fixture.host.data.transactions
        fixture.network.override = { call in
            guard call.kind == .fetch else { return nil }
            return .page(CloudKitSyncPage(records: [], changeToken: call.since, moreComing: true))
        }
        fixture.coordinator.synchronize(); try await settled(fixture)
        XCTAssertEqual(try fixture.host.sqlite.cloudKitChangeToken(contextKey: context), before)
        XCTAssertEqual(fixture.host.data.transactions, original)
        XCTAssertNotNil(fixture.host.failure)
    }

    func testRemotePayloadIdentityMismatchCannotPublishOrAdvanceToken() async throws {
        let fixture = try fixture()
        fixture.enable(); try await settled(fixture)
        let before = try fixture.host.sqlite.cloudKitChangeToken(contextKey: context)
        let original = fixture.host.data.transactions
        var remote = try CKTestData.record(original[0], type: "transaction", parent: original[0].ledgerID)
        remote.recordID = UUID().uuidString
        let bad = remote
        fixture.network.override = { call in
            guard call.kind == .fetch else { return nil }
            return .page(CloudKitSyncPage(records: [bad], changeToken: Data("bad-identity-token".utf8), moreComing: false))
        }
        fixture.coordinator.synchronize(); try await settled(fixture)
        XCTAssertEqual(fixture.host.data.transactions, original)
        XCTAssertEqual(try fixture.host.sqlite.cloudKitChangeToken(contextKey: context), before)
        XCTAssertNotNil(fixture.host.failure)
    }

    func testFailedSQLiteCommitRestoresPreviouslyInstalledReceiptBytes() async throws {
        let fixture = try fixture(receipt: true)
        fixture.enable(); try await settled(fixture)
        let asset = try XCTUnwrap(fixture.host.data.transactions.first?.attachment?.assets.first)
        let file = fixture.directory.appendingPathComponent(asset.storedPath)
        let oldBytes = try Data(contentsOf: file)
        let original = fixture.host.data.transactions
        let before = try fixture.host.sqlite.cloudKitChangeToken(contextKey: context)
        var remote = try XCTUnwrap(fixture.server.records["attachment_asset:\(asset.id.uuidString)"])
        let newBytes = Data(repeating: 0x42, count: oldBytes.count)
        remote.assetSHA256 = ckJournalHash(newBytes)
        try fixture.server.inject(remote, assetBytes: newBytes)
        fixture.host.failNextRemoteCommit = true
        fixture.coordinator.synchronize(); try await settled(fixture)
        XCTAssertEqual(try Data(contentsOf: file), oldBytes)
        XCTAssertEqual(fixture.host.data.transactions, original)
        XCTAssertEqual(try fixture.host.sqlite.cloudKitChangeToken(contextKey: context), before)
        XCTAssertNotNil(fixture.host.failure)
    }

    func testSameMetadataDifferentReceiptBytesIsNotAnEcho() {
        let id = UUID().uuidString
        var local = CloudKitSyncRecord(recordType: "attachment_asset", recordID: id, contentHash: String(repeating: "1", count: 64), assetSHA256: String(repeating: "a", count: 64))
        var remote = local; remote.assetSHA256 = String(repeating: "b", count: 64)
        XCTAssertFalse(CloudKitJournalMerger.sameValue(local, remote))
        local.assetSHA256 = remote.assetSHA256
        XCTAssertTrue(CloudKitJournalMerger.sameValue(local, remote))
    }

    func testDifferentAppleAccountDoesNotUploadPreviouslyBoundJournal() async throws {
        let fixture = try fixture()
        fixture.enable(); try await settled(fixture)
        let original = fixture.host.data.transactions
        let count = fixture.network.calls.count
        fixture.network.override = { call in call.kind == .account ? .account("different-apple-account") : nil }
        fixture.coordinator.synchronize(); try await settled(fixture)
        XCTAssertEqual(fixture.network.calls.dropFirst(count).map(\.kind), [.account])
        XCTAssertEqual(fixture.host.data.transactions, original)
        XCTAssertNotNil(fixture.host.failure)
    }

    func testPushHintAfterCurrentPullCoalescesExactlyOneFollowUp() async throws {
        let fixture = try fixture()
        fixture.enable(); try await settled(fixture)
        fixture.host.data.transactions[0].note = "Local upload in progress"
        try fixture.host.cloudKitFlushLocalChanges()
        fixture.network.hold = { $0.kind == .modify }
        fixture.coordinator.synchronize()
        let upload = try await next(fixture, .modify)
        let fetchesBeforePush = fixture.network.calls.filter { $0.kind == .fetch }.count
        var remote = fixture.host.data.transactions[0]
        remote.id = UUID(); remote.note = "Arrived after pull checkpoint"
        for index in remote.postings.indices { remote.postings[index].id = UUID() }
        try fixture.server.inject(CKTestData.record(remote, type: "transaction", parent: remote.ledgerID))
        fixture.coordinator.synchronize(reportProgress: false, requireFollowUpIfBusy: true)
        fixture.coordinator.synchronize(reportProgress: false, requireFollowUpIfBusy: true)
        fixture.network.hold = nil
        fixture.network.reply(upload, try fixture.server.answer(upload))
        try await settled(fixture)
        XCTAssertEqual(fixture.network.calls.filter { $0.kind == .fetch }.count, fetchesBeforePush + 1)
        XCTAssertTrue(fixture.host.data.transactions.contains { $0.id == remote.id })
    }

    func testBackgroundPushesAfterPullShareOneFollowUpAndReportCommittedData() async throws {
        let deadline = ControlledRefreshDeadline(expectedRequests: 2)
        let fixture = try fixture(deadline: deadline)
        fixture.enable(); try await settled(fixture)
        fixture.host.data.transactions[0].note = "Manual upload"
        try fixture.host.cloudKitFlushLocalChanges()
        fixture.network.hold = { $0.kind == .modify }
        fixture.coordinator.synchronize()
        let upload = try await next(fixture, .modify)
        let previousFetchCount = fixture.network.calls.filter { $0.kind == .fetch }.count
        let first = BackgroundRefreshRun(fixture.coordinator), second = BackgroundRefreshRun(fixture.coordinator)
        try await deadline.waitUntilRegistered()
        var remote = fixture.host.data.transactions[0]
        remote.id = UUID(); remote.note = "New remote row"
        for index in remote.postings.indices { remote.postings[index].id = UUID() }
        try fixture.server.inject(CKTestData.record(remote, type: "transaction", parent: remote.ledgerID))
        fixture.network.hold = nil
        fixture.network.reply(upload, try fixture.server.answer(upload))
        let firstResult = try await first.result(), secondResult = try await second.result()
        XCTAssertEqual(firstResult, .newData); XCTAssertEqual(secondResult, .newData)
        try await settled(fixture)
        XCTAssertEqual(fixture.network.calls.filter { $0.kind == .fetch }.count, previousFetchCount + 1)
        XCTAssertTrue(fixture.host.data.transactions.contains { $0.id == remote.id })
    }

    func testOwnedBackgroundDeadlineDuringUploadPreservesExactRetryAndRejectsLateAcceptance() async throws {
        let deadline = ControlledRefreshDeadline()
        let fixture = try fixture(deadline: deadline)
        fixture.enable(); try await settled(fixture)
        fixture.host.data.transactions[0].note = "Deadline pending upload"
        try fixture.host.cloudKitFlushLocalChanges()
        fixture.network.hold = { $0.kind == .modify }
        let refresh = BackgroundRefreshRun(fixture.coordinator)
        let upload = try await next(fixture, .modify)
        try await deadline.waitUntilRegistered()
        let before = try fixture.host.sqlite.pendingCloudKitRecords(contextKey: context)
        let accepted = try fixture.server.answer(upload)
        XCTAssertTrue(deadline.fireNext())
        let result = try await refresh.result()
        XCTAssertEqual(result, .failed)
        XCTAssertFalse(fixture.coordinator.isSyncing)
        XCTAssertTrue(fixture.host.data.syncEnabled, "A background deadline must not persist Off")
        XCTAssertTrue(fixture.network.canceledSessions.contains(upload.session))
        XCTAssertEqual(fixture.host.modalFailureCount, 0)
        XCTAssertEqual(fixture.host.progress.state, .failed)
        XCTAssertEqual(try fixture.host.sqlite.pendingCloudKitRecords(contextKey: context), before)
        fixture.network.reply(upload, accepted)
        try await settled(fixture)
        XCTAssertEqual(try fixture.host.sqlite.pendingCloudKitRecords(contextKey: context), before)
        fixture.network.hold = nil
        fixture.coordinator.synchronize(); try await settled(fixture)
        XCTAssertTrue(try fixture.host.sqlite.pendingCloudKitRecords(contextKey: context).isEmpty)
        XCTAssertEqual(fixture.network.calls.filter { $0.kind == .modify }.count, 2, "Only initial bootstrap plus the accepted upload should have been sent")
    }

    func testDeadlineAfterCommittedPullReportsNewDataAndPreservesHeldUpload() async throws {
        let deadline = ControlledRefreshDeadline()
        let fixture = try fixture(deadline: deadline)
        fixture.enable(); try await settled(fixture)
        fixture.host.data.transactions[0].note = "Local edit awaiting upload"
        try fixture.host.cloudKitFlushLocalChanges()
        var remote = fixture.host.data.transactions[0]
        remote.id = UUID(); remote.note = "Durably downloaded before the deadline"
        for index in remote.postings.indices { remote.postings[index].id = UUID() }
        try fixture.server.inject(CKTestData.record(remote, type: "transaction", parent: remote.ledgerID))
        let committedToken = fixture.server.token
        fixture.network.hold = { $0.kind == .modify }
        let refresh = BackgroundRefreshRun(fixture.coordinator)
        let upload = try await next(fixture, .modify)
        try await deadline.waitUntilRegistered()
        let pending = try fixture.host.sqlite.pendingCloudKitRecords(contextKey: context)
        XCTAssertTrue(fixture.host.data.transactions.contains { $0.id == remote.id })
        XCTAssertEqual(try fixture.host.sqlite.cloudKitChangeToken(contextKey: context), committedToken)
        let accepted = try fixture.server.answer(upload)
        XCTAssertTrue(deadline.fireNext())
        let outcome = try await refresh.result()
        XCTAssertEqual(outcome, .newData)
        XCTAssertFalse(fixture.coordinator.isSyncing)
        XCTAssertEqual(fixture.host.progress.state, .failed, "Completion reports durable data even though the unfinished upload is paused")
        XCTAssertEqual(try fixture.host.sqlite.pendingCloudKitRecords(contextKey: context), pending)
        fixture.network.reply(upload, accepted)
        try await settled(fixture)
        XCTAssertEqual(try fixture.host.sqlite.pendingCloudKitRecords(contextKey: context), pending)
        XCTAssertEqual(try fixture.host.sqlite.cloudKitChangeToken(contextKey: context), committedToken)
        XCTAssertEqual(fixture.host.modalFailureCount, 0)
    }

    func testOwnedDeadlineReturnsBeforeAdmittedDatabaseWorkFinishes() async throws {
        let deadline = ControlledRefreshDeadline(), database = ControlledDatabaseOperation()
        let fixture = try fixture(deadline: deadline, database: database)
        fixture.enable(); try await settled(fixture)
        let initialCalls = fixture.network.calls.count
        let token = try fixture.host.sqlite.cloudKitChangeToken(contextKey: context)
        database.arm()
        defer { database.release() }
        let refresh = BackgroundRefreshRun(fixture.coordinator)
        try await database.waitUntilEntered()
        try await deadline.waitUntilRegistered()
        XCTAssertTrue(deadline.fireNext())
        let outcome = try await refresh.result()
        XCTAssertEqual(outcome, .failed)
        XCTAssertFalse(database.hasExited, "The background callback must return while the admitted database operation is still held")
        XCTAssertFalse(fixture.coordinator.isSyncing)
        XCTAssertEqual(fixture.network.calls.dropFirst(initialCalls).map(\.kind), [.account])
        database.release()
        try await settled(fixture)
        XCTAssertEqual(fixture.network.calls.dropFirst(initialCalls).map(\.kind), [.account], "No fetch or successor database work may be admitted after retirement")
        XCTAssertEqual(try fixture.host.sqlite.cloudKitChangeToken(contextKey: context), token)
        XCTAssertTrue(fixture.host.data.syncEnabled)
        XCTAssertEqual(fixture.host.progress.state, .failed)
    }

    func testWatcherJoiningDuringConflictDatabaseWriteReportsNewConflict() async throws {
        let deadline = ControlledRefreshDeadline(), database = ControlledDatabaseOperation()
        let fixture = try fixture(deadline: deadline, database: database)
        fixture.enable(); try await settled(fixture)
        fixture.host.data.transactions[0].note = "Local conflicting upload"
        try fixture.host.cloudKitFlushLocalChanges()
        fixture.network.hold = { $0.kind == .modify }
        fixture.coordinator.synchronize(reportProgress: false)
        let upload = try await next(fixture, .modify)
        var remote = fixture.host.data.transactions[0]
        remote.note = "Changed remotely after the pull"
        try fixture.server.inject(CKTestData.record(remote, type: "transaction", parent: remote.ledgerID))
        let response = try fixture.server.answer(upload)
        database.arm()
        defer { database.release() }
        fixture.network.reply(upload, response)
        try await database.waitUntilEntered()
        // No watcher existed when the async conflict write began.
        let refresh = BackgroundRefreshRun(fixture.coordinator)
        try await deadline.waitUntilRegistered()
        database.release()
        let outcome = try await refresh.result()
        XCTAssertEqual(outcome, .newData)
        try await settled(fixture)
        XCTAssertEqual(try fixture.coordinator.conflicts().count, 1)
        XCTAssertEqual(fixture.host.modalFailureCount, 0)
    }

    func testBackgroundDeadlineJoiningUnresponsiveManualPassReturnsWithoutCancelOrFollowUp() async throws {
        let deadline = ControlledRefreshDeadline()
        let fixture = try fixture(controlled: true, deadline: deadline)
        fixture.enable()
        let account = try await next(fixture, .account)
        let refresh = BackgroundRefreshRun(fixture.coordinator)
        try await deadline.waitUntilRegistered()
        XCTAssertTrue(deadline.fireNext())
        let result = try await refresh.result()
        XCTAssertEqual(result, .failed)
        XCTAssertTrue(fixture.coordinator.isSyncing)
        XCTAssertFalse(fixture.network.canceledSessions.contains(account.session))
        fixture.network.automatic = true
        fixture.network.reply(account, .account("same-apple-account"))
        try await settled(fixture)
        XCTAssertEqual(fixture.network.clientCount, 1, "An expired push must not leave a self-follow-up queued")
    }

    func testForegroundReconnectAndFallbackAfterPullEachRequestOneFollowUp() async throws {
        for reconnect in [true, false] {
            let fixture = try fixture()
            fixture.enable(); try await settled(fixture)
            fixture.host.data.transactions[0].note = "Local edit during a foreground pass"
            try fixture.host.cloudKitFlushLocalChanges()
            fixture.network.hold = { $0.kind == .modify }
            fixture.coordinator.synchronize(reportProgress: false)
            let upload = try await next(fixture, .modify)
            let previousFetchCount = fixture.network.calls.filter { $0.kind == .fetch }.count
            var remote = fixture.host.data.transactions[0]
            remote.id = UUID(); remote.note = "Became available after the current pull"
            for index in remote.postings.indices { remote.postings[index].id = UUID() }
            try fixture.server.inject(CKTestData.record(remote, type: "transaction", parent: remote.ledgerID))
            let monitor = ControlledForegroundNetwork(), fallback = ControlledRefreshDeadline()
            let triggers = CloudKitForegroundSyncTriggers(dependencies: .init(
                makeNetworkMonitor: { monitor }, waitForFallback: { try await fallback.wait() }
            )) { fixture.coordinator.synchronize(reportProgress: false, requireFollowUpIfBusy: true) }
            defer { triggers.stop(); fallback.fireAll() }
            triggers.update(isActive: true, isEnabled: true, isRecovering: false, automaticTriggersEnabled: true)
            try await fallback.waitUntilRegistered()
            if reconnect {
                monitor.send(false); monitor.send(true); monitor.send(true)
            } else {
                XCTAssertTrue(fallback.fireNext())
                try await fallback.waitUntilRegistered(count: 2)
            }
            fixture.network.hold = nil
            fixture.network.reply(upload, try fixture.server.answer(upload))
            try await settled(fixture)
            XCTAssertEqual(fixture.network.calls.filter { $0.kind == .fetch }.count, previousFetchCount + 1)
            XCTAssertTrue(fixture.host.data.transactions.contains { $0.id == remote.id })
        }
    }

    func testForegroundReconnectRetriesQueuedOfflineEditWithoutAnotherEditOrActivation() async throws {
        let now = CKJournalLocked(Date(timeIntervalSince1970: 1_800_000_000))
        let fixture = try fixture(now: { now.value })
        fixture.enable(); try await settled(fixture)
        let monitor = ControlledForegroundNetwork(), fallback = ControlledRefreshDeadline()
        let triggers = CloudKitForegroundSyncTriggers(dependencies: .init(
            makeNetworkMonitor: { monitor }, waitForFallback: { try await fallback.wait() }
        )) { fixture.coordinator.synchronize(reportProgress: false, requireFollowUpIfBusy: true) }
        defer { triggers.stop(); fallback.fireAll() }
        triggers.update(isActive: true, isEnabled: true, isRecovering: false, automaticTriggersEnabled: true)
        monitor.send(false)
        fixture.host.data.transactions[0].note = "Edited while the active app was offline"
        try fixture.host.cloudKitFlushLocalChanges()
        fixture.network.override = { call in
            call.kind == .account ? .failure(CloudKitSyncError.retryable("Network temporarily unavailable", nil)) : nil
        }
        fixture.coordinator.synchronize(reportProgress: false)
        try await settled(fixture)
        XCTAssertEqual(fixture.host.progress.state, .failed)
        XCTAssertFalse(try fixture.host.sqlite.pendingCloudKitRecords(contextKey: context).isEmpty)
        now.change { $0 = $0.addingTimeInterval(300) }
        fixture.network.override = nil
        monitor.send(true)
        try await settled(fixture)
        XCTAssertTrue(try fixture.host.sqlite.pendingCloudKitRecords(contextKey: context).isEmpty)
        XCTAssertEqual(fixture.host.progress.state, .succeeded)
        XCTAssertTrue(fixture.host.data.syncEnabled)
    }

    func testActiveApplicationPushDeadlineDoesNotCancelForegroundOwnedPass() async throws {
        let deadline = ControlledRefreshDeadline()
        let fixture = try fixture(controlled: true, deadline: deadline)
        fixture.host.data.syncEnabled = true
        let refresh = BackgroundRefreshRun(fixture.coordinator, isForeground: true)
        let account = try await next(fixture, .account)
        try await deadline.waitUntilRegistered()
        XCTAssertTrue(deadline.fireNext())
        let result = try await refresh.result()
        XCTAssertEqual(result, .failed)
        XCTAssertTrue(fixture.coordinator.isSyncing)
        XCTAssertFalse(fixture.network.canceledSessions.contains(account.session))
        fixture.network.automatic = true
        fixture.network.reply(account, .account("same-apple-account"))
        try await settled(fixture)
        XCTAssertEqual(fixture.host.progress.state, .succeeded)
        XCTAssertEqual(fixture.network.clientCount, 1)
    }

    func testLeavingForegroundRetiresUnbudgetedWorkButPreservesQueuedChanges() async throws {
        let fixture = try fixture(controlled: true)
        fixture.enable()
        let account = try await next(fixture, .account)
        fixture.coordinator.suspendForegroundWork()
        XCTAssertFalse(fixture.coordinator.isSyncing)
        XCTAssertTrue(fixture.network.canceledSessions.contains(account.session))
        XCTAssertTrue(fixture.host.data.syncEnabled)
        fixture.network.reply(account, .account("same-apple-account"))
        try await settled(fixture)
        XCTAssertEqual(fixture.network.calls.map(\.kind), [.account])
        XCTAssertEqual(fixture.host.progress.state, .idle)
    }

    func testLeavingForegroundKeepsOnlyTheExistingBoundedPushLease() async throws {
        let deadline = ControlledRefreshDeadline()
        let fixture = try fixture(controlled: true, deadline: deadline)
        fixture.host.data.syncEnabled = true
        let refresh = BackgroundRefreshRun(fixture.coordinator, isForeground: true)
        let account = try await next(fixture, .account)
        try await deadline.waitUntilRegistered()
        fixture.coordinator.suspendForegroundWork()
        XCTAssertTrue(fixture.coordinator.isSyncing)
        XCTAssertFalse(fixture.network.canceledSessions.contains(account.session))
        XCTAssertTrue(deadline.fireNext())
        let result = try await refresh.result()
        XCTAssertEqual(result, .failed)
        XCTAssertFalse(fixture.coordinator.isSyncing)
        XCTAssertTrue(fixture.network.canceledSessions.contains(account.session))
        fixture.network.reply(account, .account("same-apple-account"))
        try await settled(fixture)
        XCTAssertEqual(fixture.network.calls.map(\.kind), [.account])
    }

    func testActivePushKeepsForegroundFollowUpAfterItsCallbackDeadline() async throws {
        let deadline = ControlledRefreshDeadline()
        let fixture = try fixture(deadline: deadline)
        fixture.enable(); try await settled(fixture)
        fixture.host.data.transactions[0].note = "Foreground upload in progress"
        try fixture.host.cloudKitFlushLocalChanges()
        fixture.network.hold = { $0.kind == .modify }
        fixture.coordinator.synchronize(reportProgress: false)
        let upload = try await next(fixture, .modify)
        let previousFetchCount = fixture.network.calls.filter { $0.kind == .fetch }.count
        var remote = fixture.host.data.transactions[0]
        remote.id = UUID(); remote.note = "Available after the foreground checkpoint"
        for index in remote.postings.indices { remote.postings[index].id = UUID() }
        try fixture.server.inject(CKTestData.record(remote, type: "transaction", parent: remote.ledgerID))
        let refresh = BackgroundRefreshRun(fixture.coordinator, isForeground: true)
        try await deadline.waitUntilRegistered()
        XCTAssertTrue(deadline.fireNext())
        let result = try await refresh.result()
        XCTAssertEqual(result, .failed)
        XCTAssertFalse(fixture.network.canceledSessions.contains(upload.session))
        fixture.network.hold = nil
        fixture.network.reply(upload, try fixture.server.answer(upload))
        try await settled(fixture)
        XCTAssertEqual(fixture.network.calls.filter { $0.kind == .fetch }.count, previousFetchCount + 1)
        XCTAssertTrue(fixture.host.data.transactions.contains { $0.id == remote.id })
    }

    func testManualAndForegroundRequestsPromoteBackgroundPassBeyondItsDeadline() async throws {
        for manual in [true, false] {
            let deadline = ControlledRefreshDeadline()
            let fixture = try fixture(controlled: true, deadline: deadline)
            fixture.host.data.syncEnabled = true
            let refresh = BackgroundRefreshRun(fixture.coordinator)
            let account = try await next(fixture, .account)
            try await deadline.waitUntilRegistered()
            fixture.coordinator.synchronize(reportProgress: manual, requireFollowUpIfBusy: manual)
            XCTAssertTrue(deadline.fireNext())
            let result = try await refresh.result()
            XCTAssertEqual(result, .failed)
            XCTAssertTrue(fixture.coordinator.isSyncing)
            XCTAssertFalse(fixture.network.canceledSessions.contains(account.session), manual ? "Manual promotion" : "Foreground promotion")
            fixture.network.automatic = true
            fixture.network.reply(account, .account("same-apple-account"))
            try await settled(fixture)
            XCTAssertEqual(fixture.host.progress.state, .succeeded)
        }
    }

    func testOffReenableAndLateDeadlineCannotCancelNewSession() async throws {
        let deadline = ControlledRefreshDeadline(ignoresCancellation: true)
        let fixture = try fixture(controlled: true, deadline: deadline)
        fixture.host.data.syncEnabled = true
        let refresh = BackgroundRefreshRun(fixture.coordinator)
        let old = try await next(fixture, .account)
        try await deadline.waitUntilRegistered()
        try fixture.disable()
        let offResult = try await refresh.result()
        XCTAssertEqual(offResult, .noData)
        fixture.enable()
        let current = try await next(fixture, .account)
        XCTAssertTrue(deadline.fireNext())
        fixture.network.reply(old, .account("obsolete-account"))
        try await settled(fixture, retiredOnly: true)
        XCTAssertTrue(fixture.coordinator.isSyncing)
        XCTAssertFalse(fixture.network.canceledSessions.contains(current.session))
        fixture.network.automatic = true
        fixture.network.reply(current, .account("same-apple-account"))
        try await settled(fixture)
        XCTAssertTrue(fixture.host.data.syncEnabled)
        XCTAssertEqual(fixture.host.progress.state, .succeeded)
    }

    func testBackgroundOutcomeExcludesEchoAndTimestampButIncludesRemoteDomainAndConflict() async throws {
        let deadline = ControlledRefreshDeadline()
        let fixture = try fixture(deadline: deadline)
        fixture.enable(); try await settled(fixture)
        let echo = try await BackgroundRefreshRun(fixture.coordinator).result()
        XCTAssertEqual(echo, .noData)
        var remote = fixture.host.data.transactions[0]
        remote.note = "Changed on another device"
        try fixture.server.inject(CKTestData.record(remote, type: "transaction", parent: remote.ledgerID))
        let changed = try await BackgroundRefreshRun(fixture.coordinator).result()
        XCTAssertEqual(changed, .newData)
        XCTAssertEqual(fixture.host.data.transactions[0].note, remote.note)
        fixture.host.data.transactions[0].note = "New local conflict"
        try fixture.host.cloudKitFlushLocalChanges()
        remote.note = "New remote conflict"
        try fixture.server.inject(CKTestData.record(remote, type: "transaction", parent: remote.ledgerID))
        let conflict = try await BackgroundRefreshRun(fixture.coordinator).result()
        XCTAssertEqual(conflict, .newData)
        XCTAssertEqual(try fixture.coordinator.conflicts().count, 1)
        XCTAssertEqual(fixture.host.modalFailureCount, 0)
        let duplicate = try await BackgroundRefreshRun(fixture.coordinator).result()
        XCTAssertEqual(duplicate, .failed, "Repeated identical conflict is a failure without new fetched content")
    }

    func testBackgroundRefreshWhileOffStartsNothingAndReturnsNoData() async throws {
        let fixture = try fixture()
        let result = try await BackgroundRefreshRun(fixture.coordinator).result()
        XCTAssertEqual(result, .noData)
        XCTAssertTrue(fixture.network.calls.isEmpty)
        XCTAssertFalse(fixture.host.data.syncEnabled)
    }

    func testOnePushDeadlineDoesNotCancelAnotherActivePushLease() async throws {
        let deadline = ControlledRefreshDeadline(expectedRequests: 2)
        let fixture = try fixture(controlled: true, deadline: deadline)
        fixture.host.data.syncEnabled = true
        let first = BackgroundRefreshRun(fixture.coordinator)
        let account = try await next(fixture, .account)
        try await deadline.waitUntilRegistered(count: 1)
        let second = BackgroundRefreshRun(fixture.coordinator)
        try await deadline.waitUntilRegistered()
        XCTAssertTrue(deadline.fireNext())
        let firstResult = try await first.result()
        XCTAssertEqual(firstResult, .failed)
        XCTAssertTrue(fixture.coordinator.isSyncing)
        XCTAssertFalse(fixture.network.canceledSessions.contains(account.session))
        XCTAssertTrue(deadline.fireNext())
        let secondResult = try await second.result()
        XCTAssertEqual(secondResult, .failed)
        XCTAssertFalse(fixture.coordinator.isSyncing)
        XCTAssertTrue(fixture.network.canceledSessions.contains(account.session))
        fixture.network.reply(account, .account("same-apple-account"))
        try await settled(fixture)
    }

    private func fixture(server: CKJournalTestServer? = nil, empty: Bool = false, controlled: Bool = false, transactionCount: Int = 1, legacyAccepted: Bool = false, receipt: Bool = false, deadline: ControlledRefreshDeadline? = nil, database: ControlledDatabaseOperation? = nil, now: @escaping @Sendable () -> Date = { Date(timeIntervalSince1970: 1_800_000_000) }, configure: (inout CloudKitSyncDependencies) -> Void = { _ in }) throws -> CKJournalFixture {
        let fixture = try CKJournalFixture(server: server ?? CKJournalTestServer(), empty: empty, controlled: controlled, transactionCount: transactionCount, legacyAccepted: legacyAccepted, receipt: receipt, deadline: deadline, database: database, now: now, configure: configure)
        addTeardownBlock { await fixture.close() }
        return fixture
    }
    // These are harness liveness bounds, not the simulated background deadlines.
    // Cold hosted simulators can spend over ten seconds starting the first passes.
    private let observationTimeout: TimeInterval = 30

    private func next(_ fixture: CKJournalFixture, _ kind: CKJournalCall.Kind) async throws -> CKJournalCall {
        let ready = fixture.network.nextExpectation()
        guard await XCTWaiter.fulfillment(of: [ready], timeout: observationTimeout) == .completed, let call = fixture.network.takeNext() else {
            throw CloudKitSyncError.service("Controlled CloudKit call did not arrive. Progress: \(fixture.host.progress.state). Failure: \(fixture.host.failure ?? "none"). Calls: \(fixture.network.calls.map { $0.kind.rawValue }).")
        }
        XCTAssertEqual(call.kind, kind)
        return call
    }
    private func completeInitialHandshake(_ fixture: CKJournalFixture) async throws {
        fixture.network.reply(try await next(fixture, .account), .account("same-apple-account"))
        fixture.network.reply(try await next(fixture, .prepare), .prepared)
    }
    private func settled(_ fixture: CKJournalFixture, retiredOnly: Bool = false) async throws {
        let done = XCTestExpectation(description: "owned CloudKit passes settled")
        let task = Task {
            if retiredOnly { await fixture.coordinator.waitForRetiredPasses() }
            else { await fixture.coordinator.waitUntilIdle() }
            done.fulfill()
        }
        guard await XCTWaiter.fulfillment(of: [done], timeout: observationTimeout) == .completed else {
            fixture.coordinator.cancel(); fixture.network.abort(); task.cancel()
            throw CloudKitSyncError.service("Controlled CloudKit pass did not settle. Progress: \(fixture.host.progress.state). Failure: \(fixture.host.failure ?? "none"). Calls: \(fixture.network.calls.map { $0.kind.rawValue }).")
        }
        await task.value
    }
}

@MainActor
private final class CKJournalFixture {
    let directory: URL
    let host: CKJournalHost
    let server: CKJournalTestServer
    let network: CKJournalNetwork
    let coordinator: CloudKitJournalSyncCoordinator
    private let deadline: ControlledRefreshDeadline?
    private let database: ControlledDatabaseOperation?
    init(server: CKJournalTestServer, empty: Bool, controlled: Bool, transactionCount: Int, legacyAccepted: Bool, receipt: Bool, deadline: ControlledRefreshDeadline?, database: ControlledDatabaseOperation?, now: @escaping @Sendable () -> Date, configure: (inout CloudKitSyncDependencies) -> Void) throws {
        self.deadline = deadline
        self.database = database
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("CloudKitJournalTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var data = empty ? JournalData() : CKTestData.make(transactionCount: transactionCount)
        if receipt {
            let bytes = Data("original receipt bytes".utf8)
            let asset = AttachmentAsset(originalFilename: "original.txt", storedPath: "Attachments/original.txt", mimeType: "text/plain", sizeBytes: Int64(bytes.count))
            data.transactions[0].attachment = AttachmentContainer(assets: [asset])
            let file = directory.appendingPathComponent(asset.storedPath)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try bytes.write(to: file)
        }
        host = try CKJournalHost(data: data, directory: directory, legacyAccepted: legacyAccepted)
        self.server = server
        network = CKJournalNetwork(server: server, automatic: !controlled)
        let network = network
        var dependencies = CloudKitSyncDependencies(configuration: { CloudKitSyncConfiguration() }, makeClient: { _ in network.makeClient() }, automaticTriggersEnabled: false, now: now)
        if let deadline { dependencies.backgroundRefreshDeadline = { try await deadline.wait() } }
        if let database { dependencies.beforeDatabaseOperation = { database.enterIfArmed() } }
        configure(&dependencies)
        coordinator = CloudKitJournalSyncCoordinator(host: host, dependencies: dependencies)
    }
    func enable() { host.data.syncEnabled = true; coordinator.synchronize() }
    func disable() throws { host.data.syncEnabled = false; coordinator.cancel(); try host.cloudKitFlushLocalChanges() }
    func close() async {
        database?.release(); coordinator.cancel(); deadline?.fireAll(); network.abort(); await coordinator.waitUntilIdle()
        try? FileManager.default.removeItem(at: directory)
    }
}

@MainActor
private final class CKJournalHost: CloudKitJournalSyncHost {
    var data: JournalData
    private var baseline: JournalData
    let sqlite: SQLiteJournalStore
    let directory: URL
    var progress = CloudSyncProgress.idle
    var failure: String?
    var modalFailureCount = 0
    var failNextRemoteCommit = false
    var remoteCommitCount = 0
    var cloudKitJournalData: JournalData { data }
    var cloudKitSQLiteStore: SQLiteJournalStore { sqlite }
    init(data: JournalData, directory: URL, legacyAccepted: Bool) throws {
        self.data = data; baseline = data; self.directory = directory
        sqlite = SQLiteJournalStore(databaseURL: directory.appendingPathComponent("journal.sqlite"))
        try sqlite.replaceData(data, trackSyncChanges: true)
        if legacyAccepted {
            let pending = try sqlite.claimPendingSyncChanges(limit: 10_000)
            try sqlite.markSyncChangesAccepted(pending.enumerated().map { SQLiteAcceptedSyncChange(clientChangeID: $0.element.clientChangeID, recordType: $0.element.recordType, recordID: $0.element.recordID, serverRevision: Int64($0.offset + 1)) })
            try sqlite.setLastPulledServerRevision(Int64(pending.count))
        }
    }
    func cloudKitFlushLocalChanges() throws { try sqlite.persist(data, previous: baseline, trackSyncChanges: true); baseline = data }
    func cloudKitValidate(_ candidate: JournalData) throws {
        let ledgers = Set(candidate.ledgers.map(\.id))
        guard ledgers.count == candidate.ledgers.count, Set(candidate.accounts.map(\.id)).count == candidate.accounts.count else { throw CloudKitSyncError.invalidData("Duplicate fixture identities") }
        let accounts = Dictionary(uniqueKeysWithValues: candidate.accounts.map { ($0.id, $0) })
        for account in candidate.accounts {
            guard ledgers.contains(account.ledgerID), account.parentID == nil || accounts[account.parentID!]?.ledgerID == account.ledgerID else { throw CloudKitSyncError.invalidData("Incomplete account graph") }
        }
        for transaction in candidate.transactions {
            guard ledgers.contains(transaction.ledgerID), transaction.postings.count >= 2,
                  transaction.postings.allSatisfy({ accounts[$0.accountID]?.ledgerID == transaction.ledgerID }),
                  transaction.postings.reduce(Decimal.zero, { $0 + $1.amount }) == .zero else { throw CloudKitSyncError.invalidData("Incomplete transaction graph") }
        }
    }
    func cloudKitCommitRemote(_ records: [CloudKitSyncRecord], data candidate: JournalData, contextKey: String, changeToken: Data?, receiptInstallationID: UUID?) throws {
        if failNextRemoteCommit { failNextRemoteCommit = false; throw CloudKitSyncError.service("Injected SQLite commit failure") }
        try sqlite.persistCloudKitPull(records, data: candidate, previous: baseline, contextKey: contextKey, changeToken: changeToken, receiptInstallationID: receiptInstallationID)
        data = candidate; baseline = candidate
        remoteCommitCount += 1
    }
    func cloudKitCommitConflictResolution(id: String, keepLocal: Bool, data: JournalData, contextKey: String, receiptInstallationID: UUID?) throws {
        throw CloudKitSyncError.service("Conflict choice is outside this host fixture's scope")
    }
    func cloudKitCommitConflictResolutions(_ choices: [CloudKitConflictResolution], data candidate: JournalData, contextKey: String, verifiedRemote: [String: CloudKitSyncRecord], receiptInstallationID: UUID?) throws {
        try sqlite.resolveCloudKitConflicts(choices, contextKey: contextKey, data: candidate, previous: baseline, verifiedRemote: verifiedRemote, receiptInstallationID: receiptInstallationID)
        data = candidate; baseline = candidate
    }
    func cloudKitAttachmentURL(for asset: AttachmentAsset) throws -> URL {
        let path = asset.storedPath
        guard !path.hasPrefix("/"), !path.split(separator: "/").contains("..") else { throw CloudKitSyncError.invalidData("Invalid fixture receipt path") }
        return directory.appendingPathComponent(path)
    }
    func cloudKitSyncDidUpdate(_ value: CloudSyncProgress) { progress = value }
    func cloudKitSyncDidFail(_ message: String) { modalFailureCount += 1; failure = message }
    func cloudKitSyncDidFinish(at date: Date) throws {
        var snapshot = data; snapshot.lastSyncedAt = date
        try sqlite.persist(snapshot, previous: baseline, trackSyncChanges: false)
        data = snapshot; baseline = snapshot; failure = nil
    }
}

private enum CKTestData {
    static func make(transactionCount: Int = 1) -> JournalData {
        let ledger = Ledger(name: "Synthetic CloudKit journal")
        let currency = Commodity(ledgerID: ledger.id, symbol: "USD", name: "US Dollar")
        let assets = Account(ledgerID: ledger.id, name: "Assets", kind: .asset)
        let expenses = Account(ledgerID: ledger.id, name: "Expenses", kind: .expense)
        let checking = Account(ledgerID: ledger.id, parentID: assets.id, commodityID: currency.id, name: "Checking", kind: .asset)
        let food = Account(ledgerID: ledger.id, parentID: expenses.id, commodityID: currency.id, name: "Food", kind: .expense)
        let transactions = (0..<transactionCount).map { index in LedgerTransaction(ledgerID: ledger.id, date: Date(timeIntervalSince1970: 1_600_000_000 + Double(index)), payee: "Fixture", note: "Synthetic \(index)", number: "", cleared: true, postings: [Posting(accountID: checking.id, commodityID: currency.id, amount: -2), Posting(accountID: food.id, commodityID: currency.id, amount: 2, listIndex: 1)]) }
        return JournalData(ledgers: [ledger], commodities: [currency], accounts: [assets, expenses, checking, food], transactions: transactions, selectedLedgerID: ledger.id)
    }
    static func record<T: Encodable & Identifiable>(_ value: T, type: String, parent: UUID?) throws -> CloudKitSyncRecord where T.ID == UUID {
        let bytes = try JSONEncoder.appEncoder.encode(value)
        return CloudKitSyncRecord(recordType: type, recordID: value.id.uuidString, parentRecordID: parent?.uuidString, contentHash: ckJournalHash(bytes), payloadJSON: String(decoding: bytes, as: UTF8.self), clientChangeID: UUID().uuidString, systemFields: Data("remote-metadata".utf8))
    }
    static func records(_ data: JournalData) throws -> [CloudKitSyncRecord] {
        var records = try data.ledgers.map { try record($0, type: "ledger", parent: nil) }
        records += try data.commodities.map { try record($0, type: "commodity", parent: $0.ledgerID) }
        records += try data.accounts.map { try record($0, type: "account", parent: $0.parentID ?? $0.ledgerID) }
        records += try data.transactions.map { try record($0, type: "transaction", parent: $0.ledgerID) }
        for transaction in data.transactions {
            guard let container = transaction.attachment else { continue }
            records += try container.assets.map { try record($0, type: "attachment_asset", parent: container.id) }
        }
        return records
    }
}

private struct CKJournalCall: Sendable {
    enum Kind: String, Sendable { case account, prepare, fetch, modify }
    let id = UUID()
    let session: UUID
    let kind: Kind
    var since: Data? = nil
    var records: [CloudKitSyncRecord] = []
}
private enum CKJournalReply: Sendable {
    case account(String), prepared, page(CloudKitSyncPage), modified(CloudKitSyncModifyResult), failure(Error)
}

private final class CKJournalNetwork: @unchecked Sendable {
    private struct State {
        var calls: [CKJournalCall] = []
        var pending: [UUID: @Sendable (CKJournalReply) -> Void] = [:]
        var consumed: Set<UUID> = []
        var controlled: Set<UUID> = []
        var waiters: [XCTestExpectation] = []
        var canceled: Set<UUID> = []
        var clientCount = 0
        var automatic: Bool
        var hold: (@Sendable (CKJournalCall) -> Bool)?
        var override: (@Sendable (CKJournalCall) -> CKJournalReply?)?
    }
    private let state: CKJournalLocked<State>
    private let server: CKJournalTestServer
    init(server: CKJournalTestServer, automatic: Bool) { self.server = server; state = CKJournalLocked(State(automatic: automatic)) }
    var calls: [CKJournalCall] { state.value.calls }
    var canceledSessions: Set<UUID> { state.value.canceled }
    var clientCount: Int { state.value.clientCount }
    var automatic: Bool { get { state.value.automatic } set { state.change { $0.automatic = newValue } } }
    var hold: (@Sendable (CKJournalCall) -> Bool)? { get { state.value.hold } set { state.change { $0.hold = newValue } } }
    var override: (@Sendable (CKJournalCall) -> CKJournalReply?)? { get { state.value.override } set { state.change { $0.override = newValue } } }
    func makeClient() -> any CloudKitSyncTransport { state.change { $0.clientCount += 1 }; return CKJournalTransport(network: self) }
    func cancel(_ session: UUID) { state.change { $0.canceled.insert(session) } }
    func issue(_ call: CKJournalCall) async throws -> CKJournalReply {
        let result: CKJournalReply = await withCheckedContinuation { continuation in
            let controls = state.change { current -> (Bool, Bool, CKJournalReply?, [XCTestExpectation]) in
                current.calls.append(call); current.pending[call.id] = { continuation.resume(returning: $0) }
                let automatic = current.automatic, held = current.hold?(call) == true
                let response = current.override?(call)
                let controlled = response == nil && (!automatic || held)
                let waiters: [XCTestExpectation]
                if controlled {
                    current.controlled.insert(call.id)
                    waiters = current.waiters; current.waiters = []
                } else { waiters = [] }
                return (automatic, held, response, waiters)
            }
            if let response = controls.2 { reply(call, response) }
            else if controls.0 && !controls.1 {
                do { reply(call, try server.answer(call)) } catch { reply(call, .failure(error)) }
            }
            for waiter in controls.3 { waiter.fulfill() }
        }
        if case .failure(let error) = result { throw error }
        return result
    }
    func reply(_ call: CKJournalCall, _ response: CKJournalReply) { state.change { $0.pending.removeValue(forKey: call.id) }?(response) }
    func nextExpectation() -> XCTestExpectation {
        let ready = XCTestExpectation(description: "controlled CloudKit request")
        let available = state.change { current -> Bool in
            if current.calls.contains(where: { current.controlled.contains($0.id) && current.pending[$0.id] != nil && !current.consumed.contains($0.id) }) { return true }
            current.waiters.append(ready); return false
        }
        if available { ready.fulfill() }
        return ready
    }
    func takeNext() -> CKJournalCall? {
        state.change { current in
            guard let call = current.calls.first(where: { current.controlled.contains($0.id) && current.pending[$0.id] != nil && !current.consumed.contains($0.id) }) else { return nil }
            current.consumed.insert(call.id); return call
        }
    }
    func abort() {
        let pending = state.change { current in let values = Array(current.pending.values); current.pending = [:]; return values }
        for completion in pending { completion(.failure(CancellationError())) }
    }
}
private struct CKJournalTransport: CloudKitSyncTransport {
    let network: CKJournalNetwork
    let session = UUID()
    func accountIdentifier() async throws -> String {
        guard case .account(let value) = try await network.issue(CKJournalCall(session: session, kind: .account)) else { throw CloudKitSyncError.service("Wrong fake account response") }; return value
    }
    func prepareZone() async throws {
        guard case .prepared = try await network.issue(CKJournalCall(session: session, kind: .prepare)) else { throw CloudKitSyncError.service("Wrong fake prepare response") }
    }
    func fetchChanges(since: Data?) async throws -> CloudKitSyncPage {
        guard case .page(let value) = try await network.issue(CKJournalCall(session: session, kind: .fetch, since: since)) else { throw CloudKitSyncError.service("Wrong fake page response") }; return value
    }
    func modifyRecords(_ records: [CloudKitSyncRecord]) async throws -> CloudKitSyncModifyResult {
        guard case .modified(let value) = try await network.issue(CKJournalCall(session: session, kind: .modify, records: records)) else { throw CloudKitSyncError.service("Wrong fake modify response") }; return value
    }
    func cancel() { network.cancel(session) } // Deliberately leave responses pending for late-result tests.
}

private final class CKJournalTestServer: @unchecked Sendable {
    private struct State {
        var records: [String: CloudKitSyncRecord] = [:]
        var changes: [CloudKitSyncRecord] = []
        var blobs: [String: Data] = [:]
        var savedMutationIDs: Set<String> = []
    }
    private let state = CKJournalLocked(State())
    private let directory: URL
    private let pageSize: Int
    init(pageSize: Int = 200) throws {
        self.pageSize = pageSize
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("CloudKitFakeServer-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }
    deinit { try? FileManager.default.removeItem(at: directory) }
    var records: [String: CloudKitSyncRecord] { state.value.records }
    var savedMutationIDs: Set<String> { state.value.savedMutationIDs }
    var token: Data { Self.token(state.value.changes.count) }
    private static func token(_ value: Int) -> Data { Data("cursor-\(value)".utf8) }
    private static func position(_ token: Data?) -> Int {
        guard let token, let text = String(data: token, encoding: .utf8), text.hasPrefix("cursor-") else { return 0 }
        return Int(text.dropFirst(7)) ?? 0
    }
    func inject(_ record: CloudKitSyncRecord, assetBytes: Data? = nil) throws {
        state.change { current in
            var record = record
            record.systemFields = Data("server-version-\(current.changes.count + 1)".utf8)
            record.assetFileURL = nil
            current.records[record.key] = record; current.changes.append(record)
            if let assetBytes { current.blobs[record.key] = assetBytes }
        }
    }
    func answer(_ call: CKJournalCall) throws -> CKJournalReply {
        try state.change { current in
            switch call.kind {
            case .account: return .account("same-apple-account")
            case .prepare: return .prepared
            case .fetch:
                let start = Self.position(call.since)
                let end = min(start + pageSize, current.changes.count)
                guard start <= end else { return .failure(CloudKitSyncError.changeTokenExpired) }
                var records = Array(current.changes[start..<end])
                for index in records.indices where records[index].recordType == "attachment_asset" && records[index].operation != "delete" {
                    guard let bytes = current.blobs[records[index].key] else { continue }
                    let file = directory.appendingPathComponent(UUID().uuidString)
                    try bytes.write(to: file)
                    records[index].assetFileURL = file
                }
                return .page(CloudKitSyncPage(records: records, changeToken: Self.token(end), moreComing: end < current.changes.count))
            case .modify:
                var saved: [CloudKitSyncRecord] = [], conflicts: [CloudKitSyncRecord] = []
                for input in call.records {
                    if let existing = current.records[input.key], input.systemFields != existing.systemFields {
                        conflicts.append(existing); continue
                    }
                    var record = input
                    if record.recordType == "attachment_asset", record.operation != "delete" {
                        guard let file = record.assetFileURL else { throw CloudKitSyncError.invalidData("Fake upload needs receipt bytes") }
                        let bytes = try Data(contentsOf: file)
                        guard record.assetSHA256 == ckJournalHash(bytes) else { throw CloudKitSyncError.invalidData("Fake upload checksum mismatch") }
                        current.blobs[record.key] = bytes
                    }
                    record.assetFileURL = nil
                    record.systemFields = Data("server-version-\(current.changes.count + 1)".utf8)
                    current.records[record.key] = record; current.changes.append(record)
                    if let id = record.clientChangeID { current.savedMutationIDs.insert(id) }
                    saved.append(record)
                }
                return .modified(CloudKitSyncModifyResult(saved: saved, conflicts: conflicts))
            }
        }
    }
}

private final class CKJournalLocked<Value>: @unchecked Sendable {
    private let lock = NSRecursiveLock()
    private var storage: Value
    init(_ value: Value) { storage = value }
    var value: Value { lock.lock(); defer { lock.unlock() }; return storage }
    @discardableResult func change<Result>(_ body: (inout Value) throws -> Result) rethrows -> Result {
        lock.lock(); defer { lock.unlock() }; return try body(&storage)
    }
}
private func ckJournalHash(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

@MainActor
private final class BackgroundRefreshRun {
    private let done = XCTestExpectation(description: "background callback returned without waiting for unrelated work")
    private let task: Task<CloudKitBackgroundRefreshOutcome, Never>
    init(_ coordinator: CloudKitJournalSyncCoordinator, isForeground: Bool = false) {
        let done = done
        task = Task {
            let value = await coordinator.backgroundRefresh(isForeground: isForeground)
            done.fulfill()
            return value
        }
    }
    func result() async throws -> CloudKitBackgroundRefreshOutcome {
        guard await XCTWaiter.fulfillment(of: [done], timeout: 5) == .completed else {
            task.cancel()
            throw CloudKitSyncError.service("Background completion exceeded its controlled deadline")
        }
        return await task.value
    }
}

private final class ControlledRefreshDeadline: @unchecked Sendable {
    private struct Waiter { let id: UUID; let continuation: CheckedContinuation<Void, Error> }
    private let lock = NSLock()
    private var waiters: [Waiter] = []
    private var canceled: Set<UUID> = []
    private let ignoresCancellation: Bool
    private let expectedRequests: Int
    private var registrationCount = 0
    private var registrationWaiters: [(Int, XCTestExpectation)] = []
    init(expectedRequests: Int = 1, ignoresCancellation: Bool = false) {
        self.expectedRequests = expectedRequests
        self.ignoresCancellation = ignoresCancellation
    }
    func wait() async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                lock.lock()
                if canceled.remove(id) != nil { lock.unlock(); continuation.resume(throwing: CancellationError()); return }
                waiters.append(Waiter(id: id, continuation: continuation))
                registrationCount += 1
                let ready = registrationWaiters.filter { $0.0 <= registrationCount }.map { $0.1 }
                registrationWaiters.removeAll { $0.0 <= registrationCount }
                lock.unlock()
                for expectation in ready { expectation.fulfill() }
            }
        } onCancel: { self.cancel(id) }
    }
    private func cancel(_ id: UUID) {
        guard !ignoresCancellation else { return }
        lock.lock()
        if let index = waiters.firstIndex(where: { $0.id == id }) {
            let value = waiters.remove(at: index); lock.unlock()
            value.continuation.resume(throwing: CancellationError())
        } else { canceled.insert(id); lock.unlock() }
    }
    @discardableResult func fireNext() -> Bool {
        lock.lock()
        guard !waiters.isEmpty else { lock.unlock(); return false }
        let value = waiters.removeFirst(); lock.unlock(); value.continuation.resume()
        return true
    }
    func fireAll() { while fireNext() {} }
    private func registrationExpectation(count: Int) -> XCTestExpectation {
        let expectation = XCTestExpectation(description: "background deadline registered")
        lock.lock()
        let ready = registrationCount >= count
        if !ready { registrationWaiters.append((count, expectation)) }
        lock.unlock()
        if ready { expectation.fulfill() }
        return expectation
    }
    @MainActor func waitUntilRegistered(count: Int? = nil) async throws {
        let expectation = registrationExpectation(count: count ?? expectedRequests)
        guard await XCTWaiter.fulfillment(of: [expectation], timeout: 5) == .completed else { throw CloudKitSyncError.service("Deadline was not registered") }
    }
}

/// Holds an actual admitted coordinator database operation, with a watchdog only
/// to release resources if a regression blocks the MainActor callback itself.
private final class ControlledDatabaseOperation: @unchecked Sendable {
    private struct State { var armed = false; var exited = false }
    private let state = CKJournalLocked(State())
    private let entered = XCTestExpectation(description: "database operation admitted")
    private let resume = DispatchSemaphore(value: 0)
    var hasExited: Bool { state.value.exited }
    func arm() { state.change { $0.armed = true } }
    func enterIfArmed() {
        let hold = state.change { value in let armed = value.armed; value.armed = false; return armed }
        guard hold else { return }
        entered.fulfill()
        _ = resume.wait(timeout: .now() + 15)
        state.change { $0.exited = true }
    }
    func release() { resume.signal() }
    @MainActor func waitUntilEntered() async throws {
        guard await XCTWaiter.fulfillment(of: [entered], timeout: 5) == .completed else {
            throw CloudKitSyncError.service("Database operation was not admitted")
        }
    }
}

private final class ControlledForegroundNetwork: CloudKitForegroundNetworkMonitoring, @unchecked Sendable {
    private let callback = CKJournalLocked<(@MainActor @Sendable (Bool) -> Void)?>(nil)
    func start(onAvailabilityChange: @escaping @MainActor @Sendable (Bool) -> Void) { callback.change { $0 = onAvailabilityChange } }
    func cancel() {} // Tests may deliberately deliver a late event after cancellation.
    @MainActor func send(_ available: Bool) { callback.value?(available) }
}
