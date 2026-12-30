import Foundation
import Hummingbird
import Mustache

/// Rejects forms submitted from other websites, which could otherwise move money through a visitor's browser.
struct SameOriginMiddleware: RouterMiddleware {
    typealias Context = AppRequestContext

    func handle(
        _ request: Request,
        context: Context,
        next: (Request, Context) async throws -> Response
    ) async throws -> Response {
        if request.method != .get, request.method != .head, !isSameOrigin(request) {
            throw HTTPError(.forbidden, message: "This form was submitted from another site")
        }
        return try await next(request, context)
    }

    private func isSameOrigin(_ request: Request) -> Bool {
        if let site = request.headers[.init("Sec-Fetch-Site")!] {
            return site == "same-origin" || site == "none"
        }
        // Older browsers send only Origin. Requests with neither header do not come from a browser form.
        guard let origin = request.headers[.origin] else { return true }
        guard let url = URL(string: origin), let host = url.host else { return false }
        let authority = url.port.map { "\(host):\($0)" } ?? host
        return authority == request.head.authority
    }
}

/// Shows errors as an HTML page instead of JSON.
struct ErrorPageMiddleware: RouterMiddleware {
    typealias Context = AppRequestContext
    let templates: MustacheLibrary

    func handle(
        _ request: Request,
        context: Context,
        next: (Request, Context) async throws -> Response
    ) async throws -> Response {
        do {
            return try await next(request, context)
        } catch let error as HTTPError where error.status.code < 500 {
            let page = ErrorPage(
                title: error.status.reasonPhrase,
                message: error.body ?? "Check the address and try again.",
                userEmail: context.user?.email
            )
            return try templates.page("error", page, status: error.status).response(from: request, context: context)
        }
    }
}

struct ErrorPage {
    let title: String
    let message: String
    let userEmail: String?
}

/// Finds the signed-in user from the session cookie, if there is one.
struct SessionMiddleware: RouterMiddleware {
    typealias Context = AppRequestContext
    let auth: AuthService
    let cookie: SessionCookie

    func handle(
        _ request: Request,
        context: Context,
        next: (Request, Context) async throws -> Response
    ) async throws -> Response {
        var context = context
        if let token = cookie.token(in: request) {
            context.user = try await auth.user(forToken: token)
        }
        return try await next(request, context)
    }
}

/// Sends visitors who are not signed in to the login page.
struct RequireLoginMiddleware: RouterMiddleware {
    typealias Context = AppRequestContext

    func handle(
        _ request: Request,
        context: Context,
        next: (Request, Context) async throws -> Response
    ) async throws -> Response {
        guard context.user != nil else { return .redirect(to: "/login", type: .normal) }
        var response = try await next(request, context)
        // Keep balances out of the browser cache, so they cannot be seen after signing out.
        response.headers[.cacheControl] = "no-store"
        return response
    }
}

extension Request {
    func decodeForm<Form: Decodable>(_ type: Form.Type, context: AppRequestContext) async throws -> Form {
        do {
            return try await URLEncodedFormDecoder().decode(type, from: self, context: context)
        } catch is DecodingError {
            throw HTTPError(.badRequest, message: "The form is incomplete.")
        }
    }
}
