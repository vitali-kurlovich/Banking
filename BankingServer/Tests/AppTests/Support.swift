import Foundation
import Hummingbird
import HummingbirdTesting

@testable import App

/// Uses the cheapest password hashing, which would be unsafe outside tests.
func testApplication(
    _ database: DatabaseLocation = .memory,
    jwtSecret: String? = nil
) async throws -> some ApplicationProtocol {
    try await buildApplication(
        hostname: "127.0.0.1", port: 0, database: database, logLevel: .critical, passwordCost: 4,
        jwtSecret: jwtSecret)
}

/// Sends both credentials: the JWT for the API and the session cookie for the web pages.
struct SignedInClient: Sendable {
    let client: any TestClientProtocol
    let token: String
    let refreshToken: String

    /// Registers the user, or signs in if they already exist.
    init(_ client: any TestClientProtocol, email: String = "anna@example.com") async throws {
        let body = ByteBuffer(string: #"{"email":"\#(email)","password":"correct horse"}"#)
        var response = try await client.execute(uri: "/api/register", method: .post, body: body)
        if response.status == .conflict {
            response = try await client.execute(uri: "/api/login", method: .post, body: body)
        }
        let session = try Self.decodeSession(response)
        self.token = session.token
        self.refreshToken = session.refreshToken
        self.client = client
    }

    static func decodeSession(_ response: TestResponse) throws -> Components.Schemas.Session {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(Components.Schemas.Session.self, from: Data(buffer: response.body))
    }

    func execute(
        uri: String,
        method: HTTPRequest.Method,
        headers: HTTPFields = [:],
        body: ByteBuffer? = nil
    ) async throws -> TestResponse {
        var headers = headers
        headers[.authorization] = "Bearer \(token)"
        headers[.cookie] = "\(SessionCookie.name)=\(refreshToken)"
        return try await client.execute(uri: uri, method: method, headers: headers, body: body)
    }
}
