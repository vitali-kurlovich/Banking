import Foundation

/// Everything the app can ask the server to do. `BankingService` is the real one.
/// Take only `BankingServiceQueries` or `BankingServiceCommands` where one of them is enough.
public protocol BankingServiceProtocol: BankingServiceQueries, BankingServiceCommands {}

/// What only reads, and changes nothing for the user.
public protocol BankingServiceQueries: Sendable {
    // MARK: - Login

    var isSignedIn: Bool { get async }

    /// Receives a value when the server ends the session, but not after `signOut()`. For one reader.
    var sessionExpirations: AsyncStream<Void> { get }

    // MARK: - Accounts

    func accounts() async throws -> [Account]
    func account(_ id: UUID) async throws -> Account
    /// Of all accounts, in the same order.
    func balances() async throws -> [AccountBalance]
    func balance(of id: UUID) async throws -> AccountBalance

    // MARK: - Transactions

    /// One page of history, newest first. Starts with the newest transaction if `before` is nil.
    func transactions(of id: UUID, before: Int?, limit: Int) async throws -> [Transaction]

    /// Categories and notes saved at `date` or later, or all of them if it is nil. Oldest change first.
    func metadata(ofAccount id: UUID, since date: Date?) async throws -> [TransactionMetadata]

    /// The category and note are empty if they have never been set.
    func metadata(of transaction: Transaction) async throws -> TransactionMetadata

    /// Transactions after `lastID`, balances and metadata, as they happen. If `lastID` is nil, only new transactions are
    /// sent; 0 sends all. Metadata saved before connecting is not sent. Ends when the token expires; call again to
    /// continue.
    func events(of id: UUID, after lastID: Int?) async throws -> AsyncThrowingStream<AccountEvent, any Error>
}

extension BankingServiceQueries {
    /// The newest page of history.
    public func transactions(of id: UUID, limit: Int = 50) async throws -> [Transaction] {
        try await transactions(of: id, before: nil, limit: limit)
    }
}

/// What changes something: the session, accounts, money or metadata. Those that create or save return the result.
public protocol BankingServiceCommands: Sendable {
    // MARK: - Login

    func register(email: String, password: String) async throws
    func signIn(email: String, password: String) async throws

    /// Signs out on this device at once, then cancels the tokens on the server if it can be reached.
    func signOut() async

    // MARK: - Accounts

    /// The new account's balance is zero.
    func createAccount(owner: String, currency: String) async throws -> Account

    // MARK: - Transactions

    /// Replaces both values. Returns them as saved, without surrounding spaces.
    func setMetadata(
        of transaction: Transaction, category: String, note: String
    ) async throws -> TransactionMetadata

    /// Repeating a payment with the same key never moves money twice, so a retry must use the key of the first attempt.
    /// Apps should pay through `PaymentModel` in BankingKit, which manages the keys.
    func send(_ payment: Payment, key: String) async throws -> Transaction
}
