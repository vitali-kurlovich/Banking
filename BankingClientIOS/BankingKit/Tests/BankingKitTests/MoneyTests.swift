import Foundation
import Testing

@testable import BankingKit

struct MoneyTests {
    let us = Locale(identifier: "en_US")
    let german = Locale(identifier: "de_DE")

    @Test(arguments: [
        ("12.50", "USD", 1250), ("12.5", "USD", 1250), ("12", "USD", 1200), (" 0.01 ", "USD", 1),
        ("500", "JPY", 500), ("1.234", "KWD", 1234), ("90071992547409.91", "USD", 9_007_199_254_740_991),
    ])
    func parses(text: String, currency: String, expected: Int64) {
        #expect(Money.parse(text, currency: currency, locale: us) == expected)
    }

    @Test(arguments: [
        "", "0", "0.00", "-5", "+5", "1.234", "1.", ".5", "1,000", "1.2.3", "abc", "1e3",
        "90071992547409.92", "99999999999999999999999",
    ])
    func rejects(text: String) {
        #expect(Money.parse(text, currency: "USD", locale: us) == nil)
    }

    @Test func rejectsDecimalsWhereThereAreNone() {
        #expect(Money.parse("5.0", currency: "JPY", locale: us) == nil)
    }

    @Test func usesTheLocalesSeparatorAndDigits() {
        #expect(Money.parse("12,50", currency: "EUR", locale: german) == 1250)
        #expect(Money.parse("12.50", currency: "EUR", locale: german) == nil)
        #expect(Money.parse("١٢", currency: "USD", locale: us) == 1200)
    }

    @Test func formats() {
        #expect(Money.format(123_450, currency: "USD", locale: us) == "$1,234.50")
        #expect(Money.format(-5, currency: "USD", locale: us) == "-$0.05")
        #expect(Money.format(1250, currency: "USD", showPlus: true, locale: us) == "+$12.50")
        #expect(Money.format(500, currency: "JPY", locale: us) == "¥500")
        #expect(Money.format(9_007_199_254_740_991, currency: "USD", locale: us) == "$90,071,992,547,409.91")
    }
}
