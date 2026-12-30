import Foundation

/// What one rented server costs and when it is due. Entered on the phone or
/// brought along by the desktop's "Export for phone". Pure rules, no UI.
struct ServerPayment: Codable, Identifiable, Equatable {
    var id: String
    var name: String
    /// Every IP or hostname of the server, lower case: how relay rows find it.
    var hosts: [String]
    var price: Double
    var currency: String
    var provider: String
    /// "2027-01-15"; nil = no date set.
    var due: String?
    /// Day of the month it renews on, kept apart from `due` so a server due on
    /// the 31st is back on the 31st after February.
    var day: Int

    init(id: String = UUID().uuidString, name: String, hosts: [String], price: Double = 0,
         currency: String = "usd", provider: String = "", due: String? = nil, day: Int? = nil) {
        self.id = id; self.name = name
        self.hosts = hosts.map(PaymentRules.host).filter { !$0.isEmpty }
        self.price = PaymentRules.price(price)
        self.currency = PaymentRules.currency(currency)
        self.provider = PaymentRules.text(provider)
        self.due = due.flatMap(PaymentRules.validDay)
        self.day = day ?? self.due.flatMap { PaymentRules.parts($0)?.d } ?? 1
    }
}

enum PaymentRules {
    static let calendar = Calendar(identifier: .gregorian)

    static func host(_ s: String) -> String { s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
    static func text(_ s: String) -> String {
        String(s.filter { $0 != "<" && $0 != ">" && !$0.isNewline }.trimmingCharacters(in: .whitespaces).prefix(40))
    }
    static func price(_ p: Double) -> Double {
        p.isFinite && p > 0 ? min(100_000, (p * 100).rounded() / 100) : 0
    }
    static func currency(_ c: String) -> String {
        let l = c.trimmingCharacters(in: .whitespaces).lowercased()
        return l.count == 3 && l.allSatisfy { $0.isASCII && $0.isLetter } ? l : "usd"
    }

    static func parts(_ s: String) -> (y: Int, m: Int, d: Int)? {
        let p = s.split(separator: "-", omittingEmptySubsequences: false)
        guard p.count == 3, p[0].count == 4, p[1].count == 2, p[2].count == 2,
              let y = Int(p[0]), let m = Int(p[1]), let d = Int(p[2]) else { return nil }
        return (y, m, d)
    }
    static func date(_ s: String) -> Date? {
        guard let p = parts(s), (1...12).contains(p.m), p.d >= 1, p.d <= daysIn(p.y, p.m) else { return nil }
        // Noon: a clock change at midnight cannot push it onto another day.
        return calendar.date(from: DateComponents(year: p.y, month: p.m, day: p.d, hour: 12))
    }
    static func validDay(_ s: String) -> String? { date(s) == nil ? nil : s }
    static func day(_ d: Date) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: d)
        return String(format: "%04d-%02d-%02d", c.year ?? 1970, c.month ?? 1, c.day ?? 1)
    }
    static func daysIn(_ y: Int, _ m: Int) -> Int {
        [31, (y % 4 == 0 && y % 100 != 0) || y % 400 == 0 ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31][max(0, min(11, m - 1))]
    }

    /// Calendar days from today to the due date (negative = late).
    static func daysTo(_ due: String?, now: Date = Date()) -> Int? {
        guard let due, let d = date(due), let today = date(day(now)) else { return nil }
        return Int((d.timeIntervalSince(today) / 86_400).rounded())
    }

    /// The same day one month on, on the last day of a month too short for it.
    static func nextMonth(_ due: String, day: Int) -> String? {
        guard let p = parts(due) else { return nil }
        let y = p.m == 12 ? p.y + 1 : p.y, m = p.m == 12 ? 1 : p.m + 1
        return String(format: "%04d-%02d-%02d", y, m, min(max(1, day), daysIn(y, m)))
    }

    static func when(_ days: Int) -> String {
        switch days {
        case ..<(-1): return "\(-days) days late"
        case -1: return "1 day late"
        case 0: return "today"
        case 1: return "tomorrow"
        default: return "in \(days) days"
        }
    }

    /// The `vps` list of a desktop export. Anything malformed is skipped: a bad
    /// price must never stop the fleet itself from being imported.
    static func fromExport(_ data: Data) -> [ServerPayment] {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let list = root["vps"] as? [Any] else { return [] }
        let cur = root["currency"] as? String ?? "usd"
        return list.prefix(2000).compactMap { v in
            guard let o = v as? [String: Any], let name = o["name"] as? String, !text(name).isEmpty,
                  let hosts = o["hosts"] as? [String] else { return nil }
            let p = ServerPayment(name: text(name), hosts: Array(hosts.prefix(64)),
                                  price: (o["price"] as? NSNumber)?.doubleValue ?? 0,
                                  currency: o["currency"] as? String ?? cur,
                                  provider: o["provider"] as? String ?? "", due: o["due"] as? String)
            return p.hosts.isEmpty ? nil : p
        }
    }

    /// An import updates what it knows and keeps what was typed on the phone
    /// (dates above all: the desktop file may not carry them). Entries whose
    /// server is in neither the file nor the new list are dropped.
    static func merge(_ current: [ServerPayment], with file: [ServerPayment], fleetHosts: Set<String>) -> [ServerPayment] {
        var left = current
        var out: [ServerPayment] = []
        for f in file {
            var n = f
            if let i = left.firstIndex(where: { !Set($0.hosts).isDisjoint(with: f.hosts) }) {
                let old = left.remove(at: i)
                // Two entries that turned out to be one machine count once.
                left.removeAll { !Set($0.hosts).isDisjoint(with: f.hosts) }
                n.id = old.id
                if n.price == 0 { n.price = old.price; n.currency = old.currency }
                if n.provider.isEmpty { n.provider = old.provider }
                if n.due == nil { n.due = old.due; n.day = old.day }
            }
            out.append(n)
        }
        return out + left.filter { !fleetHosts.isDisjoint(with: $0.hosts) }
    }

    /// Sum per currency, biggest first.
    static func totals(_ list: [ServerPayment]) -> [(currency: String, sum: Double)] {
        Dictionary(grouping: list.filter { $0.price > 0 }, by: \.currency)
            .map { ($0.key, $0.value.reduce(0) { $0 + $1.price }) }
            .sorted { $0.1 != $1.1 ? $0.1 > $1.1 : $0.0 < $1.0 }
    }

    static func money(_ x: Double, _ currency: String) -> String {
        let f = NumberFormatter()
        f.numberStyle = .currency
        f.locale = Locale(identifier: "en_US")
        f.currencyCode = currency.uppercased()
        return f.string(from: NSNumber(value: x)) ?? String(format: "%.2f %@", x, currency.uppercased())
    }
}
