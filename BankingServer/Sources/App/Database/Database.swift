import FluentSQLiteDriver
import Hummingbird
import HummingbirdFluent
import Logging

enum DatabaseLocation: Sendable {
    /// Discarded when the app stops. Used in tests.
    case memory
    case file(String)
}

/// Connect to SQLite and register all migrations. Add new migrations to the end of the list.
func buildDatabase(_ location: DatabaseLocation, logger: Logger) async -> Fluent {
    // Fluent opens one connection per event loop, so one event loop means a single connection. Do not add more:
    // a request waiting for SQLite's lock blocks a thread, and enough of them leave no thread for the request
    // that holds the lock, which freezes the server. With one connection, requests queue without blocking.
    // For the same reason, use only the `db` passed to a transaction inside it, never `fluent.db()`.
    let eventLoop = EventLoopGroupProvider.singleton.eventLoopGroup.any()
    let fluent = Fluent(eventLoopGroupProvider: .shared(eventLoop), logger: logger)
    switch location {
    case .memory:
        fluent.databases.use(.sqlite(.memory), as: .sqlite)
    case .file(let path):
        fluent.databases.use(.sqlite(.file(path)), as: .sqlite)
    }
    await fluent.migrations.add(
        CreateAccounts(),
        CreateTransactions(),
        CreateUsers(),
        CreateSessions(),
        AddUserToAccounts(),
        CreatePaymentKeys(),
        CreateTransactionMetadata(),
        AddTransactionIDToMetadata(),
        AddRevisionToMetadata(),
        AddAccountIDToMetadata(),
        AddBalanceUpdateDateToAccounts()
    )
    return fluent
}
