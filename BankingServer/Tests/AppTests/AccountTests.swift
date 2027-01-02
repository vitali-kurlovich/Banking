import FluentKit
import Foundation
import Hummingbird
import HummingbirdFluent
import HummingbirdTesting
import Logging
import SQLKit
import Testing

@testable import App

@Suite struct AccountTests {
    private func app(_ database: DatabaseLocation = .memory) async throws -> some ApplicationProtocol {
        try await testApplication(database)
    }

    private func create(_ json: String, _ client: SignedInClient) async throws -> TestResponse {
        try await client.execute(uri: "/api/accounts", method: .post, body: ByteBuffer(string: json))
    }

    private func decode<T: Decodable>(_ type: T.Type, _ response: TestResponse) throws -> T {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(type, from: Data(buffer: response.body))
    }

    @Test func createThenFetchAndList() async throws {
        try await app().test(.router) { client in
            let client = try await SignedInClient(client)
            let response = try await create(#"{"owner":" Anna ","currency":"USD"}"#, client)
            #expect(response.status == .created)
            let created = try decode(Components.Schemas.Account.self, response)
            #expect(created.owner == "Anna")
            #expect(created.currency == "USD")

            let fetched = try await client.execute(uri: "/api/accounts/\(created.id)", method: .get)
            let fetchedAccount = try decode(Components.Schemas.Account.self, fetched)
            #expect(fetchedAccount.id == created.id)

            let list = try await client.execute(uri: "/api/accounts", method: .get)
            let accounts = try decode([Components.Schemas.Account].self, list)
            #expect(accounts.map(\.id) == [created.id])
        }
    }

    @Test func balancesAreSeparateAndPrivate() async throws {
        try await app().test(.router) { client in
            let anna = TransactionTests.API(client: try await SignedInClient(client))
            let eve = TransactionTests.API(client: try await SignedInClient(client, email: "eve@example.com"))
            let first = try await anna.account(balance: 1000)
            let second = try await anna.account(currency: "EUR")

            let account = try await anna.client.execute(uri: "/api/accounts/\(first)", method: .get)
            #expect(!String(buffer: account.body).contains("balance"))
            typealias Balance = Components.Schemas.AccountBalance
            let all = try await anna.get("/api/accounts/balances", as: [Balance].self)
            #expect(all.map(\.accountId) == [first, second])
            #expect(all.map(\.amount) == [
                .init(amountMinor: 1000, currency: "USD"), .init(amountMinor: 0, currency: "EUR"),
            ])
            let one = try await anna.get("/api/accounts/\(first)/balance", as: Balance.self)
            #expect(one == all[0])

            let eves = try await eve.get("/api/accounts/balances", as: [Balance].self)
            #expect(eves.isEmpty)
            let refused = try await eve.client.execute(uri: "/api/accounts/\(first)/balance", method: .get)
            #expect(refused.status == .notFound)
            let signedOut = try await client.execute(uri: "/api/accounts/balances", method: .get)
            #expect(signedOut.status == .unauthorized)
        }
    }

    @Test func balanceHasTheTimeOfItsLastChange() async throws {
        let fluent = await buildDatabase(.memory, logger: Logger(label: "test"))
        do {
            try await fluent.migrate()
            let auth = AuthService(fluent: fluent, accessTokens: try await AccessTokens(secret: nil), passwordCost: 4)
            let userID = try await auth.register(email: "anna@example.com", password: "correct horse").userID
            let ledger = Ledger(fluent: fluent, changes: AccountChanges())
            let past = Date(timeIntervalSince1970: 1_000_000)
            func balance(_ id: UUID) async throws -> Components.Schemas.AccountBalance {
                try .init(#require(try await Account.find(id, on: fluent.db())))
            }
            /// Makes everything so far look old, so that the next change is easy to tell apart.
            func age() async throws {
                try await fluent.db().sql().raw("UPDATE accounts SET created_at = \(bind: past)").run()
                try await fluent.db().sql().raw(
                    "UPDATE accounts SET balance_update_date = \(bind: past) WHERE balance_update_date IS NOT NULL"
                ).run()
            }
            var ids: [UUID] = []
            for _ in 0..<3 {
                let account = Account(owner: "Anna", currency: "USD", userID: userID)
                try await account.create(on: fluent.db())
                ids.append(try account.requireID())
            }
            try await age()
            // Never changed, so this is when the account was created.
            #expect(try await balance(ids[0]).updateDate == past)

            let start = Date()
            _ = try await ledger.deposit(1000, to: ids[0])
            #expect(try await balance(ids[0]).updateDate >= start.addingTimeInterval(-1))
            #expect(try await balance(ids[1]).updateDate == past)

            try await age()
            _ = try await ledger.transfer(100, from: ids[0], to: ids[1])
            #expect(try await balance(ids[0]).updateDate >= start.addingTimeInterval(-1))
            #expect(try await balance(ids[1]).updateDate >= start.addingTimeInterval(-1))

            try await age()
            await #expect(throws: HTTPError.self) { try await ledger.transfer(5000, from: ids[0], to: ids[1]) }
            #expect(try await balance(ids[0]).updateDate == past)

            // As in a database from before the column was added.
            let migration = AddBalanceUpdateDateToAccounts()
            try await migration.revert(on: fluent.db())
            try await migration.prepare(on: fluent.db())
            let latest = try await AccountTransaction.query(on: fluent.db())
                .filter(\.$accountID == ids[1]).sort(\.$id, .descending).first()
            #expect(try await balance(ids[1]).updateDate == latest?.createdAt)
            #expect(try await balance(ids[1]).amount.amountMinor == 100)
            #expect(try await balance(ids[2]).updateDate == past)
        } catch {
            try await fluent.shutdown()
            throw error
        }
        try await fluent.shutdown()
    }

    @Test(arguments: [
        #"{"owner":"  ","currency":"USD"}"#,
        #"{"owner":"Anna","currency":"usd"}"#,
        #"{"owner":"Anna"}"#,
        "not json",
    ])
    func invalidInputIsRejected(json: String) async throws {
        try await app().test(.router) { client in
            let client = try await SignedInClient(client)
            let response = try await create(json, client)
            #expect(response.status == .badRequest)
        }
    }

    @Test func unknownAccountReturns404() async throws {
        try await app().test(.router) { client in
            let client = try await SignedInClient(client)
            let response = try await client.execute(uri: "/api/accounts/\(UUID())", method: .get)
            #expect(response.status == .notFound)
        }
    }

    @Test func accountsSurviveRestart() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let database = DatabaseLocation.file(directory.appendingPathComponent("test.sqlite").path)

        try await app(database).test(.router) { client in
            let client = try await SignedInClient(client)
            let response = try await create(#"{"owner":"Anna","currency":"USD"}"#, client)
            #expect(response.status == .created)
        }
        try await app(database).test(.router) { client in
            let client = try await SignedInClient(client)
            let list = try await client.execute(uri: "/api/accounts", method: .get)
            let accounts = try decode([Components.Schemas.Account].self, list)
            #expect(accounts.map(\.owner) == ["Anna"])
        }
    }
}
