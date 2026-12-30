import BankingKit
import SwiftUI

@main
struct BankingApp: App {
    @State private var session = AppSession(service: .fromInfoPlist())

    var body: some Scene {
        WindowGroup {
            RootView().environment(session)
        }
    }
}

/// Whether someone is signed in, which decides what the app shows.
@MainActor @Observable
final class AppSession {
    enum State { case starting, signedOut, signedIn }

    let service: BankingService
    private(set) var state = State.starting
    /// Why the user has to sign in again.
    private(set) var notice: String?

    init(service: BankingService) {
        self.service = service
    }

    func run() async {
        state = await service.isSignedIn ? .signedIn : .signedOut
        for await _ in service.sessionExpirations {
            notice = SignedOutError().localizedDescription
            state = .signedOut
        }
    }

    func signIn(email: String, password: String, isNew: Bool) async throws {
        if isNew {
            try await service.register(email: email, password: password)
        } else {
            try await service.signIn(email: email, password: password)
        }
        notice = nil
        state = .signedIn
    }

    func signOut() {
        state = .signedOut
        Task { await service.signOut() }
    }
}

struct RootView: View {
    @Environment(AppSession.self) private var session

    var body: some View {
        Group {
            switch session.state {
            case .starting: ProgressView()
            case .signedOut: LoginView()
            case .signedIn: AccountsView(service: session.service)
            }
        }
        .task { await session.run() }
    }
}

extension BankingService {
    static func fromInfoPlist() -> BankingService {
        guard let text = Bundle.main.object(forInfoDictionaryKey: "BankingServerURL") as? String,
            let url = URL(string: text), url.host() != nil
        else { fatalError("Set BANKING_SERVER_URL in project.yml") }
        return BankingService(serverURL: url, store: KeychainTokenStore(serverURL: url))
    }
}
