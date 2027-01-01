import BankingAPI
import BankingKit
import SwiftData
import SwiftUI

@main
struct BankingApp: App {
    @State private var session = AppSession.fromInfoPlist()

    var body: some Scene {
        WindowGroup {
            RootView().environment(session)
        }
    }
}

/// Whether someone is signed in, which decides what the app shows.
@MainActor @Observable
final class AppSession {
    enum State {
        case starting, signedOut
        case signedIn(BankingStorage)
    }

    let service: any BankingServiceProtocol
    private let container: ModelContainer
    private(set) var state = State.starting
    /// Why the user has to sign in again.
    private(set) var notice: String?

    init(service: any BankingServiceProtocol, container: ModelContainer) {
        self.service = service
        self.container = container
    }

    func run() async {
        if await service.isSignedIn {
            state = .signedIn(BankingStorage(container: container))
        } else {
            endSession()
        }
        for await _ in service.sessionExpirations {
            notice = SignedOutError().localizedDescription
            endSession()
        }
    }

    func signIn(email: String, password: String, isNew: Bool) async throws {
        if isNew {
            try await service.register(email: email, password: password)
        } else {
            try await service.signIn(email: email, password: password)
        }
        notice = nil
        state = .signedIn(BankingStorage(container: container))
    }

    func signOut() {
        endSession()
        Task { await service.signOut() }
    }

    /// Leaves nothing on the device for the next user to see.
    private func endSession() {
        if case .signedIn(let storage) = state {
            storage.erase()
        } else {
            BankingStorage(container: container).erase()
        }
        state = .signedOut
    }
}

struct RootView: View {
    @Environment(AppSession.self) private var session

    var body: some View {
        Group {
            switch session.state {
            case .starting: ProgressView()
            case .signedOut: LoginView()
            case .signedIn(let storage): AccountsView(service: session.service, storage: storage)
            }
        }
        .task { await session.run() }
    }
}

extension AppSession {
    static func fromInfoPlist() -> AppSession {
        guard let text = Bundle.main.object(forInfoDictionaryKey: "BankingServerURL") as? String,
            let url = URL(string: text), url.host() != nil
        else { fatalError("Set BANKING_SERVER_URL in project.yml") }
        return AppSession(
            service: BankingService(serverURL: url, store: KeychainTokenStore(serverURL: url)),
            container: BankingStorage.container(serverURL: url))
    }
}
