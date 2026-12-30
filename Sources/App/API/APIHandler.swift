import FluentKit
import Foundation
import Hummingbird
import HummingbirdFluent

/// Implements the operations in `openapi.yaml`. `APIProtocol` is generated from that file at build time,
/// so an operation that is in the document but not here is a compile error.
///
/// Handlers throw `HTTPError` for the error responses; `APIErrorMiddleware` turns them into JSON.
struct APIHandler: APIProtocol {
    let fluent: Fluent
    let ledger: Ledger

    func getHealth(_ input: Operations.GetHealth.Input) async throws -> Operations.GetHealth.Output {
        .ok(.init(body: .json(.init(status: "ok"))))
    }

    // MARK: - Accounts

    func listAccounts(_ input: Operations.ListAccounts.Input) async throws -> Operations.ListAccounts.Output {
        let accounts = try await Account.query(on: fluent.db()).sort(\.$createdAt).all()
        return .ok(.init(body: .json(try accounts.map(Components.Schemas.Account.init))))
    }

    func getAccount(_ input: Operations.GetAccount.Input) async throws -> Operations.GetAccount.Output {
        guard let account = try await Account.find(input.path.id, on: fluent.db()) else {
            throw HTTPError(.notFound, message: "Account not found")
        }
        return .ok(.init(body: .json(try .init(account))))
    }

    func createAccount(_ input: Operations.CreateAccount.Input) async throws -> Operations.CreateAccount.Output {
        let body = switch input.body { case .json(let body): body }
        let account = try body.validated()
        try await account.create(on: fluent.db())
        return .created(.init(body: .json(try .init(account))))
    }

    // MARK: - Transactions

    func createDeposit(_ input: Operations.CreateDeposit.Input) async throws -> Operations.CreateDeposit.Output {
        let body = switch input.body { case .json(let body): body }
        let transaction = try await ledger.deposit(body.amountMinor, to: input.path.id)
        return .created(.init(body: .json(try .init(transaction))))
    }

    func createTransfer(_ input: Operations.CreateTransfer.Input) async throws -> Operations.CreateTransfer.Output {
        let body = switch input.body { case .json(let body): body }
        let transaction = try await ledger.transfer(body.amountMinor, from: body.fromAccountId, to: body.toAccountId)
        return .created(.init(body: .json(try .init(transaction))))
    }

    func listTransactions(
        _ input: Operations.ListTransactions.Input
    ) async throws -> Operations.ListTransactions.Output {
        let limit = input.query.limit ?? 50
        guard (1...100).contains(limit) else {
            throw HTTPError(.badRequest, message: "limit must be between 1 and 100")
        }
        let history = try await ledger.history(of: input.path.id, limit: limit, before: input.query.before)
        return .ok(.init(body: .json(try history.map(Components.Schemas.Transaction.init))))
    }
}

// MARK: - Conversions
// The generator does not enforce limits such as maxLength or pattern, so they are checked in code.

extension Components.Schemas.CreateAccount {
    func validated() throws -> Account {
        let owner = owner.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...100).contains(owner.count) else {
            throw HTTPError(.badRequest, message: "owner must be 1 to 100 characters")
        }
        guard currency.utf8.count == 3, currency.utf8.allSatisfy({ (65...90).contains($0) }) else {
            throw HTTPError(.badRequest, message: "currency must be a three-letter code such as USD")
        }
        return Account(owner: owner, currency: currency)
    }
}

extension Components.Schemas.Account {
    init(_ account: App.Account) throws {
        self.init(
            id: try account.requireID(),
            owner: account.owner,
            currency: account.currency,
            balanceMinor: account.balanceMinor,
            createdAt: try required(account.createdAt, "accounts.created_at")
        )
    }
}

extension Components.Schemas.Transaction {
    init(_ transaction: AccountTransaction) throws {
        self.init(
            id: try transaction.requireID(),
            accountId: transaction.accountID,
            kind: .init(transaction.kind),
            amountMinor: transaction.amountMinor,
            balanceAfterMinor: transaction.balanceAfterMinor,
            transferId: transaction.transferID,
            counterpartyId: transaction.counterpartyID,
            createdAt: try required(transaction.createdAt, "transactions.created_at")
        )
    }
}

extension Components.Schemas.TransactionKind {
    init(_ kind: AccountTransaction.Kind) {
        self =
            switch kind {
            case .deposit: .deposit
            case .transferOut: .transferOut
            case .transferIn: .transferIn
            }
    }
}

private func required<T>(_ value: T?, _ name: String) throws -> T {
    guard let value else { throw HTTPError(.internalServerError, message: "\(name) is missing") }
    return value
}
