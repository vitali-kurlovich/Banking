@testable import BankingKit

@MainActor
func memoryStorage() -> BankingStorage { BankingStorage(container: BankingStorage.inMemoryContainer()) }
