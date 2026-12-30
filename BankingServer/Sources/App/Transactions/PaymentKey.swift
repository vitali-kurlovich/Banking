import FluentKit
import Foundation
import Hummingbird
import SQLKit

/// Identifies one intended payment, so that sending it again does not pay again.
struct PaymentKey: Sendable {
    let userID: UUID
    let value: String

    init(_ value: String, user: CurrentUser) throws {
        guard (1...255).contains(value.utf8.count), value.utf8.allSatisfy({ (0x21...0x7E).contains($0) }) else {
            throw HTTPError(
                .badRequest, message: "Idempotency-Key must be 1 to 255 visible ASCII characters without spaces")
        }
        self.userID = user.id
        self.value = value
    }

    /// Reserve the key for this request. Returns the original transaction if it was already paid.
    ///
    /// Call this first inside the payment's database transaction. The insert takes the write lock, so of two
    /// identical requests the second waits for the first. If the payment fails, the key is rolled back with it.
    func reserve(for request: String, on db: any Database) async throws -> AccountTransaction? {
        struct Inserted: Decodable { let key: String }
        let inserted = try await db.sql().raw(
            """
            INSERT INTO payment_keys (user_id, key, request, created_at)
            VALUES (\(bind: userID), \(bind: value), \(bind: request), \(bind: Date()))
            ON CONFLICT (user_id, key) DO NOTHING
            RETURNING key
            """
        ).first(decoding: Inserted.self)
        if inserted != nil { return nil }

        struct Existing: Decodable {
            let request: String
            let transaction_id: Int
        }
        let existing = try await db.sql().raw(
            """
            SELECT request, transaction_id FROM payment_keys
            WHERE user_id = \(bind: userID) AND key = \(bind: value)
            """
        ).first(decoding: Existing.self)
        guard let existing, let transaction = try await AccountTransaction.find(existing.transaction_id, on: db) else {
            throw HTTPError(.internalServerError)
        }
        guard existing.request == request else {
            throw HTTPError(.unprocessableContent, message: "This Idempotency-Key was already used for a different payment")
        }
        return transaction
    }

    func complete(with transaction: AccountTransaction, on db: any Database) async throws {
        try await db.sql().raw(
            """
            UPDATE payment_keys SET transaction_id = \(bind: try transaction.requireID())
            WHERE user_id = \(bind: userID) AND key = \(bind: value)
            """
        ).run()
    }
}

/// Keys are kept for good: forgetting one would let a late retry pay again.
struct CreatePaymentKeys: AsyncMigration {
    func prepare(on database: Database) async throws {
        try await database.schema("payment_keys")
            .field("user_id", .uuid, .required, .references(User.schema, "id"))
            .field("key", .string, .required)
            .field("request", .string, .required)
            .field("transaction_id", .int, .references(AccountTransaction.schema, "id"))
            .field("created_at", .datetime, .required)
            .unique(on: "user_id", "key")
            .create()
    }

    func revert(on database: Database) async throws {
        try await database.schema("payment_keys").delete()
    }
}
