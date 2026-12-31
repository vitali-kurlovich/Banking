import FluentKit
import Foundation
import Hummingbird
import HummingbirdFluent
import HummingbirdTesting
import Logging
import SQLKit
import Testing

@testable import App

@Suite struct TransactionMetadataTests {
    private func withTransaction(_ body: (any Database, AccountTransaction) async throws -> Void) async throws {
        let fluent = await buildDatabase(.memory, logger: Logger(label: "test"))
        do {
            try await fluent.migrate()
            let user = User(email: "anna@example.com", passwordHash: "")
            try await user.create(on: fluent.db())
            let account = Account(owner: "Anna", currency: "USD", userID: try user.requireID())
            try await account.create(on: fluent.db())
            let transaction = AccountTransaction(
                accountID: try account.requireID(), kind: .deposit, amountMinor: 100, balanceAfterMinor: 100)
            try await transaction.create(on: fluent.db())
            try await body(fluent.db(), transaction)
        } catch {
            try await fluent.shutdown()
            throw error
        }
        try await fluent.shutdown()
    }

    private typealias Metadata = Components.Schemas.TransactionMetadata

    private func path(_ account: UUID, _ transaction: Int) -> String {
        "/api/accounts/\(account)/transactions/\(transaction)/metadata"
    }

    private func put(
        _ api: TransactionTests.API, _ path: String, category: String, note: String
    ) async throws -> TestResponse {
        let body = try JSONEncoder().encode(["category": category, "note": note])
        return try await api.client.execute(uri: path, method: .put, body: ByteBuffer(bytes: body))
    }

    @Test func isSetAndReplacedThroughTheAPI() async throws {
        try await testApplication().test(.router) { client in
            let api = TransactionTests.API(client: try await SignedInClient(client))
            let account = try await api.account(balance: 100)
            let id = try #require(try await api.history(account).first).id
            let path = path(account, id)
            #expect(try await api.get(path, as: Metadata.self) == Metadata(transactionId: id, accountId: account, category: "", note: ""))

            let response = try await put(api, path, category: " Food ", note: "Lunch\n")
            #expect(response.status == .ok)
            let saved = try api.decode(Metadata.self, response)
            #expect(saved.transactionId == id)
            #expect(saved.accountId == account)
            #expect(saved.category == "Food")
            #expect(saved.note == "Lunch")
            #expect(abs(try #require(saved.updateDate).timeIntervalSinceNow) < 60)
            #expect(try await api.get(path, as: Metadata.self) == saved)

            #expect(try await put(api, path, category: "Travel", note: "").status == .ok)
            let replaced = try await api.get(path, as: Metadata.self)
            #expect(replaced.category == "Travel")
            #expect(replaced.note == "")
        }
    }

    @Test func isIncludedInTransactions() async throws {
        try await testApplication().test(.router) { client in
            let api = TransactionTests.API(client: try await SignedInClient(client))
            let account = try await api.account(balance: 100)
            let key: HTTPFields = [.init("Idempotency-Key")!: "same"]
            func deposit() async throws -> Components.Schemas.Transaction {
                let response = try await api.client.execute(
                    uri: "/api/accounts/\(account)/deposits", method: .post, headers: key,
                    body: ByteBuffer(string: #"{"amountMinor":5}"#))
                return try api.decode(Components.Schemas.Transaction.self, response)
            }
            let id = try await deposit().id
            #expect(try await put(api, path(account, id), category: "Food", note: "").status == .ok)

            let history = try await api.history(account)
            #expect(history.map(\.category) == ["Food", nil])
            #expect(history.map(\.note) == [nil, nil])
            #expect(try await deposit().category == "Food")
        }
    }

    @Test func isListedByLastUpdate() async throws {
        try await testApplication().test(.router) { client in
            let api = TransactionTests.API(client: try await SignedInClient(client))
            let account = try await api.account(balance: 100)
            let other = try await api.account(balance: 100)
            let list = "/api/accounts/\(account)/metadata"
            #expect(try await api.get(list, as: [Metadata].self) == [])

            for _ in 1...2 { _ = try await api.deposit(5, to: account) }
            let ids = try await api.history(account).map(\.id)
            for (id, category) in [(ids[0], "Old"), (ids[1], "Food"), (ids[0], "")] {
                #expect(try await put(api, path(account, id), category: category, note: "").status == .ok)
            }
            let otherID = try #require(try await api.history(other).first).id
            #expect(try await put(api, path(other, otherID), category: "Other", note: "").status == .ok)

            // The last saved comes last, also when it was cleared. Those never set and other accounts' are left out.
            let all = try await api.get(list, as: [Metadata].self)
            #expect(all.map(\.transactionId) == [ids[1], ids[0]])
            #expect(all.map(\.category) == ["Food", ""])
            #expect(all.allSatisfy { $0.accountId == account })

            let latest = try #require(all.last?.updateDate)
            func since(_ date: Date) async throws -> [Metadata] {
                try await api.get("\(list)?lastUpdate=\(date.formatted(.iso8601))", as: [Metadata].self)
            }
            #expect(try await since(latest).last == all.last)
            #expect(try await since(latest.addingTimeInterval(-3600)) == all)
            #expect(try await since(latest.addingTimeInterval(3600)) == [])
            #expect(try await api.client.execute(uri: "\(list)?lastUpdate=never", method: .get).status == .badRequest)

            let eve = try await SignedInClient(client, email: "eve@example.com")
            #expect(try await eve.execute(uri: list, method: .get).status == .notFound)
        }
    }

    @Test func listStartsAtTheGivenTime() async throws {
        try await withTransaction { db, transaction in
            try await TransactionMetadata(for: transaction, category: "Food", note: "").save(replacingOn: db)
            let saved = Date(timeIntervalSince1970: 1_000_000.7)
            try await db.sql().raw("UPDATE transaction_metadata SET update_date = \(bind: saved)").run()
            func count(since seconds: Double) async throws -> Int {
                try await TransactionMetadata.list(
                    in: transaction.accountID, since: Date(timeIntervalSince1970: seconds), on: db
                ).count
            }
            // Clients see the time in whole seconds, so 1,000,000 has to include it.
            #expect(try await count(since: 1_000_000) == 1)
            #expect(try await count(since: 1_000_000.7) == 1)
            #expect(try await count(since: 1_000_001) == 0)
        }
    }

    @Test func lengthIsLimited() async throws {
        try await testApplication().test(.router) { client in
            let api = TransactionTests.API(client: try await SignedInClient(client))
            let account = try await api.account(balance: 100)
            let path = path(account, try #require(try await api.history(account).first).id)
            let longest = (String(repeating: "a", count: 50), String(repeating: "b", count: 500))
            #expect(try await put(api, path, category: longest.0, note: longest.1).status == .ok)
            #expect(try await put(api, path, category: longest.0 + "a", note: "").status == .badRequest)
            #expect(try await put(api, path, category: "", note: longest.1 + "b").status == .badRequest)
        }
    }

    @Test func isPrivateToTheTransactionsAccount() async throws {
        try await testApplication().test(.router) { client in
            let anna = TransactionTests.API(client: try await SignedInClient(client))
            let eve = TransactionTests.API(client: try await SignedInClient(client, email: "eve@example.com"))
            let annas = try await anna.account(balance: 100)
            let eves = try await eve.account()
            let id = try #require(try await anna.history(annas).first).id
            #expect(try await put(anna, path(annas, id), category: "Food", note: "Lunch").status == .ok)

            // Neither Anna's account nor her transaction under Eve's own account.
            for path in [path(annas, id), path(eves, id), path(eves, id + 1000)] {
                #expect(try await eve.client.execute(uri: path, method: .get).status == .notFound)
                #expect(try await put(eve, path, category: "Stolen", note: "").status == .notFound)
            }
            #expect(try await anna.get(path(annas, id), as: Metadata.self).category == "Food")
        }
    }

    @Test func isFoundByTransactionID() async throws {
        try await withTransaction { db, transaction in
            try await TransactionMetadata(for: transaction, category: "Food", note: "Lunch").create(on: db)
            let saved = try #require(try await TransactionMetadata.query(on: db).filter(\.$transactionID == transaction.requireID()).first())
            #expect(saved.accountID == transaction.accountID)
            #expect(saved.updateDate != nil)
            #expect(saved.category == "Food")
            #expect(saved.note == "Lunch")
        }
    }

    @Test func replacingKeepsTheRowAndMovesTheUpdateDate() async throws {
        try await withTransaction { db, transaction in
            let old = try TransactionMetadata(for: transaction, category: "Food", note: "")
            try await old.create(on: db)
            try await db.sql().raw("UPDATE transaction_metadata SET update_date = 0").run()
            try await TransactionMetadata(for: transaction, category: "Travel", note: "").save(replacingOn: db)
            let rows = try await TransactionMetadata.query(on: db).all()
            #expect(rows.map(\.id) == [old.id])
            #expect(rows.map(\.category) == ["Travel"])
            #expect(abs(try #require(rows.first?.updateDate).timeIntervalSinceNow) < 60)
        }
    }

    @Test func migrationKeepsExistingMetadata() async throws {
        try await withTransaction { db, transaction in
            let id = try transaction.requireID()
            try await AddAccountIDToMetadata().revert(on: db)
            try await AddRevisionToMetadata().revert(on: db)
            try await AddTransactionIDToMetadata().revert(on: db)
            try await db.sql().raw(
                "INSERT INTO transaction_metadata (id, category, note) VALUES (\(bind: id), 'Food', 'Lunch')"
            ).run()
            try await AddTransactionIDToMetadata().prepare(on: db)
            try await AddRevisionToMetadata().prepare(on: db)
            try await db.sql().raw("UPDATE transaction_metadata SET revision = 7").run()
            try await AddAccountIDToMetadata().prepare(on: db)
            let rows = try await TransactionMetadata.query(on: db).all()
            #expect(rows.map(\.transactionID) == [id])
            #expect(rows.map(\.accountID) == [transaction.accountID])
            #expect(rows.map(\.revision) == [7])
            #expect(rows.map(\.note) == ["Lunch"])
            #expect(rows.first?.updateDate != nil)
        }
    }

    @Test func needsAnExistingTransaction() async throws {
        try await withTransaction { db, transaction in
            let missing = AccountTransaction(
                accountID: transaction.accountID, kind: .deposit, amountMinor: 1, balanceAfterMinor: 1)
            missing.id = try transaction.requireID() + 1
            await #expect(throws: (any Error).self) {
                try await TransactionMetadata(for: missing, category: "Food", note: "").create(on: db)
            }
        }
    }

    @Test func isLimitedToOnePerTransaction() async throws {
        try await withTransaction { db, transaction in
            try await TransactionMetadata(for: transaction, category: "Food", note: "").create(on: db)
            await #expect(throws: (any Error).self) {
                try await TransactionMetadata(for: transaction, category: "Travel", note: "").create(on: db)
            }
        }
    }
}
