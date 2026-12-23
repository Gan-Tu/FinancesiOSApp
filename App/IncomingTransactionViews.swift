import SwiftUI

@MainActor
enum IncomingTransactionDraftFactory {
    static func make(request: IncomingTransactionRequest, store: MobileLedgerStore, visibility: JournalVisibility? = nil) -> TransactionDraft {
        if let transaction = request.sharedTransaction { return transaction.draft(operationID: request.id) }
        let hidden = visibility ?? JournalVisibility(rawValue: MobileDisplayPreferences.defaults.string(forKey: JournalVisibility.preferenceKey) ?? "")
        let journals = hidden.visible(in: store.orderedLedgers)
        let requestedID = request.prefill?.journalID ?? store.selectedLedgerID
        let journalID = journals.first { $0.id == requestedID }?.id ?? journals.first?.id
        let accounts = journalID.map { store.leafAccountNodes(ledgerID: $0).map(\.account) } ?? []
        let currencyCode = request.prefill?.currencyCode ?? ""
        let funding = accounts.filter { $0.kind == .asset || $0.kind == .liability }
        let history = previousAccounts(payee: request.prefill?.payee ?? "", ledgerID: journalID, accounts: accounts, store: store)
        let account = history.funding ?? funding.first
        let currency = currencyCode.isEmpty
            ? account?.commodityID.flatMap { store.commodity($0) }
            : store.data.commodities.first { $0.ledgerID == journalID && $0.symbol.caseInsensitiveCompare(currencyCode) == .orderedSame }
        // The first category in the list would be a wrong guess that is ready to
        // save. Reuse the category of the last entry with this payee, or leave
        // it for the user to choose.
        let expense = request.prefill == nil ? accounts.first { $0.kind == .expense } : history.expense
        let amount = request.prefill?.amount
        var draft = TransactionDraft(ledgerID: journalID)
        draft.saveOperationID = request.id
        draft.incomingEditorSessionID = UUID()
        draft.date = request.prefill?.date ?? Date()
        draft.payee = request.prefill?.payee ?? ""
        draft.note = request.prefill?.note ?? ""
        draft.cleared = request.prefill == nil
        draft.postings = [PostingDraft(accountID: account?.id, amount: amount.map { decimalInputString(-$0) } ?? "-", commodityID: currency?.id),
            PostingDraft(accountID: expense?.id, amount: amount.map(decimalInputString) ?? "", commodityID: currency?.id)]
        return draft
    }

    /// Accounts of the most recent simple purchase with this payee. Splits and
    /// transfers do not say which category a new purchase belongs to.
    private static func previousAccounts(payee: String, ledgerID: UUID?, accounts: [Account],
                                         store: MobileLedgerStore) -> (funding: Account?, expense: Account?) {
        let payee = payee.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !payee.isEmpty, let ledgerID else { return (nil, nil) }
        let available = Dictionary(accounts.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for row in store.registerSourceRows(ledgerID: ledgerID) where row.postings.count == 2 {
            guard row.payee.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare(payee) == .orderedSame else { continue }
            let used = row.postings.compactMap { available[$0.accountID] }
            guard used.count == 2, let expense = used.first(where: { $0.kind == .expense }),
                  let funding = used.first(where: { $0.kind == .asset || $0.kind == .liability }) else { continue }
            return (funding, expense)
        }
        return (nil, nil)
    }
}

struct IncomingTransactionView: View {
    @EnvironmentObject private var store: MobileLedgerStore
    let request: IncomingTransactionRequest
    var body: some View {
        NavigationStack {
            TransactionEditorView(title: "New Transaction", initialDraft: IncomingTransactionDraftFactory.make(request: request, store: store),
                allowsJournalSelection: true, captureCurrencyCode: request.prefill?.currencyCode ?? "",
                initialReceiptURLs: request.receiptURLs)
        }
    }
}

struct SystemIntegrationsSettingsView: View {
    var body: some View {
        List {
            NavigationLink("Home Screen Quick Actions") { HomeScreenQuickActionSettingsView() }
            Section("Siri & Shortcuts") {
                Text("Use New Transaction, Use Transaction Template, or New Transaction with Receipts in Shortcuts. You can assign a shortcut to your Action button or Control Center.")
                Text("Try saying ‘Log an expense in Finances’. Transactions open as drafts for you to review and save.")
            }
            Section("Share a Receipt") {
                Text("Share or open an image or PDF in Finances to start a transaction with the receipt attached. Choose the journal and edit the transaction before saving.")
            }
        }.navigationTitle("Quick Entry & Shortcuts").navigationBarTitleDisplayMode(.inline)
    }
}
