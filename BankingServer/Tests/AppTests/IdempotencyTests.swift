import Foundation
import HTTPTypes
import Hummingbird
import HummingbirdTesting
import Testing

@testable import App

@Suite struct IdempotencyTests {
    private static let key = HTTPField.Name("Idempotency-Key")!
    private static let replayed = HTTPField.Name("Idempotency-Replayed")!

    private func withAPI(
        _ database: DatabaseLocation = .memory,
        _ body: @escaping @Sendable (TransactionTests.API) async throws -> Void
    ) async throws {
        try await testApplication(database).test(.router) {
            try await body(TransactionTests.API(client: try await SignedInClient($0)))
        }
    }

    private func pay(
        _ api: TransactionTests.API, _ amount: Int64, from: UUID, to: UUID, key: String
    ) async throws -> TestResponse {
        let json = #"{"fromAccountId":"\#(from)","toAccountId":"\#(to)","amountMinor":\#(amount)}"#
        return try await api.client.execute(
            uri: "/api/transfers", method: .post, headers: [Self.key: key], body: ByteBuffer(string: json))
    }

    @Test func repeatedTransferPaysOnce() async throws {
        try await withAPI { api in
            let sender = try await api.account(balance: 500)
            let recipient = try await api.account()
            let first = try await pay(api, 400, from: sender, to: recipient, key: "k1")
            // The balance is now too low to pay again, but the repeat still reports the original success.
            let second = try await pay(api, 400, from: sender, to: recipient, key: "k1")
            #expect(first.status == .created)
            #expect(second.status == .created)
            #expect(String(buffer: first.body) == String(buffer: second.body))
            #expect(first.headers[Self.replayed] == "false")
            #expect(second.headers[Self.replayed] == "true")
            let balance = try await api.balance(sender)
            let history = try await api.history(recipient)
            #expect(balance == 100)
            #expect(history.count == 1)

            let other = try await pay(api, 50, from: sender, to: recipient, key: "k2")
            #expect(other.headers[Self.replayed] == "false")
            let after = try await api.balance(sender)
            #expect(after == 50)
        }
    }

    @Test func repeatedDepositPaysOnce() async throws {
        try await withAPI { api in
            let id = try await api.account()
            for _ in 0..<3 {
                let response = try await api.client.execute(
                    uri: "/api/accounts/\(id)/deposits", method: .post, headers: [Self.key: "k"],
                    body: ByteBuffer(string: #"{"amountMinor":10}"#))
                #expect(response.status == .created)
            }
            let balance = try await api.balance(id)
            #expect(balance == 10)
        }
    }

    @Test func keyCannotBeReusedForAnotherPayment() async throws {
        try await withAPI { api in
            let sender = try await api.account(balance: 500)
            let recipient = try await api.account()
            _ = try await pay(api, 100, from: sender, to: recipient, key: "k")
            let changed = try await pay(api, 200, from: sender, to: recipient, key: "k")
            #expect(changed.status == .unprocessableContent)
            let balance = try await api.balance(sender)
            #expect(balance == 400)
        }
    }

    @Test func refusedPaymentDoesNotUseUpItsKey() async throws {
        try await withAPI { api in
            let sender = try await api.account()
            let recipient = try await api.account()
            let refused = try await pay(api, 100, from: sender, to: recipient, key: "k")
            #expect(refused.status == .conflict)
            _ = try await api.deposit(100, to: sender)
            let retried = try await pay(api, 100, from: sender, to: recipient, key: "k")
            #expect(retried.status == .created)
            #expect(retried.headers[Self.replayed] == "false")
        }
    }

    @Test func keysBelongToOneUser() async throws {
        try await testApplication().test(.router) { client in
            let anna = TransactionTests.API(client: try await SignedInClient(client))
            let eve = TransactionTests.API(client: try await SignedInClient(client, email: "eve@example.com"))
            for api in [anna, eve] {
                let from = try await api.account(balance: 10)
                let to = try await api.account()
                let response = try await pay(api, 5, from: from, to: to, key: "same")
                #expect(response.status == .created)
                #expect(response.headers[Self.replayed] == "false")
            }
        }
    }

    @Test func simultaneousRepeatsPayOnce() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try await withAPI(.file(directory.appendingPathComponent("test.sqlite").path)) { api in
            let sender = try await api.account(balance: 1000)
            let recipient = try await api.account()
            let results = try await withThrowingTaskGroup(of: String?.self) { group in
                for _ in 0..<20 {
                    group.addTask {
                        let response = try await pay(api, 10, from: sender, to: recipient, key: "k")
                        return response.status == .created ? response.headers[Self.replayed] : nil
                    }
                }
                return try await group.reduce(into: []) { $0.append($1) }
            }
            #expect(results.filter { $0 == "false" }.count == 1)
            #expect(results.filter { $0 == "true" }.count == 19)
            let balance = try await api.balance(sender)
            #expect(balance == 990)
        }
    }

    /// More simultaneous payments than there are threads used to freeze the server.
    @Test(.timeLimit(.minutes(1))) func manySimultaneousPaymentsFinish() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try await withAPI(.file(directory.appendingPathComponent("test.sqlite").path)) { api in
            let sender = try await api.account(balance: 1000)
            let recipient = try await api.account()
            try await withThrowingTaskGroup(of: HTTPResponse.Status.self) { group in
                for index in 0..<200 {
                    group.addTask { try await pay(api, 1, from: sender, to: recipient, key: "k\(index)").status }
                }
                for try await status in group { #expect(status == .created) }
            }
            let balance = try await api.balance(sender)
            #expect(balance == 800)
        }
    }

    @Test func missingOrInvalidKeyIsRejected() async throws {
        try await withAPI { api in
            let id = try await api.account()
            let body = ByteBuffer(string: #"{"amountMinor":10}"#)
            let missing = try await api.client.client.execute(
                uri: "/api/accounts/\(id)/deposits", method: .post,
                headers: [.authorization: "Bearer \(api.client.token)"], body: body)
            #expect(missing.status == .badRequest)
            #expect(String(buffer: missing.body).contains("Idempotency-Key"))
            for key in ["has space", String(repeating: "x", count: 256)] {
                let response = try await api.client.execute(
                    uri: "/api/accounts/\(id)/deposits", method: .post, headers: [Self.key: key], body: body)
                #expect(response.status == .badRequest)
            }
            let balance = try await api.balance(id)
            #expect(balance == 0)
        }
    }

    @Test func webFormPaysOnce() async throws {
        try await testApplication().test(.router) { client in
            let browser = WebTests.Browser(client: try await SignedInClient(client))
            let account = try await browser.account("Anna")
            let page = try await browser.get(account).html
            let keys = page.matches(of: /name="key" value="([^"]+)"/).map { String($0.output.1) }
            #expect(Set(keys).count == 2)

            let first = try await browser.post("\(account)/deposits", "amount=5&key=\(keys[0])")
            let second = try await browser.post("\(account)/deposits", "amount=5&key=\(keys[0])")
            #expect(first.location == "\(account)?done=deposit")
            #expect(second.location == "\(account)?done=repeat")
            let after = try await browser.get("\(account)?done=repeat").html
            #expect(after.contains(#"aria-live="polite">5.00 USD</p>"#))
            #expect(after.contains("was not sent again"))
            #expect(!after.contains(keys[0]))
        }
    }
}
