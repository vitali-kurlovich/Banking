import Hummingbird

struct AppRequestContext: RequestContext {
    var coreContext: CoreRequestContextStorage
    /// Set on web pages when the browser is signed in. API operations use `APIAuth.current` instead.
    var user: CurrentUser?

    init(source: Source) {
        self.coreContext = .init(source: source)
    }

    func requireUser() throws -> CurrentUser {
        guard let user else { throw HTTPError(.unauthorized, message: "Sign in to continue") }
        return user
    }
}
