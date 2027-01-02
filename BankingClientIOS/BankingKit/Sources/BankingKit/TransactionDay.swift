import BankingAPI
import Foundation

/// The transactions of one day, for showing the history in sections.
public struct TransactionDay: Identifiable, Equatable, Sendable {
    /// The start of the day where the user is.
    public let date: Date
    /// In the order they were given.
    public fileprivate(set) var transactions: [Transaction]

    public var id: Date { date }

    /// "Today", "Yesterday" or the date, which has the year only if it is not the current one.
    public func title(now: Date = .now, calendar: Calendar = .current, locale: Locale = .current) -> String {
        if calendar.isDate(date, inSameDayAs: now) { return "Today" }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
            calendar.isDate(date, inSameDayAs: yesterday) {
            return "Yesterday"
        }
        var style = Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone)
            .weekday(.wide).day().month(.wide)
        if !calendar.isDate(date, equalTo: now, toGranularity: .year) { style = style.year() }
        return date.formatted(style)
    }
}

extension Sequence<Transaction> {
    /// Keeps the order, and has each day only once.
    public func groupedByDay(calendar: Calendar = .current) -> [TransactionDay] {
        var days: [TransactionDay] = []
        var indexes: [Date: Int] = [:]
        for transaction in self {
            let date = calendar.startOfDay(for: transaction.createdAt)
            if let index = indexes[date] {
                days[index].transactions.append(transaction)
            } else {
                indexes[date] = days.count
                days.append(TransactionDay(date: date, transactions: [transaction]))
            }
        }
        return days
    }
}
