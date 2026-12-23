import AppIntents
import Foundation

struct JournalIntentEntity: AppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Journal"
    static let defaultQuery = JournalIntentQuery()
    var id: UUID
    var name: String
    var displayRepresentation: DisplayRepresentation { .init(title: "\(name)") }
}

struct JournalIntentQuery: EntityStringQuery {
    func entities(for identifiers: [UUID]) async throws -> [JournalIntentEntity] {
        try await suggestedEntities().filter { identifiers.contains($0.id) }
    }
    func suggestedEntities() async throws -> [JournalIntentEntity] {
        try await SystemIntegrationCatalogRepository.shared.load().journals.map { .init(id: $0.id, name: $0.name) }
    }
    func entities(matching string: String) async throws -> [JournalIntentEntity] {
        try await suggestedEntities().filter { $0.name.localizedStandardContains(string) }
    }
}

struct TemplateIntentEntity: AppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Transaction Template"
    static let defaultQuery = TemplateIntentQuery()
    var id: UUID
    var name: String
    var journalName: String
    var displayRepresentation: DisplayRepresentation { .init(title: "\(name)", subtitle: "\(journalName)") }
}

struct TemplateIntentQuery: EntityStringQuery {
    func entities(for identifiers: [UUID]) async throws -> [TemplateIntentEntity] {
        try await suggestedEntities().filter { identifiers.contains($0.id) }
    }
    func suggestedEntities() async throws -> [TemplateIntentEntity] {
        try await SystemIntegrationCatalogRepository.shared.load().templates.map { .init(id: $0.id, name: $0.name, journalName: $0.journalName) }
    }
    func entities(matching string: String) async throws -> [TemplateIntentEntity] {
        try await suggestedEntities().filter { $0.name.localizedStandardContains(string) || $0.journalName.localizedStandardContains(string) }
    }
}

struct NewFinancesTransactionIntent: AppIntent {
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresLocalDeviceAuthentication
    static let title: LocalizedStringResource = "New Transaction"
    static let description = IntentDescription("Open an editable transaction draft. Nothing is recorded until you save.")
    static let openAppWhenRun = true
    @Parameter(title: "Journal") var journal: JournalIntentEntity?
    @Parameter(title: "Amount") var amount: IntentCurrencyAmount?
    @Parameter(title: "Payee") var payee: String?
    @Parameter(title: "Notes") var notes: String?
    static var parameterSummary: some ParameterSummary {
        Summary("Draft a transaction in \(\.$journal)") { \.$amount; \.$payee; \.$notes }
    }
    func perform() async throws -> some IntentResult {
        let prefill = try TransactionPrefill(amount: amount?.amount, currencyCode: amount?.currencyCode ?? "",
            payee: payee ?? "", note: notes ?? "", journalID: journal?.id).validated()
        await SystemEntryRouter.shared.openNewTransaction(prefill)
        return .result()
    }
}

struct UseFinancesTemplateIntent: AppIntent {
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresLocalDeviceAuthentication
    static let title: LocalizedStringResource = "Use Transaction Template"
    static let description = IntentDescription("Open a new transaction using one of your included templates.")
    static let openAppWhenRun = true
    @Parameter(title: "Template") var template: TemplateIntentEntity
    static var parameterSummary: some ParameterSummary { Summary("Create a transaction using \(\.$template)") }
    func perform() async throws -> some IntentResult {
        await SystemEntryRouter.shared.openTemplate(template.id)
        return .result()
    }
}

struct FinancesAppShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: NewFinancesTransactionIntent(), phrases: ["Log an expense in \(.applicationName)", "New transaction in \(.applicationName)"], shortTitle: "New Transaction", systemImageName: "square.and.pencil")
        AppShortcut(intent: UseFinancesTemplateIntent(), phrases: ["Use a template in \(.applicationName)"], shortTitle: "Use Template", systemImageName: "doc.badge.plus")
        AppShortcut(intent: NewReceiptTransactionIntent(), phrases: ["New receipt in \(.applicationName)"], shortTitle: "Receipt Transaction", systemImageName: "doc.viewfinder")
    }
}
