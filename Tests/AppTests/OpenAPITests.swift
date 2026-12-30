import Foundation
import Hummingbird
import HummingbirdTesting
import Testing

@testable import App

@Suite struct OpenAPITests {
    private func withClient(_ body: @escaping @Sendable (any TestClientProtocol) async throws -> Void) async throws {
        let app = try await buildApplication(hostname: "127.0.0.1", port: 0, database: .memory, logLevel: .critical)
        try await app.test(.router) { try await body($0) }
    }

    private func message(_ response: TestResponse) throws -> String {
        try JSONDecoder().decode(Components.Schemas._Error.self, from: Data(buffer: response.body)).error.message
    }

    @Test func documentIsServed() async throws {
        try await withClient { client in
            let response = try await client.execute(uri: "/openapi.yaml", method: .get)
            #expect(response.status == .ok)
            #expect(response.headers[.contentType] == "application/yaml")
            #expect(String(buffer: response.body).hasPrefix("openapi: 3.1.0"))
        }
    }

    @Test(arguments: [
        (#"{"owner":"Anna"}"#, "currency is required"),
        (#"{"owner":1,"currency":"USD"}"#, "owner has the wrong type"),
        (#"{"owner":"","currency":"USD"}"#, "owner must be 1 to 100 characters"),
    ])
    func badRequestsExplainTheProblem(json: String, expected: String) async throws {
        try await withClient { client in
            let response = try await client.execute(
                uri: "/api/accounts", method: .post, body: ByteBuffer(string: json))
            #expect(response.status == .badRequest)
            let message = try message(response)
            #expect(message == expected)
        }
    }

    @Test func malformedAccountIDIsRejected() async throws {
        try await withClient { client in
            let response = try await client.execute(uri: "/api/accounts/not-a-uuid", method: .get)
            #expect(response.status == .badRequest)
        }
    }

    @Test func nonJSONBodyIsRejected() async throws {
        try await withClient { client in
            let response = try await client.execute(
                uri: "/api/accounts",
                method: .post,
                headers: [.contentType: "application/x-www-form-urlencoded"],
                body: ByteBuffer(string: #"{"owner":"Anna","currency":"USD"}"#)
            )
            #expect(response.status == .unsupportedMediaType)
        }
    }

    @Test func oversizedBodyIsRejected() async throws {
        try await withClient { client in
            let body = ByteBuffer(repeating: UInt8(ascii: " "), count: 3_000_000)
            let response = try await client.execute(uri: "/api/accounts", method: .post, body: body)
            #expect(response.status == .contentTooLarge)
        }
    }
}
