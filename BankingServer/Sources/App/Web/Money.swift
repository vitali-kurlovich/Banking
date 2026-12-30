import Foundation

/// Converts between amounts people read ("12.50") and the smallest currency unit (1250).
/// Works on digits rather than floating-point numbers, so nothing is ever rounded.
enum Money {
    private static let noDecimals: Set<String> = [
        "BIF", "CLP", "DJF", "GNF", "ISK", "JPY", "KMF", "KRW", "PYG", "RWF", "UGX", "VND", "VUV", "XAF", "XOF", "XPF",
    ]
    private static let threeDecimals: Set<String> = ["BHD", "IQD", "JOD", "KWD", "LYD", "OMR", "TND"]

    static func decimals(for currency: String) -> Int {
        noDecimals.contains(currency) ? 0 : threeDecimals.contains(currency) ? 3 : 2
    }

    /// Returns nil unless the text is a plain positive number with no more decimals than the currency has.
    static func parse(_ text: String, currency: String) -> Int64? {
        let decimals = decimals(for: currency)
        let parts = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: ".", omittingEmptySubsequences: false)
        guard (1...2).contains(parts.count), !parts[0].isEmpty else { return nil }
        let fraction = parts.count == 2 ? parts[1] : ""
        guard parts.count == 1 || (1...max(decimals, 1)).contains(fraction.count), fraction.count <= decimals else {
            return nil
        }
        let digits = parts[0] + fraction + String(repeating: "0", count: decimals - fraction.count)
        guard digits.utf8.allSatisfy({ (48...57).contains($0) }), let amount = Int64(digits), amount > 0 else {
            return nil
        }
        return amount
    }

    /// For example `-1,234.50 USD`.
    static func format(_ amount: Int64, currency: String, showPlus: Bool = false) -> String {
        let decimals = decimals(for: currency)
        var digits = String(amount.magnitude)
        digits = String(repeating: "0", count: max(0, decimals + 1 - digits.count)) + digits
        var whole = ""
        for (index, digit) in digits.dropLast(decimals).reversed().enumerated() {
            if index > 0, index.isMultiple(of: 3) { whole.append(",") }
            whole.append(digit)
        }
        let sign = amount < 0 ? "-" : showPlus && amount > 0 ? "+" : ""
        let fraction = decimals > 0 ? "." + digits.suffix(decimals) : ""
        return "\(sign)\(String(whole.reversed()))\(fraction) \(currency)"
    }
}
