import FluentKit
import Foundation
import Hummingbird

/// Makes random deposits and transfers, for trying out clients. Use it only with test data.
///
/// The payments are ordinary ones made through `Ledger`, so balances stay correct and open streams get them.
/// Transfers go only between the user's own accounts.
struct MockTransactions: Sendable {
    static let maxCount = 100

    let ledger: Ledger

    /// Returns the account's new transactions, newest first. If a payment fails, those before it are kept.
    func make(_ count: Int, in account: Account, of user: CurrentUser) async throws -> [AccountTransaction] {
        guard (1...Self.maxCount).contains(count) else {
            throw HTTPError(.badRequest, message: "count must be between 1 and \(Self.maxCount)")
        }
        let id = try account.requireID()
        var made: [AccountTransaction] = []
        for _ in 0..<count {
            made.append(try await makeOne(in: id, currency: account.currency, of: user))
        }
        return made.reversed()
    }

    private func makeOne(in id: UUID, currency: String, of user: CurrentUser) async throws -> AccountTransaction {
        // Read again each time, because every payment changes the balances.
        let accounts = try await Account.all(ownedBy: user.id, on: ledger.fluent.db())
            .filter { $0.currency == currency }
        let other = accounts.filter { $0.id != id }.randomElement()
        if let other, Bool.random() {
            let otherID = try other.requireID()
            let isIncoming = Bool.random()
            let balance = (isIncoming ? other : accounts.first { $0.id == id })?.balanceMinor ?? 0
            if balance > 0 {
                let amount = min(amount(in: currency), balance)
                do {
                    return try await transfer(
                        amount, from: isIncoming ? otherID : id, to: isIncoming ? id : otherID, seenFrom: id, by: user)
                } catch let error as HTTPError where error.status == .conflict {
                    // The money was spent in the meantime, so make a deposit instead.
                }
            }
        }
        return try await ledger.deposit(amount(in: currency), to: id, key: newKey(for: user)).transaction
    }

    /// Returns the given account's side of the transfer.
    private func transfer(
        _ amount: Int64, from senderID: UUID, to recipientID: UUID, seenFrom id: UUID, by user: CurrentUser
    ) async throws -> AccountTransaction {
        let payment = try await ledger.transfer(amount, from: senderID, to: recipientID, key: newKey(for: user))
        let sent = payment.transaction
        if id == senderID { return sent }
        let received = try await AccountTransaction.query(on: ledger.fluent.db())
            .filter(\.$accountID == id)
            .filter(\.$transferID == sent.transferID)
            .first()
        guard let received else { throw HTTPError(.internalServerError) }
        return received
    }

    /// From 1 to 500 whole units of the currency, with random cents.
    private func amount(in currency: String) -> Int64 {
        let unit = (0..<Money.decimals(for: currency)).reduce(Int64(1)) { unit, _ in unit * 10 }
        return Int64.random(in: unit...500 * unit)
    }

    private func newKey(for user: CurrentUser) throws -> PaymentKey {
        try PaymentKey("mock-\(UUID())", user: user)
    }
}
