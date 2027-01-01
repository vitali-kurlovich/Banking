import BankingAPI
import Foundation
import Observation

/// Loads one transaction's category and note, and saves changes to them.
@MainActor @Observable
public final class MetadataModel {
    public enum State: Equatable {
        case loading
        /// Nothing can be edited until loading works, or saving could erase what is on the server.
        case failed(problem: String)
        /// `problem` says why the last save failed.
        case editing(problem: String?)
        case saving
        /// With the values as the server saved them.
        case saved(TransactionMetadata)
    }

    /// The server's limits, in characters.
    public static let maxCategoryLength = 50
    public static let maxNoteLength = 500

    public let transaction: Transaction
    public private(set) var state = State.loading
    public var category = ""
    public var note = ""

    private let service: any BankingServiceProtocol
    private var original = (category: "", note: "")

    public init(transaction: Transaction, service: any BankingServiceProtocol) {
        self.transaction = transaction
        self.service = service
    }

    public var hasChanges: Bool { (category, note) != original }

    /// What has to be corrected before saving, if anything.
    public var lengthProblem: String? {
        if Self.length(category) > Self.maxCategoryLength {
            return "The category can have up to \(Self.maxCategoryLength) characters."
        }
        if Self.length(note) > Self.maxNoteLength { return "The note can have up to \(Self.maxNoteLength) characters." }
        return nil
    }

    public var canSave: Bool {
        guard case .editing = state else { return false }
        return hasChanges && lengthProblem == nil
    }

    /// Does nothing once loaded, so it cannot replace what the user has typed.
    public func load() async {
        switch state {
        case .loading, .failed: break
        case .editing, .saving, .saved: return
        }
        state = .loading
        do {
            let metadata = try await service.metadata(of: transaction)
            original = (metadata.category, metadata.note)
            (category, note) = original
            state = .editing(problem: nil)
        } catch {
            // If cancelled, stay in `loading`, so that the next call starts again.
            if !error.isCancellation { state = .failed(problem: error.localizedDescription) }
        }
    }

    /// Safe to repeat after any failure, because it replaces both values.
    public func save() async {
        guard canSave else { return }
        state = .saving
        do {
            state = .saved(try await service.setMetadata(of: transaction, category: category, note: note))
        } catch {
            state = .editing(problem: error.localizedDescription)
        }
    }

    /// The server removes surrounding spaces before it checks the length.
    private static func length(_ text: String) -> Int {
        text.trimmingCharacters(in: .whitespacesAndNewlines).count
    }
}
