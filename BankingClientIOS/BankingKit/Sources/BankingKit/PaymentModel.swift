import Foundation
import Observation

public enum Payment: Sendable, Equatable {
    case deposit(amountMinor: Int64, to: UUID)
    case transfer(amountMinor: Int64, from: UUID, to: UUID)
}

/// Sends one payment and makes sure that trying again cannot pay twice.
///
/// If no answer arrives, the money may or may not have moved. The payment is then kept, with its key, and can only
/// be repeated exactly as it was. The server recognises the key and returns the original result.
@MainActor @Observable
public final class PaymentModel {
    public enum State: Equatable {
        /// `problem` says why the last payment was refused.
        case editing(problem: String?)
        case sending
        /// It is not known whether the money moved.
        case unconfirmed
        case done(Transaction)
    }

    public private(set) var state = State.editing(problem: nil)

    private let service: BankingService
    private var pending: (payment: Payment, key: String)?

    public init(service: BankingService) {
        self.service = service
    }

    public func send(_ payment: Payment) async {
        guard case .editing = state else { return }
        await attempt(payment, key: UUID().uuidString, isRetry: false)
    }

    public func retry() async {
        guard state == .unconfirmed, let pending else { return }
        await attempt(pending.payment, key: pending.key, isRetry: true)
    }

    private func attempt(_ payment: Payment, key: String, isRetry: Bool) async {
        pending = (payment, key)
        state = .sending
        do {
            state = .done(try await service.send(payment, key: key))
            pending = nil
        } catch {
            if Self.isRefusal(error) || (!isRetry && Self.wasNeverSent(error)) {
                pending = nil
                state = .editing(problem: error.localizedDescription)
            } else {
                state = .unconfirmed
            }
        }
    }

    /// The server answered that it did not make the payment. For a retry this also covers the earlier attempts,
    /// because the server looks up the key first.
    private static func isRefusal(_ error: any Error) -> Bool {
        guard let error = error as? APIError else { return false }
        return (400..<500).contains(error.status) && ![401, 408].contains(error.status)
    }

    private static func wasNeverSent(_ error: any Error) -> Bool {
        guard let error = error as? URLError else { return false }
        return [.notConnectedToInternet, .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed].contains(error.code)
    }
}
