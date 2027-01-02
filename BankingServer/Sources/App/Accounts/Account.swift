import FluentKit
import Foundation

final class Account: Model, @unchecked Sendable {
    static let schema = "accounts"

    @ID(key: .id)
    var id: UUID?

    @Field(key: "owner")
    var owner: String

    /// The user who can see and spend from the account. Nil for accounts older than login.
    @OptionalField(key: "user_id")
    var userID: UUID?

    /// ISO 4217 style code, e.g. "USD".
    @Field(key: "currency")
    var currency: String

    /// Balance in the currency's smallest unit (cents for USD), so money is never a floating-point value.
    @Field(key: "balance_minor")
    var balanceMinor: Int64

    /// When the balance last changed. Nil if it never has. Set by `Ledger`.
    @OptionalField(key: "balance_update_date")
    var balanceUpdateDate: Date?

    @Timestamp(key: "created_at", on: .create)
    var createdAt: Date?

    init() {}

    init(owner: String, currency: String, userID: UUID) {
        self.userID = userID
        self.owner = owner
        self.currency = currency
        self.balanceMinor = 0
    }

    /// Returns nil both for unknown accounts and for other people's, so callers cannot tell them apart.
    static func find(_ id: UUID, ownedBy user: CurrentUser, on db: any Database) async throws -> Account? {
        try await query(on: db).filter(\.$id == id).filter(\.$userID == user.id).first()
    }

    /// Oldest first.
    static func all(ownedBy userID: UUID, on db: any Database) async throws -> [Account] {
        try await query(on: db).filter(\.$userID == userID).sort(\.$createdAt).all()
    }
}

struct CreateAccounts: AsyncMigration {
    func prepare(on database: Database) async throws {
        try await database.schema(Account.schema)
            .id()
            .field("owner", .string, .required)
            .field("currency", .string, .required)
            .field("balance_minor", .int64, .required)
            .field("created_at", .datetime)
            .create()
    }

    func revert(on database: Database) async throws {
        try await database.schema(Account.schema).delete()
    }
}

/// Existing accounts get the time of their latest transaction.
struct AddBalanceUpdateDateToAccounts: AsyncMigration {
    func prepare(on database: Database) async throws {
        try await database.transaction { db in
            try await db.schema(Account.schema).field("balance_update_date", .datetime).update()
            try await db.sql().raw(
                """
                UPDATE accounts SET balance_update_date = (
                    SELECT created_at FROM transactions WHERE account_id = accounts.id ORDER BY id DESC LIMIT 1
                )
                """
            ).run()
        }
    }

    func revert(on database: Database) async throws {
        try await database.schema(Account.schema).deleteField("balance_update_date").update()
    }
}
