import FluentKit
import Foundation
import Hummingbird
import HummingbirdFluent
import HummingbirdTesting
import Logging
import Testing

@testable import App

@Suite struct AuthTests {
    private func withClient(_ body: @escaping @Sendable (any TestClientProtocol) async throws -> Void) async throws {
        try await testApplication().test(.router) { try await body($0) }
    }

    private func withAuth(
        sessionLifetime: TimeInterval = 60,
        _ body: (AuthService) async throws -> Void
    ) async throws {
        var logger = Logger(label: "test")
        logger.logLevel = .critical
        let fluent = await buildDatabase(.memory, logger: logger)
        do {
            try await fluent.migrate()
            let accessTokens = try await AccessTokens(secret: nil)
            try await body(AuthService(
                fluent: fluent, accessTokens: accessTokens, passwordCost: 4, sessionLifetime: sessionLifetime))
        } catch {
            try await fluent.shutdown()
            throw error
        }
        try await fluent.shutdown()
    }

    private func post(
        _ client: any TestClientProtocol,
        _ path: String,
        _ body: String,
        headers: HTTPFields = [:]
    ) async throws -> TestResponse {
        try await client.execute(uri: path, method: .post, headers: headers, body: ByteBuffer(string: body))
    }

    // MARK: - API

    @Test func apiNeedsAToken() async throws {
        try await withClient { client in
            let id = UUID()
            let requests: [(HTTPRequest.Method, String)] = [
                (.get, "/api/accounts"), (.post, "/api/accounts"), (.get, "/api/accounts/\(id)"),
                (.post, "/api/accounts/\(id)/deposits"), (.get, "/api/accounts/\(id)/transactions"),
                (.post, "/api/transfers"), (.post, "/api/logout"),
            ]
            for (method, path) in requests {
                for header in [nil, "Bearer wrong", "Basic abc", "Bearer"] {
                    var headers = HTTPFields()
                    headers[.authorization] = header
                    let response = try await client.execute(uri: path, method: method, headers: headers, body: nil)
                    #expect(response.status == .unauthorized, "\(method) \(path)")
                }
            }
            let health = try await client.execute(uri: "/health", method: .get)
            #expect(health.status == .ok)
        }
    }

    @Test func apiIgnoresCookies() async throws {
        try await withClient { client in
            let anna = try await SignedInClient(client)
            let response = try await client.execute(
                uri: "/api/accounts", method: .get, headers: [.cookie: "\(SessionCookie.name)=\(anna.refreshToken)"])
            #expect(response.status == .unauthorized)
        }
    }

    @Test func logoutCancelsTheToken() async throws {
        try await withClient { client in
            let anna = try await SignedInClient(client)
            let before = try await anna.execute(uri: "/api/accounts", method: .get)
            #expect(before.status == .ok)
            let logout = try await anna.execute(uri: "/api/logout", method: .post)
            #expect(logout.status == .noContent)
            let after = try await anna.execute(uri: "/api/accounts", method: .get)
            #expect(after.status == .unauthorized)
        }
    }

    @Test func loginFailuresLookTheSame() async throws {
        try await withClient { client in
            _ = try await SignedInClient(client)
            let wrong = try await post(client, "/api/login", #"{"email":"anna@example.com","password":"wrong pass"}"#)
            let unknown = try await post(client, "/api/login", #"{"email":"no@example.com","password":"wrong pass"}"#)
            #expect(wrong.status == .unauthorized)
            #expect(unknown.status == .unauthorized)
            #expect(String(buffer: wrong.body) == String(buffer: unknown.body))
            let upper = try await post(client, "/api/login", #"{"email":" ANNA@example.com","password":"correct horse"}"#)
            #expect(upper.status == .ok)
        }
    }

    @Test func registrationIsChecked() async throws {
        try await withClient { client in
            _ = try await SignedInClient(client)
            let long = String(repeating: "x", count: 73)
            let cases: [(String, String, HTTPResponse.Status)] = [
                ("Anna@Example.com", "correct horse", .conflict), ("ben@example.com", "short", .badRequest),
                ("ben@example.com", long, .badRequest), ("ben@example.com", #"password\u0000x"#, .badRequest),
                ("ben", "correct horse", .badRequest), ("@example.com", "correct horse", .badRequest),
            ]
            for (email, password, expected) in cases {
                let response = try await post(
                    client, "/api/register", #"{"email":"\#(email)","password":"\#(password)"}"#)
                #expect(response.status == expected, "\(email) \(password)")
            }
        }
    }

    // MARK: - Ownership

    @Test func usersCannotTouchEachOthersAccounts() async throws {
        try await withClient { client in
            let anna = TransactionTests.API(client: try await SignedInClient(client))
            let eve = TransactionTests.API(client: try await SignedInClient(client, email: "eve@example.com"))
            let annas = try await anna.account(balance: 1000)
            let eves = try await eve.account()

            for path in ["/api/accounts/\(annas)", "/api/accounts/\(annas)/transactions", "/accounts/\(annas)"] {
                let response = try await eve.client.execute(uri: path, method: .get)
                #expect(response.status == .notFound, "\(path)")
            }
            let theft = try await eve.transfer(500, from: annas, to: eves)
            let deposit = try await eve.deposit(5, to: annas)
            #expect(theft.status == .notFound)
            #expect(deposit.status == .notFound)
            for (path, form) in [("transfers", "to=\(eves)&amount=5"), ("deposits", "amount=5")] {
                let response = try await eve.post("/accounts/\(annas)/\(path)", form)
                #expect(response.status == .notFound)
            }

            let evesList = try await eve.get("/api/accounts", as: [Components.Schemas.Account].self)
            #expect(evesList.map(\.id) == [eves])
            let page = try await eve.client.execute(uri: "/accounts/\(eves)", method: .get)
            #expect(!String(buffer: page.body).contains(annas.uuidString))

            // Paying someone else is allowed.
            let payment = try await anna.transfer(400, from: annas, to: eves)
            #expect(payment.status == .created)
            let annasBalance = try await anna.balance(annas)
            let evesBalance = try await eve.balance(eves)
            #expect(annasBalance == 600)
            #expect(evesBalance == 400)
        }
    }

    // MARK: - Web

    @Test func webSignInAndOut() async throws {
        try await withClient { client in
            for path in ["/accounts", "/accounts/\(UUID())"] {
                let response = try await client.execute(uri: path, method: .get)
                #expect(response.status == .seeOther)
                #expect(response.headers[.location] == "/login")
            }

            let form = "email=anna%40example.com&password=correct+horse"
            let registered = try await post(client, "/register", form)
            #expect(registered.status == .seeOther)
            let setCookie = registered.headers[.setCookie] ?? ""
            #expect(setCookie.contains("HttpOnly"))
            #expect(setCookie.contains("SameSite=Lax"))

            let cookie = String(setCookie.prefix { $0 != ";" })
            let accounts = try await client.execute(uri: "/accounts", method: .get, headers: [.cookie: cookie])
            #expect(accounts.status == .ok)
            #expect(accounts.headers[.cacheControl] == "no-store")
            #expect(String(buffer: accounts.body).contains("anna@example.com"))

            let logout = try await post(client, "/logout", "", headers: [.cookie: cookie])
            #expect(logout.status == .seeOther)
            let after = try await client.execute(uri: "/accounts", method: .get, headers: [.cookie: cookie])
            #expect(after.status == .seeOther)

            let wrong = try await post(client, "/login", "email=anna%40example.com&password=nope")
            #expect(wrong.status == .unauthorized)
            let html = String(buffer: wrong.body)
            #expect(html.contains("Wrong email or password"))
            #expect(html.contains(#"value="anna@example.com""#))
            #expect(!html.contains("nope"))

            let foreign = try await post(client, "/login", form, headers: [.origin: "https://evil.example"])
            #expect(foreign.status == .forbidden)
        }
    }

    // MARK: - Storage

    @Test func secretsAreStoredHashed() async throws {
        try await withAuth { auth in
            let session = try await auth.register(email: "anna@example.com", password: "correct horse")
            let user = try #require(try await User.query(on: auth.fluent.db()).first())
            #expect(user.passwordHash.hasPrefix("$2"))
            let stored = try #require(try await Session.query(on: auth.fluent.db()).first())
            #expect(stored.tokenHash != session.token)
            #expect(session.token.count == 64)
            let current = try await auth.user(forToken: session.token)
            #expect(current?.email == "anna@example.com")
        }
    }

    @Test func expiredSessionsAreRejected() async throws {
        try await withAuth(sessionLifetime: -1) { auth in
            let session = try await auth.register(email: "anna@example.com", password: "correct horse")
            let user = try await auth.user(forToken: session.token)
            #expect(user == nil)
        }
    }

    @Test func oldAccountsCanBeClaimed() async throws {
        try await withAuth { auth in
            let db = auth.fluent.db()
            let old = Account(owner: "Old", currency: "USD", userID: UUID())
            old.userID = nil
            try await old.create(on: db)
            await #expect(throws: AuthSetupError.self) { try await auth.claimUnownedAccounts(email: "anna@example.com") }

            let session = try await auth.register(email: "anna@example.com", password: "correct horse")
            let user = try #require(try await auth.user(forToken: session.token))
            let before = try await Account.find(try old.requireID(), ownedBy: user, on: db)
            #expect(before == nil)
            let first = try await auth.claimUnownedAccounts(email: "anna@example.com")
            let second = try await auth.claimUnownedAccounts(email: "anna@example.com")
            #expect(first == 1)
            #expect(second == 0)
            let after = try await Account.find(try old.requireID(), ownedBy: user, on: db)
            #expect(after != nil)
        }
    }
}
