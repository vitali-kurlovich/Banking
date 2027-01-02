import BankingAPI
import BankingAPITestSupport
import Foundation
import Testing

@testable import BankingKit

struct TransactionDayTests {
    private let locale = Locale(identifier: "en_US")

    private func calendar(_ timeZone: String) throws -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: timeZone))
        return calendar
    }

    private func date(_ text: String) throws -> Date { try Date(text, strategy: .iso8601) }

    private func transaction(_ id: Int, _ time: String) throws -> Transaction {
        var transaction = try BankingAPITestSupport.transaction(id: id)
        transaction.createdAt = try date(time)
        return transaction
    }

    @Test func daysFollowTheTimeZone() throws {
        let history = [
            try transaction(4, "2026-03-02T01:00:00Z"), try transaction(3, "2026-03-01T23:30:00Z"),
            try transaction(2, "2026-03-01T22:00:00Z"), try transaction(1, "2026-02-27T12:00:00Z"),
        ]
        let utc = history.groupedByDay(calendar: try calendar("UTC"))
        #expect(utc.map { $0.transactions.map(\.id) } == [[4], [3, 2], [1]])
        #expect(utc.map(\.date) == [
            try date("2026-03-02T00:00:00Z"), try date("2026-03-01T00:00:00Z"), try date("2026-02-27T00:00:00Z"),
        ])
        // One hour ahead, so 23:30 is already the next day.
        let berlin = history.groupedByDay(calendar: try calendar("Europe/Berlin"))
        #expect(berlin.map { $0.transactions.map(\.id) } == [[4, 3], [2], [1]])
        #expect([Transaction]().groupedByDay().isEmpty)
    }

    /// The list needs unique sections, even if the server's clock was once set back.
    @Test func eachDayAppearsOnce() throws {
        let days = [
            try transaction(3, "2026-03-01T10:00:00Z"), try transaction(2, "2026-03-02T10:00:00Z"),
            try transaction(1, "2026-03-01T09:00:00Z"),
        ].groupedByDay(calendar: try calendar("UTC"))
        #expect(days.map { $0.transactions.map(\.id) } == [[3, 1], [2]])
    }

    @Test(arguments: [
        ("2027-01-02T23:59:00Z", "Today"), ("2027-01-01T00:00:00Z", "Yesterday"),
        ("2026-12-31T12:00:00Z", "Thursday, December 31, 2026"),
    ])
    func titles(time: String, expected: String) throws {
        let calendar = try calendar("UTC")
        let day = try #require([try transaction(1, time)].groupedByDay(calendar: calendar).first)
        #expect(day.title(now: try date("2027-01-02T08:00:00Z"), calendar: calendar, locale: locale) == expected)
    }

    @Test func currentYearIsLeftOut() throws {
        let calendar = try calendar("UTC")
        let day = try #require([try transaction(1, "2027-01-02T12:00:00Z")].groupedByDay(calendar: calendar).first)
        #expect(day.title(now: try date("2027-03-01T08:00:00Z"), calendar: calendar, locale: locale)
            == "Saturday, January 2")
    }
}
