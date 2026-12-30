import ArgumentParser
import Hummingbird
import Logging

@main
struct AppCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "App")

    @Option(name: .shortAndLong, help: "Host name or address to bind to.")
    var hostname: String = "127.0.0.1"

    @Option(name: .shortAndLong, help: "Port to listen on.")
    var port: Int = 8080

    @Option(name: .shortAndLong, help: "Path to the SQLite database file. Created if missing.")
    var database: String = "banking.sqlite"

    @Option(name: .shortAndLong, help: "Log level: trace, debug, info, notice, warning, error or critical.")
    var logLevel: Logger.Level = .info

    func run() async throws {
        let app = try await buildApplication(
            hostname: hostname,
            port: port,
            database: .file(database),
            logLevel: logLevel
        )
        try await app.runService()
    }
}

extension Logger.Level: @retroactive ExpressibleByArgument {}
