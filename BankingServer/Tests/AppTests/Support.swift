import Foundation
import FluentKit
import HTTPTypes
import Hummingbird
import HummingbirdTesting

@testable import App

/// Uses the cheapest password hashing, which would be unsafe outside tests.
func testApplication(
    _ database: DatabaseLocation = .memory,
    jwtSecret: String? = nil,
    mockTransactions: Bool = false,
    responseDelay: Duration = .zero
) async throws -> some ApplicationProtocol {
    try await buildApplication(
        hostname: "127.0.0.1", port: 0, database: database, logLevel: .critical, passwordCost: 4,
        jwtSecret: jwtSecret, mockTransactions: mockTransactions, responseDelay: responseDelay)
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
        let idempotencyKey = HTTPField.Name("Idempotency-Key")!
        if method == .post, headers[idempotencyKey] == nil { headers[idempotencyKey] = UUID().uuidString }
        headers[.cookie] = "\(SessionCookie.name)=\(refreshToken)"
        return try await client.execute(uri: uri, method: method, headers: headers, body: body)
    }
}

extension Ledger {
    /// Makes a payment with a new key, as the account's own user.
    func deposit(_ amount: Int64, to id: UUID) async throws -> AccountTransaction {
        try await deposit(amount, to: id, key: newKey(id)).transaction
    }

    func transfer(_ amount: Int64, from sender: UUID, to recipient: UUID) async throws -> AccountTransaction {
        try await transfer(amount, from: sender, to: recipient, key: newKey(sender)).transaction
    }

    private func newKey(_ accountID: UUID) async throws -> PaymentKey {
        guard let userID = try await Account.find(accountID, on: fluent.db())?.userID else { throw CancellationError() }
        return try PaymentKey(UUID().uuidString, user: CurrentUser(id: userID, email: ""))
    }
}
