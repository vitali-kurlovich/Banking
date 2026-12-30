import Foundation
import JWTKit

/// Claims in the JWT that API clients send with each request.
struct AccessTokenPayload: JWTPayload {
    static let issuer = "banking"
    static let audience = "banking-api"

    /// User id.
    let sub: SubjectClaim
    /// Session id. Lets signing out cancel the token before it expires.
    let sid: UUID
    let iss: IssuerClaim
    let aud: AudienceClaim
    let iat: IssuedAtClaim
    let exp: ExpirationClaim

    func verify(using algorithm: some JWTAlgorithm) async throws {
        try exp.verifyNotExpired()
        try aud.verifyIntendedAudience(includes: Self.audience)
        guard iss.value == Self.issuer else {
            throw JWTError.claimVerificationFailure(failedClaim: iss, reason: "unexpected issuer")
        }
    }
}

struct AccessToken: Sendable {
    let token: String
    let expiresAt: Date
}

/// Signs and checks JWTs with HMAC-SHA256.
struct AccessTokens: Sendable {
    private let keys = JWTKeyCollection()
    private let lifetime: TimeInterval

    /// - Parameter secret: At least 32 bytes. Pass nil for a random secret, which makes existing access tokens
    ///   stop working when the app restarts; clients then use their refresh token.
    init(secret: String?, lifetime: TimeInterval = 15 * 60) async throws {
        self.lifetime = lifetime
        let key: Data
        if let secret {
            key = Data(secret.utf8)
            guard key.count >= 32 else {
                throw AuthSetupError(description: "JWT_SECRET must be at least 32 bytes. Create one with: openssl rand -hex 32")
            }
        } else {
            var generator = SystemRandomNumberGenerator()
            key = Data((0..<32).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
        }
        await keys.add(hmac: HMACKey(from: key), digestAlgorithm: .sha256)
    }

    func issue(userID: UUID, sessionID: UUID) async throws -> AccessToken {
        let now = Date()
        // JWT times are written in whole seconds.
        let expiresAt = Date(timeIntervalSince1970: (now.timeIntervalSince1970 + lifetime).rounded(.down))
        let payload = AccessTokenPayload(
            sub: .init(value: userID.uuidString),
            sid: sessionID,
            iss: .init(value: AccessTokenPayload.issuer),
            aud: .init(value: [AccessTokenPayload.audience]),
            iat: .init(value: now),
            exp: .init(value: expiresAt)
        )
        return AccessToken(token: try await keys.sign(payload), expiresAt: expiresAt)
    }

    /// Returns nil unless the token was signed by this app, is meant for this API and has not expired.
    func verify(_ token: String) async -> AccessTokenPayload? {
        try? await keys.verify(token, as: AccessTokenPayload.self)
    }
}
