import Foundation

/// The text format of `text/event-stream`.
enum ServerSentEvent {
    /// Tells clients how long to wait before reconnecting, in milliseconds.
    static let retry = "retry: 3000\n\n"
    /// A comment, which clients ignore.
    static let keepAlive = ": keep-alive\n\n"

    static func encode(_ name: String, id: Int? = nil, _ data: some Encodable) throws -> String {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        // JSON from this encoder is a single line, as the format requires.
        let json = String(decoding: try encoder.encode(data), as: UTF8.self)
        return (id.map { "id: \($0)\n" } ?? "") + "event: \(name)\ndata: \(json)\n\n"
    }
}
