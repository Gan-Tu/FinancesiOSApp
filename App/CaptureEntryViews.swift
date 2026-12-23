import SwiftUI

@MainActor
enum IncomingTransactionDraftFactory {
    static func make(request: IncomingTransactionRequest, store: MobileLedgerStore, visibility: JournalVisibility? = nil,
                     cards: [UUID: PaymentAccountMetadata]? = nil) -> TransactionDraft {
        if let transaction = request.sharedTransaction { return transaction.draft(operationID: request.id) }
        let hidden = visibility ?? JournalVisibility(rawValue: MobileDisplayPreferences.defaults.string(forKey: JournalVisibility.preferenceKey) ?? "")
        let journals = hidden.visible(in: store.orderedLedgers)
        let requestedID = request.suggestion?.journalID ?? store.selectedLedgerID
        let journalID = journals.first { $0.id == requestedID }?.id ?? journals.first?.id
        let accounts = journalID.map { store.leafAccountNodes(ledgerID: $0).map(\.account) } ?? []
        let currencyCode = request.suggestion?.currencyCode ?? ""
        let funding = accounts.filter { $0.kind == .asset || $0.kind == .liability }
        let card = request.suggestion?.card ?? ""
        let matches = funding.filter { $0.name.caseInsensitiveCompare(card) == .orderedSame }
        let history = previousAccounts(payee: request.suggestion?.merchant ?? "", ledgerID: journalID, accounts: accounts, store: store)
        let account = card.isEmpty ? (history.funding ?? funding.first)
            : (matches.count == 1 ? matches.first : (matches.isEmpty ? accountForCard(card, funding: funding, cards: cards ?? PaymentMetadataStore.shared.metadata) : nil))
        let currency = currencyCode.isEmpty
            ? account?.commodityID.flatMap { store.commodity($0) }
            : store.data.commodities.first { $0.ledgerID == journalID && $0.symbol.caseInsensitiveCompare(currencyCode) == .orderedSame }
        // A purchase has a merchant, so the first category in the list would be
        // a wrong guess that is ready to save. Reuse the category of the last
        // entry with this payee, or leave it for the user to choose.
        let expense = request.suggestion == nil ? accounts.first { $0.kind == .expense } : history.expense
        let amount = request.suggestion?.amount
        var draft = TransactionDraft(ledgerID: journalID)
        draft.saveOperationID = request.suggestion?.id ?? request.id
        draft.incomingEditorSessionID = UUID()
        draft.date = request.suggestion?.date ?? Date()
        draft.payee = request.suggestion?.merchant ?? ""
        draft.note = request.suggestion?.note ?? ""
        draft.cleared = request.suggestion == nil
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

    /// Wallet reports the card's own name or number, not the Finances account
    /// name. Use the saved card labels when exactly one account matches.
    private static func accountForCard(_ card: String, funding: [Account], cards: [UUID: PaymentAccountMetadata]) -> Account? {
        let name = card.trimmingCharacters(in: .whitespacesAndNewlines)
        let numbers = Set(name.split(whereSeparator: { !$0.isASCII || !$0.isNumber }).filter { $0.count >= 4 }.map { String($0.suffix(4)) })
        func only(_ matches: (PaymentIdentity) -> Bool) -> Account? {
            let found = funding.filter { cards[$0.id]?.identities.contains(where: matches) == true }
            return found.count == 1 ? found[0] : nil
        }
        return only { $0.label.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare(name) == .orderedSame }
            ?? only { numbers.contains($0.last4) }
    }
}

struct IncomingTransactionView: View {
    @EnvironmentObject private var store: MobileLedgerStore
    let request: IncomingTransactionRequest
    var body: some View {
        NavigationStack {
            TransactionEditorView(title: "New Transaction", initialDraft: IncomingTransactionDraftFactory.make(request: request, store: store),
                allowsJournalSelection: true, captureCurrencyCode: request.suggestion?.currencyCode ?? "",
                initialReceiptURLs: request.receiptURLs, onSaved: {
                    if let id = request.suggestion?.id { Task { await SystemEntryRouter.shared.dismissSuggestion(id, store: store) } }
                })
        }
    }
}

struct CaptureSuggestionsView: View {
    @EnvironmentObject private var store: MobileLedgerStore
    @ObservedObject private var inbox = SystemEntryRouter.shared
    @State private var route: EditorRoute?
    var body: some View {
        List {
            Section {
                ForEach(inbox.suggestions) { suggestion in
                    Button {
                        route = .incoming(.init(suggestion: suggestion))
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(suggestion.merchant.isEmpty ? "Purchase" : suggestion.merchant).foregroundStyle(.primary)
                                Text(suggestion.date, style: .date).font(.caption).foregroundStyle(.secondary)
                                if !suggestion.card.isEmpty { Text(suggestion.card).font(.caption).foregroundStyle(.secondary) }
                            }
                            Spacer()
                            if let amount = suggestion.amount { Text(moneyString(amount, symbol: suggestion.currencyCode)).foregroundStyle(.primary) }
                        }.frame(minHeight: 44).contentShape(Rectangle())
                    }
                    .swipeActions {
                        Button("Dismiss", role: .destructive) { Task { await inbox.dismissSuggestion(suggestion.id, store: store) } }
                    }
                }
            } footer: {
                Text("Suggestions are pending drafts on this iPhone. Review a suggestion and tap Save to add it to a journal.")
            }
            Section {
                NavigationLink("Set Up Apple Pay Capture") { ApplePayCaptureSetupView() }
            }
        }
        .overlay {
            if inbox.suggestions.isEmpty {
                ContentUnavailableView("No Suggestions", systemImage: "tray", description: Text("Wallet captures will appear here for review."))
                    .allowsHitTesting(false)
            }
        }
        .navigationTitle("Suggestions")
        .sheet(item: $route, onDismiss: { Task { await inbox.reloadSuggestions(store: store) } }) { EditorSheet(route: $0) }
        .task { await inbox.reloadSuggestions(store: store) }
        .alert(item: $inbox.error) { error in Alert(title: Text("Suggestions"), message: Text(error.message)) }
    }
}

struct ApplePayCaptureSetupView: View {
    var body: some View {
        List {
            Section("One-Time Setup") {
                Text("1. Open Shortcuts → Automation → + → Transaction (or Wallet).")
                Text("2. Choose the card you tap with Apple Pay and select Run Immediately.")
                Text("3. Add the Finances action ‘Add Apple Pay to Suggestions’.")
                Text("4. Connect Amount to the transaction’s amount and currency, and Merchant to its merchant. Optionally add Card Name, Notes and Date. Choose a journal, or leave it open for review.")
                Text("5. Check the currency on your first capture. If Wallet supplies a number without currency, set Currency Code explicitly in the action.")
            }
            Section("Card Name & Notes") {
                Text("Card Name is the account name in Finances, such as AMEX Platinum. A unique matching account is selected when you review the draft. A saved card label or its last four digits also match. Otherwise, choose the account during review.")
                Text("The category comes from your last purchase at the same merchant. For a new merchant, choose it during review.")
                Text("Notes is optional. Enter text or connect a Shortcuts variable; it will appear in the transaction’s Notes field when you review the suggestion.")
            }
            Section {
                Text("The automation captures supported Wallet transactions. It does not import your card’s full history or record purchases automatically in the ledger.")
                Text("Open Suggestions in Finances to check the amount, currency, journal and accounts before saving.")
            }
        }.navigationTitle("Apple Pay Capture").navigationBarTitleDisplayMode(.inline)
    }
}

struct SystemIntegrationsSettingsView: View {
    var body: some View {
        List {
            NavigationLink("Home Screen Quick Actions") { HomeScreenQuickActionSettingsView() }
            NavigationLink("Apple Pay Suggestions") { ApplePayCaptureSetupView() }
            Section("Siri & Shortcuts") {
                Text("Use New Transaction, Use Transaction Template, Open Suggestions, or New Transaction with Receipts in Shortcuts. You can assign a shortcut to your Action button or Control Center.")
                Text("Try saying ‘Log an expense in Finances’. Transactions open as drafts for you to review and save.")
            }
            Section("Share a Receipt") {
                Text("Share or open an image or PDF in Finances to start a transaction with the receipt attached. Choose the journal and edit the transaction before saving.")
            }
        }.navigationTitle("Quick Entry & Shortcuts").navigationBarTitleDisplayMode(.inline)
    }
}
