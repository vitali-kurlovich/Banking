import BankingAPI
import BankingAPITestSupport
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
        func json(_ id: Int, _ category: String, second: Int) -> String {
            """
            {"transactionId":\(id),"accountId":"\(accountID)","category":"\(category)","note":"",\
            "updateDate":"2026-01-01T00:00:0\(second)Z"}
            """
        }
        // What is missed before each of the first three connections. The second one also sends an event.
        let missed = ["[\(json(1, "One", second: 1)),\(json(2, "Two", second: 2))]", "[]", "[\(json(1, "", second: 4))]"]
        let event = "id: 2\nevent: metadata\ndata: \(json(2, "Event", second: 3))\n\n"
        let queries = Mutex<[String]>([])
        let server = FakeServer { request in
            let path = request.path ?? ""
            if path == "/api/login" { return (200, tokensJSON("t")) }
            if path.hasSuffix("/events") {
                let balance = "id: 2\nevent: balance\ndata: {\"amountMinor\":200,\"currency\":\"USD\"}\n\n"
                return (200, balance + (queries.withLock { $0.count } == 1 ? event : ""))
            }
            if path.contains("/metadata") {
                return queries.withLock {
                    $0.append(path.removingPercentEncoding ?? path)
                    return (200, $0.count <= missed.count ? missed[$0.count - 1] : "[]")
                }
            }
            return (200, "[\(transactionJSON(id: 2)),\(transactionJSON(id: 1))]")
        }
        let service = server.service()
        try await service.signIn(email: "a@b.c", password: "password")
        let account = Account(
            id: accountID, owner: "Anna", balance: .init(amountMinor: 0, currency: "USD"), createdAt: .now)
        let storage = memoryStorage()
        storage.replaceAccounts(with: [account])
        let model = AccountModel(account: account, service: service, storage: storage)
        let following = Task { await model.follow(retryDelay: .milliseconds(20)) }
        defer { following.cancel() }

        while model.metadata.mapValues(\.category) != [1: "One", 2: "Two"] { try await Task.sleep(for: .milliseconds(1)) }
        // Saved here, so it says nothing about what other devices saved before it.
        model.apply(TransactionMetadata(
            transactionId: 1, accountId: accountID, category: "Mine", note: "", updateDate: .distantFuture))
        while queries.withLock({ $0.count }) < 4 { try await Task.sleep(for: .milliseconds(5)) }

        #expect(model.metadata.mapValues(\.category) == [1: "", 2: "Event"])
        #expect(storage.metadata(of: accountID) == model.metadata)
        #expect(storage.transactions(of: account) == model.transactions)
        let path = "/api/accounts/\(accountID)/metadata"
        #expect(queries.withLock { Array($0.prefix(4)) } == [
            path, "\(path)?lastUpdate=2026-01-01T00:00:02Z", "\(path)?lastUpdate=2026-01-01T00:00:03Z",
            "\(path)?lastUpdate=2026-01-01T00:00:04Z",
        ])
        // The transactions themselves are loaded only once.
        #expect(server.requests(to: "/api/accounts/\(accountID)/transactions?limit=50").count == 1)
    }

    @Test(.timeLimit(.minutes(1)))
    func reconnectingContinuesAfterTheNewestTransaction() async throws {
        let server = FakeServer { request in
            let path = request.path ?? ""
            if path == "/api/login" { return (200, tokensJSON("t")) }
            if path.hasSuffix("/events") {
                // Sends the next transaction, then loses the connection.
                let last = request.headerFields[HTTPField.Name("Last-Event-ID")!].flatMap { Int($0) } ?? 0
                let json = transactionJSON(id: last + 1).replacing("\n", with: "")
                return (200, "id: \(last + 1)\nevent: transaction\ndata: \(json)\n\n")
            }
            if path.contains("/metadata") { return (200, "[]") }
            return (200, "[\(transactionJSON(id: 2)),\(transactionJSON(id: 1))]")
        }
        let service = server.service()
        try await service.signIn(email: "a@b.c", password: "password")
        let account = Account(
            id: accountID, owner: "Anna", balance: .init(amountMinor: 0, currency: "USD"), createdAt: .now)
        let model = AccountModel(account: account, service: service, storage: memoryStorage())
        let following = Task { await model.follow(retryDelay: .milliseconds(20)) }
        defer { following.cancel() }

        while model.transactions.count < 4 { try await Task.sleep(for: .milliseconds(1)) }
        #expect(model.transactions.suffix(4).map(\.id) == [4, 3, 2, 1])
        let sent = server.requests(to: "/api/accounts/\(accountID)/events")
            .map { $0.headerFields[HTTPField.Name("Last-Event-ID")!] }
        #expect(sent.prefix(2) == ["2", "3"])
    }

    @Test func eventsAreAppliedOnce() throws {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let transaction = try decoder.decode(Transaction.self, from: Data(transactionJSON(id: 7).utf8))
        let account = Account(
            id: accountID, owner: "Anna", balance: .init(amountMinor: 0, currency: "USD"), createdAt: .now)
        let storage = memoryStorage()
        let model = AccountModel(account: account, service: FakeServer { _ in (500, "") }.service(), storage: storage)
        // Saved already, so the model has to read it from there.
        try storage.save([try decoder.decode(Transaction.self, from: Data(transactionJSON(id: 6).utf8))])
        try model.apply(.transaction(transaction))
        try model.apply(.transaction(transaction))
        try model.apply(.balance(.init(amountMinor: 100, currency: "USD")))
        #expect(model.transactions.map(\.id) == [7, 6])
        #expect(model.account.balance.amountMinor == 100)

        try model.apply(.metadata(.init(transactionId: 7, accountId: accountID, category: "Food", note: "")))
        model.apply(TransactionMetadata(transactionId: 8, accountId: accountID, category: "Other", note: ""))
        // Kept for when an older page with transaction 8 is loaded.
        #expect(model.metadata.mapValues(\.category) == [7: "Food", 8: "Other"])
    }
}
