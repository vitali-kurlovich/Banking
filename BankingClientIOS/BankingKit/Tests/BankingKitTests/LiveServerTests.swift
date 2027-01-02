import BankingAPI
import BankingAPITestSupport
import Foundation
import Testing

@testable import BankingKit

private let liveServer = ProcessInfo.processInfo.environment["BANKING_TEST_SERVER"].flatMap(URL.init)

/// Runs against a real server. Creates users and accounts there, so use a throwaway database.
@MainActor
@Suite(.enabled(if: liveServer != nil))
struct LiveServerTests {
    @Test(.timeLimit(.minutes(1)))
    func paymentsReachBothAccountsLive() async throws {
        let store = MemoryStore()
        let service = BankingService(serverURL: try #require(liveServer), store: store)
        try await service.register(email: "\(UUID())@example.com", password: "a long password")
        let from = try await service.createAccount(owner: "Anna", currency: "USD")
        let to = try await service.createAccount(owner: "Ben", currency: "USD")
        #expect(try await service.accounts() == [from, to])
        #expect(try await service.balances().map(\.accountId) == [from.id, to.id])

        // Repeating a key must not pay twice.
        let deposit = Payment.deposit(amountMinor: 1000, to: from.id)
        let first = try await service.send(deposit, key: "same")
        #expect(try await service.send(deposit, key: "same") == first)

        let empty = TransactionMetadata(transactionId: first.id, accountId: from.id, category: "", note: "")
        #expect(try await service.metadata(of: first) == empty)
        let metadata = try await service.setMetadata(of: first, category: " Salary ", note: "June")
        #expect(metadata.transactionId == first.id)
        #expect(metadata.accountId == from.id)
        #expect(metadata.category == "Salary")
        #expect(metadata.note == "June")
        #expect(metadata.updateDate != nil)
        #expect(try await service.metadata(of: first) == metadata)
        #expect(try await service.metadata(ofAccount: from.id, since: nil) == [metadata])
        await #expect(throws: APIError(status: 400, message: "category must be at most 50 characters")) {
            try await service.setMetadata(of: first, category: String(repeating: "a", count: 51), note: "")
        }

        let model = AccountModel(account: to, service: service, storage: memoryStorage(), pageSize: 2)
        let following = Task { await model.follow(retryDelay: .milliseconds(100)) }
        defer { following.cancel() }
        try await waitUntil { model.isLive }

        for amount in [100, 200, 300] as [Int64] {
            let payment = PaymentModel(service: service)
            await payment.send(.transfer(amountMinor: amount, from: from.id, to: to.id))
            guard case .done = payment.state else { Issue.record("Not paid: \(payment.state)"); return }
        }
        try await waitUntil { model.balance?.amountMinor == 600 }
        #expect(model.transactions.map(\.amount.amountMinor) == [300, 200, 100])
        #expect(try await service.balance(of: from.id).amount.amountMinor == 400)

        // As if saved on another device.
        _ = try await service.setMetadata(of: model.transactions[1], category: "Gift", note: "")
        try await waitUntil { model.metadata[model.transactions[1].id]?.category == "Gift" }

        // Saved while disconnected.
        following.cancel()
        await following.value
        let oldest = model.transactions[2]
        _ = try await service.setMetadata(of: oldest, category: "Missed", note: "")
        let missed = try await service.send(.transfer(amountMinor: 5, from: from.id, to: to.id), key: "missed")
        let returning = Task { await model.follow(retryDelay: .milliseconds(100)) }
        defer { returning.cancel() }
        try await waitUntil { model.metadata[oldest.id]?.category == "Missed" && model.transactions.count == 4 }
        #expect(model.transactions[0].transferId == missed.transferId)

        let history = AccountModel(account: to, service: service, storage: memoryStorage(), pageSize: 2)
        let loading = Task { await history.follow() }
        defer { loading.cancel() }
        try await waitUntil { history.hasLoaded }
        #expect(history.hasMore)
        await history.loadMore()
        #expect(history.transactions.count == 4)

        let tooMuch = PaymentModel(service: service)
        await tooMuch.send(.transfer(amountMinor: 5000, from: from.id, to: to.id))
        #expect(tooMuch.state == .editing(problem: "Insufficient funds"))

        await service.signOut()
        await #expect(throws: SignedOutError.self) { try await service.accounts() }
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        while !condition() { try await Task.sleep(for: .milliseconds(20)) }
    }
}
