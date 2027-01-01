import Foundation
import Hummingbird
import HummingbirdTesting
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
            #expect(created.balance == .init(balanceMinor: 0, currency: "USD"))

            let fetched = try await client.execute(uri: "/api/accounts/\(created.id)", method: .get)
            let fetchedAccount = try decode(Components.Schemas.Account.self, fetched)
            #expect(fetchedAccount.id == created.id)

            let list = try await client.execute(uri: "/api/accounts", method: .get)
            let accounts = try decode([Components.Schemas.Account].self, list)
            #expect(accounts.map(\.id) == [created.id])
        }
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
