import XCTest
@testable import FinancesClone

@MainActor
final class SystemEntryTests: XCTestCase {
    private var stores: [MobileLedgerStore] = []
    private var storeDirectories: [URL] = []
    override func tearDown() async throws {
        for store in stores { await store.waitForCloudKitSyncIdle() }
        stores.removeAll()
        await MobileLedgerStore.drainPersistenceQueueForTesting()
        for directory in storeDirectories { try FileManager.default.removeItem(at: directory) }
        storeDirectories.removeAll()
        try await super.tearDown()
    }
    private func prefill(amount: Decimal? = Decimal(string: "12.34")!, currency: String = "USD") -> TransactionPrefill {
        .init(date: Date(timeIntervalSince1970: 1_788_858_000), amount: amount, currencyCode: currency, payee: "Test Merchant")
    }

    func testInvalidShortcutMoneyIsRejectedAndValidTextIsNormalized() throws {
        for value in [prefill(amount: -1), prefill(amount: 0), prefill(currency: ""), prefill(currency: "$"), prefill(amount: .nan)] {
            XCTAssertThrowsError(try value.validated()) { XCTAssertTrue($0 is ValidationError) }
        }
        var value = prefill(currency: " eur ")
        value.payee = " Test Merchant\n"; value.note = "Lunch with Alex\n收据 #123"
        let valid = try value.validated()
        XCTAssertEqual(valid.currencyCode, "EUR")
        XCTAssertEqual(valid.payee, "Test Merchant")
        XCTAssertEqual(valid.note, value.note)
        XCTAssertEqual(valid.amount, Decimal(string: "12.34"))
        XCTAssertNoThrow(try prefill(amount: nil, currency: "").validated(), "Every Shortcut field is optional")
    }

    @MainActor
    func testIncomingDraftPreservesShortcutValuesWithoutPosting() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        storeDirectories.append(directory)
        let dependencies = CloudKitSyncDependencies(configuration: { nil }, makeClient: { _ in
            throw ValidationError(message: "Synthetic captures never connect to CloudKit.")
        }, automaticTriggersEnabled: false)
        let store = MobileLedgerStore(supportDirectory: directory, initialData: DemoData.fixture(), cloudKitSyncDependencies: dependencies)
        stores.append(store)
        var values = prefill()
        values.note = "Lunch with Alex\n收据 #123"
        let original = store.data
        let request = IncomingTransactionRequest(prefill: values)
        let draft = IncomingTransactionDraftFactory.make(request: request, store: store)
        XCTAssertEqual(draft.saveOperationID, request.id)
        XCTAssertEqual(draft.payee, values.payee)
        XCTAssertEqual(draft.note, values.note)
        XCTAssertEqual(draft.date, values.date)
        XCTAssertFalse(draft.cleared)
        XCTAssertEqual(decimalFromInput(draft.postings[0].amount), -values.amount!)
        XCTAssertEqual(decimalFromInput(draft.postings[1].amount), values.amount)
        XCTAssertEqual(store.data.transactions, original.transactions, "Opening a draft must not post a transaction")
        let hidden = JournalVisibility(rawValue: store.data.ledgers.map { $0.id.uuidString }.joined(separator: ","))
        let hiddenDraft = IncomingTransactionDraftFactory.make(request: request, store: store, visibility: hidden)
        XCTAssertNil(hiddenDraft.ledgerID)
        XCTAssertTrue(hiddenDraft.postings.allSatisfy { $0.accountID == nil }, "A nil choice must not fall back to hidden journal accounts")
        try await store.flushLocalChangesAsync()
    }

    func testShortcutDraftReusesTheLastAccountsForItsPayee() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        storeDirectories.append(directory)
        let dependencies = CloudKitSyncDependencies(configuration: { nil }, makeClient: { _ in
            throw ValidationError(message: "Synthetic captures never connect to CloudKit.")
        }, automaticTriggersEnabled: false)
        var data = DemoData.fixture()
        let journalID = try XCTUnwrap(data.selectedLedgerID)
        let expenses = data.accounts.filter { $0.ledgerID == journalID && $0.kind == .expense && !$0.isGroup }
        let assets = data.accounts.filter { $0.ledgerID == journalID && $0.kind == .asset && !$0.isGroup }
        let category = try XCTUnwrap(expenses.last), older = try XCTUnwrap(expenses.first), card = try XCTUnwrap(assets.last)
        XCTAssertNotEqual(category.id, older.id)
        for (account, days) in [(older, 9.0), (category, 2.0)] {
            data.transactions.append(LedgerTransaction(ledgerID: journalID, date: Date().addingTimeInterval(-days * 86400), payee: "test merchant ", note: "", number: "", cleared: true,
                postings: [Posting(accountID: card.id, commodityID: card.commodityID, amount: -3), Posting(accountID: account.id, commodityID: card.commodityID, amount: 3, listIndex: 1)]))
        }
        let store = MobileLedgerStore(supportDirectory: directory, initialData: data, cloudKitSyncDependencies: dependencies)
        stores.append(store)
        func draft(_ values: TransactionPrefill) -> TransactionDraft {
            IncomingTransactionDraftFactory.make(request: .init(prefill: values), store: store)
        }
        var values = prefill()
        XCTAssertEqual(draft(values).postings.map(\.accountID), [card.id, category.id])
        values.payee = "Never seen before"
        XCTAssertNil(draft(values).postings[1].accountID, "A new payee needs a category before it can be saved")
        try await store.flushLocalChangesAsync()
    }

    func testSharedReceiptsDefaultToClearedAndCurrentLocalTimestampOnEachForeground() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        storeDirectories.append(directory)
        let dependencies = CloudKitSyncDependencies(configuration: { nil }, makeClient: { _ in
            throw ValidationError(message: "Synthetic shares never connect to CloudKit.")
        }, automaticTriggersEnabled: false)
        let store = MobileLedgerStore(supportDirectory: directory, initialData: DemoData.fixture(), cloudKitSyncDependencies: dependencies)
        stores.append(store)
        let original = store.data.transactions
        let inbox = SharedReceiptInbox(directory: directory.appendingPathComponent("shared"))
        let local = SharedReceiptInbox(directory: directory.appendingPathComponent("local"))
        let router = SystemEntryRouter(receiptInbox: local, extensionReceiptInbox: inbox)
        await router.restoreSharedReceipts(store: store)
        XCTAssertNil(router.takeNext())

        let source = directory.appendingPathComponent("Edited Screenshot.png")
        try Data([137, 80, 78, 71]).write(to: source)
        let entry = try await inbox.stage([source])
        let handoff = try SharedReceiptHandoff(receiptID: entry.id).write(in: directory.appendingPathComponent("handoff"))
        await router.restoreSharedReceipts(store: store)
        try await router.openReceiptHandoff(handoff)
        try await router.openReceiptHandoff(handoff)
        guard case .incoming(let request) = router.takeNext()?.destination else { return XCTFail("Foreground must discover a new extension receipt") }
        let before = Date()
        let draft = IncomingTransactionDraftFactory.make(request: request, store: store)
        let after = Date()
        XCTAssertTrue(draft.cleared)
        XCTAssertGreaterThanOrEqual(draft.date, before)
        XCTAssertLessThanOrEqual(draft.date, after)
        XCTAssertEqual(Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: draft.date),
                       Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: before))
        XCTAssertEqual(draft.saveOperationID, entry.id)
        XCTAssertEqual(request.sharedReceiptID, entry.id)
        XCTAssertEqual(request.receiptURLs.count, 1)
        XCTAssertEqual(store.data.transactions, original)
        await router.restoreSharedReceipts(store: store)
        XCTAssertNil(router.takeNext(), "Foregrounding again must not replace or duplicate an open draft")
        router.finishSharedReceipt(entry.id)
        // The cleanup task is asynchronous; let it complete before asserting.
        for _ in 0..<100 {
            if try await inbox.pendingEntries().isEmpty { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let remaining = try await inbox.pendingEntries()
        XCTAssertTrue(remaining.isEmpty, "Cancel must discard the extension batch, not the local inbox")
        try await router.openReceiptHandoff(handoff)
        XCTAssertNil(router.takeNext(), "A late Open In callback must not reopen a finished share")
        try await store.flushLocalChangesAsync()
    }

    @MainActor
    func testRouterRetainsSeparateIncomingActionsUntilConsumed() {
        let router = SystemEntryRouter()
        let templateID = UUID()
        router.openTemplate(templateID)
        router.openNewTransaction(prefill())
        router.openNewTransaction()
        XCTAssertEqual(router.requests.count, 3)
        guard case .template(let id) = router.takeNext()?.destination else { return XCTFail("First entry was replaced") }
        XCTAssertEqual(id, templateID)
        guard case .incoming(let filled) = router.takeNext()?.destination else { return XCTFail("Draft was lost") }
        XCTAssertEqual(filled.prefill, prefill())
        guard case .incoming(let empty) = router.takeNext()?.destination else { return XCTFail("Second draft was lost") }
        XCTAssertNil(empty.prefill)
        XCTAssertNil(router.takeNext())
    }

    func testReceiptDraftDefaultsToFundingCurrencyWhileShortcutKeepsExplicitCurrency() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        storeDirectories.append(directory)
        var data = DemoData.fixture()
        data.transactions = []
        let ledgerID = data.ledgers[0].id
        let euros = Commodity(ledgerID: ledgerID, symbol: "EUR", name: "Euro")
        data.commodities.append(euros)
        for index in data.accounts.indices where data.accounts[index].ledgerID == ledgerID && data.accounts[index].kind == .asset {
            data.accounts[index].commodityID = euros.id
        }
        var dependencies = CloudKitSyncDependencies.live; dependencies.automaticTriggersEnabled = false
        let store = MobileLedgerStore(supportDirectory: directory, initialData: data, cloudKitSyncDependencies: dependencies)
        stores.append(store)
        let receipt = IncomingTransactionDraftFactory.make(request: .init(), store: store)
        XCTAssertEqual(receipt.postings.map(\.commodityID), [euros.id, euros.id])
        let shortcut = IncomingTransactionDraftFactory.make(request: .init(prefill: prefill()), store: store)
        let dollars = try XCTUnwrap(data.commodities.first { $0.ledgerID == ledgerID && $0.symbol == "USD" })
        XCTAssertEqual(shortcut.postings.map(\.commodityID), [dollars.id, dollars.id])
    }

    @MainActor
    func testNestedEditorLeaseKeepsIncomingRequestQueued() {
        let router = SystemEntryRouter()
        let editorID = UUID()
        router.beginEditor(editorID)
        router.openNewTransaction(prefill())
        XCTAssertNil(router.takeNext())
        XCTAssertEqual(router.requests.count, 1)
        router.endEditor(editorID)
        XCTAssertNotNil(router.takeNext())
    }

    @MainActor
    func testConcurrentReceiptDeliveryQueuesOneDraftAndLateDeliveryStaysDismissed() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let image = directory.appendingPathComponent("synthetic.png")
        try Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+aF1kAAAAASUVORK5CYII=")!.write(to: image)
        let inbox = SharedReceiptInbox(directory: directory.appendingPathComponent("inbox"))
        let entry = try await inbox.stage([image])
        let router = SystemEntryRouter(receiptInbox: inbox)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<8 { group.addTask { try await router.openSharedReceipt(entry) } }
            try await group.waitForAll()
        }
        XCTAssertEqual(router.requests.count, 1)
        _ = router.takeNext()
        router.finishSharedReceipt(entry.id)
        try await router.openSharedReceipt(entry)
        XCTAssertTrue(router.requests.isEmpty)
        try await inbox.discard(entry.id)
    }

    func testCatalogRoundTripContainsOnlyProvidedVisibleEntities() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let repository = SystemIntegrationCatalogRepository(url: directory.appendingPathComponent("catalog.json"))
        let journalID = UUID()
        let catalog = SystemIntegrationCatalog(journals: [.init(id: journalID, name: "Test Journal")], templates: [.init(id: UUID(), journalID: journalID, name: "Test Expense", journalName: "Test Journal")])
        try await repository.save(catalog)
        let loaded = try await repository.load()
        XCTAssertEqual(loaded, catalog)
        try await repository.save(.init())
        let cleared = try await repository.load()
        XCTAssertTrue(cleared.journals.isEmpty)
        XCTAssertTrue(cleared.templates.isEmpty)
    }

    func testCatalogRetriesUnchangedMetadataAfterStorageRecovers() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let blockedParent = directory.appendingPathComponent("blocked")
        try Data("Synthetic write obstruction".utf8).write(to: blockedParent)
        let repository = SystemIntegrationCatalogRepository(url: blockedParent.appendingPathComponent("Catalog.json"))
        var publications = 0
        let router = SystemEntryRouter(catalogRepository: repository, publishShortcutParameters: { publications += 1 })
        let data = DemoData.fixture(includeTemplates: true)
        router.updateCatalog(data: data, hiddenLedgerIDs: [])
        await router.waitForCatalogUpdates()
        XCTAssertEqual(publications, 0)
        try FileManager.default.removeItem(at: blockedParent)
        router.updateCatalog(data: data, hiddenLedgerIDs: [])
        await router.waitForCatalogUpdates()
        let loaded = try await repository.load()
        XCTAssertEqual(publications, 1)
        XCTAssertEqual(Set(loaded.journals.map(\.id)), Set(data.ledgers.map(\.id)))
        XCTAssertEqual(Set(loaded.templates.map(\.id)), Set(data.transactionTemplates.filter(\.enabled).map(\.id)))
        router.updateCatalog(data: data, hiddenLedgerIDs: [])
        await router.waitForCatalogUpdates()
        XCTAssertEqual(publications, 1, "Successful unchanged snapshots should stay cached")
    }
}
