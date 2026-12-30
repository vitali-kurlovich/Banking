import FluentKit
import Foundation

final class User: Model, @unchecked Sendable {
    static let schema = "users"

    @ID(key: .id)
    var id: UUID?

    /// Always lowercase.
    @Field(key: "email")
    var email: String

    @Field(key: "password_hash")
    var passwordHash: String

    @Timestamp(key: "created_at", on: .create)
    var createdAt: Date?

    init() {}

    init(email: String, passwordHash: String) {
        self.email = email
        self.passwordHash = passwordHash
    }
}

/// A signed-in browser or API client. Only a hash of the token is stored, so a leaked database
/// cannot be used to sign in.
final class Session: Model, @unchecked Sendable {
    static let schema = "sessions"

    @ID(key: .id)
    var id: UUID?

    @Field(key: "token_hash")
    var tokenHash: String

    @Field(key: "user_id")
    var userID: UUID

    @Field(key: "expires_at")
    var expiresAt: Date

    init() {}

    init(tokenHash: String, userID: UUID, expiresAt: Date) {
        self.tokenHash = tokenHash
        self.userID = userID
        self.expiresAt = expiresAt
    }
}

struct CreateUsers: AsyncMigration {
    func prepare(on database: Database) async throws {
        try await database.schema(User.schema)
            .id()
            .field("email", .string, .required)
            .field("password_hash", .string, .required)
            .field("created_at", .datetime)
            .unique(on: "email")
            .create()
    }

    func revert(on database: Database) async throws {
        try await database.schema(User.schema).delete()
    }
}

struct CreateSessions: AsyncMigration {
    func prepare(on database: Database) async throws {
        try await database.schema(Session.schema)
            .id()
            .field("token_hash", .string, .required)
            .field("user_id", .uuid, .required, .references(User.schema, "id", onDelete: .cascade))
            .field("expires_at", .datetime, .required)
            .unique(on: "token_hash")
            .create()
    }

    func revert(on database: Database) async throws {
        try await database.schema(Session.schema).delete()
    }
}

/// Accounts created before login existed have no user until they are claimed.
struct AddUserToAccounts: AsyncMigration {
    func prepare(on database: Database) async throws {
        try await database.schema(Account.schema)
            .field("user_id", .uuid, .references(User.schema, "id"))
            .update()
    }

    func revert(on database: Database) async throws {
        try await database.schema(Account.schema).deleteField("user_id").update()
    }
}
