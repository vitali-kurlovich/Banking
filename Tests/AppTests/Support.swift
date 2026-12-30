import Foundation
import Hummingbird
import HummingbirdTesting

@testable import App

/// Uses the cheapest password hashing, which would be unsafe outside tests.
func testApplication(_ database: DatabaseLocation = .memory) async throws -> some ApplicationProtocol {
    try await buildApplication(
        hostname: "127.0.0.1", port: 0, database: database, logLevel: .critical, passwordCost: 4)
}

/// Sends the token both ways: as a bearer token for the API and as a cookie for the web pages.
struct SignedInClient: Sendable {
    let client: any TestClientProtocol
    let token: String

    /// Registers the user, or signs in if they already exist.
    init(_ client: any TestClientProtocol, email: String = "anna@example.com") async throws {
        let body = ByteBuffer(string: #"{"email":"\#(email)","password":"correct horse"}"#)
        var response = try await client.execute(uri: "/api/register", method: .post, body: body)
        if response.status == .conflict {
            response = try await client.execute(uri: "/api/login", method: .post, body: body)
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        self.token = try decoder.decode(Components.Schemas.Session.self, from: Data(buffer: response.body)).token
        self.client = client
    }

    func execute(
        uri: String,
        method: HTTPRequest.Method,
        headers: HTTPFields = [:],
        body: ByteBuffer? = nil
    ) async throws -> TestResponse {
        var headers = headers
        headers[.authorization] = "Bearer \(token)"
        headers[.cookie] = "\(SessionCookie.name)=\(token)"
        return try await client.execute(uri: uri, method: method, headers: headers, body: body)
    }
}
