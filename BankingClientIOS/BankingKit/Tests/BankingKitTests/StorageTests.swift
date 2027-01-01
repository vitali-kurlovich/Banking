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
        id: accountID, owner: "Anna", balance: .init(balanceMinor: 5, currency: "USD"), createdAt: .distantPast)
    private let ben = Account(
        id: UUID(), owner: "Ben", balance: .init(balanceMinor: 7, currency: "EUR"), createdAt: .distantPast)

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
            transfer.category = "Gift"
            transfer.note = "For Ben"
            let deposit = try transaction(id: 1)

            let storage = BankingStorage(container: BankingStorage.container(directory: directory))
            // The dates are equal, so only the saved position keeps the order.
            storage.replaceAccounts(with: [ben, anna])
            storage.save([deposit, transfer])

            let reopened = BankingStorage(container: BankingStorage.container(directory: directory))
            #expect(reopened.accounts() == [ben, anna])
            #expect(reopened.transactions(of: accountID) == [transfer, deposit])
            #expect(reopened.transactions(of: ben.id).isEmpty)
            #expect(try directory.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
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
        storage.save([try transaction(id: 1), try transaction(id: 2)])

        var second = try transaction(id: 2)
        second.category = "Food"
        storage.replaceTransactions(of: accountID, with: [try transaction(id: 3), second])
        #expect(storage.transactions(of: accountID).map(\.id) == [3, 2])
        #expect(storage.transactions(of: accountID).map(\.category) == [nil, "Food"])

        storage.setBalance(99, of: accountID)
        #expect(storage.accounts().map(\.balance.balanceMinor) == [99, 7])
        storage.replaceAccounts(with: [ben])
        #expect(storage.accounts() == [ben])
        #expect(storage.transactions(of: accountID).isEmpty)
    }

    @Test func nothingComesBackAfterErasing() throws {
        let container = BankingStorage.inMemoryContainer()
        let old = BankingStorage(container: container)
        old.replaceAccounts(with: [anna])
        old.save([try transaction(id: 1)])
        old.erase()
        // An answer that was still on its way at sign-out.
        old.replaceAccounts(with: [anna])
        old.save([try transaction(id: 1)])

        let next = BankingStorage(container: container)
        #expect(next.accounts().isEmpty)
        #expect(next.transactions(of: accountID).isEmpty)
    }

    @Test func erasingLeavesNothingInTheFiles() throws {
        try withDirectory { directory in
            func filesContainNote() throws -> Bool {
                try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
                    .contains { try Data(contentsOf: $0).range(of: Data("Secret note".utf8)) != nil }
            }
            let container = BankingStorage.container(directory: directory)
            let storage = BankingStorage(container: container)
            storage.replaceAccounts(with: [anna])
            storage.save(try (1...200).map {
                var transaction = try transaction(id: $0)
                transaction.note = "Secret note \($0)"
                return transaction
            })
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

    @Test(.timeLimit(.minutes(1)))
    func savedDataIsShownOffline() async throws {
        let isOffline = Mutex(false)
        let account = """
            {"id":"\(accountID)","owner":"Anna","balance":{"balanceMinor":100,"currency":"USD"},"createdAt":"2026-01-01T00:00:00Z"}
            """
        let server = FakeServer { request in
            if isOffline.withLock({ $0 }) { throw URLError(.notConnectedToInternet) }
            let path = request.path ?? ""
            if path == "/api/login" { return (200, tokensJSON("t")) }
            if path == "/api/accounts" { return (200, "[\(account)]") }
            if path.hasSuffix("/metadata") { return (200, "[]") }
            if path.hasSuffix("/events") {
                return (200, """
                    id: 2
                    event: transaction
                    data: \(transactionJSON(id: 2, amount: 50).replacing("\n", with: ""))

                    id: 2
                    event: balance
                    data: {"balanceMinor":150,"currency":"USD"}


                    """)
            }
            return (200, "[\(transactionJSON(id: 1))]")
        }
        let service = server.service()
        try await service.signIn(email: "a@b.c", password: "password")
        let storage = memoryStorage()

        let accounts = AccountsModel(service: service, storage: storage)
        await accounts.load()
        let model = AccountModel(account: try #require(accounts.accounts?.first), service: service, storage: storage)
        let following = Task { await model.follow(retryDelay: .milliseconds(20)) }
        while model.account.balance.balanceMinor != 150 { try await Task.sleep(for: .milliseconds(5)) }
        following.cancel()
        await following.value

        isOffline.withLock { $0 = true }
        let offlineAccounts = AccountsModel(service: service, storage: storage)
        await offlineAccounts.load()
        #expect(offlineAccounts.accounts?.map(\.balance.balanceMinor) == [150])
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
