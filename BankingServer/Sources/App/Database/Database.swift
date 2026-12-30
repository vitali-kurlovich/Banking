import FluentSQLiteDriver
import HummingbirdFluent
import Logging

enum DatabaseLocation: Sendable {
    /// Discarded when the app stops. Used in tests.
    case memory
    case file(String)
}

/// Connect to SQLite and register all migrations. Add new migrations to the end of the list.
func buildDatabase(_ location: DatabaseLocation, logger: Logger) async -> Fluent {
    let fluent = Fluent(logger: logger)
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
        AddUserToAccounts()
    )
    return fluent
}
