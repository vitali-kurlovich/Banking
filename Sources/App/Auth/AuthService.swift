import Crypto
import FluentKit
import Foundation
import Hummingbird
import HummingbirdBcrypt
import HummingbirdFluent

struct CurrentUser: Sendable {
    let id: UUID
    let email: String
}

struct NewSession: Sendable {
    /// Sent to the client once and never stored.
    let token: String
    let expiresAt: Date
}

/// Registers users, checks passwords and manages sessions.
struct AuthService: Sendable {
    let fluent: Fluent
    /// Each step up doubles the time needed to check, or guess, a password.
    var passwordCost: UInt8 = 12
    var sessionLifetime: TimeInterval = 7 * 24 * 60 * 60

    func register(email: String, password: String) async throws -> NewSession {
        let email = Self.normalize(email)
        guard Self.isValid(email: email) else {
            throw HTTPError(.badRequest, message: "Enter a valid email address")
        }
        // bcrypt ignores everything after 72 bytes or a zero byte, so refuse such passwords.
        guard password.count >= 8, password.utf8.count <= 72, !password.utf8.contains(0) else {
            throw HTTPError(.badRequest, message: "Password must be at least 8 characters and at most 72 bytes")
        }
        let user = User(email: email, passwordHash: try await hash(password))
        do {
            try await user.create(on: fluent.db())
        } catch let error as any DatabaseError where error.isConstraintFailure {
            throw HTTPError(.conflict, message: "This email is already registered")
        }
        return try await startSession(for: user)
    }

    func login(email: String, password: String) async throws -> NewSession {
        let user = try await User.query(on: fluent.db()).filter(\.$email == Self.normalize(email)).first()
        guard let user else {
            // Take as long as a real check, so response times do not reveal which emails are registered.
            _ = try await hash(password)
            throw Self.wrongCredentials
        }
        let passwordHash = user.passwordHash
        let matches = try await NIOThreadPool.singleton.runIfActive {
            Bcrypt.verify(password, hash: passwordHash)
        }
        guard matches, !password.utf8.contains(0), password.utf8.count <= 72 else { throw Self.wrongCredentials }
        return try await startSession(for: user)
    }

    func logout(token: String) async throws {
        try await Session.query(on: fluent.db()).filter(\.$tokenHash == Self.hash(token: token)).delete()
    }

    /// Returns nil if the token is unknown or has expired.
    func user(forToken token: String) async throws -> CurrentUser? {
        let db = fluent.db()
        guard
            let session = try await Session.query(on: db)
                .filter(\.$tokenHash == Self.hash(token: token))
                .filter(\.$expiresAt > Date())
                .first(),
            let user = try await User.find(session.userID, on: db)
        else { return nil }
        return CurrentUser(id: try user.requireID(), email: user.email)
    }

    /// Give accounts created before login existed to a registered user. Returns how many were claimed.
    func claimUnownedAccounts(email: String) async throws -> Int {
        let email = Self.normalize(email)
        return try await fluent.db().transaction { db in
            guard let user = try await User.query(on: db).filter(\.$email == email).first() else {
                throw AuthSetupError(description: "No user is registered as \(email). Register first, then claim accounts.")
            }
            let accounts = try await Account.query(on: db).filter(\.$userID == nil).all()
            for account in accounts {
                account.userID = try user.requireID()
                try await account.update(on: db)
            }
            return accounts.count
        }
    }

    // MARK: - Helpers

    private static let wrongCredentials = HTTPError(.unauthorized, message: "Wrong email or password")

    private func startSession(for user: User) async throws -> NewSession {
        let userID = try user.requireID()
        var generator = SystemRandomNumberGenerator()
        let token = Self.hex((0..<32).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
        let expiresAt = Date().addingTimeInterval(sessionLifetime)
        let db = fluent.db()
        try await Session.query(on: db).filter(\.$expiresAt <= Date()).delete()
        try await Session(tokenHash: Self.hash(token: token), userID: userID, expiresAt: expiresAt).create(on: db)
        return NewSession(token: token, expiresAt: expiresAt)
    }

    /// bcrypt is slow on purpose, so it runs off the threads that serve requests.
    private func hash(_ password: String) async throws -> String {
        let cost = passwordCost
        return try await NIOThreadPool.singleton.runIfActive { Bcrypt.hash(password, cost: cost) }
    }

    /// Tokens are long and random, so unlike passwords they are safe with a fast hash.
    static func hash(token: String) -> String {
        hex(SHA256.hash(data: Data(token.utf8)))
    }

    private static func hex(_ bytes: some Sequence<UInt8>) -> String {
        bytes.map { byte in
            let digits = String(byte, radix: 16)
            return digits.count == 1 ? "0" + digits : digits
        }.joined()
    }

    private static func normalize(_ email: String) -> String {
        email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private static func isValid(email: String) -> Bool {
        let parts = email.split(separator: "@", omittingEmptySubsequences: false)
        return parts.count == 2 && parts.allSatisfy { !$0.isEmpty } && email.utf8.count <= 254
            && !email.contains { $0.isWhitespace }
    }
}

struct AuthSetupError: Error, CustomStringConvertible {
    let description: String
}
