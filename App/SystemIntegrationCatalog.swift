import Foundation

enum SystemIntegrationStorage {
    static var directory: URL {
        #if DEBUG
        if CommandLine.arguments.contains("--demo") {
            return URL.applicationSupportDirectory.appending(path: "FinancesSystemIntegrationDemo", directoryHint: .isDirectory)
        }
        #endif
        return URL.applicationSupportDirectory.appending(path: "FinancesSystemIntegration", directoryHint: .isDirectory)
    }
}

/// Values a Shortcut supplies for a new transaction. They only fill in an
/// editable draft; nothing is stored until the user saves it.
struct TransactionPrefill: Equatable, Sendable {
    var date = Date()
    var amount: Decimal?
    var currencyCode = ""
    var payee = ""
    var note = ""
    var journalID: UUID?

    func validated() throws -> Self {
        guard amount.map({ !$0.isNaN && $0 > 0 }) ?? true else {
            throw ValidationError(message: "Enter a positive amount.")
        }
        var result = self
        result.currencyCode = currencyCode.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard amount == nil || !result.currencyCode.isEmpty else {
            throw ValidationError(message: "An amount needs its currency code.")
        }
        guard result.currencyCode.isEmpty || (result.currencyCode.count >= 3 && result.currencyCode.count <= 8
            && result.currencyCode.allSatisfy({ $0.isASCII && $0.isLetter })) else {
            throw ValidationError(message: "Use a currency code such as USD or EUR.")
        }
        guard payee.count <= 1_000, note.count <= 10_000 else {
            throw ValidationError(message: "The payee or notes are too long.")
        }
        result.payee = payee.trimmingCharacters(in: .whitespacesAndNewlines)
        return result
    }
}

struct SystemIntegrationCatalog: Codable, Equatable, Sendable {
    struct Journal: Codable, Equatable, Sendable, Identifiable { var id: UUID; var name: String }
    struct Template: Codable, Equatable, Sendable, Identifiable { var id: UUID; var journalID: UUID; var name: String; var journalName: String }
    var journals: [Journal] = []
    var templates: [Template] = []
}

actor SystemIntegrationCatalogRepository {
    static let shared = SystemIntegrationCatalogRepository(url: SystemIntegrationStorage.directory.appendingPathComponent("Catalog.json"))
    let url: URL
    init(url: URL) { self.url = url }
    func save(_ catalog: SystemIntegrationCatalog) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(catalog).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
    func load() throws -> SystemIntegrationCatalog {
        guard FileManager.default.fileExists(atPath: url.path) else { return .init() }
        return try JSONDecoder().decode(SystemIntegrationCatalog.self, from: Data(contentsOf: url))
    }
}
