import Foundation
import HTTPTypes
import Hummingbird
import OpenAPIRuntime

/// The user and session behind the API request being handled.
struct APIAuth: Sendable {
    @TaskLocal static var current: APIAuth?

    let user: CurrentUser
    let sessionID: UUID
    let token: String

    static func require() throws -> APIAuth {
        guard let current else { throw unauthorized }
        return current
    }

    static let unauthorized = HTTPError(
        .unauthorized,
        headers: [.wwwAuthenticate: "Bearer"],
        message: "Sign in and send the token as Authorization: Bearer <token>"
    )
}

/// Requires a JWT access token for every API operation except the ones listed here.
/// Cookies are ignored, so other websites cannot call the API through a signed-in browser.
struct APIAuthMiddleware: ServerMiddleware {
    static let publicOperations: Set<String> = ["getHealth", "register", "login", "refresh"]

    let auth: AuthService

    func intercept(
        _ request: HTTPRequest,
        body: HTTPBody?,
        metadata: ServerRequestMetadata,
        operationID: String,
        next: @Sendable (HTTPRequest, HTTPBody?, ServerRequestMetadata) async throws -> (HTTPResponse, HTTPBody?)
    ) async throws -> (HTTPResponse, HTTPBody?) {
        if Self.publicOperations.contains(operationID) {
            return try await next(request, body, metadata)
        }
        guard let token = Self.bearerToken(request),
            let (user, sessionID) = try await auth.authenticate(accessToken: token)
        else {
            throw APIAuth.unauthorized
        }
        return try await APIAuth.$current.withValue(APIAuth(user: user, sessionID: sessionID, token: token)) {
            try await next(request, body, metadata)
        }
    }

    private static func bearerToken(_ request: HTTPRequest) -> String? {
        guard let header = request.headerFields[.authorization] else { return nil }
        let parts = header.split(separator: " ")
        guard parts.count == 2, parts[0].lowercased() == "bearer" else { return nil }
        return String(parts[1])
    }
}
