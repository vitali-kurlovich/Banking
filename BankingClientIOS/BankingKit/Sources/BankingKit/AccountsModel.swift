import BankingAPI
import Foundation
import Observation

/// The user's accounts, oldest first.
@MainActor @Observable
public final class AccountsModel {
    /// Nil until there is something to show.
    public private(set) var accounts: [Account]?
    public private(set) var problem: String?

    private let service: any BankingServiceProtocol
    private let storage: BankingStorage

    public init(service: any BankingServiceProtocol, storage: BankingStorage) {
        self.service = service
        self.storage = storage
    }

    /// Shows the accounts saved on this device, then those from the server.
    public func load() async {
        let saved = storage.accounts()
        if !saved.isEmpty { accounts = saved }
        do {
            let loaded = try await service.accounts()
            accounts = loaded
            problem = nil
            storage.replaceAccounts(with: loaded)
        } catch {
            if !error.isCancellation { problem = error.localizedDescription }
        }
    }

    /// Shows an account that was just created.
    public func add(_ account: Account) {
        let all = (accounts ?? []) + [account]
        accounts = all
        storage.replaceAccounts(with: all)
    }
}
