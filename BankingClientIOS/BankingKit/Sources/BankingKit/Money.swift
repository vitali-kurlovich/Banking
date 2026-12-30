import Foundation

/// Converts between amounts people read ("12.50") and the smallest currency unit (1250), without floating point.
/// The number of decimals per currency must match `Money.swift` in BankingServer.
public enum Money {
    /// The largest amount the API accepts.
    static let maximum: Int64 = 9_007_199_254_740_991

    private static let noDecimals: Set<String> = [
        "BIF", "CLP", "DJF", "GNF", "ISK", "JPY", "KMF", "KRW", "PYG", "RWF", "UGX", "VND", "VUV", "XAF", "XOF", "XPF",
    ]
    private static let threeDecimals: Set<String> = ["BHD", "IQD", "JOD", "KWD", "LYD", "OMR", "TND"]

    static func decimals(for currency: String) -> Int {
        noDecimals.contains(currency) ? 0 : threeDecimals.contains(currency) ? 3 : 2
    }

    /// Returns nil unless the text is a plain positive number with no more decimals than the currency has.
    /// Only the locale's own decimal separator is accepted: guessing could turn 1.234 into a thousand times more or less.
    public static func parse(_ text: String, currency: String, locale: Locale = .current) -> Int64? {
        let decimals = decimals(for: currency)
        let parts = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .components(separatedBy: locale.decimalSeparator ?? ".")
        guard (1...2).contains(parts.count), !parts[0].isEmpty else { return nil }
        let fraction = parts.count == 2 ? parts[1] : ""
        guard parts.count == 1 || !fraction.isEmpty, fraction.count <= decimals else { return nil }

        var amount: Int64 = 0
        for character in parts[0] + fraction + String(repeating: "0", count: decimals - fraction.count) {
            // Number pads type the locale's digits, which are not always 0-9.
            guard let digit = character.wholeNumberValue, (0...9).contains(digit) else { return nil }
            amount = amount * 10 + Int64(digit)
            guard amount <= maximum else { return nil }
        }
        return amount > 0 ? amount : nil
    }

    public static func format(
        _ amount: Int64, currency: String, showPlus: Bool = false, locale: Locale = .current
    ) -> String {
        let decimals = decimals(for: currency)
        let value = Decimal(amount) / pow(Decimal(10), decimals)
        return value.formatted(
            .currency(code: currency)
                .precision(.fractionLength(decimals))
                .sign(strategy: showPlus ? .always(showZero: false) : .automatic)
                .locale(locale))
    }
}
