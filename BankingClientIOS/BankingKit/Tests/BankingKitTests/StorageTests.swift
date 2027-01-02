import BankingAPI
import BankingAPITestSupport
import Foundation
import SwiftData
import Synchronization
import Testing

@testable import BankingKit

@MainActor
struct StorageTests {
    private let anna = Account(
        id: accountID, owner: "Anna", currency: "USD", createdAt: .distantPast)
    private let ben = Account(
        id: UUID(), owner: "Ben", currency: "EUR", createdAt: .distantPast)

    private func metadata(_ id: Int, _ category: String, _ note: String = "") -> TransactionMetadata {
        TransactionMetadata(
            transactionId: id, accountId: accountID, category: category, note: note, updateDate: .distantPast)
    }

    private func withDirectory(_ work: (URL) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "BankingStorage-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        try work(directory)
    }

    @Test func survivesARestart() throws {
        try withDirectory { directory in
            var transfer = try transaction(id: 2, amount: -100)
            transfer.kind = .transferOut
            transfer.transferId = UUID()
            transfer.counterpartyId = ben.id
            let deposit = try transaction(id: 1)
            let gift = metadata(2, "Gift", "For Ben")

            let storage = BankingStorage(container: BankingStorage.container(directory: directory))
            // The dates are equal, so only the saved position keeps the order.
            storage.replaceAccounts(with: [ben, anna])
            try storage.save([deposit, transfer])
            storage.save([gift], of: accountID)

            let reopened = BankingStorage(container: BankingStorage.container(directory: directory))
            #expect(reopened.accounts() == [ben, anna])
            #expect(reopened.transactions(of: anna) == [transfer, deposit])
            #expect(reopened.transactions(of: ben).isEmpty)
            #expect(reopened.metadata(of: accountID) == [2: gift])
            #expect(reopened.metadata(of: ben.id).isEmpty)
            #expect(try directory.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
        }
    }

    /// Categories and notes used to be saved in the transactions, and every account had a balance.
    @Test func fileOfThePreviousVersionIsKept() throws {
        try withDirectory { directory in
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            do {
                let container = try ModelContainer(
                    for: PreviousVersion.StoredAccount.self, PreviousVersion.StoredTransaction.self,
                    configurations: ModelConfiguration(
                        url: directory.appending(path: "bank.store"), cloudKitDatabase: .none))
                let context = ModelContext(container)
                context.insert(PreviousVersion.StoredAccount(anna, balanceMinor: 5))
                context.insert(PreviousVersion.StoredTransaction(id: 1, accountID: accountID))
                try context.save()
            }
            let storage = BankingStorage(container: BankingStorage.container(directory: directory))
            #expect(storage.accounts() == [anna])
            #expect(storage.balances() == [accountID: Amount(amountMinor: 5, currency: "USD")])
            #expect(storage.transactions(of: anna).map(\.id) == [1])
            storage.save([metadata(1, "Food")], of: accountID)
            #expect(storage.metadata(of: accountID) == [1: metadata(1, "Food")])
        }
    }

    @Test func damagedFileIsReplaced() throws {
        try withDirectory { directory in
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data(repeating: 7, count: 10_000).write(to: directory.appending(path: "bank.store"))
            BankingStorage(container: BankingStorage.container(directory: directory)).replaceAccounts(with: [anna])
            let reopened = BankingStorage(container: BankingStorage.container(directory: directory))
            #expect(reopened.accounts() == [anna])
        }
    }

    @Test func serverAnswersReplaceWhatIsSaved() throws {
        let storage = memoryStorage()
        storage.replaceAccounts(with: [anna, ben])
        try storage.save([try transaction(id: 1), try transaction(id: 2)])

        try storage.replaceTransactions(of: accountID, with: [try transaction(id: 3), try transaction(id: 2)])
        #expect(storage.transactions(of: anna).map(\.id) == [3, 2])

        storage.save([metadata(2, "Food"), metadata(3, "Gift")], of: accountID)
        storage.save([metadata(2, "Travel", "Train")], of: accountID)
        #expect(storage.metadata(of: accountID) == [2: metadata(2, "Travel", "Train"), 3: metadata(3, "Gift")])

        #expect(storage.balances().isEmpty)
        let balance = Amount(amountMinor: 99, currency: "USD")
        storage.save([AccountBalance(accountId: accountID, amount: balance, updateDate: .distantPast)])
        // Accounts come without balances, so the saved ones stay.
        storage.replaceAccounts(with: [anna, ben])
        #expect(storage.balances() == [accountID: balance])
        storage.replaceAccounts(with: [ben])
        #expect(storage.balances().isEmpty)
        #expect(storage.accounts() == [ben])
        #expect(storage.transactions(of: anna).isEmpty)
        #expect(storage.metadata(of: accountID).isEmpty)
    }

    @Test func nothingComesBackAfterErasing() throws {
        let container = BankingStorage.inMemoryContainer()
        let old = BankingStorage(container: container)
        old.replaceAccounts(with: [anna])
        try old.save([try transaction(id: 1)])
        old.save([metadata(1, "Food")], of: accountID)
        old.erase()
        // An answer that was still on its way at sign-out.
        old.replaceAccounts(with: [anna])
        try old.save([try transaction(id: 1)])
        old.save([metadata(1, "Food")], of: accountID)

        let next = BankingStorage(container: container)
        #expect(next.accounts().isEmpty)
        #expect(next.transactions(of: anna).isEmpty)
        #expect(next.metadata(of: accountID).isEmpty)
    }

    @Test func erasingLeavesNothingInTheFiles() throws {
        try withDirectory { directory throws in
            func filesContainNote() throws -> Bool {
                try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
                    .contains { try Data(contentsOf: $0).range(of: Data("Secret note".utf8)) != nil }
            }
            let container = BankingStorage.container(directory: directory)
            let storage = BankingStorage(container: container)
            storage.replaceAccounts(with: [anna])
            storage.save((1...200).map { metadata($0, "", "Secret note \($0)") }, of: accountID)
            #expect(try filesContainNote())
            storage.erase()
            #expect(try !filesContainNote())

            // The next user signs in without restarting the app.
            let next = BankingStorage(container: container)
            next.replaceAccounts(with: [ben])
            #expect(next.accounts() == [ben])
            #expect(BankingStorage(container: BankingStorage.container(directory: directory)).accounts() == [ben])
        }
    }

    @Test func transactionsThatCannotBeSavedAreReported() throws {
        try withDirectory { directory in
            let writable = BankingStorage(container: BankingStorage.container(directory: directory))
            writable.replaceAccounts(with: [anna])
            try writable.save([try transaction(id: 1)])

            let container = try ModelContainer(
                for: StoredAccount.self, StoredTransaction.self, StoredMetadata.self,
                configurations: ModelConfiguration(
                    url: directory.appending(path: "bank.store"), allowsSave: false, cloudKitDatabase: .none))
            let storage = BankingStorage(container: container)
            #expect(throws: StorageError.self) { try storage.save([try transaction(id: 2)]) }
            #expect(storage.transactions(of: anna).map(\.id) == [1])
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func savedDataIsShownOffline() async throws {
        let isOffline = Mutex(false)
        let account = """
            {"id":"\(accountID)","owner":"Anna","currency":"USD","createdAt":"2026-01-01T00:00:00Z"}
            """
        let server = FakeServer { request in
            if isOffline.withLock({ $0 }) { throw URLError(.notConnectedToInternet) }
            let path = request.path ?? ""
            if path == "/api/login" { return (200, tokensJSON("t")) }
            if path == "/api/accounts" { return (200, "[\(account)]") }
            if path == "/api/accounts/balances" { return (200, "[\(balanceJSON(100))]") }
            if path.hasSuffix("/metadata") { return (200, "[]") }
            if path.hasSuffix("/events") {
                return (200, """
                    id: 2
                    event: transaction
                    data: \(transactionJSON(id: 2, amount: 50).replacing("\n", with: ""))

                    id: 2
                    event: balance
                    data: \(balanceJSON(150))


                    """)
            }
            return (200, "[\(transactionJSON(id: 1))]")
        }
        let service = server.service()
        try await service.signIn(email: "a@b.c", password: "password")
        let storage = memoryStorage()

        let accounts = AccountsModel(service: service, storage: storage)
        await accounts.load()
        #expect(accounts.balances[accountID]?.amountMinor == 100)
        let model = AccountModel(account: try #require(accounts.accounts?.first), service: service, storage: storage)
        let following = Task { await model.follow(retryDelay: .milliseconds(20)) }
        while model.balance?.amountMinor != 150 { try await Task.sleep(for: .milliseconds(5)) }
        following.cancel()
        await following.value

        isOffline.withLock { $0 = true }
        let offlineAccounts = AccountsModel(service: service, storage: storage)
        await offlineAccounts.load()
        #expect(offlineAccounts.balances.mapValues(\.amountMinor) == [accountID: 150])
        #expect(offlineAccounts.problem != nil)

        let offline = AccountModel(
            account: try #require(offlineAccounts.accounts?.first), service: service, storage: storage)
        let retrying = Task { await offline.follow(retryDelay: .milliseconds(20)) }
        defer { retrying.cancel() }
        while offline.problem == nil { try await Task.sleep(for: .milliseconds(5)) }
        #expect(offline.transactions.map(\.id) == [2, 1])
        #expect(!offline.hasLoaded)
        #expect(!offline.isLive)
    }
}

private enum PreviousVersion {
    @Model
    final class StoredAccount {
        #Unique<StoredAccount>([\.id])
        var id: UUID
        var owner: String
        var currency: String
        var balanceMinor: Int64
        var createdAt: Date
        var position: Int

        init(_ account: Account, balanceMinor: Int64) {
            id = account.id
            owner = account.owner
            currency = account.currency
            self.balanceMinor = balanceMinor
            createdAt = account.createdAt
            position = 0
        }
    }

    @Model
    final class StoredTransaction {
        #Unique<StoredTransaction>([\.id])
        #Index<StoredTransaction>([\.accountID, \.id])
        var id: Int
        var accountID: UUID
        var kind = "deposit"
        var amountMinor: Int64 = 100
        var balanceAfterMinor: Int64 = 100
        var transferID: UUID?
        var counterpartyID: UUID?
        var createdAt = Date.distantPast
        var category: String? = "Food"
        var note: String? = "Lunch"

        init(id: Int, accountID: UUID) {
            self.id = id
            self.accountID = accountID
        }
    }
}
