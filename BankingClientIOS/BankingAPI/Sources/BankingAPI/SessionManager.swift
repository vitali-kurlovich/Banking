import Foundation

/// Owns the tokens. A refresh token works only once, so all refreshes go through here, one at a time.
actor SessionManager {
    /// Receives a value when the server ends the session, but not when the user signs out.
    nonisolated let expirations: AsyncStream<Void>

    private let expired: AsyncStream<Void>.Continuation
    private let store: any TokenStore
    private let requestTokens: @Sendable (_ refreshToken: String) async throws -> Tokens
    private var tokens: Tokens?
    private var refreshing: Task<String, any Error>?

    init(store: any TokenStore, requestTokens: @escaping @Sendable (String) async throws -> Tokens) {
        self.store = store
        self.requestTokens = requestTokens
        (expirations, expired) = AsyncStream.makeStream()
        tokens = store.load().flatMap { try? JSONDecoder().decode(Tokens.self, from: $0) }
    }

    var isSignedIn: Bool { tokens != nil }

    func start(_ tokens: Tokens) throws {
        try store.save(JSONEncoder().encode(tokens))
        self.tokens = tokens
    }

    /// Forgets the session and returns its tokens, so they can be cancelled on the server.
    func end() -> Tokens? {
        defer { tokens = nil }
        try? store.save(nil)
        return tokens
    }

    func accessToken() throws -> String {
        guard let tokens else { throw SignedOutError() }
        return tokens.token
    }

    /// Call when the server refuses a token. Returns a different one to try.
    func replacement(for rejected: String) async throws -> String {
        guard let current = tokens else { throw SignedOutError() }
        // Another request already refreshed it.
        if current.token != rejected { return current.token }
        if let refreshing { return try await refreshing.value }

        // A separate task, so that leaving a screen halfway does not lose the new refresh token.
        let task = Task { try await refresh(current) }
        refreshing = task
        defer { refreshing = nil }
        return try await task.value
    }

    private func refresh(_ old: Tokens) async throws -> String {
        do {
            let new = try await requestTokens(old.refreshToken)
            // The user may have signed out in the meantime.
            guard tokens?.refreshToken == old.refreshToken else { throw SignedOutError() }
            tokens = new
            try? store.save(JSONEncoder().encode(new))
            return new.token
        } catch let error as APIError where error.status == 401 {
            if tokens?.refreshToken == old.refreshToken {
                _ = end()
                expired.yield()
            }
            throw SignedOutError()
        }
    }
}
