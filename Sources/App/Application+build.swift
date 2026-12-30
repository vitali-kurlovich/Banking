import Foundation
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
    claimAccountsFor claimEmail: String? = nil
) async throws -> some ApplicationProtocol {
    var logger = Logger(label: "Banking")
    logger.logLevel = logLevel

    let templates = try await MustacheLibrary.bundled()
    let accessTokens = try await AccessTokens(secret: jwtSecret)
    let fluent = await buildDatabase(database, logger: logger)
    let auth = AuthService(
        fluent: fluent,
        accessTokens: accessTokens,
        passwordCost: passwordCost
    )
    if jwtSecret == nil {
        logger.info("JWT_SECRET is not set. Using a random one, so API clients must refresh their token after a restart.")
    }

    var app = Application(
        router: try buildRouter(
            templates: templates,
            fluent: fluent,
            auth: auth,
            cookie: SessionCookie(secure: secureCookies)
        ),
        configuration: .init(
            address: .hostname(hostname, port: port),
            serverName: "Banking"
        ),
        services: [fluent],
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
    cookie: SessionCookie
) throws -> Router<AppRequestContext> {
    let router = Router(context: AppRequestContext.self)
    router.addMiddleware {
        LogRequestsMiddleware(.info)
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
    let ledger = Ledger(fluent: fluent)
    WebController(templates: templates, fluent: fluent, ledger: ledger).addRoutes(to: web)

    // Every route in openapi.yaml, including /health.
    try APIHandler(fluent: fluent, ledger: ledger, auth: auth).registerHandlers(
        on: router.group().add(middleware: APIErrorMiddleware()),
        configuration: .init(jsonEncodingOptions: [.sortedKeys, .withoutEscapingSlashes]),
        middlewares: [APIAuthMiddleware(auth: auth)]
    )

    let document = try openAPIDocument()
    router.get("/openapi.yaml") { _, _ in
        Response(
            status: .ok,
            headers: [.contentType: "application/yaml"],
            body: .init(byteBuffer: document)
        )
    }
    return router
}

struct HomePage {
    let title: String
    let message: String
    var userEmail: String? = nil
}

private func openAPIDocument() throws -> ByteBuffer {
    guard let url = Bundle.module.url(forResource: "openapi", withExtension: "yaml") else {
        throw CocoaError(.fileNoSuchFile)
    }
    return ByteBuffer(bytes: try Data(contentsOf: url))
}
