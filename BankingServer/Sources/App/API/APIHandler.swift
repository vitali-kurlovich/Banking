import FluentKit
import Foundation
import Hummingbird
import HummingbirdFluent
import OpenAPIRuntime

/// Implements the operations in `openapi.yaml`. `APIProtocol` is generated from that file at build time,
/// so an operation that is in the document but not here is a compile error.
///
/// Handlers throw `HTTPError` for the error responses; `APIErrorMiddleware` turns them into JSON.
struct APIHandler: APIProtocol {
    let fluent: Fluent
    let ledger: Ledger
    let auth: AuthService
    /// Nil if they are turned off.
    let mockTransactions: MockTransactions?

    func getHealth(_ input: Operations.GetHealth.Input) async throws -> Operations.GetHealth.Output {
        .ok(.init(body: .json(.init(status: "ok"))))
    }

    // MARK: - Login

    func register(_ input: Operations.Register.Input) async throws -> Operations.Register.Output {
        let body = switch input.body { case .json(let body): body }
        let session = try await auth.register(email: body.email, password: body.password)
        return .created(.init(body: .json(try await tokens(for: session))))
    }

    func login(_ input: Operations.Login.Input) async throws -> Operations.Login.Output {
        let body = switch input.body { case .json(let body): body }
        let session = try await auth.login(email: body.email, password: body.password)
        return .ok(.init(body: .json(try await tokens(for: session))))
    }

    func logout(_ input: Operations.Logout.Input) async throws -> Operations.Logout.Output {
        try await auth.logout(sessionID: APIAuth.require().sessionID)
        return .noContent(.init())
    }

    func refresh(_ input: Operations.Refresh.Input) async throws -> Operations.Refresh.Output {
        let body = switch input.body { case .json(let body): body }
        let session = try await auth.refresh(token: body.refreshToken)
        return .ok(.init(body: .json(try await tokens(for: session))))
    }

    private func tokens(for session: NewSession) async throws -> Components.Schemas.Session {
        let access = try await auth.accessToken(for: session)
        return .init(
            token: access.token,
            expiresAt: access.expiresAt,
            refreshToken: session.token,
            refreshExpiresAt: session.expiresAt
        )
    }

    // MARK: - Accounts

    func listAccounts(_ input: Operations.ListAccounts.Input) async throws -> Operations.ListAccounts.Output {
        let user = try APIAuth.require().user
        let accounts = try await Account.all(ownedBy: user.id, on: fluent.db())
        return .ok(.init(body: .json(try accounts.map(Components.Schemas.Account.init))))
    }

    func getAccount(_ input: Operations.GetAccount.Input) async throws -> Operations.GetAccount.Output {
        let account = try await ownAccount(input.path.id)
        return .ok(.init(body: .json(try .init(account))))
    }

    func listBalances(_ input: Operations.ListBalances.Input) async throws -> Operations.ListBalances.Output {
        let accounts = try await Account.all(ownedBy: APIAuth.require().user.id, on: fluent.db())
        return .ok(.init(body: .json(try accounts.map(Components.Schemas.AccountBalance.init))))
    }

    func getBalance(_ input: Operations.GetBalance.Input) async throws -> Operations.GetBalance.Output {
        let account = try await ownAccount(input.path.id)
        return .ok(.init(body: .json(try .init(account))))
    }

    func createAccount(_ input: Operations.CreateAccount.Input) async throws -> Operations.CreateAccount.Output {
        let body = switch input.body { case .json(let body): body }
        let account = try body.validated(for: APIAuth.require().user)
        try await account.create(on: fluent.db())
        ledger.changes.notify(account.userID)
        return .created(.init(body: .json(try .init(account))))
    }

    func streamAccounts(_ input: Operations.StreamAccounts.Input) async throws -> Operations.StreamAccounts.Output {
        let current = try APIAuth.require()
        let events = AccountListEvents(
            userID: current.user.id,
            fluent: fluent,
            changes: ledger.changes,
            isAuthorized: { [auth] in try await auth.authenticate(accessToken: current.token) != nil }
        )
        return .ok(.init(
            headers: .init(cacheControl: "no-store"),
            body: .textEventStream(HTTPBody(events, length: .unknown, iterationBehavior: .single))
        ))
    }

    // MARK: - Transactions

    func createDeposit(_ input: Operations.CreateDeposit.Input) async throws -> Operations.CreateDeposit.Output {
        let body = switch input.body { case .json(let body): body }
        let account = try await ownAccount(input.path.id)
        let key = try PaymentKey(input.headers.idempotencyKey, user: APIAuth.require().user)
        let payment = try await ledger.deposit(body.amountMinor, to: input.path.id, key: key)
        return .created(.init(
            headers: .init(idempotencyReplayed: payment.isRepeat),
            body: .json(try .init(payment.transaction, in: account))
        ))
    }

    func createTransfer(_ input: Operations.CreateTransfer.Input) async throws -> Operations.CreateTransfer.Output {
        let body = switch input.body { case .json(let body): body }
        let account = try await ownAccount(body.fromAccountId)
        let key = try PaymentKey(input.headers.idempotencyKey, user: APIAuth.require().user)
        let payment = try await ledger.transfer(
            body.amountMinor, from: body.fromAccountId, to: body.toAccountId, key: key)
        return .created(.init(
            headers: .init(idempotencyReplayed: payment.isRepeat),
            body: .json(try .init(payment.transaction, in: account))
        ))
    }

    func createMockTransactions(
        _ input: Operations.CreateMockTransactions.Input
    ) async throws -> Operations.CreateMockTransactions.Output {
        guard let mockTransactions else {
            throw HTTPError(.notFound, message: "Mock transactions are off. Start the server with --mock-transactions.")
        }
        let body = switch input.body { case .json(let body): body }
        let account = try await ownAccount(input.path.id)
        let made = try await mockTransactions.make(body.count, in: account, of: APIAuth.require().user)
        return .created(.init(body: .json(try made.map { try .init($0, in: account) })))
    }

    func listTransactions(
        _ input: Operations.ListTransactions.Input
    ) async throws -> Operations.ListTransactions.Output {
        let limit = input.query.limit ?? 50
        guard (1...100).contains(limit) else {
            throw HTTPError(.badRequest, message: "limit must be between 1 and 100")
        }
        let account = try await ownAccount(input.path.id)
        let history = try await ledger.history(of: input.path.id, limit: limit, before: input.query.before)
        return .ok(.init(body: .json(try history.map { try .init($0, in: account) })))
    }

    func listTransactionMetadata(
        _ input: Operations.ListTransactionMetadata.Input
    ) async throws -> Operations.ListTransactionMetadata.Output {
        _ = try await ownAccount(input.path.id)
        let metadata = try await TransactionMetadata.list(
            in: input.path.id, since: input.query.lastUpdate, on: fluent.db())
        return .ok(.init(body: .json(metadata.map { .init($0) })))
    }

    func getTransactionMetadata(
        _ input: Operations.GetTransactionMetadata.Input
    ) async throws -> Operations.GetTransactionMetadata.Output {
        let transaction = try await ownTransaction(input.path.transactionId, in: input.path.id)
        let metadata = try await TransactionMetadata.find(transactionID: transaction.requireID(), on: fluent.db())
            ?? .init(for: transaction, category: "", note: "")
        return .ok(.init(body: .json(.init(metadata))))
    }

    func setTransactionMetadata(
        _ input: Operations.SetTransactionMetadata.Input
    ) async throws -> Operations.SetTransactionMetadata.Output {
        let body = switch input.body { case .json(let body): body }
        let transaction = try await ownTransaction(input.path.transactionId, in: input.path.id)
        let metadata = try body.validated(for: transaction)
        try await metadata.save(replacingOn: fluent.db())
        ledger.changes.notify(input.path.id)
        return .ok(.init(body: .json(.init(metadata))))
    }

    func streamAccountEvents(
        _ input: Operations.StreamAccountEvents.Input
    ) async throws -> Operations.StreamAccountEvents.Output {
        let current = try APIAuth.require()
        let account = try await ownAccount(input.path.id)
        let events = AccountEvents(
            accountID: try account.requireID(),
            fluent: fluent,
            changes: ledger.changes,
            after: input.headers.lastEventID ?? input.query.after,
            isAuthorized: { [auth] in try await auth.authenticate(accessToken: current.token) != nil }
        )
        return .ok(.init(
            headers: .init(cacheControl: "no-store"),
            body: .textEventStream(HTTPBody(events, length: .unknown, iterationBehavior: .single))
        ))
    }

    /// Every operation on an account must go through this check.
    private func ownAccount(_ id: UUID) async throws -> Account {
        guard let account = try await Account.find(id, ownedBy: APIAuth.require().user, on: fluent.db()) else {
            throw HTTPError(.notFound, message: "Account not found")
        }
        return account
    }

    /// Checks that the account is the user's and that the transaction belongs to it.
    private func ownTransaction(_ id: Int, in accountID: UUID) async throws -> AccountTransaction {
        _ = try await ownAccount(accountID)
        guard let transaction = try await AccountTransaction.find(id, in: accountID, on: fluent.db()) else {
            throw HTTPError(.notFound, message: "Transaction not found")
        }
        return transaction
    }
}

// MARK: - Conversions
// The generator does not enforce limits such as maxLength or pattern, so they are checked in code.

extension Components.Schemas.CreateAccount {
    func validated(for user: CurrentUser) throws -> Account {
        let owner = owner.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...100).contains(owner.count) else {
            throw HTTPError(.badRequest, message: "owner must be 1 to 100 characters")
        }
        guard currency.utf8.count == 3, currency.utf8.allSatisfy({ (65...90).contains($0) }) else {
            throw HTTPError(.badRequest, message: "currency must be a three-letter code such as USD")
        }
        return Account(owner: owner, currency: currency, userID: user.id)
    }
}

extension Components.Schemas.SetTransactionMetadata {
    func validated(for transaction: AccountTransaction) throws -> TransactionMetadata {
        let category = category.trimmingCharacters(in: .whitespacesAndNewlines)
        let note = note.trimmingCharacters(in: .whitespacesAndNewlines)
        guard category.count <= 50 else {
            throw HTTPError(.badRequest, message: "category must be at most 50 characters")
        }
        guard note.count <= 500 else {
            throw HTTPError(.badRequest, message: "note must be at most 500 characters")
        }
        return try TransactionMetadata(for: transaction, category: category, note: note)
    }
}

extension Components.Schemas.Account {
    init(_ account: App.Account) throws {
        self.init(
            id: try account.requireID(),
            owner: account.owner,
            currency: account.currency,
            createdAt: try required(account.createdAt, "accounts.created_at")
        )
    }
}

extension Components.Schemas.AccountBalance {
    init(_ account: App.Account) throws {
        self.init(
            accountId: try account.requireID(),
            amount: .init(amountMinor: account.balanceMinor, currency: account.currency),
            updateDate: try account.balanceUpdateDate ?? required(account.createdAt, "accounts.created_at")
        )
    }
}

extension Components.Schemas.Transaction {
    /// Transactions are in the currency of their account, which never changes.
    init(_ transaction: AccountTransaction, in account: App.Account) throws {
        self.init(
            id: try transaction.requireID(),
            accountId: transaction.accountID,
            kind: .init(transaction.kind),
            amount: .init(amountMinor: transaction.amountMinor, currency: account.currency),
            balanceAfter: .init(amountMinor: transaction.balanceAfterMinor, currency: account.currency),
            transferId: transaction.transferID,
            counterpartyId: transaction.counterpartyID,
            createdAt: try required(transaction.createdAt, "transactions.created_at")
        )
    }
}

extension Components.Schemas.TransactionMetadata {
    init(_ metadata: TransactionMetadata) {
        self.init(
            transactionId: metadata.transactionID,
            accountId: metadata.accountID,
            category: metadata.category,
            note: metadata.note,
            updateDate: metadata.updateDate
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
