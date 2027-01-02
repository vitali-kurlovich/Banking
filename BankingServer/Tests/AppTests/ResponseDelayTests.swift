import Foundation
import Hummingbird
import HummingbirdTesting
import Testing

@testable import App

@Suite struct ResponseDelayTests {
    @Test(arguments: [
        ("/health", .ok), ("/login", .ok), ("/api/accounts", .unauthorized), ("/accounts/nope", .seeOther),
        ("/nope", .notFound),
    ] as [(String, HTTPResponse.Status)])
    func everyResponseIsDelayed(path: String, status: HTTPResponse.Status) async throws {
        let delay = Duration.milliseconds(200)
        try await testApplication(responseDelay: delay).test(.router) { client in
            let start = ContinuousClock.now
            let response = try await client.execute(uri: path, method: .get)
            #expect(response.status == status)
            #expect(ContinuousClock.now - start >= delay)
        }
    }

    @Test(.timeLimit(.minutes(1))) func requestsAreHandledBeforeTheDelay() async throws {
        let changes = AccountChanges()
        let fluent = await buildDatabase(.memory, logger: .init(label: "test"))
        try await fluent.migrate()
        let auth = AuthService(fluent: fluent, accessTokens: try await AccessTokens(secret: nil), passwordCost: 4)
        let router = try buildRouter(
            templates: try await .bundled(), fluent: fluent, auth: auth, changes: changes,
            cookie: SessionCookie(secure: false), responseDelay: .seconds(1))
        try await Application(router: router).test(.router) { client in
            let isAnswered = Flag()
            async let registering: Void = {
                _ = try await SignedInClient(client)
                await isAnswered.set()
            }()
            while try await User.query(on: fluent.db()).count() == 0 { try await Task.sleep(for: .milliseconds(5)) }
            let answered = await isAnswered.value
            #expect(!answered)
            try await registering
        }
        try await fluent.shutdown()
    }

    private actor Flag {
        private(set) var value = false
        func set() { value = true }
    }

    @Test(arguments: ["-1", "61", "nan", "soon"]) func invalidDelaysAreRefused(value: String) {
        #expect(throws: (any Error).self) { try AppCommand.parse(["--response-delay=\(value)"]) }
    }

    @Test func delayIsReadInSeconds() throws {
        #expect(try AppCommand.parse(["--response-delay", "1.5"]).responseDelay == 1.5)
        #expect(try AppCommand.parse([]).responseDelay == 0)
    }
}
