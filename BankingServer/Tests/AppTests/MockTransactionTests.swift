import Foundation
import Hummingbird
import HummingbirdTesting
import Testing

@testable import App

@Suite struct MockTransactionTests {
    private typealias API = TransactionTests.API

    private func withAPI(
        isOn: Bool = true, _ body: @escaping @Sendable (TransactionTests.API) async throws -> Void
    ) async throws {
        let app = try await testApplication(mockTransactions: isOn)
        try await app.test(.router) { try await body(.init(client: SignedInClient($0))) }
    }

    private func make(_ count: Int, in id: UUID, _ api: TransactionTests.API) async throws -> TestResponse {
        try await api.post("/api/accounts/\(id)/mock-transactions", #"{"count":\#(count)}"#)
    }

    /// Every balance has to follow from the one before it.
    private func expectConsistent(_ history: [Components.Schemas.Transaction], balance: Int64) {
        var expected: Int64 = 0
        for transaction in history.reversed() {
            expected += transaction.amount.amountMinor
            #expect(transaction.balanceAfter.amountMinor == expected)
            #expect(expected >= 0)
        }
        #expect(balance == expected)
    }

    @Test func depositsAndTransfersAreMade() async throws {
        try await withAPI { api in
            let first = try await api.account()
            let second = try await api.account()
            let euros = try await api.account(currency: "EUR")
            let response = try await make(100, in: first, api)
            #expect(response.status == .created)

            let made = try api.decode([Components.Schemas.Transaction].self, response)
            let history = try await api.history(first, query: "?limit=100")
            #expect(made.count == 100)
            #expect(made == history)
            // The chance that 100 random payments leave one kind out is below one in a million.
            #expect(Set(made.map(\.kind)) == [.deposit, .transferOut, .transferIn])
            #expect(Set(made.compactMap(\.counterpartyId)) == [second])
            #expect(made.allSatisfy { (1...50_000).contains(abs($0.amount.amountMinor)) })

            expectConsistent(history, balance: try await api.balance(first))
            expectConsistent(try await api.history(second, query: "?limit=100"), balance: try await api.balance(second))
            let untouched = try await api.history(euros)
            #expect(untouched.isEmpty)
        }
    }

    @Test func onlyDepositsAreMadeWithoutAnotherAccount() async throws {
        try await withAPI { api in
            // Yen have no smaller unit.
            let id = try await api.account(currency: "JPY")
            let response = try await make(20, in: id, api)
            let made = try api.decode([Components.Schemas.Transaction].self, response)
            #expect(made.count == 20)
            #expect(made.allSatisfy { $0.kind == .deposit && (1...500).contains($0.amount.amountMinor) })
        }
    }

    @Test(arguments: [0, -1, 101]) func countIsLimited(count: Int) async throws {
        try await withAPI { api in
            let id = try await api.account()
            let response = try await make(count, in: id, api)
            #expect(response.status == .badRequest)
            let history = try await api.history(id)
            #expect(history.isEmpty)
        }
    }

    @Test func otherPeoplesAccountsAreRefused() async throws {
        try await withAPI { api in
            let id = try await api.account()
            let ben = API(client: try await SignedInClient(api.client.client, email: "ben@example.com"))
            let response = try await make(1, in: id, ben)
            #expect(response.status == .notFound)
            let history = try await api.history(id)
            #expect(history.isEmpty)
        }
    }

    @Test func accountPageHasAForm() async throws {
        try await testApplication(mockTransactions: true).test(.router) { client in
            let browser = WebTests.Browser(client: try await SignedInClient(client))
            let account = try await browser.account("Anna")
            let form = try await browser.get(account).html
            #expect(form.contains(#"action="\#(account)/mock-transactions""#))
            #expect(form.contains(#"value="20" min="1" max="100""#))

            let made = try await browser.post("\(account)/mock-transactions", "count=3")
            #expect(made.status == .seeOther)
            #expect(made.location == "\(account)?done=mock")
            let page = try await browser.get("\(account)?done=mock").html
            #expect(page.contains("Mock transactions added."))
            #expect(page.matches(of: /<td>Deposit/).count == 3)

            for count in ["0", "101", "1.5", "many", ""] {
                let refused = try await browser.post("\(account)/mock-transactions", "count=\(count)")
                #expect(refused.status == .badRequest)
                #expect(refused.html.contains("Enter a whole number from 1 to 100"))
                #expect(refused.html.contains(#"value="\#(count)" min="1""#))
            }
            let unchanged = try await browser.get(account).html
            #expect(unchanged.matches(of: /<td>Deposit/).count == 3)

            let eve = WebTests.Browser(client: try await SignedInClient(client, email: "eve@example.com"))
            let others = try await eve.post("\(account)/mock-transactions", "count=3")
            #expect(others.status == .notFound)
        }
    }

    @Test func accountPageHasNoFormWhenOff() async throws {
        try await testApplication().test(.router) { client in
            let browser = WebTests.Browser(client: try await SignedInClient(client))
            let account = try await browser.account("Anna")
            let page = try await browser.get(account).html
            #expect(!page.contains("mock-transactions"))
            let refused = try await browser.post("\(account)/mock-transactions", "count=3")
            #expect(refused.status == .notFound)
            #expect(refused.html.contains("Mock transactions are turned off."))
        }
    }

    @Test func isOffByDefault() async throws {
        try await withAPI(isOn: false) { api in
            let id = try await api.account()
            let response = try await make(1, in: id, api)
            #expect(response.status == .notFound)
            let history = try await api.history(id)
            #expect(history.isEmpty)
        }
    }
}
