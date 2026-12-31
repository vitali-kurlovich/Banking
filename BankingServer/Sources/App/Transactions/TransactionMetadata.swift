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

    /// The transaction's account, repeated here to find an account's metadata without reading its transactions.
    @Field(key: "account_id")
    var accountID: UUID

    @Field(key: "category")
    var category: String

    @Field(key: "note")
    var note: String

    /// When the category and note were last saved.
    @Timestamp(key: "update_date", on: .update)
    var updateDate: Date?

    /// Increases with every save of any metadata, so event streams can find what is new. Set by `save(replacingOn:)`.
    @Field(key: "revision")
    var revision: Int

    init() {}

    init(for transaction: AccountTransaction, category: String, note: String) throws {
        self.transactionID = try transaction.requireID()
        self.accountID = transaction.accountID
        self.category = category
        self.note = note
        self.revision = 0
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

    /// Metadata of the account's transactions saved at `date` or later, oldest change first. Nil means all.
    static func list(in accountID: UUID, since date: Date?, on db: any Database) async throws -> [TransactionMetadata] {
        let query = query(on: db).filter(\.$accountID == accountID).sort(\.$revision)
        if let date { query.filter(\.$updateDate >= date) }
        return try await query.all()
    }

    static func latestRevision(on db: any Database) async throws -> Int {
        try await query(on: db).max(\.$revision) ?? 0
    }

    /// Metadata of the account's transactions saved after `revision`, oldest first.
    static func changes(
        in accountID: UUID, after revision: Int, limit: Int, on db: any Database
    ) async throws -> [TransactionMetadata] {
        try await query(on: db)
            .filter(\.$accountID == accountID)
            .filter(\.$revision > revision)
            .sort(\.$revision)
            .limit(limit)
            .all()
    }

    /// Creates the row or replaces the existing one, in one statement so that simultaneous requests cannot collide.
    /// Then notify `AccountChanges`, so that open streams send the change.
    func save(replacingOn db: any Database) async throws {
        let now = Date()
        try await db.sql().raw(
            """
            INSERT INTO transaction_metadata (transaction_id, account_id, category, note, update_date, revision)
            VALUES (\(bind: transactionID), \(bind: accountID), \(bind: category), \(bind: note), \(bind: now),
                (SELECT COALESCE(MAX(revision), 0) + 1 FROM transaction_metadata))
            ON CONFLICT (transaction_id) DO UPDATE
            SET category = excluded.category, note = excluded.note, update_date = excluded.update_date,
                revision = excluded.revision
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

struct AddRevisionToMetadata: AsyncMigration {
    func prepare(on database: Database) async throws {
        try await database.transaction { db in
            try await db.sql().raw(
                "ALTER TABLE transaction_metadata ADD COLUMN revision INTEGER NOT NULL DEFAULT 0"
            ).run()
            try await db.sql().raw("CREATE INDEX transaction_metadata_revision ON transaction_metadata (revision)").run()
        }
    }

    func revert(on database: Database) async throws {
        try await database.transaction { db in
            try await db.sql().raw("DROP INDEX transaction_metadata_revision").run()
            try await db.sql().raw("ALTER TABLE transaction_metadata DROP COLUMN revision").run()
        }
    }
}

/// Adds `account_id`, taken from each row's transaction. SQLite cannot add a required reference to an existing table,
/// so the table is rebuilt and its rows are copied.
struct AddAccountIDToMetadata: AsyncMigration {
    func prepare(on database: Database) async throws {
        try await database.transaction { db in
            try await db.sql().raw("ALTER TABLE transaction_metadata RENAME TO transaction_metadata_old").run()
            try await db.schema(TransactionMetadata.schema)
                .field("id", .int, .identifier(auto: true))
                .field("transaction_id", .int, .required, .references(AccountTransaction.schema, "id"))
                .field("account_id", .uuid, .required, .references(Account.schema, "id"))
                .field("category", .string, .required)
                .field("note", .string, .required)
                .field("update_date", .datetime, .required)
                .field("revision", .int, .required)
                .unique(on: "transaction_id")
                .create()
            try await db.sql().raw(
                """
                INSERT INTO transaction_metadata (id, transaction_id, account_id, category, note, update_date, revision)
                SELECT old.id, old.transaction_id, transactions.account_id, old.category, old.note, old.update_date,
                    old.revision
                FROM transaction_metadata_old AS old JOIN transactions ON transactions.id = old.transaction_id
                """
            ).run()
            // Also removes its index, whose name is used again below.
            try await db.sql().raw("DROP TABLE transaction_metadata_old").run()
            try await db.sql().raw("CREATE INDEX transaction_metadata_revision ON transaction_metadata (revision)").run()
            try await db.sql().raw(
                "CREATE INDEX transaction_metadata_account ON transaction_metadata (account_id, revision)"
            ).run()
        }
    }

    func revert(on database: Database) async throws {
        try await database.transaction { db in
            try await db.sql().raw("ALTER TABLE transaction_metadata RENAME TO transaction_metadata_new").run()
            try await db.schema(TransactionMetadata.schema)
                .field("id", .int, .identifier(auto: true))
                .field("transaction_id", .int, .required, .references(AccountTransaction.schema, "id"))
                .field("category", .string, .required)
                .field("note", .string, .required)
                .field("update_date", .datetime, .required)
                .field("revision", .int, .required)
                .unique(on: "transaction_id")
                .create()
            try await db.sql().raw(
                """
                INSERT INTO transaction_metadata (id, transaction_id, category, note, update_date, revision)
                SELECT id, transaction_id, category, note, update_date, revision FROM transaction_metadata_new
                """
            ).run()
            try await db.sql().raw("DROP TABLE transaction_metadata_new").run()
            try await db.sql().raw("CREATE INDEX transaction_metadata_revision ON transaction_metadata (revision)").run()
        }
    }
}
