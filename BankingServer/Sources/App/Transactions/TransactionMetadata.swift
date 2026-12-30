import FluentKit
import Foundation
import SQLKit

/// A description of one transaction, kept apart from the transaction itself, whose row is never edited.
final class TransactionMetadata: Model, @unchecked Sendable {
    static let schema = "transaction_metadata"

    @ID(custom: "id", generatedBy: .database)
    var id: Int?

    /// Unique, so a transaction has at most one metadata row.
    @Field(key: "transaction_id")
    var transactionID: Int

    @Field(key: "category")
    var category: String

    @Field(key: "note")
    var note: String

    /// When the category and note were last saved.
    @Timestamp(key: "update_date", on: .update)
    var updateDate: Date?

    init() {}

    init(transactionID: Int, category: String, note: String) {
        self.transactionID = transactionID
        self.category = category
        self.note = note
    }

    static func find(transactionID: Int, on db: any Database) async throws -> TransactionMetadata? {
        try await query(on: db).filter(\.$transactionID == transactionID).first()
    }

    /// Metadata of the given transactions, by transaction id. Those without any are left out.
    static func find(
        for transactions: some Sequence<AccountTransaction>, on db: any Database
    ) async throws -> [Int: TransactionMetadata] {
        let ids = try transactions.map { try $0.requireID() }
        let found = try await query(on: db).filter(\.$transactionID ~~ ids).all()
        return Dictionary(uniqueKeysWithValues: found.map { ($0.transactionID, $0) })
    }

    /// Creates the row or replaces the existing one, in one statement so that simultaneous requests cannot collide.
    func save(replacingOn db: any Database) async throws {
        let now = Date()
        try await db.sql().raw(
            """
            INSERT INTO transaction_metadata (transaction_id, category, note, update_date)
            VALUES (\(bind: transactionID), \(bind: category), \(bind: note), \(bind: now))
            ON CONFLICT (transaction_id) DO UPDATE
            SET category = excluded.category, note = excluded.note, update_date = excluded.update_date
            """
        ).run()
        updateDate = now
    }
}

extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

struct CreateTransactionMetadata: AsyncMigration {
    func prepare(on database: Database) async throws {
        try await database.schema(TransactionMetadata.schema)
            .field("id", .int, .identifier(auto: false), .references(AccountTransaction.schema, "id"))
            .field("category", .string, .required)
            .field("note", .string, .required)
            .create()
    }

    func revert(on database: Database) async throws {
        try await database.schema(TransactionMetadata.schema).delete()
    }
}

/// Gives metadata its own `id` and adds `transaction_id` and `update_date`. Before this, `id` was the transaction's.
/// SQLite cannot add such columns to an existing table, so the table is rebuilt and its rows are copied.
struct AddTransactionIDToMetadata: AsyncMigration {
    func prepare(on database: Database) async throws {
        try await database.transaction { db in
            try await db.sql().raw("ALTER TABLE transaction_metadata RENAME TO transaction_metadata_old").run()
            try await db.schema(TransactionMetadata.schema)
                .field("id", .int, .identifier(auto: true))
                .field("transaction_id", .int, .required, .references(AccountTransaction.schema, "id"))
                .field("category", .string, .required)
                .field("note", .string, .required)
                .field("update_date", .datetime, .required)
                .unique(on: "transaction_id")
                .create()
            // The real time of the last change is unknown, so use the time of the migration.
            try await db.sql().raw(
                """
                INSERT INTO transaction_metadata (transaction_id, category, note, update_date)
                SELECT id, category, note, \(bind: Date()) FROM transaction_metadata_old ORDER BY id
                """
            ).run()
            try await db.sql().raw("DROP TABLE transaction_metadata_old").run()
        }
    }

    func revert(on database: Database) async throws {
        try await database.transaction { db in
            try await db.sql().raw("ALTER TABLE transaction_metadata RENAME TO transaction_metadata_new").run()
            try await CreateTransactionMetadata().prepare(on: db)
            try await db.sql().raw(
                """
                INSERT INTO transaction_metadata (id, category, note)
                SELECT transaction_id, category, note FROM transaction_metadata_new
                """
            ).run()
            try await db.sql().raw("DROP TABLE transaction_metadata_new").run()
        }
    }
}
