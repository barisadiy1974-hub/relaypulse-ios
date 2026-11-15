import Foundation

/// Each server's traffic over its billing month and the quota set for it —
/// the VPS Info page. Same rules as desktop src/vps-usage.js:
///
/// Every poll already reads the box's byte counters (/proc/net/dev, since
/// boot). The month is summed from the growth between polls; a counter that
/// went down is a reboot only when the box's uptime says it booted after the
/// last poll (rows of one box can answer out of order). Traffic while the app
/// is closed is still counted at the next poll, unless the box rebooted.
/// Default counting is in + out; the month starts on the renewal day.
///
/// Keyed by the box's public IP (agent `publicIp`), else the row's host.
final class VpsUsage {
    static let shared = VpsUsage()

    struct Quota: Codable, Equatable {
        var tb: Double
        var outOnly: Bool
        var resetDay: Int
    }

    struct Record: Codable {
        var period: Double
        var rx: Double
        var tx: Double
        var lastRx: Double
        var lastTx: Double
        var since: Double
        var partial: Bool
        var seen: Double
        var hist: [[Double]]
        var memTotalMB: Double?
        var memUsedMB: Double?
    }

    struct Report {
        var counted: Double
        var rx: Double
        var tx: Double
        var projected: Double?
        var since: Date?
        var partial: Bool
        var start: Date
        var end: Date
        var quota: Quota?
        var pct: Double?
        var projectedPct: Double?
        var memTotalMB: Double?
        var memUsedMB: Double?
    }

    private struct Store: Codable {
        var traffic: [String: Record] = [:]
        var quotas: [String: Quota] = [:]
    }

    private let key = "vpsUsage.v1"
    private let lock = NSLock()
    private var data: Store
    private var savedAt = Date.distantPast
    private static let day: Double = 86_400
    private static let sampleEvery: Double = 1_800

    private init() {
        if let raw = UserDefaults.standard.data(forKey: key),
           let s = try? JSONDecoder().decode(Store.self, from: raw) {
            data = s
        } else {
            data = Store()
        }
    }

    private func save(force: Bool = false) {
        let now = Date()
        guard force || now.timeIntervalSince(savedAt) > 60 else { return }
        savedAt = now
        if let raw = try? JSONEncoder().encode(data) { UserDefaults.standard.set(raw, forKey: key) }
    }

    static func norm(_ h: String) -> String { h.trimmingCharacters(in: .whitespaces).lowercased() }

    /// "up 2 weeks, 3 days, 4 hours" or "12:00 up 3 days, 4:05, ..." -> seconds.
    static func uptimeSeconds(_ text: String?) -> Double? {
        let s = (text ?? "").lowercased()
        guard s.range(of: #"\bup\b"#, options: .regularExpression) != nil else { return nil }
        let units: [String: Double] = ["year": 31_536_000, "month": 2_592_000, "week": 604_800,
                                       "day": 86_400, "hour": 3_600, "minute": 60, "min": 60]
        var sec = 0.0
        var found = false
        let re = try! NSRegularExpression(pattern: #"(\d+)\s*(year|month|week|day|hour|minute|min)s?\b"#)
        let ns = s as NSString
        for m in re.matches(in: s, range: NSRange(location: 0, length: ns.length)) {
            sec += (Double(ns.substring(with: m.range(at: 1))) ?? 0) * (units[ns.substring(with: m.range(at: 2))] ?? 0)
            found = true
        }
        let hm = try! NSRegularExpression(pattern: #"up\s+(?:\d+\s+days?,\s*)?(\d+):(\d+)"#)
        if let m = hm.firstMatch(in: s, range: NSRange(location: 0, length: ns.length)) {
            sec += (Double(ns.substring(with: m.range(at: 1))) ?? 0) * 3600 + (Double(ns.substring(with: m.range(at: 2))) ?? 0) * 60
            found = true
        }
        return found ? sec : nil
    }

    static func periodStart(_ resetDay: Int, _ now: Date = Date()) -> Date {
        let day = max(1, min(28, resetDay))
        let cal = Calendar.current
        var c = cal.dateComponents([.year, .month], from: now)
        c.day = day
        var start = cal.date(from: c) ?? now
        if start > now { start = cal.date(byAdding: .month, value: -1, to: start) ?? start }
        return start
    }

    static func nextPeriodStart(_ resetDay: Int, _ now: Date = Date()) -> Date {
        Calendar.current.date(byAdding: .month, value: 1, to: periodStart(resetDay, now)) ?? now
    }

    func quota(_ host: String) -> Quota? {
        lock.lock(); defer { lock.unlock() }
        return data.quotas[Self.norm(host)]
    }

    /// One quota for a whole box, written to each of its hosts. tb 0 removes it.
    func setQuota(_ hosts: [String], _ q: Quota) {
        lock.lock()
        let clean = Quota(tb: max(0, min(10_000, (q.tb * 100).rounded() / 100)),
                          outOnly: q.outOnly, resetDay: max(1, min(28, q.resetDay)))
        for h in hosts.map(Self.norm) where !h.isEmpty {
            if clean.tb > 0 { data.quotas[h] = clean } else { data.quotas.removeValue(forKey: h) }
        }
        save(force: true)
        lock.unlock()
    }

    /// A good poll of a server: byte counters since boot, uptime text, memory.
    func note(_ host: String, rx: Double?, tx: Double?, uptime: String?, memTotalMB: Double?, memUsedMB: Double?) {
        let h = Self.norm(host)
        guard !h.isEmpty, let rx, let tx, rx >= 0, tx >= 0 else { return }
        lock.lock(); defer { lock.unlock() }
        let now = Date().timeIntervalSince1970
        let resetDay = data.quotas[h]?.resetDay ?? 1
        let start = Self.periodStart(resetDay).timeIntervalSince1970
        guard var r = data.traffic[h] else {
            let up = Self.uptimeSeconds(uptime)
            let boot = up.map { now - $0 }
            let bootedInMonth = boot.map { $0 >= start } ?? false
            let since = bootedInMonth ? boot! : now
            var r = Record(period: start, rx: bootedInMonth ? rx : 0, tx: bootedInMonth ? tx : 0,
                           lastRx: rx, lastTx: tx, since: since, partial: since > start + 60,
                           seen: now, hist: [], memTotalMB: memTotalMB, memUsedMB: memUsedMB)
            sample(&r, now)
            data.traffic[h] = r
            save()
            return
        }
        r.memTotalMB = memTotalMB ?? r.memTotalMB
        r.memUsedMB = memUsedMB ?? r.memUsedMB
        if rx < r.lastRx || tx < r.lastTx {
            let up = Self.uptimeSeconds(uptime)
            let rebooted = up.map { now - $0 > r.seen - 300 } ?? false
            if !rebooted {
                r.seen = max(r.seen, now)
                data.traffic[h] = r
                return
            }
        }
        let dRx = rx >= r.lastRx ? rx - r.lastRx : rx
        let dTx = tx >= r.lastTx ? tx - r.lastTx : tx
        if r.period != start {
            r.period = start; r.rx = 0; r.tx = 0; r.since = start; r.partial = false
        }
        r.rx += dRx; r.tx += dTx; r.lastRx = rx; r.lastTx = tx
        sample(&r, now)
        r.seen = now
        data.traffic[h] = r
        save()
    }

    /// The month's running totals every half hour, two days kept: the
    /// projection uses the rate of the last 24 h.
    private func sample(_ r: inout Record, _ now: Double) {
        if let last = r.hist.last, last[0] >= r.period, now - last[0] < Self.sampleEvery { return }
        if let last = r.hist.last, last[0] < r.period { r.hist.removeAll() }
        r.hist.append([now, r.rx, r.tx])
        while r.hist.count > 2 && r.hist[1][0] <= now - 2 * Self.day { r.hist.removeFirst() }
    }

    func report(_ host: String) -> Report {
        lock.lock(); defer { lock.unlock() }
        let h = Self.norm(host)
        let q = data.quotas[h]
        let resetDay = q?.resetDay ?? 1
        let now = Date()
        let start = Self.periodStart(resetDay, now)
        let end = Self.nextPeriodStart(resetDay, now)
        guard let r = data.traffic[h], r.period == start.timeIntervalSince1970 else {
            let r = data.traffic[h]
            return Report(counted: 0, rx: 0, tx: 0, projected: nil, since: nil, partial: false, start: start, end: end,
                          quota: q, pct: nil, projectedPct: nil, memTotalMB: r?.memTotalMB, memUsedMB: r?.memUsedMB)
        }
        let outOnly = q?.outOnly ?? false
        let counted = outOnly ? r.tx : r.rx + r.tx
        var base: [Double]?
        for s in r.hist where s[0] <= now.timeIntervalSince1970 - Self.day { base = s }
        var projected: Double?
        if let base {
            let then = outOnly ? base[2] : base[1] + base[2]
            let rate = max(0, counted - then) / max(1, now.timeIntervalSince1970 - base[0])
            projected = counted + rate * max(0, end.timeIntervalSince(now))
        }
        let cap = (q?.tb ?? 0) * 1e12
        return Report(counted: counted, rx: r.rx, tx: r.tx, projected: projected,
                      since: Date(timeIntervalSince1970: r.since), partial: r.partial, start: start, end: end, quota: q,
                      pct: cap > 0 ? counted / cap * 100 : nil,
                      projectedPct: cap > 0 && projected != nil ? projected! / cap * 100 : nil,
                      memTotalMB: r.memTotalMB, memUsedMB: r.memUsedMB)
    }
}
