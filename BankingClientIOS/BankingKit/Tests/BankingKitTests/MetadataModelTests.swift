import BankingAPI
import BankingAPITestSupport
import Foundation
import Synchronization
import Testing

@testable import BankingKit

@MainActor
struct MetadataModelTests {
    private let path = "/api/accounts/\(accountID)/transactions/7/metadata"

    /// Signs in, then answers each metadata request with the next step.
    private func setUp(_ steps: [@Sendable () throws -> (Int, String)]) async throws -> (FakeServer, MetadataModel) {
        let remaining = Mutex(steps)
        let server = FakeServer { request in
            if request.path == "/api/login" { return (200, tokensJSON("t")) }
            return try remaining.withLock { $0.removeFirst() }()
        }
        let service = server.service()
        try await service.signIn(email: "a@b.c", password: "password")
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let transaction = try decoder.decode(Transaction.self, from: Data(transactionJSON(id: 7).utf8))
        return (server, MetadataModel(transaction: transaction, service: service))
    }

    private nonisolated static func json(_ category: String, _ note: String) -> String {
        #"{"transactionId":7,"accountId":"\#(accountID)","category":"\#(category)","note":"\#(note)"}"#
    }

    @Test func changesAreLoadedAndSaved() async throws {
        let (server, model) = try await setUp([
            { (200, Self.json("Food", "Lunch")) }, { (200, Self.json("Travel", "Lunch")) },
        ])
        await model.load()
        #expect(model.category == "Food")
        #expect(model.note == "Lunch")
        #expect(!model.canSave)

        model.category = "Travel"
        #expect(model.canSave)
        // Loading again must not replace what was typed.
        await model.load()
        #expect(model.category == "Travel")

        await model.save()
        #expect(model.state == .saved(.init(transactionId: 7, accountId: accountID, category: "Travel", note: "Lunch")))
        #expect(server.requests(to: path).map(\.method) == [.get, .put])
    }

    @Test func nothingIsSavedUntilLoadingWorks() async throws {
        let (server, model) = try await setUp([
            { (500, errorJSON("Broken")) }, { (200, Self.json("Food", "")) },
        ])
        await model.load()
        #expect(model.state == .failed(problem: "Broken"))
        model.category = "Travel"
        await model.save()
        #expect(server.requests(to: path).count == 1)

        await model.load()
        #expect(model.state == .editing(problem: nil))
        #expect(model.category == "Food")
    }

    @Test func failedSaveKeepsWhatWasTyped() async throws {
        let (_, model) = try await setUp([
            { (200, Self.json("", "")) }, { throw URLError(.timedOut) }, { (200, Self.json("Food", "")) },
        ])
        await model.load()
        model.category = "Food"
        await model.save()
        guard case .editing(.some) = model.state else { Issue.record("Unexpected \(model.state)"); return }
        #expect(model.category == "Food")
        await model.save()
        #expect(model.state == .saved(.init(transactionId: 7, accountId: accountID, category: "Food", note: "")))
    }

    @Test func lengthIsLimited() async throws {
        let (_, model) = try await setUp([{ (200, Self.json("", "")) }])
        await model.load()
        model.category = String(repeating: "a", count: 50) + " "
        model.note = String(repeating: "b", count: 500)
        #expect(model.canSave)
        model.note += "b"
        #expect(!model.canSave)
        #expect(model.lengthProblem?.contains("500") == true)
        model.category += "a"
        #expect(model.lengthProblem?.contains("50 ") == true)
    }
}
