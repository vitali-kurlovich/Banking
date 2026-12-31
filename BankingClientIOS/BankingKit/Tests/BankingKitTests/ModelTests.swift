import Foundation
import HTTPTypes
import Synchronization
import Testing

@testable import BankingKit

@MainActor
struct ModelTests {
    private let path = "/api/accounts/\(accountID)/deposits"
    private let payment = Payment.deposit(amountMinor: 100, to: accountID)

    /// Signs in, then answers each payment with the next step.
    private func setUp(_ steps: [@Sendable () throws -> (Int, String)]) async throws -> (FakeServer, PaymentModel) {
        let remaining = Mutex(steps)
        let server = FakeServer { request in
            if request.path == "/api/login" { return (200, tokensJSON("t")) }
            return try remaining.withLock { $0.removeFirst() }()
        }
        let service = server.service()
        try await service.signIn(email: "a@b.c", password: "password")
        return (server, PaymentModel(service: service))
    }

    private func keys(_ server: FakeServer) -> [String?] {
        server.requests(to: path).map { $0.headerFields[HTTPField.Name("Idempotency-Key")!] }
    }

    @Test func retryAfterALostAnswerUsesTheSameKey() async throws {
        let (server, model) = try await setUp([
            { throw URLError(.timedOut) }, { (500, "") }, { throw URLError(.notConnectedToInternet) },
            { (201, transactionJSON(id: 1)) },
        ])
        await model.send(payment)
        #expect(model.state == .unconfirmed)
        // A different payment must not start while this one is open.
        await model.send(.deposit(amountMinor: 999, to: accountID))
        #expect(keys(server).count == 1)

        await model.retry()
        #expect(model.state == .unconfirmed)
        await model.retry()
        // Being offline now says nothing about the first attempt.
        #expect(model.state == .unconfirmed)
        await model.retry()
        guard case .done(let transaction) = model.state else { Issue.record("Not done: \(model.state)"); return }
        #expect(transaction.id == 1)
        #expect(keys(server).count == 4)
        #expect(Set(keys(server)).count == 1)
    }

    @Test func refusedPaymentCanBeChanged() async throws {
        let (server, model) = try await setUp([
            { (409, errorJSON("Insufficient funds")) }, { (201, transactionJSON(id: 1)) },
        ])
        await model.send(payment)
        #expect(model.state == .editing(problem: "Insufficient funds"))
        await model.send(payment)
        #expect(Set(keys(server)).count == 2)
    }

    @Test func unsentPaymentCanBeChanged() async throws {
        let (_, model) = try await setUp([{ throw URLError(.cannotConnectToHost) }])
        await model.send(payment)
        guard case .editing(.some) = model.state else { Issue.record("Unexpected \(model.state)"); return }
    }

    @Test(.timeLimit(.minutes(1)))
    func metadataSavedWhileDisconnectedIsLoaded() async throws {
        // Pages of one: 2 and 1 are shown, then both get a category before the stream connects.
        let isChanged = Mutex(false)
        let server = FakeServer { request in
            let path = request.path ?? ""
            if path == "/api/login" { return (200, tokensJSON("t")) }
            if path.hasSuffix("/events") {
                isChanged.withLock { $0 = true }
                return (200, "id: 2\nevent: balance\ndata: {\"balanceMinor\":200,\"currency\":\"USD\"}\n\n")
            }
            let id = path.contains("before=2") ? 1 : 2
            let json = transactionJSON(id: id)
            return (200, isChanged.withLock { $0 } ? "[\(json.dropLast()),\"category\":\"New \(id)\"}]" : "[\(json)]")
        }
        let service = server.service()
        try await service.signIn(email: "a@b.c", password: "password")
        let account = Account(id: accountID, owner: "Anna", currency: "USD", balanceMinor: 0, createdAt: .now)
        let model = AccountModel(account: account, service: service, storage: memoryStorage(), pageSize: 1)
        let following = Task { await model.follow(retryDelay: .milliseconds(20)) }
        defer { following.cancel() }
        while model.transactions.first?.category == nil { try await Task.sleep(for: .milliseconds(5)) }
        await model.loadMore()
        while model.transactions.count < 2 || model.transactions.contains(where: { $0.category == nil }) {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(model.transactions.map(\.category) == ["New 2", "New 1"])
    }

    @Test func eventsAreAppliedOnce() throws {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let transaction = try decoder.decode(Transaction.self, from: Data(transactionJSON(id: 7).utf8))
        let account = Account(id: accountID, owner: "Anna", currency: "USD", balanceMinor: 0, createdAt: .now)
        let model = AccountModel(account: account, service: FakeServer { _ in (500, "") }.service(), storage: memoryStorage())
        model.apply(.transaction(transaction))
        model.apply(.transaction(transaction))
        model.apply(.balance(.init(balanceMinor: 100, currency: "USD")))
        #expect(model.transactions.map(\.id) == [7])
        #expect(model.account.balanceMinor == 100)

        model.apply(.metadata(.init(transactionId: 7, accountId: accountID, category: "Food", note: "")))
        model.apply(TransactionMetadata(transactionId: 8, accountId: accountID, category: "Other", note: ""))
        #expect(model.transactions.map(\.category) == ["Food"])
        #expect(model.transactions.map(\.note) == [nil])
    }
}
