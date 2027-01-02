import Foundation

public typealias Account = Components.Schemas.Account
public typealias AccountBalance = Components.Schemas.AccountBalance
public typealias Transaction = Components.Schemas.Transaction
public typealias TransactionMetadata = Components.Schemas.TransactionMetadata
public typealias Amount = Components.Schemas.Amount
typealias Tokens = Components.Schemas.Session

extension Account: Identifiable {}
extension Transaction: Identifiable {}

public enum Payment: Sendable, Equatable {
    case deposit(amountMinor: Int64, to: UUID)
    case transfer(amountMinor: Int64, from: UUID, to: UUID)
}

public enum AccountEvent: Sendable, Equatable {
    case transaction(Transaction)
    case balance(AccountBalance)
    /// A category or note was saved, here or on another device.
    case metadata(TransactionMetadata)
}

/// An error response from the server, with the message it sent.
public struct APIError: LocalizedError, Equatable {
    public let status: Int
    public let message: String

    public init(status: Int, message: String) {
        self.status = status
        self.message = message
    }

    public var errorDescription: String? { message }
}

/// There is no session, or the server no longer accepts it. The user has to sign in again.
public struct SignedOutError: LocalizedError {
    public init() {}

    public var errorDescription: String? { "Your session has ended. Sign in again." }
}

extension Error {
    /// True if the work was stopped on purpose, so there is nothing to show the user.
    public var isCancellation: Bool {
        self is CancellationError || (self as? URLError)?.code == .cancelled
    }
}
