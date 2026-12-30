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
            let page = ErrorPage(title: error.status.reasonPhrase, message: error.body ?? "Check the address and try again.")
            return try templates.page("error", page, status: error.status).response(from: request, context: context)
        }
    }
}

struct ErrorPage {
    let title: String
    let message: String
}
