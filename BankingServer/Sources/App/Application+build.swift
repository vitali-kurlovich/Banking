import Hummingbird
import HummingbirdFluent
import Logging
import Mustache
import OpenAPIHummingbird
import OpenAPIRuntime

func buildApplication(
    hostname: String,
    port: Int,
    database: DatabaseLocation,
    logLevel: Logger.Level = .info,
    secureCookies: Bool = false,
    passwordCost: UInt8 = 12,
    jwtSecret: String? = nil,
    claimAccountsFor claimEmail: String? = nil,
    mockTransactions: Bool = false,
    responseDelay: Duration = .zero
) async throws -> some ApplicationProtocol {
    var logger = Logger(label: "Banking")
    logger.logLevel = logLevel

    let templates = try await MustacheLibrary.bundled()
    let accessTokens = try await AccessTokens(secret: jwtSecret)
    let fluent = await buildDatabase(database, logger: logger)
    let changes = AccountChanges()
    let auth = AuthService(
        fluent: fluent,
        accessTokens: accessTokens,
        passwordCost: passwordCost
    )
    if jwtSecret == nil {
        logger.info("JWT_SECRET is not set. Using a random one, so API clients must refresh their token after a restart.")
    }

    if mockTransactions {
        logger.warning("Mock transactions are on. Use only a test database.")
    }

    if responseDelay > .zero {
        logger.warning("Every response is delayed by \(responseDelay).")
    }

    var app = Application(
        router: try buildRouter(
            templates: templates,
            fluent: fluent,
            auth: auth,
            changes: changes,
            cookie: SessionCookie(secure: secureCookies),
            mockTransactions: mockTransactions,
            responseDelay: responseDelay
        ),
        configuration: .init(
            address: .hostname(hostname, port: port),
            serverName: "Banking"
        ),
        services: [fluent, changes],
        logger: logger
    )
    app.beforeServerStarts {
        try await fluent.migrate()
        if let claimEmail {
            let count = try await auth.claimUnownedAccounts(email: claimEmail)
            fluent.logger.notice("Claimed \(count) accounts")
        }
    }
    return app
}

func buildRouter(
    templates: MustacheLibrary,
    fluent: Fluent,
    auth: AuthService,
    changes: AccountChanges,
    cookie: SessionCookie,
    mockTransactions: Bool = false,
    responseDelay: Duration = .zero
) throws -> Router<AppRequestContext> {
    let router = Router(context: AppRequestContext.self)
    router.addMiddleware {
        LogRequestsMiddleware(.info)
    }
    if responseDelay > .zero {
        router.add(middleware: ResponseDelayMiddleware(delay: responseDelay))
    }

    let web = router.group()
        .add(middleware: SessionMiddleware(auth: auth, cookie: cookie))
        .add(middleware: ErrorPageMiddleware(templates: templates))
        .add(middleware: SameOriginMiddleware())
    web.get("/") { _, context in
        let page = HomePage(title: "Banking", message: "Banking server is running", userEmail: context.user?.email)
        return try templates.page("home", page)
    }
    LoginController(templates: templates, auth: auth, cookie: cookie).addRoutes(to: web)
    let ledger = Ledger(fluent: fluent, changes: changes)
    let mock = mockTransactions ? MockTransactions(ledger: ledger) : nil
    WebController(
        templates: templates, auth: auth, cookie: cookie, fluent: fluent, ledger: ledger, mockTransactions: mock
    ).addRoutes(to: web)

    // Every route in openapi.yaml, including /health.
    try APIHandler(fluent: fluent, ledger: ledger, auth: auth, mockTransactions: mock).registerHandlers(
        on: router.group().add(middleware: APIErrorMiddleware()),
        configuration: .init(jsonEncodingOptions: [.sortedKeys, .withoutEscapingSlashes]),
        middlewares: [APIAuthMiddleware(auth: auth)]
    )

    try DocsController().addRoutes(to: router)
    return router
}

struct HomePage {
    let title: String
    let message: String
    var userEmail: String? = nil
}
