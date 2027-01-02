import FluentKit
import Foundation
import Hummingbird
import HummingbirdFluent
import SQLKit

/// The only place that changes balances. Every change is saved together with its transaction row,
/// or not at all.
///
/// Each operation starts by reserving its `PaymentKey`. That takes SQLite's write lock before anything
/// is read, so concurrent requests cannot both spend the same money. Keep a write as the first step.
struct Ledger: Sendable {
    struct Payment: Sendable {
        let transaction: AccountTransaction
        /// True if this payment was already made earlier, so no money moved this time.
        let isRepeat: Bool
    }

    /// Largest integer that JSON clients such as JavaScript represent exactly (2^53 - 1).
    static let maxBalanceMinor: Int64 = 9_007_199_254_740_991

    let fluent: Fluent
    /// Told about changes only after they are saved.
    let changes: AccountChanges

    func deposit(_ amount: Int64, to accountID: UUID, key: PaymentKey) async throws -> Payment {
        try validate(amount)
        let (payment, userID) = try await fluent.db().transaction { db -> (Payment, UUID?) in
            if let original = try await key.reserve(for: "deposit \(amount) to \(accountID)", on: db) {
                return (Payment(transaction: original, isRepeat: true), nil)
            }
            let account = try await credit(amount, to: accountID, currency: nil, on: db)
            let transaction = AccountTransaction(
                accountID: accountID,
                kind: .deposit,
                amountMinor: amount,
                balanceAfterMinor: account.balance_minor
            )
            try await transaction.create(on: db)
            try await key.complete(with: transaction, on: db)
            return (Payment(transaction: transaction, isRepeat: false), account.user_id)
        }
        if !payment.isRepeat { changes.notify(accountID, userID) }
        return payment
    }

    /// Returns the sender's side of the transfer.
    func transfer(
        _ amount: Int64,
        from senderID: UUID,
        to recipientID: UUID,
        key: PaymentKey
    ) async throws -> Payment {
        try validate(amount)
        guard senderID != recipientID else {
            throw HTTPError(.badRequest, message: "Cannot transfer to the same account")
        }
        let (payment, senderUserID, recipientUserID) = try await fluent.db().transaction {
            db -> (Payment, UUID?, UUID?) in
            let request = "transfer \(amount) from \(senderID) to \(recipientID)"
            if let original = try await key.reserve(for: request, on: db) {
                return (Payment(transaction: original, isRepeat: true), nil, nil)
            }
            let sender = try await debit(amount, from: senderID, on: db)
            let recipient = try await credit(amount, to: recipientID, currency: sender.currency, on: db)
            let transferID = UUID()
            let outgoing = AccountTransaction(
                accountID: senderID,
                kind: .transferOut,
                amountMinor: -amount,
                balanceAfterMinor: sender.balance_minor,
                transferID: transferID,
                counterpartyID: recipientID
            )
            let incoming = AccountTransaction(
                accountID: recipientID,
                kind: .transferIn,
                amountMinor: amount,
                balanceAfterMinor: recipient.balance_minor,
                transferID: transferID,
                counterpartyID: senderID
            )
            try await outgoing.create(on: db)
            try await incoming.create(on: db)
            try await key.complete(with: outgoing, on: db)
            return (Payment(transaction: outgoing, isRepeat: false), sender.user_id, recipient.user_id)
        }
        if !payment.isRepeat { changes.notify(senderID, recipientID, senderUserID, recipientUserID) }
        return payment
    }

    /// Newest first. Pass the last `id` of one page as `before` to get the next page.
    func history(of accountID: UUID, limit: Int, before: Int?) async throws -> [AccountTransaction] {
        let db = fluent.db()
        guard try await Account.find(accountID, on: db) != nil else { throw Self.notFound(accountID) }
        let query = AccountTransaction.query(on: db)
            .filter(\.$accountID == accountID)
            .sort(\.$id, .descending)
            .limit(limit)
        if let before { query.filter(\.$id < before) }
        return try await query.all()
    }

    // MARK: - Balance updates

    private struct UpdatedAccount: Decodable {
        let balance_minor: Int64
        let currency: String
        let user_id: UUID?
    }

    private func debit(_ amount: Int64, from id: UUID, on db: any Database) async throws -> UpdatedAccount {
        let updated = try await db.sql().raw(
            """
            UPDATE accounts SET balance_minor = balance_minor - \(bind: amount), balance_update_date = \(bind: Date())
            WHERE id = \(bind: id) AND balance_minor >= \(bind: amount)
            RETURNING balance_minor, currency, user_id
            """
        ).first(decoding: UpdatedAccount.self)
        if let updated { return updated }

        guard try await Account.find(id, on: db) != nil else { throw Self.notFound(id) }
        throw HTTPError(.conflict, message: "Insufficient funds")
    }

    /// - Parameter currency: Required currency of the account, or nil to accept any.
    private func credit(
        _ amount: Int64,
        to id: UUID,
        currency: String?,
        on db: any Database
    ) async throws -> UpdatedAccount {
        let updated = try await db.sql().raw(
            """
            UPDATE accounts SET balance_minor = balance_minor + \(bind: amount), balance_update_date = \(bind: Date())
            WHERE id = \(bind: id) AND balance_minor <= \(bind: Self.maxBalanceMinor - amount)
            RETURNING balance_minor, currency, user_id
            """
        ).first(decoding: UpdatedAccount.self)
        guard let updated else {
            guard try await Account.find(id, on: db) != nil else { throw Self.notFound(id) }
            throw HTTPError(.conflict, message: "Balance limit exceeded")
        }
        // Throwing here rolls the whole transaction back, including the update above.
        if let currency, updated.currency != currency {
            throw HTTPError(.conflict, message: "Accounts have different currencies")
        }
        return updated
    }

    private func validate(_ amount: Int64) throws {
        guard (1...Self.maxBalanceMinor).contains(amount) else {
            throw HTTPError(.badRequest, message: "amountMinor must be between 1 and \(Self.maxBalanceMinor)")
        }
    }

    private static func notFound(_ id: UUID) -> HTTPError {
        HTTPError(.notFound, message: "Account \(id) not found")
    }
}

extension Database {
    func sql() -> any SQLDatabase {
        guard let sql = self as? any SQLDatabase else {
            preconditionFailure("The app requires an SQL database")
        }
        return sql
    }
}
