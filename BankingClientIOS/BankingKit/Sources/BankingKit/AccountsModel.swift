import BankingAPI
import Foundation
import Observation



struct AccountsRepository {
    private let service: any BankingServiceQueries
    private let storage: BankingStorage
    
    init(service: any BankingServiceQueries, storage: BankingStorage) {
        self.service = service
        self.storage = storage
    }
}


/// The user's accounts, oldest first.
@MainActor @Observable
public final class AccountsModel {
    /// Nil until there is something to show.
    public private(set) var accounts: [Account]?
    /// By account id. Those not known yet are missing.
    public private(set) var balances: [UUID: Amount] = [:]
    public private(set) var problem: String?

    private let service: any BankingServiceQueries
    private let storage: BankingStorage

    public init(service: any BankingServiceQueries, storage: BankingStorage) {
        self.service = service
        self.storage = storage
    }

    /// Shows the accounts saved on this device, then those from the server.
    public func load() async {
        let saved = storage.accounts()
        if !saved.isEmpty { accounts = saved }
        balances.merge(storage.balances()) { $1 }
        do {
            let loaded = try await service.accounts()
            accounts = loaded
            storage.replaceAccounts(with: loaded)
            // After the accounts, so that none of them is left without a balance.
            show(try await service.balances())
            problem = nil
        } catch {
            if !error.isCancellation { problem = error.localizedDescription }
        }
    }

    private func show(_ new: [AccountBalance]) {
        for balance in new { balances[balance.accountId] = balance.amount }
        storage.save(new)
    }

    /// Shows an account that was just created, so its balance is zero.
    public func add(_ account: Account) {
        let all = (accounts ?? []) + [account]
        accounts = all
        storage.replaceAccounts(with: all)
        let zero = Amount(amountMinor: 0, currency: account.currency)
        show([AccountBalance(accountId: account.id, amount: zero, updateDate: account.createdAt)])
    }
}
