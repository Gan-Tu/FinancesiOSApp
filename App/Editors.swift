import SwiftUI
import UIKit
import VisionKit

enum TransactionEditorField: Hashable {
    case amount(UUID), notes, payee, number
}

extension TransactionDraft {
    /// Seed a sign once when opening a new, empty amount. Subsequent edits,
    /// including deleting the sign, belong entirely to the user.
    var preparedForAmountEntry: TransactionDraft {
        guard id == nil, !isDuplicate else { return self }
        var editable = self
        for index in editable.postings.indices {
            let text = editable.postings[index].amount
            if text.isEmpty || decimalFromInput(text) == 0 {
                editable.postings[index].amount = index == 0 ? "-" : ""
            }
        }
        return editable
    }
}

extension AmountKeyboardInput {
    static func insertOperator(_ symbol: String) {
        // Use the active field's native selection/caret and editing events so
        // SwiftUI updates the draft and its balancing posting just as typing does.
        UIApplication.shared.sendAction(#selector(UIKeyInput.insertText(_:)), to: nil,
            from: operatorText(symbol), for: nil)
    }

    static func moveAfterLoneSign() {
        UIApplication.shared.sendAction(#selector(UIResponder.moveAfterLoneAmountSign), to: nil, from: nil, for: nil)
    }

    static func moveToEndOnFocus() {
        UIApplication.shared.sendAction(#selector(UIResponder.moveToEndOfAmountOnFocus), to: nil, from: nil, for: nil)
    }
}

extension UIResponder {
    @objc fileprivate func moveToEndOfAmountOnFocus() {
        guard let field = self as? UITextField, field.keyboardType == .decimalPad,
              field.selectedTextRange?.isEmpty == true else { return }
        field.selectedTextRange = field.textRange(from: field.endOfDocument, to: field.endOfDocument)
    }

    @objc fileprivate func moveAfterLoneAmountSign() {
        guard let field = self as? UITextField, field.text == "-", field.selectedTextRange?.isEmpty == true else { return }
        field.selectedTextRange = field.textRange(from: field.endOfDocument, to: field.endOfDocument)
    }
}

/// Keep every step in the original transaction sheet, without briefly presenting
/// the detailed editor or its amount keyboard underneath. A Scan Invoice template
/// opens the camera first, then asks for accounts, then shows the editor.
struct TemplateTransactionEntryView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let title: String
    @State private var draft: TransactionDraft
    @State private var accountPostingIDs: [UUID]
    @State private var isScanning: Bool
    /// The editor imports these pages when it appears, so cancelling before
    /// then leaves no attachment behind.
    @State private var scannedPages: [Data] = []
    @State private var scanError: String?

    init(title: String, initialDraft: TransactionDraft, accountPostingIDs: [UUID], scanInvoice: Bool) {
        self.title = title
        _draft = State(initialValue: initialDraft)
        _accountPostingIDs = State(initialValue: accountPostingIDs)
        let canScan = VNDocumentCameraViewController.isSupported
        _isScanning = State(initialValue: scanInvoice && canScan)
        _scanError = State(initialValue: scanInvoice && !canScan
            ? "Receipt scanning is unavailable on this device. Choose a file or photo instead." : nil)
    }

    var body: some View {
        Group {
            if isScanning {
                ReceiptScanner(completion: finishScan)
                    .ignoresSafeArea()
                    // Swiping down would discard every page scanned so far.
                    .interactiveDismissDisabled()
            } else {
                entry
            }
        }
        .alert("Couldn’t Add Receipt", isPresented: Binding(get: { scanError != nil }, set: { if !$0 { scanError = nil } })) {
            Button("OK") { scanError = nil }
        } message: { Text(scanError ?? "") }
    }

    /// Cancelling or failing to scan continues without a receipt. The template
    /// is still usable, and the editor can add an attachment later.
    private func finishScan(_ scan: Result<[Data], Error>) {
        var result = scan
        #if DEBUG
        // The Simulator has no camera. UI tests close the scanner and continue
        // as if it had returned two pages.
        if CommandLine.arguments.contains("--demo"), CommandLine.arguments.contains("--demo-scanned-pages") {
            let page = UIGraphicsImageRenderer(size: CGSize(width: 60, height: 80)).jpegData(withCompressionQuality: 0.8) { context in
                UIColor.white.setFill(); context.fill(CGRect(x: 0, y: 0, width: 60, height: 80))
            }
            result = .success([page, page])
        }
        #endif
        switch result {
        case .success(let pages): scannedPages = pages
        case .failure(let error): scanError = error.localizedDescription
        }
        withAnimation(FinanceMotion.disclosure(reduceMotion: reduceMotion)) { isScanning = false }
    }

    private var entry: some View {
        NavigationStack {
            if let postingID = accountPostingIDs.first,
               let index = draft.postings.firstIndex(where: { $0.id == postingID }) {
                AccountPickerScreen(ledgerID: draft.ledgerID, selected: $draft.postings[index].accountID,
                    onSelection: { accountID in
                        guard accountPostingIDs.first == postingID,
                              let index = draft.postings.firstIndex(where: { $0.id == postingID }) else { return }
                        withAnimation(FinanceMotion.disclosure(reduceMotion: reduceMotion)) {
                            draft.postings[index].accountID = accountID
                            _ = accountPostingIDs.removeFirst()
                        }
                    })
                    .id(postingID)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                    }
                    .transition(.opacity)
            } else {
                TransactionEditorView(title: title, initialDraft: draft, scannedPages: scannedPages)
                    .transition(.opacity)
            }
        }
    }
}

struct TransactionEditorView: View {
    @EnvironmentObject private var store: MobileLedgerStore
    @EnvironmentObject private var receiptImports: ReceiptImportSession
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dismiss) private var dismiss
    var title: String
    private let initialDraft: TransactionDraft
    private let scannedPages: [Data]
    private let allowsJournalSelection: Bool
    private let captureCurrencyCode: String
    private let initialReceiptURLs: [URL]
    @State private var draft: TransactionDraft
    @State private var incomingCurrency: IncomingCaptureCurrency
    @FocusState private var focusedField: TransactionEditorField?
    @State private var accountPostingID: UUID?
    @State private var showingRecurringSaveScope = false
    @State private var hasAppliedInitialFocus = false
    @State private var showingDatePicker = false
    @State private var isSaving = false
    @State private var isActive = false
    @State private var importedInitialReceipts = false

    init(title: String, initialDraft: TransactionDraft, scannedPages: [Data] = [],
         allowsJournalSelection: Bool = false, captureCurrencyCode: String = "",
         initialReceiptURLs: [URL] = []) {
        self.title = title
        self.initialDraft = initialDraft
        self.scannedPages = scannedPages
        self.allowsJournalSelection = allowsJournalSelection
        self.captureCurrencyCode = captureCurrencyCode
        self.initialReceiptURLs = initialReceiptURLs
        _draft = State(initialValue: initialDraft.preparedForAmountEntry)
        _incomingCurrency = State(initialValue: IncomingCaptureCurrency(code: captureCurrencyCode, draft: initialDraft))
    }

    private var focusedAmountID: UUID? {
        if case .amount(let id) = focusedField { return id }
        return nil
    }

    private var recurrencePolicy: RecurringTransactionEditPolicy {
        RecurringTransactionEditPolicy(
            initialDraft: initialDraft, editedDraft: draft,
            anchorID: initialDraft.recurrenceRuleID.flatMap { store.recurrenceAnchorID(ruleID: $0) }
        )
    }

    var body: some View {
        FinanceForm(spacing: 0) {
            if allowsJournalSelection {
                FinanceFormCard {
                    FinanceFormRow(last: true) {
                        Picker("Journal", selection: $draft.ledgerID) {
                            Text("Choose Journal").tag(UUID?.none)
                            ForEach(JournalVisibility(rawValue: MobileDisplayPreferences.defaults.string(forKey: JournalVisibility.preferenceKey) ?? "").visible(in: store.orderedLedgers)) { journal in
                                Text(journal.name).tag(Optional(journal.id))
                            }
                        }.accessibilityIdentifier("incoming-journal-picker")
                    }
                }.padding(.bottom, 24)
                if missingCaptureCurrency {
                    Text("This purchase is in \(captureCurrencyCode). Choose a journal with that currency, or add the currency in Settings first.")
                        .font(.footnote).foregroundStyle(.orange).padding(.bottom, 16)
                }
            }
            VStack(spacing: 7) {
                FinanceFormCard {
                    ForEach($draft.postings) { $posting in
                        FinanceDeletableFormRow(last: posting.id == draft.postings.last?.id,
                            canDelete: draft.postings.count > 2, deleteIdentifier: "delete-posting-\(posting.id)",
                            delete: { removePosting(posting.id) }) {
                            PostingEditorRow(posting: $posting, ledgerID: draft.ledgerID,
                                allowsCurrencySelection: !missingCaptureJournal && !missingCaptureCurrency,
                                focusedField: $focusedField,
                                changeAmount: { text in
                                    if let index = draft.postings.firstIndex(where: { $0.id == posting.id }) { updateAmount(text, at: index) }
                                }, chooseAccount: { focusedField = nil; accountPostingID = posting.id })
                        }
                        .transition(.opacity)
                    }
                }
                HStack {
                    Button {
                        withAnimation(FinanceMotion.disclosure(reduceMotion: reduceMotion)) {
                            draft.postings.append(PostingDraft(accountID: store.leafAccountNodes(ledgerID: draft.ledgerID).first?.account.id, amount: ""))
                        }
                    } label: {
                        Image(systemName: "plus.circle.fill").font(.system(size: 22)).foregroundStyle(.green)
                    }
                    .accessibilityLabel("Posting")
                    Spacer()
                    Button("Balance") { balancePosting() }.font(.footnote).foregroundStyle(.tint)
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 8)
                .frame(height: 28)
            }
            .padding(.bottom, 32)

            FinanceFormCard {
                FinanceFormRow {
                    Button {
                        hasAppliedInitialFocus = true
                        focusedField = nil
                        withAnimation(FinanceMotion.disclosure(reduceMotion: reduceMotion)) {
                            showingDatePicker.toggle()
                        }
                    } label: {
                        FinanceFormLabel(title: "Date", value: compactTransactionDate(draft.date), chevron: false)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("transaction-date-toggle")
                    .accessibilityLabel("Date")
                    .accessibilityValue(compactTransactionDate(draft.date))
                    .accessibilityHint(showingDatePicker ? "Collapse date picker" : "Expand date picker")
                }
                if showingDatePicker {
                    DatePicker("Date", selection: $draft.date, displayedComponents: [.date, .hourAndMinute])
                        .datePickerStyle(.wheel)
                        .labelsHidden()
                        .frame(maxWidth: .infinity)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 8)
                        .overlay(alignment: .bottom) { Divider().padding(.leading, 20) }
                        .accessibilityIdentifier("transaction-date-picker")
                        .transition(.opacity)
                }
                FinanceFormRow {
                    VStack(alignment: .leading, spacing: 2) {
                        if !draft.note.isEmpty { Text("Notes").font(.caption).foregroundStyle(.secondary) }
                        TextField("Notes", text: $draft.note, axis: .vertical).accessibilityLabel("Notes").focused($focusedField, equals: .notes)
                    }
                    .frame(minHeight: draft.note.isEmpty ? 0 : 44, alignment: .leading)
                }
                FinanceFormRow { TextField("Payee", text: $draft.payee).textInputAutocapitalization(.words).focused($focusedField, equals: .payee) }
                FinanceFormRow(last: true) { TextField("Number", text: $draft.number).focused($focusedField, equals: .number) }
            }
            .padding(.bottom, 40)

            FinanceFormCard {
                FinanceFormRow {
                    NavigationLink {
                        RepeatFrequencyEditor(draft: $draft)
                    } label: { FinanceFormLabel(title: "Repeat", value: repeatDescription(draft)) }
                    .buttonStyle(.plain)
                    .disabled(!recurrencePolicy.canEditRepeatSettings)
                }
                if draft.repeatFrequency != .never {
                    FinanceFormRow {
                        NavigationLink {
                            RepeatEndEditor(draft: $draft)
                        } label: { FinanceFormLabel(title: "End Repeat", value: repeatEndDescription(draft)) }
                        .buttonStyle(.plain)
                        .disabled(!recurrencePolicy.canEditRepeatSettings)
                    }
                }
                FinanceFormRow(last: true) { Toggle("Cleared", isOn: $draft.cleared) }
            }
            .padding(.bottom, 40)
            if !recurrencePolicy.canEditRepeatSettings {
                Text("Repeat settings belong to the first entry in this series.")
                    .font(.footnote).foregroundStyle(.secondary)
            }

            FinanceFormCard {
                ForEach(draft.attachments) { asset in
                    FinanceFormRow {
                        ReceiptAttachmentEditorRow(asset: asset) {
                            draft.attachments.removeAll { $0.id == asset.id }
                        }
                    }
                }
                FinanceFormRow(last: draft.attachments.isEmpty) {
                    ReceiptPicker(assets: $draft.attachments, textOnly: true, scannedPages: scannedPages)
                }
                if let ledgerID = draft.ledgerID ?? store.selectedLedgerID {
                    ReceiptAnalysisPanel(draft: $draft, initialDraft: initialDraft.preparedForAmountEntry, ledgerID: ledgerID,
                        accounts: store.data.accounts.filter { $0.ledgerID == ledgerID },
                        commodities: store.data.commodities.filter { $0.ledgerID == ledgerID },
                        attachmentURL: store.attachmentURL(for:), inReceiptCard: true)
                }
            }
        }
        .disabled(isSaving)
        .interactiveDismissDisabled(isSaving)
        .onAppear { isActive = true }
        .onDisappear { isActive = false }
        .navigationDestination(item: $accountPostingID) { id in
            if let index = draft.postings.firstIndex(where: { $0.id == id }) {
                AccountPickerScreen(ledgerID: draft.ledgerID, selected: $draft.postings[index].accountID)
            }
        }
        .performanceDestination("transaction-editor-navigation")
        .performanceDestination("template-editor")
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") {
                    if initialDraft.id != nil { FinancePerformanceTrace.begin("transaction-editor-cancel") }
                    receiptImports.cancel()
                    dismiss()
                }.disabled(isSaving)
            }
            ToolbarItem(placement: .confirmationAction) {
                Button {
                    if initialDraft.recurrenceRuleID != nil {
                        showingRecurringSaveScope = true
                    } else {
                        save(scope: .occurrence)
                    }
                } label: { EditorSaveLabel(isSaving: isSaving) }
                .disabled(isSaving || missingCaptureJournal || missingCaptureCurrency || !receiptImports.canSave || draft.postings.count < 2 || draft.postings.contains { $0.accountID == nil || decimalFromInput($0.amount) == nil } || !draft.postings.contains { (decimalFromInput($0.amount) ?? 0) != 0 })
            }
        }
        .modifier(FinanceKeyboardAccessory(isPresented: isActive && focusedField != nil) { keyboardToolbar })
        .task {
            reconcileIncomingCurrency()
            if !importedInitialReceipts && !initialReceiptURLs.isEmpty {
                importedInitialReceipts = true
                let generation = store.attachmentImportGeneration
                receiptImports.start { operationID in
                    for url in initialReceiptURLs {
                        try Task.checkCancellation()
                        _ = try await store.importAttachmentAsync(from: url, expectedGeneration: generation) { asset in
                            try receiptImports.accept(asset, for: operationID)
                            draft.attachments.append(asset)
                        }
                    }
                }
            }
            guard initialDraft.id == nil, scannedPages.isEmpty, !hasAppliedInitialFocus else { return }
            hasAppliedInitialFocus = true
            do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
            guard focusedField == nil, accountPostingID == nil, !showingDatePicker else { return }
            focusedField = draft.postings.first.map { .amount($0.id) }
        }
        .onChange(of: focusedField) { _, field in
            if case .amount = field {
                // The first tap can land before an existing negative amount.
                // Start at the end so calculator keys continue that amount;
                // taps while already focused still position the caret normally.
                DispatchQueue.main.async { AmountKeyboardInput.moveToEndOnFocus() }
            }
            if field != nil && showingDatePicker {
                withAnimation(FinanceMotion.disclosure(reduceMotion: reduceMotion)) {
                    showingDatePicker = false
                }
            }
        }
        .onChange(of: draft.ledgerID) { old, new in
            guard allowsJournalSelection, old != new else { return }
            focusedField = nil
            reconcileIncomingCurrency()
        }
        .onChange(of: store.data.commodities) { reconcileIncomingCurrency() }
        .confirmationDialog(
            recurrencePolicy.requiresScheduleConfirmation ? "Update repeating schedule" : "Save recurring transaction changes",
            isPresented: $showingRecurringSaveScope,
            titleVisibility: .visible
        ) {
            if recurrencePolicy.requiresScheduleConfirmation {
                Button("Update Repeating Schedule") { save(scope: .future) }
            } else {
                Button("This Occurrence Only") { save(scope: .occurrence) }
                Button("This and Future Occurrences") { save(scope: .future) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(recurrencePolicy.requiresScheduleConfirmation
                ? "Changing the first entry's date or Repeat settings updates the repeating series and regenerates later occurrences."
                : "Choose whether to update only this entry or this entry and later entries in the same series. Other occurrence dates, receipts, and cleared status remain unchanged.")
        }
        .alert("Couldn’t Save Transaction", isPresented: Binding(get: { store.validationError != nil }, set: { if !$0 { store.validationError = nil } })) {
            Button("OK") { store.validationError = nil }
        } message: { Text(store.validationError?.message ?? "") }

    }

    private var missingCaptureCurrency: Bool {
        allowsJournalSelection && incomingCurrency.preventsSaving(draft: draft, commodities: store.data.commodities)
    }

    private func reconcileIncomingCurrency() {
        guard allowsJournalSelection else { return }
        incomingCurrency.reconcile(draft: &draft, commodities: store.data.commodities)
    }

    private var missingCaptureJournal: Bool {
        guard allowsJournalSelection else { return false }
        let hidden = JournalVisibility(rawValue: MobileDisplayPreferences.defaults.string(forKey: JournalVisibility.preferenceKey) ?? "").hiddenIDs
        return !store.data.ledgers.contains { $0.id == draft.ledgerID && !hidden.contains($0.id) }
    }

    private var historicalSuggestionField: HistoricalTextSuggestionField? {
        switch focusedField {
        case .notes: .note
        case .payee: .payee
        default: nil
        }
    }

    @ViewBuilder private var keyboardToolbar: some View {
        if let field = historicalSuggestionField, let ledgerID = draft.ledgerID {
            let query = field == .note ? draft.note : draft.payee
            HistoricalTextSuggestionToolbar(cache: store.historicalTextSuggestions, data: store.data,
                ledgerID: ledgerID, accountID: draft.postings.first(where: {
                    guard let account = store.account($0.accountID) else { return false }
                    return account.kind == .asset || account.kind == .liability
                })?.accountID, field: field, query: query,
                select: { text in
                    guard !isSaving, historicalSuggestionField == field,
                          (field == .note ? draft.note : draft.payee) == query else { return }
                    if field == .note { draft.note = text }
                    else { draft.payee = text }
                }, done: { focusedField = nil })
        } else {
            AmountKeyboardToolbar(amount: focusedAmountBinding, insertOperator: insertOperator, done: { focusedField = nil })
        }
    }

    private func updateAmount(_ value: String, at index: Int) {
        draft = PostingBalance.settingAmount(value, at: index, in: draft, accounts: store.data.accounts, commodities: store.data.commodities)
    }

    private func insertOperator(_ symbol: String) {
        guard focusedAmountID != nil else { return }
        AmountKeyboardInput.insertOperator(symbol)
    }

    private var focusedAmountBinding: Binding<String>? {
        guard let id = focusedAmountID else { return nil }
        return Binding(get: { draft.postings.first { $0.id == id }?.amount ?? "" }, set: { value in
            guard let index = draft.postings.firstIndex(where: { $0.id == id }) else { return }
            updateAmount(value, at: index)
        })
    }

    private func save(scope: RecurringJournalEditor.Scope) {
        reconcileIncomingCurrency()
        guard !isSaving, receiptImports.canSave, !missingCaptureJournal, !missingCaptureCurrency else { return }
        let snapshot = draft
        isSaving = true
        focusedField = nil
        Task {
            defer { isSaving = false }
            if await store.saveTransactionAndFlushAsync(snapshot, scope: scope, supersedesPendingAttachments: true) {
                receiptImports.didCommit()
                if isActive { dismiss() }
            }
        }
    }

    private func removePosting(_ id: UUID) {
        guard draft.postings.count > 2 else { return }
        if focusedAmountID == id { focusedField = nil }
        if accountPostingID == id { accountPostingID = nil }
        withAnimation(FinanceMotion.disclosure(reduceMotion: reduceMotion)) {
            draft.postings.removeAll { $0.id == id }
        }
    }

    private func balancePosting() {
        do {
            draft = try PostingBalance.balancing(draft, focusedPostingID: focusedAmountID,
                accounts: store.data.accounts, commodities: store.data.commodities)
        } catch { store.validationError = ValidationError(message: error.localizedDescription) }
    }

}

struct PostingEditorRow: View {
    @ScaledMetric(relativeTo: .body) private var amountWidth: CGFloat = 82
    @ScaledMetric(relativeTo: .body) private var currencyWidth: CGFloat = 38
    @EnvironmentObject private var store: MobileLedgerStore
    @Binding var posting: PostingDraft
    let ledgerID: UUID?
    var allowsCurrencySelection = true
    var focusedField: FocusState<TransactionEditorField?>.Binding
    let changeAmount: (String) -> Void
    let chooseAccount: () -> Void

    private var postingSymbol: String {
        let amount = decimalFromInput(posting.amount) ?? 0
        return amount == 0 ? "circle.fill" : (amount < 0 ? "arrow.left.circle.fill" : "arrow.right.circle.fill")
    }

    var body: some View {
        HStack(spacing: 8) {
            Button(action: chooseAccount) {
                HStack(spacing: 9) {
                    Image(systemName: postingSymbol)
                        .font(.system(size: 22))
                        .foregroundStyle(AppColors.color(store.account(posting.accountID)?.colorName ?? "gray"))
                    Text(store.account(posting.accountID)?.name ?? "Choose Account")
                        .foregroundStyle(.primary).lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .layoutPriority(1)
            TextField("0.00", text: Binding(get: { posting.amount }, set: { value in changeAmount(value) }))
                .keyboardType(.decimalPad).multilineTextAlignment(.trailing)
                .focused(focusedField, equals: .amount(posting.id))
                .frame(width: amountWidth).monospacedDigit()
                .accessibilityLabel("Amount for \(store.account(posting.accountID)?.name ?? "account")")
                .syntheticSplitPostingIdentifier(posting)
                .simultaneousGesture(TapGesture().onEnded {
                    guard posting.amount == "-" else { return }
                    // Let UITextField finish placing its caret before correcting
                    // a tap on an otherwise empty amount's default sign.
                    DispatchQueue.main.async { AmountKeyboardInput.moveAfterLoneSign() }
                })
            Menu {
                Button("Account Currency") { posting.commodityID = nil }
                ForEach(ledgerID.map { store.commodities(for: $0) } ?? []) { currency in
                    Button(currency.symbol) { posting.commodityID = currency.id }
                }
            } label: {
                Text(store.symbol(for: posting.commodityID ?? store.account(posting.accountID)?.commodityID, ledgerID: ledgerID))
                    .foregroundColor(Color(uiColor: .secondaryLabel))
                    .lineLimit(1).minimumScaleFactor(0.75)
                    .frame(width: currencyWidth, alignment: .trailing)
            }
            .tint(.secondary)
            .disabled(!allowsCurrencySelection)
            .accessibilityLabel("Currency")
        }
    }

}

private extension View {
    @ViewBuilder func syntheticSplitPostingIdentifier(_ posting: PostingDraft) -> some View {
        #if DEBUG
        if DemoData.isSplitEditorFixtureRequested {
            // The test reads the native field's value separately. These literal
            // IDs distinguish account/currency reassignment from mere formatting.
            accessibilityIdentifier("synthetic-split-amount|\(posting.id.uuidString)|\(posting.accountID?.uuidString ?? "nil")|\(posting.commodityID?.uuidString ?? "nil")")
        } else { self }
        #else
        self
        #endif
    }
}

struct AccountPickerScreen: View {
    @EnvironmentObject private var store: MobileLedgerStore
    let ledgerID: UUID?
    @Binding var selected: UUID?
    var onSelection: ((UUID) -> Void)? = nil
    @State private var search = ""
    @State private var creating = false
    var body: some View {
        ScrollViewReader { proxy in
            List {
                ForEach(AccountKind.allCases) { kind in
                    let rows = options(for: kind)
                    if !rows.isEmpty {
                        Section(kind.title) {
                            ForEach(rows) { node in
                                AccountPickerChoice(node: node, selected: $selected, onSelection: onSelection)
                                    .id(node.id)
                                    .listRowInsets(EdgeInsets(top: 8, leading: 20, bottom: 8, trailing: 20))
                            }
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .compactGroupedForm(sectionSpacing: 0)
            .onAppear {
                guard let account = store.account(selected), account.ledgerID == ledgerID else { return }
                let target = account.isGroup ? options(for: account.kind).first?.id : account.id
                if let target { proxy.scrollTo(target, anchor: .center) }
            }
            .searchable(text: $search, prompt: "Find an account")
            .navigationTitle("Choose Account").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("New Account", systemImage: "plus") { creating = true } } }
            .sheet(isPresented: $creating) { AccountEditorView(initialDraft: ledgerID.map { store.newAccountDraft(ledgerID: $0) } ?? store.draft(for: nil)) }
        }
    }
    private func options(for kind: AccountKind) -> [MobileAccountNode] {
        store.accountNodes(kind: kind, ledgerID: ledgerID).filter { node in
            node.account.parentID != nil && (search.isEmpty || node.account.name.localizedCaseInsensitiveContains(search) || node.account.note.localizedCaseInsensitiveContains(search))
        }
    }

}

struct AccountEditorView: View {
    @EnvironmentObject private var store: MobileLedgerStore
    @Environment(\.dismiss) private var dismiss
    private let isNew: Bool
    @State private var draft: MobileAccountDraft
    @State private var isSaving = false
    @State private var isActive = false
    @StateObject private var cards = PaymentIdentityDraft()
    @State private var cardSaveError = ""

    init(initialDraft: MobileAccountDraft) {
        isNew = initialDraft.id == nil
        var editable = initialDraft
        if initialDraft.id == nil { editable.name = "" }
        _draft = State(initialValue: editable)
    }

    private var groupName: String {
        if draft.isGroup { return "No Group" }
        if let parent = store.account(draft.parentID) { return parent.name }
        return draft.ledgerID.flatMap { id in store.accounts(for: id).first { $0.parentID == nil && $0.kind == draft.kind }?.name } ?? draft.kind.title
    }

    var body: some View {
        NavigationStack {
            FinanceForm(spacing: 36) {
                FinanceFormCard {
                    FinanceFormRow { TextField("Name", text: $draft.name) }
                    FinanceFormRow(last: true) { TextField("Description", text: $draft.note, axis: .vertical) }
                }
                FinanceFormCard {
                    FinanceFormRow {
                        NavigationLink {
                            AccountGroupPicker(draft: $draft)
                        } label: { FinanceFormLabel(title: "Group In", value: groupName) }
                        .buttonStyle(.plain)
                    }
                    FinanceFormRow(last: true) {
                        NavigationLink {
                            AccountCurrencyPicker(draft: $draft)
                        } label: { FinanceFormLabel(title: "Currency", value: draft.commodityID.flatMap { store.commodity($0)?.name } ?? "") }
                        .buttonStyle(.plain)
                    }
                }
                if [.asset, .liability, .equity].contains(draft.kind), let id = draft.id, let ledgerID = draft.ledgerID ?? store.selectedLedgerID {
                    FinanceFormCard { FinanceFormRow(last: true) { PaymentIdentityEditor(accountID: id, ledgerID: ledgerID, draft: cards) } }
                }
                FinanceFormCard {
                    ForEach(AppColors.names, id: \.self) { name in
                        FinanceFormRow(last: name == AppColors.names.last, separatorLeading: 58) {
                            Button { draft.colorName = name } label: {
                                HStack(spacing: 16) {
                                    Circle().fill(AppColors.color(name)).frame(width: 22, height: 22)
                                    Text(AppColors.displayName(name)).foregroundColor(Color(uiColor: .label))
                                    Spacer()
                                    if draft.colorName == name { Image(systemName: "checkmark").fontWeight(.semibold).foregroundColor(.blue) }
                                }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                            }.buttonStyle(.plain)
                        }
                    }
                }
            }
            .navigationTitle(isNew ? "New Account" : "Edit Account")
            .navigationBarTitleDisplayMode(.inline)
            .disabled(isSaving)
            .interactiveDismissDisabled(isSaving)
            .onAppear { isActive = true }
            .onDisappear { isActive = false }
            .journalEditorValidation()
            .alert("Unable to Save Cards", isPresented: Binding(
                get: { !cardSaveError.isEmpty },
                set: { if !$0 { cardSaveError = "" } }
            )) {
                Button("OK", role: .cancel) { cardSaveError = "" }
            } message: { Text(cardSaveError) }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        dismiss()
                    }.disabled(isSaving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        guard !isSaving else { return }
                        isSaving = true
                        guard let savedID = store.saveAccount(draft) else { isSaving = false; return }
                        draft.id = savedID
                        Task {
                            defer { isSaving = false }
                            do { try await store.flushLocalChangesAsync() }
                            catch { return /* Keep this draft for retry; the store presents persistence errors. */ }
                            do {
                                if [.asset, .liability, .equity].contains(draft.kind),
                                   let ledgerID = draft.ledgerID ?? store.selectedLedgerID {
                                    try await cards.save(accountID: savedID, ledgerID: ledgerID, store: .shared)
                                }
                                if isActive { dismiss() }
                            } catch { cardSaveError = error.localizedDescription }
                        }
                    } label: { EditorSaveLabel(isSaving: isSaving) }
                    .disabled(isSaving || draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }

        }
    }
}

struct CurrencyEditorView: View {
    @EnvironmentObject private var store: MobileLedgerStore
    @Environment(\.dismiss) private var dismiss
    private let isNew: Bool
    @State private var draft: CurrencyDraft
    @State private var isSaving = false
    @State private var isActive = false

    init(initialDraft: CurrencyDraft) {
        isNew = initialDraft.id == nil
        _draft = State(initialValue: initialDraft)
    }

    var body: some View {
        NavigationStack {
            FinanceForm {
                FinanceFormCard {
                    FinanceFormRow {
                        NavigationLink {
                            CurrencyCatalogPicker(selectedName: Binding(get: { draft.name }, set: { draft.name = $0; draft.syncFromCatalogName() }))
                        } label: { FinanceFormLabel(title: "Currency", value: draft.name) }
                        .buttonStyle(.plain)
                    }
                    FinanceFormRow { TextField("Symbol", text: $draft.symbol).textInputAutocapitalization(.characters) }
                    FinanceFormRow(last: true) { TextField("Name", text: $draft.name) }
                }
            }
            .navigationTitle(isNew ? "New Currency" : "Edit Currency")
            .navigationBarTitleDisplayMode(.inline)
            .disabled(isSaving)
            .interactiveDismissDisabled(isSaving)
            .onAppear { isActive = true }
            .onDisappear { isActive = false }
            .journalEditorValidation()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        dismiss()
                    }.disabled(isSaving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        guard !isSaving else { return }
                        isSaving = true
                        guard let savedID = store.saveCurrency(draft) else { isSaving = false; return }
                        draft.id = savedID
                        Task {
                            defer { isSaving = false }
                            do { try await store.flushLocalChangesAsync(); if isActive { dismiss() } }
                            catch { /* The store retains and orders persistence errors. Keep this draft for retry. */ }
                        }
                    } label: { EditorSaveLabel(isSaving: isSaving) }.disabled(isSaving || draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || draft.symbol.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }
}

enum JournalEditorMode {
    case create
    case rename(Ledger)
}

struct JournalEditorView: View {
    @EnvironmentObject private var store: MobileLedgerStore
    @Environment(\.dismiss) private var dismiss
    var mode: JournalEditorMode
    @State private var name: String
    @State private var currencyName = "US Dollar"
    @State private var template = "Personal"
    @State private var createdLedgerID: UUID?
    @State private var isSaving = false
    @State private var isActive = false

    init(mode: JournalEditorMode) {
        self.mode = mode
        switch mode {
        case .create:
            _name = State(initialValue: "")
        case .rename(let ledger):
            _name = State(initialValue: ledger.name)
        }
    }

    var body: some View {
        NavigationStack {
            FinanceForm(spacing: 0, topInset: 4) {
                FinanceFormCard {
                    FinanceFormRow(last: true) { TextField("Name", text: $name) }
                }
                .padding(.bottom, 40)
                if case .create = mode {
                    FinanceFormCard {
                        FinanceFormRow(last: true) {
                            NavigationLink {
                                CurrencyCatalogPicker(selectedName: $currencyName)
                            } label: { FinanceFormLabel(title: "Currency", value: currencyName) }
                            .buttonStyle(.plain)
                            .disabled(createdLedgerID != nil)
                        }
                    }
                    .padding(.bottom, 36)
                    VStack(alignment: .leading, spacing: 8) {
                        Text("TEMPLATES").font(.footnote).foregroundStyle(.secondary).padding(.leading, 16)
                        FinanceFormCard {
                            ForEach(["Personal", "Business"], id: \.self) { option in
                                FinanceFormRow(last: option == "Business") {
                                    Button { template = option } label: {
                                        HStack {
                                            Text(option).foregroundStyle(.primary)
                                            Spacer()
                                            if template == option { Image(systemName: "checkmark").fontWeight(.semibold).foregroundStyle(.tint) }
                                        }.contentShape(Rectangle())
                                    }.buttonStyle(.plain).disabled(createdLedgerID != nil)
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.large)
            .disabled(isSaving)
            .interactiveDismissDisabled(isSaving)
            .onAppear { isActive = true }
            .onDisappear { isActive = false }
            .journalEditorValidation()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        dismiss()
                    }.disabled(isSaving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        guard !isSaving else { return }
                        isSaving = true
                        switch mode {
                        case .create:
                            if let createdLedgerID {
                                store.renameJournal(createdLedgerID, name: name)
                            } else {
                                guard let savedID = store.addJournal(name: name, currencyName: currencyName, template: template) else { isSaving = false; return }
                                createdLedgerID = savedID
                            }
                        case .rename(let ledger):
                            store.renameJournal(ledger.id, name: name)
                        }
                        guard store.validationError == nil else { isSaving = false; return }
                        Task {
                            defer { isSaving = false }
                            do { try await store.flushLocalChangesAsync(); if isActive { dismiss() } }
                            catch { /* The store retains and orders persistence errors. Keep this draft for retry. */ }
                        }
                    } label: { EditorSaveLabel(isSaving: isSaving) }
                    .disabled(isSaving || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }

    private var title: String {
        switch mode {
        case .create: "New Journal"
        case .rename: "Rename Journal"
        }
    }
}

struct TemplateEditorView: View {
    @EnvironmentObject private var store: MobileLedgerStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dismiss) private var dismiss
    private let isNew: Bool
    @State private var draft: TransactionTemplateDraft
    @State private var showingDeleteConfirmation = false
    @State private var isSaving = false
    @State private var isActive = false
    private enum Field: Hashable { case name, note, payee }
    @FocusState private var focusedField: Field?

    init(initialDraft: TransactionTemplateDraft) {
        isNew = initialDraft.id == nil
        var editable = initialDraft
        if initialDraft.id == nil { editable.name = "" }
        _draft = State(initialValue: editable)
    }

    var body: some View {
        NavigationStack {
            FinanceForm {
                FinanceFormCard {
                    FinanceFormRow(last: true) { TextField("Name", text: $draft.name).focused($focusedField, equals: .name) }
                }
                VStack(alignment: .leading, spacing: 8) {
                    Text("POSTINGS").font(.footnote).foregroundStyle(.secondary).padding(.leading, 16)
                    FinanceFormCard {
                        ForEach($draft.postings) { $posting in
                            FinanceFormRow(last: posting.id == draft.postings.last?.id) {
                                HStack {
                                    NavigationLink {
                                        AccountPickerScreen(ledgerID: draft.ledgerID, selected: $posting.accountID)
                                    } label: { FinanceFormLabel(title: "Account", value: store.account(posting.accountID)?.name ?? "Choose Account") }
                                    .buttonStyle(.plain)
                                    if draft.postings.count > 2 {
                                        Button("Remove Posting", systemImage: "minus.circle", role: .destructive) {
                                            withAnimation(FinanceMotion.disclosure(reduceMotion: reduceMotion)) {
                                                draft.postings.removeAll { $0.id == posting.id }
                                            }
                                        }.labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.red)
                                    }
                                }
                            }
                            .transition(.opacity)
                        }
                    }
                    Button {
                        withAnimation(FinanceMotion.disclosure(reduceMotion: reduceMotion)) {
                            draft.postings.append(PostingTemplateDraft(accountID: store.leafAccountNodes(ledgerID: draft.ledgerID).first?.id))
                        }
                    } label: {
                        Image(systemName: "plus.circle.fill").font(.system(size: 22)).foregroundStyle(.green)
                    }
                    .buttonStyle(.plain).accessibilityLabel("Posting").padding(.leading, 8)
                }
                FinanceFormCard {
                    FinanceFormRow { TextField("Payee", text: $draft.payee).focused($focusedField, equals: .payee) }
                    FinanceFormRow { TextField("Note", text: $draft.note, axis: .vertical).focused($focusedField, equals: .note) }
                    FinanceFormRow { Toggle("Cleared", isOn: $draft.cleared) }
                    FinanceFormRow(last: true) { Toggle("Scan Invoice", isOn: $draft.scanInvoice) }
                }
                if draft.id != nil {
                    FinanceFormCard {
                        FinanceFormRow(last: true) {
                            Button("Delete", role: .destructive) { showingDeleteConfirmation = true }
                                .foregroundStyle(.red).accessibilityLabel("Delete Template")
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
            }
            .confirmationDialog("Delete this template permanently?", isPresented: $showingDeleteConfirmation, titleVisibility: .visible) {
                Button("Delete Template", role: .destructive) {
                    guard !isSaving, let id = draft.id else { return }
                    isSaving = true
                    store.deleteTransactionTemplate(id)
                    guard store.validationError == nil else { isSaving = false; return }
                    Task {
                        defer { isSaving = false }
                        do { try await store.flushLocalChangesAsync(); if isActive { dismiss() } }
                        catch { /* The store retains and orders persistence errors. Keep this draft for retry. */ }
                    }
                }
                Button("Cancel", role: .cancel) {}
            }
            .navigationTitle(isNew ? "New Template" : "Edit Template")
            .navigationBarTitleDisplayMode(.inline)
            .disabled(isSaving)
            .interactiveDismissDisabled(isSaving)
            .onAppear { isActive = true }
            .onDisappear { isActive = false }
            .journalEditorValidation()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        dismiss()
                    }.disabled(isSaving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        guard !isSaving else { return }
                        isSaving = true
                        guard let savedID = store.saveTransactionTemplate(draft) else { isSaving = false; return }
                        draft.id = savedID
                        Task {
                            defer { isSaving = false }
                            do { try await store.flushLocalChangesAsync(); if isActive { dismiss() } }
                            catch { /* The store retains and orders persistence errors. Keep this draft for retry. */ }
                        }
                    } label: { EditorSaveLabel(isSaving: isSaving) }.disabled(isSaving || draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .modifier(FinanceKeyboardAccessory(isPresented: isActive && focusedField != nil) { keyboardToolbar })
        }
    }

    private var historicalSuggestionField: HistoricalTextSuggestionField? {
        switch focusedField {
        case .note: .note
        case .payee: .payee
        default: nil
        }
    }

    @ViewBuilder private var keyboardToolbar: some View {
        if let field = historicalSuggestionField, let ledgerID = draft.ledgerID {
            let query = field == .note ? draft.note : draft.payee
            HistoricalTextSuggestionToolbar(cache: store.historicalTextSuggestions, data: store.data,
                ledgerID: ledgerID, accountID: draft.postings.first(where: {
                    guard let account = store.account($0.accountID) else { return false }
                    return account.kind == .asset || account.kind == .liability
                })?.accountID, field: field, query: query,
                select: { text in
                    guard !isSaving, historicalSuggestionField == field,
                          (field == .note ? draft.note : draft.payee) == query else { return }
                    if field == .note { draft.note = text }
                    else { draft.payee = text }
                }, done: { focusedField = nil })
        } else {
            AmountKeyboardToolbar(amount: nil, insertOperator: { _ in }, done: { focusedField = nil })
        }
    }
}


/// Preserve the toolbar item's dimensions while a durable save is pending.
private struct EditorSaveLabel: View {
    let isSaving: Bool
    var body: some View {
        ZStack {
            Text("Save").opacity(isSaving ? 0 : 1)
            if isSaving { ProgressView().controlSize(.small) }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Save")
        .accessibilityValue(isSaving ? "Saving" : "")
    }
}

private struct JournalEditorValidation: ViewModifier {
    @EnvironmentObject private var store: MobileLedgerStore
    func body(content: Content) -> some View {
        content.alert("Couldn’t Save", isPresented: Binding(get: { store.validationError != nil }, set: { if !$0 { store.validationError = nil } })) {
            Button("OK") { store.validationError = nil }
        } message: { Text(store.validationError?.message ?? "") }
    }
}

private extension View {
    func journalEditorValidation() -> some View { modifier(JournalEditorValidation()) }
}

private struct AccountPickerChoice: View {
    @EnvironmentObject private var store: MobileLedgerStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dismissSearch) private var dismissSearch
    let node: MobileAccountNode
    @Binding var selected: UUID?
    var onSelection: ((UUID) -> Void)? = nil
    var body: some View {
        Button {
            dismissSearch()
            if let onSelection {
                onSelection(node.id)
            } else {
                selected = node.id
                dismiss()
            }
        } label: {
            AccountSelectionLabel(account: node.account, depth: max(node.depth - 1, 0), currency: currencySymbol, selected: selected == node.id)
        }.buttonStyle(.plain)
    }

    private var currencySymbol: String {
        node.account.commodityID.flatMap { store.commodity($0)?.symbol } ?? store.commodities(for: node.account.ledgerID).first?.symbol ?? ""
    }
}
