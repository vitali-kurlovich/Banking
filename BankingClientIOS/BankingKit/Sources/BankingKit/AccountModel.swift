import Foundation
import Observation

/// One account with its history, kept up to date by the server. Starts with what is saved on this device.
@MainActor @Observable
public final class AccountModel {
    public private(set) var account: Account
    /// Newest first.
    public private(set) var transactions: [Transaction] = []
    /// Whether the history has come from the server, and not only from this device.
    public private(set) var hasLoaded = false
    public private(set) var hasMore = false
    public private(set) var isLive = false
    public private(set) var problem: String?

    private let service: BankingService
    private let storage: BankingStorage
    private let pageSize: Int
    private var isLoadingMore = false

    public init(account: Account, service: BankingService, storage: BankingStorage, pageSize: Int = 50) {
        self.account = account
        self.service = service
        self.storage = storage
        self.pageSize = pageSize
    }

    /// Loads the history, then follows changes until cancelled. Reconnects when the connection is lost.
    public func follow(retryDelay: Duration = .seconds(3)) async {
        defer { isLive = false }
        if !hasLoaded, transactions.isEmpty { transactions = storage.transactions(of: account.id) }
        while !Task.isCancelled {
            do {
                if !hasLoaded { try await loadFirstPage() }
                var isSynced = false
                for try await event in try await service.events(of: account.id, after: transactions.first?.id ?? 0) {
                    isLive = true
                    problem = nil
                    apply(event)
                    // The server does not send metadata saved while disconnected, so look once per connection.
                    if !isSynced {
                        try await reloadMetadata()
                        isSynced = true
                    }
                }
            } catch is SignedOutError {
                return
            } catch {
                if !error.isCancellation { problem = error.localizedDescription }
            }
            isLive = false
            try? await Task.sleep(for: retryDelay)
        }
    }

    public func loadMore() async {
        guard hasMore, !isLoadingMore, let last = transactions.last else { return }
        isLoadingMore = true
        defer { isLoadingMore = false }
        do {
            let page = try await service.transactions(of: account.id, before: last.id, limit: pageSize)
            transactions += page
            storage.save(page)
            hasMore = page.count == pageSize
        } catch {
            if !error.isCancellation { problem = error.localizedDescription }
        }
    }

    private func loadFirstPage() async throws {
        let page = try await service.transactions(of: account.id, limit: pageSize)
        transactions = page
        storage.replaceTransactions(of: account.id, with: page)
        hasMore = page.count == pageSize
        hasLoaded = true
        problem = nil
    }

    /// Gets the categories and notes of all transactions shown.
    private func reloadMetadata() async throws {
        guard let oldest = transactions.last?.id else { return }
        var before: Int?
        while true {
            let page = try await service.transactions(of: account.id, before: before, limit: pageSize)
            let loaded = Dictionary(uniqueKeysWithValues: page.map { ($0.id, $0) })
            for index in transactions.indices {
                guard let new = loaded[transactions[index].id] else { continue }
                transactions[index].category = new.category
                transactions[index].note = new.note
            }
            storage.save(transactions.filter { loaded[$0.id] != nil })
            guard page.count == pageSize, let last = page.last?.id, last > oldest else { return }
            before = last
        }
    }

    /// Shows a category and note that were just saved.
    public func apply(_ metadata: TransactionMetadata) {
        guard let index = transactions.firstIndex(where: { $0.id == metadata.transactionId }) else { return }
        // The server leaves empty values out of transactions.
        transactions[index].category = metadata.category.isEmpty ? nil : metadata.category
        transactions[index].note = metadata.note.isEmpty ? nil : metadata.note
        storage.save([transactions[index]])
    }

    func apply(_ event: AccountEvent) {
        switch event {
        case .transaction(let transaction):
            // Ids only increase, so anything else has been received already.
            guard transaction.id > transactions.first?.id ?? 0 else { return }
            transactions.insert(transaction, at: 0)
            storage.save([transaction])
        case .balance(let balance):
            account.balanceMinor = balance.balanceMinor
            storage.setBalance(balance.balanceMinor, of: account.id)
        case .metadata(let metadata):
            apply(metadata)
        }
    }
}
