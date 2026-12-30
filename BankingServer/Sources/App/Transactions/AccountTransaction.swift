import FluentKit
import Foundation
import SQLKit

/// One change to one account's balance. Rows are only ever added, never edited.
/// A transfer adds two rows, one per account, sharing a `transferID`.
final class AccountTransaction: Model, @unchecked Sendable {
    static let schema = "transactions"

    enum Kind: String, Codable, Sendable {
        case deposit
        case transferOut = "transfer_out"
        case transferIn = "transfer_in"
    }

    /// Increases with every row, so it also gives the order in which changes happened.
    @ID(custom: "id", generatedBy: .database)
    var id: Int?

    @Field(key: "account_id")
    var accountID: UUID

    @Field(key: "kind")
    var kind: Kind

    /// Signed change in the currency's smallest unit; negative for money leaving the account.
    @Field(key: "amount_minor")
    var amountMinor: Int64

    @Field(key: "balance_after_minor")
    var balanceAfterMinor: Int64

    @OptionalField(key: "transfer_id")
    var transferID: UUID?

    /// The other account in a transfer.
    @OptionalField(key: "counterparty_id")
    var counterpartyID: UUID?

    @Timestamp(key: "created_at", on: .create)
    var createdAt: Date?

    init() {}

    init(
        accountID: UUID,
        kind: Kind,
        amountMinor: Int64,
        balanceAfterMinor: Int64,
        transferID: UUID? = nil,
        counterpartyID: UUID? = nil
    ) {
        self.accountID = accountID
        self.kind = kind
        self.amountMinor = amountMinor
        self.balanceAfterMinor = balanceAfterMinor
        self.transferID = transferID
        self.counterpartyID = counterpartyID
    }

    /// Returns nil if the transaction belongs to another account. Check first that the account is the user's.
    static func find(_ id: Int, in accountID: UUID, on db: any Database) async throws -> AccountTransaction? {
        try await query(on: db).filter(\.$id == id).filter(\.$accountID == accountID).first()
    }
}

struct CreateTransactions: AsyncMigration {
    func prepare(on database: Database) async throws {
        try await database.schema(AccountTransaction.schema)
            .field("id", .int, .identifier(auto: true))
            .field("account_id", .uuid, .required, .references(Account.schema, "id"))
            .field("kind", .string, .required)
            .field("amount_minor", .int64, .required)
            .field("balance_after_minor", .int64, .required)
            .field("transfer_id", .uuid)
            .field("counterparty_id", .uuid, .references(Account.schema, "id"))
            .field("created_at", .datetime)
            .create()
        try await database.sql()
            .create(index: "transactions_account_id_id")
            .on(AccountTransaction.schema)
            .column("account_id")
            .column("id")
            .run()
    }

    func revert(on database: Database) async throws {
        try await database.schema(AccountTransaction.schema).delete()
    }
}
