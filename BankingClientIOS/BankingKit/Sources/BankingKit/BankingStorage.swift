import BankingAPI
import Foundation
import SQLite3
import SwiftData

@Model
final class StoredAccount {
    #Unique<StoredAccount>([\.id])
    var id: UUID
    var owner: String
    var currency: String
    /// Nil until it is known.
    var balanceMinor: Int64?
    var createdAt: Date
    /// The place in the server's list.
    var position: Int

    init(_ account: Account, position: Int) {
        id = account.id
        owner = account.owner
        currency = account.currency
        createdAt = account.createdAt
        self.position = position
    }

    var account: Account {
        Account(id: id, owner: owner, currency: currency, createdAt: createdAt)
    }

    var balance: Amount? {
        balanceMinor.map { Amount(amountMinor: $0, currency: currency) }
    }
}

@Model
final class StoredTransaction {
    #Unique<StoredTransaction>([\.id])
    #Index<StoredTransaction>([\.accountID, \.id])
    var id: Int
    var accountID: UUID
    var kind: String
    var amountMinor: Int64
    var balanceAfterMinor: Int64
    var transferID: UUID?
    var counterpartyID: UUID?
    var createdAt: Date

    init(_ transaction: Transaction) {
        id = transaction.id
        accountID = transaction.accountId
        kind = transaction.kind.rawValue
        amountMinor = transaction.amount.amountMinor
        balanceAfterMinor = transaction.balanceAfter.amountMinor
        transferID = transaction.transferId
        counterpartyID = transaction.counterpartyId
        createdAt = transaction.createdAt
    }

    /// Nil if the kind was saved by a version of the app that knew more kinds.
    func transaction(currency: String) -> Transaction? {
        guard let kind = Components.Schemas.TransactionKind(rawValue: kind) else { return nil }
        return Transaction(
            id: id, accountId: accountID, kind: kind, amount: .init(amountMinor: amountMinor, currency: currency),
            balanceAfter: .init(amountMinor: balanceAfterMinor, currency: currency),
            transferId: transferID, counterpartyId: counterpartyID, createdAt: createdAt)
    }
}

@Model
final class StoredMetadata {
    #Unique<StoredMetadata>([\.transactionID])
    #Index<StoredMetadata>([\.accountID])
    var transactionID: Int
    var accountID: UUID
    var category: String
    var note: String
    var updateDate: Date?

    init(_ metadata: TransactionMetadata) {
        transactionID = metadata.transactionId
        accountID = metadata.accountId
        category = metadata.category
        note = metadata.note
        updateDate = metadata.updateDate
    }

    var metadata: TransactionMetadata {
        TransactionMetadata(
            transactionId: transactionID, accountId: accountID, category: category, note: note, updateDate: updateDate)
    }
}

/// A copy of the signed-in user's accounts and history on this device. The app shows transactions only from here, and
/// accounts and metadata until the server answers.
///
/// The server is always right: whatever it sends replaces what is here. Losing the copy does no harm, so failures to
/// save are ignored, except for transactions, which could not be shown. Use a new instance for each sign-in, and
/// `erase()` it when the session ends.
@MainActor
public final class BankingStorage {
    private let context: ModelContext
    private var isErased = false

    public init(container: ModelContainer) {
        context = ModelContext(container)
        context.autosaveEnabled = false
    }

    /// Opens the file for one server, creating it if needed. Never fails: at worst, nothing is kept between launches.
    public static func container(serverURL: URL) -> ModelContainer {
        let name = String(serverURL.absoluteString.map { $0.isASCII && ($0.isLetter || $0.isNumber) ? $0 : "-" })
        return container(directory: .applicationSupportDirectory.appending(path: "Banking/\(name)"))
    }

    static func container(directory: URL) -> ModelContainer {
        if let container = try? open(directory) { return container }
        // Damaged, or from an incompatible version. The server has everything, so start again.
        try? FileManager.default.removeItem(at: directory)
        if let container = try? open(directory) { return container }
        return inMemoryContainer()
    }

    static func inMemoryContainer() -> ModelContainer {
        do {
            return try ModelContainer(
                for: StoredAccount.self, StoredTransaction.self, StoredMetadata.self,
                configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        } catch {
            fatalError("The storage models are invalid: \(error)")
        }
    }

    private static func open(_ directory: URL) throws -> ModelContainer {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // Like the session in the keychain, this stays on the device.
        var directory = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try directory.setResourceValues(values)
        return try ModelContainer(
            for: StoredAccount.self, StoredTransaction.self, StoredMetadata.self,
            configurations: ModelConfiguration(url: directory.appending(path: "bank.store"), cloudKitDatabase: .none))
    }

    // MARK: - Reading

    /// In the server's order. Empty if they were never loaded.
    func accounts() -> [Account] {
        fetch(FetchDescriptor<StoredAccount>(sortBy: [SortDescriptor(\.position)])).map(\.account)
    }

    /// By account id. Those that were never loaded are missing.
    func balances() -> [UUID: Amount] {
        Dictionary(uniqueKeysWithValues: fetch(FetchDescriptor<StoredAccount>()).compactMap { account in
            account.balance.map { (account.id, $0) }
        })
    }

    /// Newest first, without gaps.
    func transactions(of account: Account) -> [Transaction] {
        fetch(stored(of: account.id)).compactMap { $0.transaction(currency: account.currency) }
    }

    /// By transaction id. Can include transactions that are not saved.
    func metadata(of id: UUID) -> [Int: TransactionMetadata] {
        Dictionary(uniqueKeysWithValues: fetch(storedMetadata(of: id)).map { ($0.transactionID, $0.metadata) })
    }

    // MARK: - Writing

    /// Replaces the list of accounts but keeps their balances, and removes the history of those that are gone.
    func replaceAccounts(with accounts: [Account]) {
        change {
            var old = Dictionary(uniqueKeysWithValues: fetch(FetchDescriptor<StoredAccount>()).map { ($0.id, $0) })
            for (position, account) in accounts.enumerated() {
                if let stored = old.removeValue(forKey: account.id) {
                    stored.owner = account.owner
                    stored.currency = account.currency
                    stored.position = position
                } else {
                    context.insert(StoredAccount(account, position: position))
                }
            }
            for account in old.values {
                fetch(stored(of: account.id)).forEach(context.delete)
                fetch(storedMetadata(of: account.id)).forEach(context.delete)
                context.delete(account)
            }
        }
    }

    /// Skips accounts that are not saved.
    func save(_ balances: [AccountBalance]) {
        change {
            for balance in balances { storedAccount(balance.accountId)?.balanceMinor = balance.amount.amountMinor }
        }
    }

    /// Replaces an account's history with its newest page, because there could be a gap between it and older ones.
    func replaceTransactions(of id: UUID, with page: [Transaction]) throws {
        try changeOrThrow {
            let ids = Set(page.map(\.id))
            for old in fetch(stored(of: id)) where !ids.contains(old.id) { context.delete(old) }
            insert(page)
        }
    }

    /// Adds transactions next to those already saved.
    func save(_ transactions: [Transaction]) throws {
        try changeOrThrow { insert(transactions) }
    }

    /// Adds or replaces metadata of one account's transactions.
    func save(_ metadata: [TransactionMetadata], of id: UUID) {
        change {
            let old = Dictionary(uniqueKeysWithValues: fetch(storedMetadata(of: id)).map { ($0.transactionID, $0) })
            for metadata in metadata {
                if let stored = old[metadata.transactionId] {
                    stored.category = metadata.category
                    stored.note = metadata.note
                    stored.updateDate = metadata.updateDate
                } else {
                    context.insert(StoredMetadata(metadata))
                }
            }
        }
    }

    /// Removes everything. Later changes are ignored, so an answer that arrives late cannot bring the data back.
    public func erase() {
        change {
            fetch(FetchDescriptor<StoredMetadata>()).forEach(context.delete)
            fetch(FetchDescriptor<StoredTransaction>()).forEach(context.delete)
            fetch(FetchDescriptor<StoredAccount>()).forEach(context.delete)
        }
        isErased = true
        for configuration in context.container.configurations where !configuration.isStoredInMemoryOnly {
            Self.removeDeletedData(from: configuration.url)
        }
    }

    /// SQLite leaves deleted rows readable in the file and its log until the space is used again. SwiftData has no way
    /// to clear them, so this uses a second connection.
    private static func removeDeletedData(from url: URL) {
        var database: OpaquePointer?
        defer { sqlite3_close(database) }
        guard sqlite3_open_v2(url.path(percentEncoded: false), &database, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK
        else { return }
        sqlite3_busy_timeout(database, 500)
        sqlite3_exec(database, "VACUUM; PRAGMA wal_checkpoint(TRUNCATE)", nil, nil, nil)
    }

    /// Skips those already saved, because transactions never change.
    private func insert(_ transactions: [Transaction]) {
        let ids = transactions.map(\.id)
        let saved = Set(
            fetch(FetchDescriptor<StoredTransaction>(predicate: #Predicate { ids.contains($0.id) })).map(\.id))
        for transaction in transactions where !saved.contains(transaction.id) {
            context.insert(StoredTransaction(transaction))
        }
    }

    private func storedAccount(_ id: UUID) -> StoredAccount? {
        fetch(FetchDescriptor<StoredAccount>(predicate: #Predicate { $0.id == id })).first
    }

    private func stored(of id: UUID) -> FetchDescriptor<StoredTransaction> {
        FetchDescriptor(predicate: #Predicate { $0.accountID == id }, sortBy: [SortDescriptor(\.id, order: .reverse)])
    }

    private func storedMetadata(of id: UUID) -> FetchDescriptor<StoredMetadata> {
        FetchDescriptor(predicate: #Predicate { $0.accountID == id })
    }

    private func fetch<T: PersistentModel>(_ descriptor: FetchDescriptor<T>) -> [T] {
        isErased ? [] : (try? context.fetch(descriptor)) ?? []
    }

    private func change(_ work: () -> Void) {
        try? changeOrThrow(work)
    }

    private func changeOrThrow(_ work: () -> Void) throws {
        guard !isErased else { return }
        work()
        do {
            try context.save()
        } catch {
            context.rollback()
            throw StorageError()
        }
    }
}

struct StorageError: LocalizedError {
    var errorDescription: String? { "The history could not be saved on this device." }
}
