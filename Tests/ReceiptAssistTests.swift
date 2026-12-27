import CloudKit
import Foundation
import XCTest
#if os(iOS)
import SwiftUI
import UIKit
#endif

@testable import FinancesClone

private actor AssistTestTransport: CloudKitSyncTransport {
    var identity = "test-user"
    var rows: [CloudKitSyncRecord] = []
    var failing = false
    func accountIdentifier() async throws -> String { identity }
    func prepareZone() async throws {}
    func fetchChanges(since: Data?) async throws -> CloudKitSyncPage {
        if failing { throw AssistError.message("Offline") }
        return .init(records: rows, changeToken: nil, moreComing: false)
    }
    func modifyRecords(_ records: [CloudKitSyncRecord]) async throws -> CloudKitSyncModifyResult {
        for record in records {
            rows.removeAll { $0.recordID == record.recordID }
            rows.append(record)
        }
        return .init(saved: records, conflicts: [])
    }
    func setFailing(_ value: Bool) { failing = value }
    func setRows(_ values: [CloudKitSyncRecord]) { rows = values }
    func switchAccount() {
        identity = "another-user"
        rows = []
    }
    nonisolated func cancel() {}
}
@MainActor final class ReceiptAssistTests: XCTestCase {
    func testSpeedDefaultsLegacyDecodingAndModelSupport() throws {
        var settings = ReceiptAISettings()
        XCTAssertEqual(settings.speed, "fast")
        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(settings)) as? [String: Any])
        legacy.removeValue(forKey: "speed")
        let restored = try JSONDecoder().decode(ReceiptAISettings.self, from: JSONSerialization.data(withJSONObject: legacy))
        XCTAssertEqual(restored.speed, "fast")
        XCTAssertEqual(restored.model, settings.model)
        for model in ReceiptAISettings.models {
            settings.model = model
            for speed in ["standard", "fast", "ultrafast"] {
                settings.speed = speed
                let supported = speed != "ultrafast" || ["gpt-6.2-sol", "gpt-6.3-astra"].contains(model)
                XCTAssertEqual(settings.speeds.contains(speed), supported)
                if supported {
                    let preferences = ReceiptPreferences(settings)
                    XCTAssertEqual(try ReceiptPreferences.decode(preferences.record(previous: nil)), preferences)
                } else { XCTAssertThrowsError(try ReceiptPreferences(settings).validate()) }
            }
        }
        var oldCloud = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(ReceiptPreferences())) as? [String: Any])
        oldCloud.removeValue(forKey: "speed")
        XCTAssertEqual(try JSONDecoder().decode(ReceiptPreferences.self, from: JSONSerialization.data(withJSONObject: oldCloud)).speed, "fast")
    }

    func testSpeedAndModelMergeAtomicallyWithIndependentInstructions() throws {
        var base = ReceiptPreferences(); base.model = "gpt-6.2-sol"
        var local = base; local.speed = "ultrafast"
        var remote = base; remote.model = "gpt-6-luna"; remote.instructions = "Remote notes"
        let merged = ReceiptPreferences.merge(base: base, local: local, remote: remote)
        XCTAssertEqual(merged.conflicts, ["Model, reasoning effort and speed"])
        XCTAssertEqual(merged.value.model, local.model)
        XCTAssertEqual(merged.value.speed, "ultrafast")
        XCTAssertEqual(merged.value.instructions, remote.instructions)
        XCTAssertNoThrow(try merged.value.validate())
    }

    func testLegacyModelSettingsUpgradeWithoutLosingPreferences() throws {
        for (old, current) in [("gpt-6-astra", "gpt-6.3-astra"), ("gpt-6.2-astra", "gpt-6.3-astra"), ("gpt-6.1-sol", "gpt-6.2-sol"), ("gpt-5.6-sol", "gpt-6.2-sol"), ("gpt-5.6-terra", "gpt-6.1-terra"), ("gpt-6-sol", "gpt-6.2-sol"), ("gpt-5.6-luna", "gpt-6-luna")] {
            var legacy = ReceiptAISettings()
            legacy.model = old; legacy.effort = "high"; legacy.instructions = "Keep merchant names"
            let data = try JSONEncoder().encode(legacy)
            let restored = try JSONDecoder().decode(ReceiptAISettings.self, from: data)
            XCTAssertEqual(restored.model, current)
            XCTAssertEqual(restored.effort, legacy.effort)
            XCTAssertEqual(restored.instructions, legacy.instructions)
            XCTAssertEqual(restored.endpoint, legacy.endpoint)
            XCTAssertTrue(ReceiptAISettings.models.contains(current))
            XCTAssertFalse(ReceiptAISettings.models.contains(old))
            let cloudData = try JSONEncoder().encode(ReceiptPreferences(legacy))
            let preferences = try JSONDecoder().decode(ReceiptPreferences.self, from: cloudData)
            XCTAssertEqual(preferences.model, current)
            XCTAssertEqual(preferences.effort, legacy.effort)
            XCTAssertEqual(preferences.instructions, legacy.instructions)
            XCTAssertNoThrow(try preferences.validate())
            XCTAssertEqual(try ReceiptPreferences.decode(preferences.record(previous: nil)), preferences)
        }
    }

    private func metadata() -> PaymentAccountMetadata {
        .init(
            id: UUID(), ledgerID: UUID(),
            identities: [
                .init(label: "Target", network: nil, last4: "0414"),
                .init(label: "Wallet", network: "visa", last4: "0691"),
            ])
    }
    func testWebCompatibleMetadataPreservesMultipleCardsAndLeadingZeros() throws {
        let value = metadata()
        let record = try value.record(previous: nil)
        XCTAssertEqual(try PaymentAccountMetadata.decode(record), value)
        let json = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(record.payloadJSON!.utf8)) as? [String: Any])
        let cards = try XCTUnwrap(json["identities"] as? [[String: Any]])
        XCTAssertTrue(cards[0]["network"] is NSNull)
        XCTAssertEqual(cards[0]["last4"] as? String, "0414")
        var corrupted = record
        corrupted.payloadJSON = "{}"
        XCTAssertThrowsError(try PaymentAccountMetadata.decode(corrupted))
    }
    func testJournalZoneRejectsAssistRecordsAndAssistZoneRejectsJournalRecords() throws {
        let journal = CloudKitSyncRecordCodec(
            zoneID: .init(zoneName: "FinancesJournal_v1", ownerName: CKCurrentUserDefaultName))
        let assist = CloudKitSyncRecordCodec(
            zoneID: .init(zoneName: "FinancesAssist_v1", ownerName: CKCurrentUserDefaultName))
        XCTAssertThrowsError(try journal.recordID(type: "assist_account", id: UUID().uuidString))
        XCTAssertThrowsError(try assist.recordID(type: "transaction", id: UUID().uuidString))
        XCTAssertNoThrow(try assist.recordID(type: "assist_account", id: UUID().uuidString))
    }
    #if os(iOS)
    func testAccountCardDraftSavesEditsAndRemovals() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PaymentMetadataStore(directory: directory, network: AssistTestTransport())
        await store.refresh()
        let value = metadata()
        try await store.save(value, expected: nil)
        let draft = PaymentIdentityDraft()
        draft.reload(accountID: value.id, store: store)
        draft.identities[0].label = "Updated with account"
        try await draft.save(accountID: value.id, ledgerID: value.ledgerID, store: store)
        XCTAssertEqual(store.metadata[value.id]?.identities[0].label, "Updated with account")
        draft.identities.append(PaymentIdentity(label: "Second card", last4: "1234"))
        try await draft.save(accountID: value.id, ledgerID: value.ledgerID, store: store)
        XCTAssertEqual(store.metadata[value.id]?.identities.count, value.identities.count + 1)
        XCTAssertEqual(store.metadata[value.id]?.identities.last?.label, "Second card")
        draft.identities.removeAll()
        try await draft.save(accountID: value.id, ledgerID: value.ledgerID, store: store)
        XCTAssertEqual(store.metadata[value.id]?.identities, [])
        draft.identities.append(PaymentIdentity(label: "Invalid", last4: "12"))
        do {
            try await draft.save(accountID: value.id, ledgerID: value.ledgerID, store: store)
            XCTFail("Invalid card edits must keep the account editor open for correction")
        } catch {
            XCTAssertEqual(draft.identities[0].last4, "12")
            XCTAssertEqual(store.metadata[value.id]?.identities, [])
        }
    }
    #endif

    func testOfflinePendingWritesConflictsAndAccountIsolation() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let network = AssistTestTransport()
        let value = metadata()
        let store = PaymentMetadataStore(directory: directory, network: network)
        await store.refresh()
        XCTAssertTrue(store.error.isEmpty)
        await network.setFailing(true)
        try await store.save(value, expected: nil)
        XCTAssertEqual(store.pendingCount, 1)
        XCTAssertEqual(store.metadata[value.id], value)
        await network.setFailing(false)
        let restored = PaymentMetadataStore(directory: directory, network: network)
        await restored.refresh()
        XCTAssertEqual(restored.pendingCount, 0)
        XCTAssertEqual(restored.metadata[value.id], value)
        var remote = value
        remote.identities[0].label = "Edited on web"
        await network.setFailing(true)
        var local = value
        local.identities[0].label = "Edited locally"
        try await restored.save(local, expected: value)
        await network.setRows([try remote.record(previous: nil)])
        await network.setFailing(false)
        await restored.refresh()
        XCTAssertTrue(restored.conflicts.contains(value.id))
        XCTAssertEqual(restored.metadata[value.id], local)
        try await restored.resolve(value.id, keepLocal: false)
        XCTAssertEqual(restored.metadata[value.id], remote)
        await network.switchAccount()
        await restored.refresh()
        XCTAssertTrue(restored.metadata.isEmpty)
    }
    private func datedReceipt(_ date: String, dateTime: String? = nil) throws -> ReceiptAnalysisResponse {
        var suggestion: [String: Any] = ["date": date, "postings": [], "warnings": []]
        suggestion["dateTime"] = dateTime
        let data = try JSONSerialization.data(withJSONObject: ["suggestion": suggestion, "postingsApplicable": false])
        return try JSONDecoder().decode(ReceiptAnalysisResponse.self, from: data)
    }
    func testReceiptTimeIsAppliedAndSameDayManualEditsRemainProtected() throws {
        let response = try datedReceipt("2026-09-19", dateTime: "2026-09-19T19:22:00")
        let proposal = try ReceiptDraftProposal.make(response, accounts: [], commodities: [])
        var initial = TransactionDraft()
        initial.date = try XCTUnwrap(ReceiptDraftProposal.receiptDate("2026-09-19T12:00:00")?.date)
        var draft = initial
        XCTAssertTrue(proposal.autofill(&draft, initial: initial, protected: []).isEmpty)
        let clock = Calendar.current.dateComponents([.hour, .minute], from: draft.date)
        XCTAssertEqual(clock.hour, 19); XCTAssertEqual(clock.minute, 22)
        XCTAssertFalse(ReceiptDraftProposal.equal(.date, initial, draft))
        var edited = initial
        edited.date = initial.date.addingTimeInterval(3600)
        XCTAssertEqual(proposal.autofill(&edited, initial: initial, protected: [.date]), [.date])
        XCTAssertEqual(edited.date, initial.date.addingTimeInterval(3600))
    }
    func testDateOnlyReceiptPreservesTheDraftClock() throws {
        let proposal = try ReceiptDraftProposal.make(datedReceipt("2026-09-19"), accounts: [], commodities: [])
        var draft = TransactionDraft()
        draft.date = try XCTUnwrap(ReceiptDraftProposal.receiptDate("2026-09-20T08:17:26.125")?.date)
        proposal.apply(.date, to: &draft)
        let expected = try XCTUnwrap(ReceiptDraftProposal.receiptDate("2026-09-19T08:17:26.125")?.date)
        XCTAssertEqual(draft.date.timeIntervalSinceReferenceDate, expected.timeIntervalSinceReferenceDate, accuracy: 0.001)
    }
    func testReceiptTimestampOffsetsAndInvalidClocks() throws {
        let offset = try XCTUnwrap(ReceiptDraftProposal.receiptDate("2026-09-19T00:22:00+14:00")?.date)
        let utc = try XCTUnwrap(ReceiptDraftProposal.receiptDate("2026-09-18T10:22:00Z")?.date)
        XCTAssertEqual(offset, utc)
        for invalid in ["2026-02-30T19:22:00", "2026-09-19T25:22:00", "2026-09-19T19:60:00", "2026-09-19 trailing"] {
            XCTAssertNil(ReceiptDraftProposal.receiptDate(invalid))
        }
    }
    func testPartialCategoriesAndUserEditsArePreserved() throws {
        let ledger = UUID()
        let parent = UUID()
        let currency = Commodity(ledgerID: ledger, symbol: "USD", name: "Dollar")
        let expense = Account(
            ledgerID: ledger, parentID: parent, commodityID: currency.id, name: "Groceries", kind: .expense)
        let json = """
            {"suggestion":{"date":null,"note":"Fresh Groceries","payee":"Market","invoiceNumber":null,"orderNumber":null,"postings":[{"accountID":"\(expense.id)","commodityID":"\(currency.id)","amount":"12.30","role":"counter"}],"warnings":[]},"postingsApplicable":false}
            """
        let response = try JSONDecoder().decode(ReceiptAnalysisResponse.self, from: Data(json.utf8))
        let proposal = try ReceiptDraftProposal.make(response, accounts: [expense], commodities: [currency])
        XCTAssertNil(proposal.postings?.first?.accountID)
        XCTAssertEqual(proposal.postings?.last?.accountID, expense.id)
        let initial = TransactionDraft()
        var current = initial
        current.note = "My own note"
        let replacements = proposal.autofill(&current, initial: initial, protected: [.note])
        XCTAssertEqual(current.note, "My own note")
        XCTAssertEqual(current.payee, "Market")
        XCTAssertEqual(replacements, [.note])
        XCTAssertEqual(current.postings.last?.amount, "12.30")
    }
    func testBackupRestorationAndDeletedMetadataRecreation() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let network = AssistTestTransport()
        let value = metadata()
        let store = PaymentMetadataStore(directory: directory, network: network)
        await store.refresh()
        try await store.save(value, expected: nil)
        let backup = try store.backup()
        var deleted = try value.record(previous: nil)
        deleted.operation = "delete"
        deleted.payloadJSON = nil
        await network.setRows([deleted])
        await store.refresh()
        XCTAssertNil(store.metadata[value.id])
        let account = Account(
            id: value.id, ledgerID: value.ledgerID, parentID: UUID(), name: "Test", kind: .asset)
        try await store.restore(backup, validAccounts: [account])
        XCTAssertEqual(store.metadata[value.id], value)
        XCTAssertEqual(store.pendingCount, 0)
        let rows = await network.rows
        XCTAssertEqual(rows.first?.operation, "upsert")
        var changed = value
        changed.identities[0].last4 = "1234"
        try await store.save(changed, expected: value)
        do {
            try await store.restore(backup, validAccounts: [account])
            XCTFail("Must preserve later edits")
        } catch { XCTAssertEqual(store.metadata[value.id], changed) }
    }

    func testLargePhotosAreReducedForAnalysisWithoutTouchingTheOriginal() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        func image(_ name: String, _ size: CGSize) throws -> URL {
            let format = UIGraphicsImageRendererFormat(); format.scale = 1
            let bytes = UIGraphicsImageRenderer(size: size, format: format).jpegData(withCompressionQuality: 1) { context in
                for index in 0..<200 {
                    UIColor(hue: CGFloat(index) / 200, saturation: 1, brightness: 1, alpha: 1).setFill()
                    context.fill(CGRect(x: 0, y: size.height * CGFloat(index) / 200, width: size.width, height: size.height / 200))
                }
            }
            let url = folder.appendingPathComponent(name); try bytes.write(to: url); return url
        }
        let photo = try image("photo.jpg", CGSize(width: 3024, height: 4032)), original = try Data(contentsOf: photo)
        let reduced = try XCTUnwrap(ReceiptAnalysisClient.imageForAnalysis(photo))
        let size = try XCTUnwrap(UIImage(data: reduced)?.size)
        XCTAssertEqual(min(size.width, size.height), 1600, accuracy: 1)
        XCTAssertEqual(size.height / size.width, 4032.0 / 3024.0, accuracy: 0.01)
        XCTAssertLessThan(reduced.count, original.count)
        XCTAssertNil(ReceiptAnalysisClient.imageForAnalysis(try image("long.jpg", CGSize(width: 1100, height: 5000))), "A long narrow receipt keeps every pixel")
        let asset = AttachmentAsset(originalFilename: "photo.heic", storedPath: "photo.jpg", sizeBytes: Int64(original.count))
        let body = try ReceiptAnalysisClient.multipart(context: Data("{}".utf8), assets: [(asset, photo)], boundary: "test")
        XCTAssertNotNil(body.range(of: Data("filename=\"photo.jpg\"\r\nContent-Type: image/jpeg".utf8)))
        XCTAssertLessThan(body.count, original.count)
        XCTAssertEqual(try Data(contentsOf: photo), original)
    }

    func testAttachmentCountLimitAndModelEfforts() throws {
        let asset = AttachmentAsset(originalFilename: "image.png", storedPath: "image.png", sizeBytes: 1)
        XCTAssertThrowsError(
            try ReceiptAnalysisClient.multipart(
                context: Data(),
                assets: Array(repeating: (asset, URL(fileURLWithPath: "/missing.png")), count: 11),
                boundary: "test"))
        var settings = ReceiptAISettings()
        XCTAssertEqual(settings.model, "gpt-6.3-astra")
        XCTAssertEqual(settings.effort, "medium")
        settings.model = "gpt-6.2-sol"
        XCTAssertFalse(settings.efforts.contains("none"))
    }
}

@MainActor final class ReceiptAssistOfflineIntegrationTests: XCTestCase {
    func testRealReceiptInferenceIsBlockedBeforeAnyNetworkOrFileRead() async throws {
        XCTAssertTrue(AIInferencePolicy.blocksNetwork)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [AssistantUploadProtocol.self]
        AssistantUploadProtocol.responder = { _ in
            XCTFail("Inference protection must run before any HTTP request")
            throw URLError(.badURL)
        }
        defer { AssistantUploadProtocol.responder = nil }
        let client = ReceiptAnalysisClient(session: URLSession(configuration: configuration))
        var settings = ReceiptAISettings(); settings.endpoint = "https://assistant-upload.invalid"
        do {
            _ = try await client.analyze(draft: TransactionDraft(), ledgerID: UUID(), accounts: [], commodities: [], metadata: [:], assets: [], settings: settings)
            XCTFail("Development receipt inference must be blocked")
        } catch { XCTAssertTrue(error.localizedDescription.contains("Real AI inference is disabled")) }
    }
}

@MainActor private final class MemoryReceiptCredentials: ReceiptCredentialStore {
    var values: [String: Data] = [:]
    func load(endpoint: String) throws -> ReceiptSessionCredential? {
        try values[endpoint].map { try JSONDecoder().decode(ReceiptSessionCredential.self, from: $0) }
    }
    func save(_ value: ReceiptSessionCredential, endpoint: String) throws {
        values[endpoint] = try JSONEncoder().encode(value)
    }
    func remove(endpoint: String) throws { values[endpoint] = nil }
}
extension ReceiptAssistTests {
    func testLargeAssistantAttachmentUsesBoundedChunksAndChatFinalize() async throws {
        let state = AssistantUploadFixture()
        let (client, session) = try uploadClient(state)
        defer { session.invalidateAndCancel(); AssistantUploadProtocol.responder = nil }
        let result: AssistantJSON = try await client.uploadAssistantAttachment(Data(repeating: 65, count: 6_000_000), contentType: "multipart/form-data; boundary=qa", endpoint: "https://assistant-upload.invalid")
        XCTAssertEqual(result["ok"].bool, true)
        let requests = state.requests
        XCTAssertEqual(requests.first?.0, "/api/v1/receipt-upload/start")
        let parts = requests.filter { $0.0 == "/api/v1/receipt-upload/part" }
        XCTAssertEqual(parts.count, 6)
        XCTAssertTrue(parts.allSatisfy { $0.1 == 1_000_000 })
        XCTAssertEqual(requests.last?.0, "/api/v1/chat-attachments")
        XCTAssertLessThan(requests.last?.1 ?? .max, 1_000)
        XCTAssertFalse(requests.contains { $0.0 == "/api/v1/receipt-analysis" })
    }
    func testSmallAssistantAttachmentRemainsDirect() async throws {
        let state = AssistantUploadFixture()
        let (client, session) = try uploadClient(state)
        defer { session.invalidateAndCancel(); AssistantUploadProtocol.responder = nil }
        let _: AssistantJSON = try await client.uploadAssistantAttachment(Data(repeating: 65, count: 1_024), contentType: "multipart/form-data; boundary=qa", endpoint: "https://assistant-upload.invalid")
        XCTAssertEqual(state.requests.map(\.0), ["/api/v1/chat-attachments"])
        XCTAssertEqual(state.requests.first?.1, 1_024)
    }
    func testFailedAssistantChunkCancelsTransferWithoutFinalizing() async throws {
        let state = AssistantUploadFixture(failPart: true)
        let (client, session) = try uploadClient(state)
        defer { session.invalidateAndCancel(); AssistantUploadProtocol.responder = nil }
        do {
            let _: AssistantJSON = try await client.uploadAssistantAttachment(Data(repeating: 65, count: 6_000_000), contentType: "multipart/form-data; boundary=qa", endpoint: "https://assistant-upload.invalid")
            XCTFail("Chunk failure must fail the upload")
        } catch { }
        for _ in 0..<100 where !state.requests.contains(where: { $0.0 == "/api/v1/receipt-upload/cancel" }) { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(state.requests.contains { $0.0 == "/api/v1/receipt-upload/cancel" })
        XCTAssertFalse(state.requests.contains { $0.0 == "/api/v1/chat-attachments" })
    }
    private func uploadClient(_ state: AssistantUploadFixture) throws -> (ReceiptAnalysisClient, URLSession) {
        let store = MemoryReceiptCredentials()
        try store.save(syntheticSession(), endpoint: "https://assistant-upload.invalid")
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AssistantUploadProtocol.self]
        let session = URLSession(configuration: config)
        AssistantUploadProtocol.responder = { request in try state.respond(request) }
        let client = ReceiptAnalysisClient(credentialStore: store, session: session)
        try client.restoreSession(endpoint: "https://assistant-upload.invalid")
        return (client, session)
    }
    private func syntheticSession() throws -> ReceiptSessionCredential {
        let data = try JSONSerialization.data(withJSONObject: [
            "exp": Date().addingTimeInterval(3600).timeIntervalSince1970
        ])
        let payload = data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        return try ReceiptSessionCredential(token: "test.\(payload).synthetic")
    }
    func testExpiredAccessRenewsFromSharedCredentialWithoutAppleSignIn() async throws {
        let store = MemoryReceiptCredentials(), endpoint = "https://assistant-upload.invalid"
        let refresh = try syntheticSession().token
        var expired = try ReceiptSessionCredential(token: syntheticSession().token, refreshToken: refresh)
        expired.expiresAt = .distantPast
        try store.save(expired, endpoint: endpoint)
        let sessionConfig = URLSessionConfiguration.ephemeral; sessionConfig.protocolClasses = [AssistantUploadProtocol.self]
        let session = URLSession(configuration: sessionConfig)
        defer { session.invalidateAndCancel(); AssistantUploadProtocol.responder = nil }
        let freshToken = try syntheticSession().token
        AssistantUploadProtocol.responder = { request in
            XCTAssertEqual(request.url?.path, "/api/v1/auth/native/refresh")
            let body = try XCTUnwrap(request.httpBody ?? request.httpBodyStream.map { stream in
                stream.open(); defer { stream.close() }
                var data = Data(), bytes = [UInt8](repeating: 0, count: 8192)
                while stream.hasBytesAvailable { let count = stream.read(&bytes, maxLength: bytes.count); if count <= 0 { break }; data.append(contentsOf: bytes.prefix(count)) }
                return data
            })
            XCTAssertEqual((try JSONSerialization.jsonObject(with: body) as? [String: String])?["refreshToken"], refresh)
            return (200, try JSONSerialization.data(withJSONObject: ["token": freshToken, "refreshToken": refresh]))
        }
        let extensionClient = ReceiptAnalysisClient(credentialStore: store, session: session)
        try extensionClient.restoreSession(endpoint: endpoint)
        XCTAssertFalse(extensionClient.authenticated)
        XCTAssertFalse(store.values.isEmpty)
        let renewed = try await extensionClient.renewSession(endpoint: endpoint)
        XCTAssertTrue(renewed); XCTAssertTrue(extensionClient.authenticated)
        let appClient = ReceiptAnalysisClient(credentialStore: store, session: session)
        try appClient.restoreSession(endpoint: endpoint)
        XCTAssertTrue(appClient.authenticated)
        XCTAssertEqual(try store.load(endpoint: endpoint)?.refreshToken, refresh)
    }
    func testRefreshOutagePreservesProofAndAccessExpiryCanRetry() async throws {
        let store = MemoryReceiptCredentials(), endpoint = "https://assistant-upload.invalid"
        let refresh = try syntheticSession().token
        let value = try ReceiptSessionCredential(token: syntheticSession().token, refreshToken: refresh)
        try store.save(value, endpoint: endpoint)
        let configuration = URLSessionConfiguration.ephemeral; configuration.protocolClasses = [AssistantUploadProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel(); AssistantUploadProtocol.responder = nil }
        let client = ReceiptAnalysisClient(credentialStore: store, session: session)
        try client.restoreSession(endpoint: endpoint)
        client.assistantSessionExpired()
        XCTAssertFalse(client.authenticated)
        XCTAssertEqual(try store.load(endpoint: endpoint)?.refreshToken, refresh)
        AssistantUploadProtocol.responder = { _ in throw URLError(.notConnectedToInternet) }
        do { _ = try await client.renewSession(endpoint: endpoint); XCTFail("Outage must be reported") }
        catch { XCTAssertEqual((error as? URLError)?.code, .notConnectedToInternet) }
        XCTAssertEqual(try store.load(endpoint: endpoint)?.refreshToken, refresh)
        let fresh = try syntheticSession().token
        AssistantUploadProtocol.responder = { _ in (200, try JSONSerialization.data(withJSONObject: ["token": fresh, "refreshToken": refresh])) }
        let renewed = try await client.renewSession(endpoint: endpoint)
        XCTAssertTrue(renewed)
        XCTAssertTrue(client.authenticated)
    }
    func testRevokedAccountRemovesBothAccessAndRefreshCredentials() async throws {
        let store = MemoryReceiptCredentials(), endpoint = "https://assistant-upload.invalid"
        let value = try ReceiptSessionCredential(token: syntheticSession().token, refreshToken: syntheticSession().token)
        try store.save(value, endpoint: endpoint)
        let client = ReceiptAnalysisClient(credentialStore: store)
        try client.restoreSession(endpoint: endpoint)
        NotificationCenter.default.post(name: .CKAccountChanged, object: nil)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertFalse(client.authenticated)
        XCTAssertNil(try store.load(endpoint: endpoint))
    }
    func testReceiptSessionRestoresAcrossClientInstances() throws {
        let store = MemoryReceiptCredentials()
        try store.save(syntheticSession(), endpoint: "https://finances.tugan.app")
        let first = ReceiptAnalysisClient(credentialStore: store)
        try first.restoreSession(endpoint: "https://finances.tugan.app/")
        XCTAssertTrue(first.authenticated)
        let relaunched = ReceiptAnalysisClient(credentialStore: store)
        try relaunched.restoreSession(endpoint: "https://finances.tugan.app")
        XCTAssertTrue(relaunched.authenticated)
    }
    func testReceiptSessionIsScopedToTheAPIServer() throws {
        let store = MemoryReceiptCredentials()
        try store.save(syntheticSession(), endpoint: "https://finances.tugan.app")
        let client = ReceiptAnalysisClient(credentialStore: store)
        try client.restoreSession(endpoint: "https://finances.tugan.app")
        XCTAssertTrue(client.authenticated)
        try client.restoreSession(endpoint: "https://another.example")
        XCTAssertFalse(client.authenticated)
        try client.restoreSession(endpoint: "https://finances.tugan.app")
        XCTAssertTrue(client.authenticated)
    }
    func testCachedClientObservesSessionRemovedByAnotherProcess() throws {
        let store = MemoryReceiptCredentials()
        let endpoint = "https://finances.tugan.app"
        try store.save(syntheticSession(), endpoint: endpoint)
        let client = ReceiptAnalysisClient(credentialStore: store)
        try client.restoreSession(endpoint: endpoint)
        XCTAssertTrue(client.authenticated)
        try store.remove(endpoint: endpoint)
        try client.restoreSession(endpoint: endpoint)
        XCTAssertFalse(client.authenticated)
        try store.save(syntheticSession(), endpoint: endpoint)
        try client.restoreSession(endpoint: endpoint)
        XCTAssertTrue(client.authenticated)
    }
    func testExpiredReceiptSessionIsRemovedInsteadOfRestored() throws {
        let store = MemoryReceiptCredentials()
        var value = try syntheticSession()
        value.expiresAt = Date().addingTimeInterval(-1)
        try store.save(value, endpoint: "https://finances.tugan.app")
        let client = ReceiptAnalysisClient(credentialStore: store)
        try client.restoreSession(endpoint: "https://finances.tugan.app")
        XCTAssertFalse(client.authenticated)
        XCTAssertTrue(store.values.isEmpty)
    }
    func testAccountChangeClearsPersistedReceiptSession() async throws {
        let store = MemoryReceiptCredentials()
        var session = try syntheticSession()
        session.cloudKitUserID = "synthetic-cloud-user"
        session.cloudKitScope = "test:production"
        try store.save(session, endpoint: "https://finances.tugan.app")
        let client = ReceiptAnalysisClient(credentialStore: store)
        try client.restoreSession(endpoint: "https://finances.tugan.app")
        try await client.scheduledBackups.refresh { try scheduledHistory() }
        XCTAssertEqual(client.scheduledBackups.history?.items.count, 2)
        NotificationCenter.default.post(name: .CKAccountChanged, object: nil)
        for _ in 0..<20 where client.authenticated { await Task.yield() }
        XCTAssertFalse(client.authenticated)
        XCTAssertNil(client.scheduledBackups.history)
        XCTAssertTrue(store.values.isEmpty)
    }
    func testReceiptSessionKeychainRoundTrip() throws {
        #if SWIFT_PACKAGE
            throw XCTSkip("Keychain requires a signed app test host; covered by the iOS app-hosted test.")
        #else
            let store = ReceiptKeychainStore()
            let endpoint = "https://synthetic-" + UUID().uuidString.lowercased() + ".invalid"
            defer { try? store.remove(endpoint: endpoint) }
            let value = try syntheticSession()
            try store.save(value, endpoint: endpoint)
            XCTAssertEqual(try store.load(endpoint: endpoint)?.token, value.token)
            try store.remove(endpoint: endpoint)
            XCTAssertNil(try store.load(endpoint: endpoint))
        #endif
    }
}

private final class AssistantUploadFixture: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [(String, Int)] = []
    private let failPart: Bool
    init(failPart: Bool = false) { self.failPart = failPart }
    var requests: [(String, Int)] { lock.lock(); defer { lock.unlock() }; return recorded }
    func respond(_ request: URLRequest) throws -> (Int, Data) {
        var body = request.httpBody ?? Data()
        if body.isEmpty, let stream = request.httpBodyStream {
            stream.open(); defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 8192)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }; body.append(buffer, count: count)
            }
        }
        let path = request.url!.path
        lock.lock(); recorded.append((path, body.count)); lock.unlock()
        var status = 200
        let result: [String: Any]
        switch path {
        case "/api/v1/receipt-upload/start": result = ["uploadToken": "synthetic-token", "chunkBytes": 1_000_000]
        case "/api/v1/receipt-upload/part":
            if failPart { status = 500; result = ["error": "Synthetic upload failure"] }
            else { result = ["part": "part-" + (request.value(forHTTPHeaderField: "X-Receipt-Part") ?? "missing")] }
        default: result = ["ok": true]
        }
        return (status, try JSONSerialization.data(withJSONObject: result))
    }
}
private final class AssistantUploadProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var responder: (@Sendable (URLRequest) throws -> (Int, Data))?
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "assistant-upload.invalid" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            let (status, data) = try Self.responder!(request)
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {}
}

extension ReceiptAssistTests {
    private func accountChoiceFixture() throws -> (ReceiptAnalysisResponse, TransactionDraft, [Account], Commodity) {
        let ledger = UUID(), parent = UUID()
        let currency = Commodity(ledgerID: ledger, symbol: "USD", name: "US Dollar")
        let bank = Account(ledgerID: ledger, parentID: parent, commodityID: currency.id, name: "AMEX Platinum", kind: .liability)
        let other = Account(ledgerID: ledger, parentID: parent, commodityID: currency.id, name: "BoA Premium Rewards", kind: .asset)
        let expense = Account(ledgerID: ledger, parentID: parent, commodityID: currency.id, name: "Dining", kind: .expense)
        let response = ReceiptAnalysisResponse(suggestion: .init(postings: [
            .init(accountID: nil, commodityID: currency.id, amount: "-52.14", role: "source"),
            .init(accountID: expense.id, commodityID: currency.id, amount: "52.14", role: "counter"),
        ], warnings: []), postingsApplicable: false)
        var draft = TransactionDraft(ledgerID: ledger)
        draft.postings = [PostingDraft(accountID: bank.id, amount: "-52.140", commodityID: currency.id),
                          PostingDraft(accountID: expense.id, amount: "52.14", commodityID: currency.id)]
        return (response, draft, [bank, other, expense], currency)
    }
    func testReviewKeepsCurrentAccountAndAppliesChosenReplacementOnlyOnRequest() throws {
        let (response, initial, accounts, currency) = try accountChoiceFixture()
        var proposal = try ReceiptDraftProposal.make(response, accounts: accounts, commodities: [currency])
        proposal.keepCurrentAccountsForReview(response: response, current: initial, accounts: accounts)
        XCTAssertEqual(proposal.postings?.first?.accountID, accounts[0].id)
        proposal.postings?[0].accountID = accounts[1].id
        XCTAssertEqual(initial.postings[0].accountID, accounts[0].id)
        var applied = initial
        proposal.apply(.postings, to: &applied)
        XCTAssertEqual(applied.postings[0].accountID, accounts[1].id)
        XCTAssertEqual(applied.postings[0].amount, "-52.14")
        XCTAssertEqual(applied.postings[1].accountID, accounts[2].id)
        XCTAssertEqual(applied.postings[1].amount, "52.14")
    }
    func testReviewDoesNotGuessAcrossAccountsOrCurrencies() throws {
        let (response, initial, accounts, currency) = try accountChoiceFixture()
        var ambiguous = initial
        ambiguous.postings.append(PostingDraft(accountID: accounts[1].id, amount: "-52.14", commodityID: currency.id))
        var proposal = try ReceiptDraftProposal.make(response, accounts: accounts, commodities: [currency])
        proposal.keepCurrentAccountsForReview(response: response, current: ambiguous, accounts: accounts)
        XCTAssertNil(proposal.postings?.first?.accountID)
        var foreign = initial
        foreign.postings[0].commodityID = UUID()
        proposal.keepCurrentAccountsForReview(response: response, current: foreign, accounts: accounts)
        XCTAssertNil(proposal.postings?.first?.accountID)
    }
    #if os(iOS)
    func testReceiptAccountChoicesFitNarrowLayout() async throws {
        let (_, draft, accounts, currency) = try accountChoiceFixture()
        let root = ReceiptPostingTable(title: "Suggested", postings: draft.postings, accounts: accounts,
            commodities: [currency], ledgerID: try XCTUnwrap(draft.ledgerID), onAccountChange: { _, _ in })
            .padding().font(.caption)
        let controller = UIHostingController(rootView: root)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 340, height: 240)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        controller.view.frame = window.bounds
        controller.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(100))
        let image = UIGraphicsImageRenderer(bounds: controller.view.bounds).image { _ in
            controller.view.drawHierarchy(in: controller.view.bounds, afterScreenUpdates: true)
        }
        let attachment = XCTAttachment(image: image)
        attachment.name = "Receipt account choices on narrow layout"
        attachment.lifetime = .keepAlways
        add(attachment)
        XCTAssertLessThanOrEqual(controller.sizeThatFits(in: CGSize(width: 340, height: 1000)).height, 240)
    }
    #endif
}

extension ReceiptAssistTests {
    private func scheduledHistory() throws -> ScheduledBackupStore.History {
        let json = #"""
        {"next":"2099-03-14T06:00:00Z","status":"complete","items":[
            {"id":"new","createdAt":"2026-12-26T06:00:00.000Z","expiresAt":"2099-01-01T00:00:00.000Z",
             "manifestHash":"h1","transactions":42,"receipts":7,"bytes":2200000000,
             "journalOptions":[{"id":"travel","name":"Travel","manifestHash":"j","transactions":4,"receipts":2,"bytes":120}]},
            {"id":"old","createdAt":"2026-12-19T06:00:00Z","manifestHash":"h2","transactions":35,"receipts":5,"bytes":210}
        ]}
        """#
        return try JSONDecoder().decode(ScheduledBackupStore.History.self, from: Data(json.utf8))
    }

    func testScheduledBackupCacheSurvivesOfflineRefreshAndRejectsStaleResponses() async throws {
        let store = ScheduledBackupStore()
        var history = try scheduledHistory()
        history.items[1].expiresAt = "2001-01-01T00:00:00Z"
        try await store.refresh {
            XCTAssertNil(store.history)
            XCTAssertEqual(store.status, .refreshing)
            return history
        }
        do {
            try await store.refresh {
                XCTAssertEqual(store.history?.items.map(\.id), ["new"])
                XCTAssertEqual(store.history?.items.first?.bytes, 2_200_000_000)
                XCTAssertFalse(store.canChange)
                throw URLError(.notConnectedToInternet)
            }
            XCTFail("Expected offline refresh to fail")
        } catch let error as URLError { XCTAssertEqual(error.code, .notConnectedToInternet) }
        XCTAssertEqual(store.status, .failed)
        XCTAssertEqual(store.history?.journals.first?.id, "travel")
        XCTAssertNil(store.deletion(for: history.items[0]))
        do {
            try await store.refresh {
                store.clear()
                return history
            }
            XCTFail("An old account's response must be discarded")
        } catch is CancellationError {}
        XCTAssertNil(store.history)
        try await store.refresh { .init(items: [], next: history.next, status: "idle") }
        XCTAssertEqual(store.status, .ready)
        XCTAssertEqual(store.history?.items.count, 0)
    }

    func testScheduledBackupDeletionRequiresAcknowledgmentAndLastBackupConfirmation() async throws {
        let store = ScheduledBackupStore()
        let history = try scheduledHistory()
        let latest = history.items[0], older = history.items[1]
        try await store.refresh { .init(items: history.items, next: history.next, status: "running") }
        XCTAssertNil(store.deletion(for: latest))
        try await store.refresh { history }
        let first = try XCTUnwrap(store.deletion(for: latest))
        let stale = try XCTUnwrap(store.deletion(for: older))
        XCTAssertEqual(Set(first.request.keys), ["action", "id", "confirmLast"])
        XCTAssertEqual(first.request["action"] as? String, "delete")
        XCTAssertEqual(first.request["id"] as? String, latest.id)
        XCTAssertEqual(first.request["confirmLast"] as? Bool, false)
        do {
            try await store.delete(first) { _ in .init(deleted: older.id) }
            XCTFail("A different snapshot ID cannot acknowledge the deletion")
        } catch let error as URLError { XCTAssertEqual(error.code, .cannotDecodeContentData) }
        XCTAssertEqual(store.history?.items.count, 2)
        XCTAssertFalse(store.canChange)
        try await store.refresh { history }
        try await store.delete(first) { request in
            XCTAssertEqual(store.status, .deleting)
            XCTAssertEqual(store.history?.items.count, 2)
            XCTAssertNil(store.deletion(for: latest))
            return .init(deleted: request.id)
        }
        XCTAssertEqual(store.history?.items.map(\.id), [older.id])
        XCTAssertTrue(store.history?.journals.isEmpty == true)
        do {
            try await store.delete(stale) { _ in
                XCTFail("Must re-confirm the last remaining backup")
                return .init(deleted: older.id)
            }
            XCTFail("Expected stale confirmation to be rejected")
        } catch let error as URLError { XCTAssertEqual(error.code, .badServerResponse) }
        let last = try XCTUnwrap(store.deletion(for: older))
        XCTAssertEqual(last.request["confirmLast"] as? Bool, true)
        try await store.delete(last) { request in .init(deleted: request.id) }
        XCTAssertEqual(store.history?.items.count, 0)
        XCTAssertNil(store.deletion(for: older))
    }
}
