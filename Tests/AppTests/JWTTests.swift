import Foundation
import Hummingbird
import HummingbirdTesting
import JWTKit
import Testing

@testable import App

@Suite struct JWTTests {
    private static let secret = "test-secret-that-is-at-least-32-bytes"

    private func withClient(_ body: @escaping @Sendable (any TestClientProtocol) async throws -> Void) async throws {
        try await testApplication(jwtSecret: Self.secret).test(.router) { try await body($0) }
    }

    private func status(_ client: any TestClientProtocol, bearer token: String) async throws -> HTTPResponse.Status {
        try await client.execute(uri: "/api/accounts", method: .get, headers: [.authorization: "Bearer \(token)"]).status
    }

    private func refresh(_ client: any TestClientProtocol, _ token: String) async throws -> TestResponse {
        let body = ByteBuffer(string: #"{"refreshToken":"\#(token)"}"#)
        return try await client.execute(uri: "/api/refresh", method: .post, body: body)
    }

    private func payload(of token: String) throws -> AccessTokenPayload {
        var part = String(token.split(separator: ".")[1])
            .replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        part += String(repeating: "=", count: (4 - part.count % 4) % 4)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return try decoder.decode(AccessTokenPayload.self, from: try #require(Data(base64Encoded: part)))
    }

    @Test func forgedTokensAreRejected() async throws {
        try await withClient { client in
            let anna = try await SignedInClient(client)
            let real = try await status(client, bearer: anna.token)
            #expect(real == .ok)
            let claims = try payload(of: anna.token)

            // The same claims signed with another secret.
            let otherKeys = JWTKeyCollection()
            await otherKeys.add(hmac: HMACKey(from: "another-secret-that-is-at-least-32-bytes"), digestAlgorithm: .sha256)
            let otherSecret = try await otherKeys.sign(claims)

            // The right secret, but the token is for another service or issuer, or has expired.
            let keys = JWTKeyCollection()
            await keys.add(hmac: HMACKey(from: Self.secret), digestAlgorithm: .sha256)
            func signed(iss: String = "banking", aud: String = "banking-api", exp: TimeInterval = 60) async throws -> String {
                try await keys.sign(AccessTokenPayload(
                    sub: claims.sub, sid: claims.sid, iss: .init(value: iss), aud: .init(value: [aud]),
                    iat: claims.iat, exp: .init(value: Date().addingTimeInterval(exp))))
            }
            let control = try await status(client, bearer: signed())
            #expect(control == .ok)

            // No signature at all: {"alg":"none","typ":"JWT"}.
            let parts = anna.token.split(separator: ".")
            let unsigned = "eyJhbGciOiJub25lIiwidHlwIjoiSldUIn0.\(parts[1])."

            let forged = [
                otherSecret, unsigned, "\(parts[0]).\(parts[1]).", try await signed(iss: "other"),
                try await signed(aud: "other"), try await signed(exp: -5), anna.refreshToken,
            ]
            for (index, token) in forged.enumerated() {
                let result = try await status(client, bearer: token)
                #expect(result == .unauthorized, "forged token \(index)")
            }
        }
    }

    @Test func refreshReplacesTheRefreshToken() async throws {
        try await withClient { client in
            let anna = try await SignedInClient(client)
            let response = try await refresh(client, anna.refreshToken)
            #expect(response.status == .ok)
            let session = try SignedInClient.decodeSession(response)
            #expect(session.refreshToken != anna.refreshToken)
            let fresh = try await status(client, bearer: session.token)
            #expect(fresh == .ok)

            let reused = try await refresh(client, anna.refreshToken)
            #expect(reused.status == .unauthorized)
            let again = try await refresh(client, session.refreshToken)
            #expect(again.status == .ok)
        }
    }

    @Test func refreshTokenWorksOnceUnderConcurrency() async throws {
        try await withClient { client in
            let anna = try await SignedInClient(client)
            var statuses: [HTTPResponse.Status] = []
            try await withThrowingTaskGroup(of: HTTPResponse.Status.self) { group in
                for _ in 0..<5 { group.addTask { try await refresh(client, anna.refreshToken).status } }
                for try await status in group { statuses.append(status) }
            }
            #expect(statuses.filter { $0 == .ok }.count == 1)
        }
    }

    @Test func logoutCancelsBothTokens() async throws {
        try await withClient { client in
            let anna = try await SignedInClient(client)
            let logout = try await anna.execute(uri: "/api/logout", method: .post)
            #expect(logout.status == .noContent)
            let access = try await status(client, bearer: anna.token)
            #expect(access == .unauthorized)
            let refreshed = try await refresh(client, anna.refreshToken)
            #expect(refreshed.status == .unauthorized)
        }
    }

    @Test func tokenHasNoPersonalData() async throws {
        try await withClient { client in
            let anna = try await SignedInClient(client)
            let payload = try payload(of: anna.token)
            #expect(UUID(uuidString: payload.sub.value) != nil)
            #expect(abs(payload.exp.value.timeIntervalSinceNow - 15 * 60) < 10)
            let part = String(anna.token.split(separator: ".")[1])
            #expect(!part.contains(Data("anna".utf8).base64EncodedString().prefix(5)))
        }
    }

    @Test func shortSecretsAreRefused() async throws {
        await #expect(throws: AuthSetupError.self) { _ = try await AccessTokens(secret: "short") }
    }
}
