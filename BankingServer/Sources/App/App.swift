import ArgumentParser
import Foundation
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

    @Flag(help: "Send the login cookie only over HTTPS. Use this whenever the site is served over HTTPS.")
    var secureCookies = false

    @Option(help: "Give accounts created before login existed to the user with this email, then start.")
    var claimAccounts: String?

    @Flag(help: "Let users fill their accounts with random transactions through the API. Only for testing.")
    var mockTransactions = false

    @Option(help: "Seconds to hold back every response, from 0 to 60, to try out clients on a slow connection.")
    var responseDelay: Double = 0

    func validate() throws {
        guard (0...60).contains(responseDelay) else {
            throw ValidationError("--response-delay must be from 0 to 60 seconds.")
        }
    }

    func run() async throws {
        let app = try await buildApplication(
            hostname: hostname,
            port: port,
            database: .file(database),
            logLevel: logLevel,
            secureCookies: secureCookies,
            jwtSecret: ProcessInfo.processInfo.environment["JWT_SECRET"],
            claimAccountsFor: claimAccounts,
            mockTransactions: mockTransactions,
            responseDelay: .seconds(responseDelay)
        )
        try await app.runService()
    }
}

extension Logger.Level: @retroactive ExpressibleByArgument {}
