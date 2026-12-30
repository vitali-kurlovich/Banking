import FluentKit
import Foundation

final class Account: Model, @unchecked Sendable {
    static let schema = "accounts"

    @ID(key: .id)
    var id: UUID?

    @Field(key: "owner")
    var owner: String

    /// ISO 4217 style code, e.g. "USD".
    @Field(key: "currency")
    var currency: String

    /// Balance in the currency's smallest unit (cents for USD), so money is never a floating-point value.
    @Field(key: "balance_minor")
    var balanceMinor: Int64

    @Timestamp(key: "created_at", on: .create)
    var createdAt: Date?

    init() {}

    init(owner: String, currency: String) {
        self.owner = owner
        self.currency = currency
        self.balanceMinor = 0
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
