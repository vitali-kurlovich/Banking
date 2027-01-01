import FluentKit
import Foundation
import Hummingbird
import HummingbirdFluent
import HummingbirdTesting
import Logging
import Synchronization
import Testing

@testable import App

@Suite struct EventTests {
    struct Setup {
        let fluent: Fluent
        let changes: AccountChanges
        let ledger: Ledger
        let user: CurrentUser

        func account() async throws -> UUID {
            let account = Account(owner: "Anna", currency: "USD", userID: user.id)
            try await account.create(on: fluent.db())
            return try account.requireID()
        }

        func events(
            _ id: UUID,
            after: Int? = nil,
            isAuthorized: @escaping @Sendable () async throws -> Bool = { true }
        ) -> AccountEvents {
            AccountEvents(accountID: id, fluent: fluent, changes: changes, after: after, isAuthorized: isAuthorized)
        }
    }

    private func withSetup(_ body: (Setup) async throws -> Void) async throws {
        var logger = Logger(label: "test")
        logger.logLevel = .critical
        let fluent = await buildDatabase(.memory, logger: logger)
        do {
            try await fluent.migrate()
            let auth = AuthService(fluent: fluent, accessTokens: try await AccessTokens(secret: nil), passwordCost: 4)
            let session = try await auth.register(email: "anna@example.com", password: "correct horse")
            let changes = AccountChanges()
            try await body(Setup(
                fluent: fluent, changes: changes, ledger: Ledger(fluent: fluent, changes: changes),
                user: CurrentUser(id: session.userID, email: "anna@example.com")))
        } catch {
            try await fluent.shutdown()
            throw error
        }
        try await fluent.shutdown()
    }

    private func text(_ chunk: ArraySlice<UInt8>?) throws -> String {
        String(decoding: try #require(chunk), as: UTF8.self)
    }

    @Test(.timeLimit(.minutes(1))) func bothSidesOfATransferAreNotified() async throws {
        try await withSetup { setup in
            let anna = try await setup.account()
            let ben = try await setup.account()
            var annas = setup.events(anna).makeAsyncIterator()
            var bens = setup.events(ben).makeAsyncIterator()

            let first = try text(try await annas.next())
            #expect(first.contains("event: balance\ndata: {\"amountMinor\":0,\"currency\":\"USD\"}\n\n"))
            #expect(!first.contains("event: transaction"))
            _ = try await bens.next()

            _ = try await setup.ledger.deposit(1000, to: anna)
            let deposit = try text(try await annas.next())
            #expect(deposit.contains("event: transaction\ndata: {"))
            #expect(deposit.contains("event: balance\ndata: {\"amountMinor\":1000,"))

            _ = try await setup.ledger.transfer(300, from: anna, to: ben)
            let sent = try text(try await annas.next())
            #expect(sent.contains("\"kind\":\"transfer_out\""))
            #expect(sent.contains("event: balance\ndata: {\"amountMinor\":700,"))
            // Ben's stream was not woken by Anna's deposit, so this is its next chunk.
            let received = try text(try await bens.next())
            #expect(received.contains("\"kind\":\"transfer_in\""))
            #expect(received.contains("event: balance\ndata: {\"amountMinor\":300,"))
        }
    }

    @Test(.timeLimit(.minutes(1))) func missedTransactionsAreSentInOrder() async throws {
        try await withSetup { setup in
            let id = try await setup.account()
            let seen = try await setup.ledger.deposit(1, to: id).requireID()
            for _ in 0..<150 { _ = try await setup.ledger.deposit(1, to: id) }

            // More than one batch, without waiting for another change.
            var events = setup.events(id, after: seen).makeAsyncIterator()
            let chunks = try text(try await events.next()) + text(try await events.next())
            let ids = chunks.matches(of: /id: (\d+)\nevent: transaction/).compactMap { Int($0.output.1) }
            #expect(ids == Array((seen + 1)...(seen + 150)))
        }
    }

    @Test(.timeLimit(.minutes(1))) func savedMetadataIsSentToItsAccountOnly() async throws {
        try await withSetup { setup in
            let anna = try await setup.account()
            let ben = try await setup.account()
            let first = try await setup.ledger.deposit(1000, to: anna)
            let sent = try await setup.ledger.transfer(300, from: anna, to: ben)
            func save(_ transaction: AccountTransaction, _ category: String) async throws {
                try await TransactionMetadata(for: transaction, category: category, note: "")
                    .save(replacingOn: setup.fluent.db())
                setup.changes.notify(anna, ben)
            }
            try await save(first, "Before")

            var annas = setup.events(anna).makeAsyncIterator()
            var bens = setup.events(ben).makeAsyncIterator()
            #expect(try await !text(annas.next()).contains("event: metadata"))
            _ = try await bens.next()

            try await save(first, "Salary")
            let change = try await text(annas.next())
            #expect(change.contains("id: \(try sent.requireID())\nevent: metadata\ndata: {\"accountId\":\"\(anna)\",\"category\":\"Salary\""))
            #expect(change.contains("\"transactionId\":\(try first.requireID())"))
            #expect(!change.contains("event: balance"))
            #expect(try await text(bens.next()) == ": keep-alive\n\n")

            // Changes that share one wake-up are all sent, once, in the order they were saved.
            try await save(sent, "Gift")
            try await save(first, "Bonus")
            let both = try await text(annas.next())
            let categories = both.matches(of: /"category":"(\w+)"/).map { String($0.output.1) }
            #expect(categories == ["Gift", "Bonus"])
            setup.changes.notify(anna)
            #expect(try await text(annas.next()) == ": keep-alive\n\n")
        }
    }

    @Test(.timeLimit(.minutes(1))) func savingThroughTheAPIAndTheWebWakesStreams() async throws {
        try await withSetup { setup in
            let id = try await setup.account()
            let transaction = try await setup.ledger.deposit(5, to: id).requireID()
            let auth = AuthService(
                fluent: setup.fluent, accessTokens: try await AccessTokens(secret: nil), passwordCost: 4)
            let router = try buildRouter(
                templates: try await .bundled(), fluent: setup.fluent, auth: auth, changes: setup.changes,
                cookie: SessionCookie(secure: false))
            try await Application(router: router).test(.router) { client in
                let anna = try await SignedInClient(client)
                var events = setup.events(id).makeAsyncIterator()
                _ = try await events.next()
                let api = try await anna.execute(
                    uri: "/api/accounts/\(id)/transactions/\(transaction)/metadata", method: .put,
                    body: ByteBuffer(string: #"{"category":"Api","note":""}"#))
                #expect(api.status == .ok)
                #expect(try await text(events.next()).contains(#""category":"Api""#))
                let web = try await anna.execute(
                    uri: "/accounts/\(id)/transactions/\(transaction)", method: .post,
                    headers: [.contentType: "application/x-www-form-urlencoded"],
                    body: ByteBuffer(string: "category=Web&note="))
                #expect(web.status == .seeOther)
                #expect(try await text(events.next()).contains(#""category":"Web""#))
            }
        }
    }

    @Test(.timeLimit(.minutes(1))) func streamEndsWhenAccessEnds() async throws {
        try await withSetup { setup in
            let id = try await setup.account()
            let flag = Flag()
            var events = setup.events(id) { flag.value }.makeAsyncIterator()
            _ = try await events.next()
            flag.value = false
            _ = try await setup.ledger.deposit(5, to: id)
            let next = try await events.next()
            #expect(next == nil)
        }
    }

    @Test(.timeLimit(.minutes(1))) func heartbeatAndCleanup() async throws {
        try await withSetup { setup in
            let id = try await setup.account()
            let changes = AccountChanges(heartbeat: .milliseconds(20))
            let heartbeats = Task { try await changes.run() }
            do {
                var events = AccountEvents(
                    accountID: id, fluent: setup.fluent, changes: changes, after: nil, isAuthorized: { true }
                ).makeAsyncIterator()
                _ = try await events.next()
                #expect(changes.subscriberCount == 1)
                let idle = try text(try await events.next())
                #expect(idle == ": keep-alive\n\n")
            }
            heartbeats.cancel()
            for _ in 0..<100 where changes.subscriberCount > 0 { try await Task.sleep(for: .milliseconds(20)) }
            #expect(changes.subscriberCount == 0)
        }
    }

    @Test func streamsArePrivate() async throws {
        try await testApplication().test(.router) { client in
            let anna = TransactionTests.API(client: try await SignedInClient(client))
            let eve = try await SignedInClient(client, email: "eve@example.com")
            let id = try await anna.account()
            for path in ["/api/accounts/\(id)/events", "/accounts/\(id)/events"] {
                let response = try await eve.execute(uri: path, method: .get)
                #expect(response.status == .notFound)
            }
            let api = try await client.execute(uri: "/api/accounts/\(id)/events", method: .get)
            #expect(api.status == .unauthorized)
            let web = try await client.execute(uri: "/accounts/\(id)/events", method: .get)
            #expect(web.status == .seeOther)
            let invalid = try await anna.client.execute(uri: "/api/accounts/\(id)/events?after=x", method: .get)
            #expect(invalid.status == .badRequest)
        }
    }

    private final class Flag: Sendable {
        private let storage = Mutex(true)
        var value: Bool {
            get { storage.withLock { $0 } }
            set { storage.withLock { $0 = newValue } }
        }
    }
}
