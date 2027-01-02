import Foundation
import Hummingbird
import HummingbirdTesting
import Testing

@testable import App

@Suite struct TransactionTests {
    /// JSON helpers around the test client.
    struct API {
        let client: SignedInClient

        func post(_ path: String, _ json: String) async throws -> TestResponse {
            try await client.execute(uri: path, method: .post, body: ByteBuffer(string: json))
        }

        func get<T: Decodable>(_ path: String, as type: T.Type) async throws -> T {
            try decode(type, try await client.execute(uri: path, method: .get))
        }

        func decode<T: Decodable>(_ type: T.Type, _ response: TestResponse) throws -> T {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            return try decoder.decode(type, from: Data(buffer: response.body))
        }

        func account(currency: String = "USD", balance: Int64 = 0) async throws -> UUID {
            let response = try await post("/api/accounts", #"{"owner":"Anna","currency":"\#(currency)"}"#)
            let id = try decode(Components.Schemas.Account.self, response).id
            if balance > 0 { _ = try await deposit(balance, to: id) }
            return id
        }

        func deposit(_ amount: Int64, to id: UUID) async throws -> TestResponse {
            try await post("/api/accounts/\(id)/deposits", #"{"amountMinor":\#(amount)}"#)
        }

        func transfer(_ amount: Int64, from: UUID, to: UUID) async throws -> TestResponse {
            try await post(
                "/api/transfers",
                #"{"fromAccountId":"\#(from)","toAccountId":"\#(to)","amountMinor":\#(amount)}"#
            )
        }

        func balance(_ id: UUID) async throws -> Int64 {
            try await get("/api/accounts/\(id)/balance", as: Components.Schemas.AccountBalance.self).amount.amountMinor
        }

        func history(_ id: UUID, query: String = "") async throws -> [Components.Schemas.Transaction] {
            try await get("/api/accounts/\(id)/transactions\(query)", as: [Components.Schemas.Transaction].self)
        }
    }

    private func withAPI(
        database: DatabaseLocation = .memory,
        _ body: @escaping @Sendable (API) async throws -> Void
    ) async throws {
        let app = try await testApplication(database)
        try await app.test(.router) { try await body(API(client: SignedInClient($0))) }
    }

    @Test func depositAndTransferAreRecorded() async throws {
        try await withAPI { api in
            let sender = try await api.account(balance: 1000)
            let recipient = try await api.account()
            let response = try await api.transfer(300, from: sender, to: recipient)
            #expect(response.status == .created)

            let senderBalance = try await api.balance(sender)
            let recipientBalance = try await api.balance(recipient)
            #expect(senderBalance == 700)
            #expect(recipientBalance == 300)

            let sent = try await api.history(sender)
            #expect(sent.map(\.kind) == [.transferOut, .deposit])
            #expect(sent.map(\.amount.amountMinor) == [-300, 1000])
            #expect(sent.map(\.balanceAfter) == [
                .init(amountMinor: 700, currency: "USD"), .init(amountMinor: 1000, currency: "USD"),
            ])
            #expect(sent[0].counterpartyId == recipient)

            let received = try await api.history(recipient)
            #expect(received.map(\.kind) == [.transferIn])
            #expect(received[0].amount == .init(amountMinor: 300, currency: "USD"))
            #expect(received[0].counterpartyId == sender)
            #expect(received[0].transferId != nil)
            #expect(received[0].transferId == sent[0].transferId)
        }
    }

    @Test func rejectedTransfersChangeNothing() async throws {
        try await withAPI { api in
            let sender = try await api.account(balance: 100)
            let recipient = try await api.account()
            let euro = try await api.account(currency: "EUR")
            let full = try await api.account(balance: Ledger.maxBalanceMinor)

            let results = [
                try await api.transfer(101, from: sender, to: recipient).status,
                try await api.transfer(50, from: sender, to: euro).status,
                try await api.transfer(50, from: sender, to: full).status,
                try await api.transfer(50, from: sender, to: UUID()).status,
                try await api.transfer(50, from: UUID(), to: sender).status,
                try await api.transfer(50, from: sender, to: sender).status,
                try await api.transfer(0, from: sender, to: recipient).status,
                try await api.transfer(-50, from: sender, to: recipient).status,
            ]
            #expect(results == [
                .conflict, .conflict, .conflict, .notFound, .notFound, .badRequest, .badRequest, .badRequest,
            ])

            let balance = try await api.balance(sender)
            let euroBalance = try await api.balance(euro)
            let history = try await api.history(sender)
            #expect(balance == 100)
            #expect(euroBalance == 0)
            #expect(history.count == 1)
        }
    }

    @Test(arguments: [#"{"amountMinor":0}"#, #"{"amountMinor":-5}"#, #"{"amountMinor":10.5}"#, "{}"])
    func invalidDepositsAreRejected(json: String) async throws {
        try await withAPI { api in
            let id = try await api.account()
            let response = try await api.post("/api/accounts/\(id)/deposits", json)
            #expect(response.status == .badRequest)
            let balance = try await api.balance(id)
            #expect(balance == 0)
        }
    }

    @Test func unknownAccountReturns404() async throws {
        try await withAPI { api in
            let deposit = try await api.deposit(1, to: UUID())
            #expect(deposit.status == .notFound)
            let history = try await api.client.execute(uri: "/api/accounts/\(UUID())/transactions", method: .get)
            #expect(history.status == .notFound)
        }
    }

    @Test func historyIsPaged() async throws {
        try await withAPI { api in
            let id = try await api.account()
            for amount in 1...5 { _ = try await api.deposit(Int64(amount), to: id) }
            let first = try await api.history(id, query: "?limit=2")
            #expect(first.map(\.amount.amountMinor) == [5, 4])
            let second = try await api.history(id, query: "?limit=2&before=\(first[1].id)")
            #expect(second.map(\.amount.amountMinor) == [3, 2])
            for query in ["?limit=0", "?limit=101", "?limit=x", "?before=x"] {
                let response = try await api.client.execute(uri: "/api/accounts/\(id)/transactions\(query)", method: .get)
                #expect(response.status == .badRequest)
            }
        }
    }

    @Test func concurrentTransfersCannotOverspend() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        try await withAPI(database: .file(directory.appendingPathComponent("test.sqlite").path)) { api in
            let sender = try await api.account(balance: 100)
            let recipient = try await api.account()
            let statuses = try await withThrowingTaskGroup(of: HTTPResponse.Status.self) { group in
                for _ in 0..<20 {
                    group.addTask { try await api.transfer(10, from: sender, to: recipient).status }
                }
                return try await group.reduce(into: []) { $0.append($1) }
            }
            #expect(statuses.filter { $0 == .created }.count == 10)
            #expect(statuses.filter { $0 == .conflict }.count == 10)
            let senderBalance = try await api.balance(sender)
            let recipientBalance = try await api.balance(recipient)
            #expect(senderBalance == 0)
            #expect(recipientBalance == 100)
        }
    }
}
