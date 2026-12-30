import Foundation
import ServiceLifecycle
import Synchronization

/// Wakes open event streams when an account changes.
///
/// It carries no data: a woken stream reads what is new from the database. So events are always in order,
/// and a wake-up that is merged with another loses nothing.
final class AccountChanges: Service {
    private let subscribers = Mutex<[UUID: [UUID: AsyncStream<Void>.Continuation]]>([:])
    private let heartbeat: Duration

    init(heartbeat: Duration = .seconds(15)) {
        self.heartbeat = heartbeat
    }

    func subscribe(to accountID: UUID) -> AsyncStream<Void> {
        let (stream, continuation) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        let id = UUID()
        subscribers.withLock { $0[accountID, default: [:]][id] = continuation }
        continuation.onTermination = { [weak self] _ in
            self?.subscribers.withLock {
                $0[accountID]?[id] = nil
                if $0[accountID]?.isEmpty == true { $0[accountID] = nil }
            }
        }
        return stream
    }

    func notify(_ accountIDs: UUID...) {
        let continuations = subscribers.withLock { all in accountIDs.flatMap { all[$0].map { Array($0.values) } ?? [] } }
        for continuation in continuations { continuation.yield() }
    }

    var subscriberCount: Int {
        subscribers.withLock { $0.values.reduce(0) { $0 + $1.count } }
    }

    /// Wakes every stream regularly, so each one notices closed connections and ended sessions.
    func run() async throws {
        try? await cancelWhenGracefulShutdown {
            while true {
                try await Task.sleep(for: self.heartbeat)
                let continuations = self.subscribers.withLock { $0.values.flatMap { Array($0.values) } }
                for continuation in continuations { continuation.yield() }
            }
        }
    }
}
