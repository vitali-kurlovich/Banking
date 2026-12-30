import Hummingbird
import Mustache

/// Sign in, registration and sign out pages.
struct LoginController: Sendable {
    let templates: MustacheLibrary
    let auth: AuthService
    let cookie: SessionCookie

    func addRoutes(to group: RouterGroup<AppRequestContext>) {
        group
            .get("login") { _, context in try page(.login, context) }
            .post("login") { request, context in try await submit(.login, request, context) }
            .get("register") { _, context in try page(.register, context) }
            .post("register") { request, context in try await submit(.register, request, context) }
            .post("logout", use: logout)
    }

    private enum Kind { case login, register }

    private func page(
        _ kind: Kind,
        _ context: AppRequestContext,
        email: String = "",
        error: HTTPError? = nil
    ) throws -> HTML {
        let page = LoginPage(
            title: kind == .login ? "Sign in" : "Create a user",
            action: kind == .login ? "/login" : "/register",
            registering: kind == .register,
            email: email,
            error: error?.body,
            userEmail: context.user?.email
        )
        return try templates.page("login", page, status: error?.status ?? .ok)
    }

    private func submit(_ kind: Kind, _ request: Request, _ context: AppRequestContext) async throws -> Response {
        let form = try await request.decodeForm(LoginForm.self, context: context)
        do {
            let session =
                switch kind {
                case .login: try await auth.login(email: form.email, password: form.password)
                case .register: try await auth.register(email: form.email, password: form.password)
                }
            var response = Response.redirect(to: "/accounts", type: .normal)
            response.setCookie(cookie.make(session.token, maxAge: Int(auth.sessionLifetime)))
            return response
        } catch let error as HTTPError where error.status.code < 500 {
            return try page(kind, context, email: form.email, error: error).response(from: request, context: context)
        }
    }

    @Sendable private func logout(_ request: Request, context: AppRequestContext) async throws -> Response {
        if let token = cookie.token(in: request) { try await auth.logout(token: token) }
        var response = Response.redirect(to: "/login", type: .normal)
        response.setCookie(cookie.make("", maxAge: 0))
        return response
    }
}

struct SessionCookie: Sendable {
    static let name = "banking_session"

    /// Send the cookie only over HTTPS.
    let secure: Bool

    func make(_ token: String, maxAge: Int) -> Cookie {
        Cookie(
            name: Self.name, value: token, maxAge: maxAge, path: "/", secure: secure, httpOnly: true, sameSite: .lax)
    }

    func token(in request: Request) -> String? {
        request.cookies[Self.name]?.value
    }
}

struct LoginForm: Decodable {
    let email: String
    let password: String
}

struct LoginPage {
    let title: String
    let action: String
    let registering: Bool
    let email: String
    let error: String?
    let userEmail: String?
}
