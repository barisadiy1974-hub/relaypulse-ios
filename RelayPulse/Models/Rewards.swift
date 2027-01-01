import Foundation

/// The hourly reward round of the Anyone network and what follows from it.
/// Pure rules, no network and no UI (scripts/rewards-selfcheck.swift runs them).
/// Same rules as the desktop app and Android Rewards.kt. Amounts are ANYONE.
struct RewardEntry: Equatable {
    var address: String
    var total: Double
    var hardware: Bool
    var exitBonus: Bool
    /// -1 = not in this round's data.
    var streak: Int
    var familySize: Int
    var familyMult: Double
    var locationSize: Int
    var locationMult: Double
    var networkRating: Double
}

struct RewardRound {
    var slot: Int
    /// Seconds since 1970.
    var ts: Double
    var period: Double
    var networkTotal: Double
    /// The whole network's score; 0 = unknown.
    var netNetwork: Double
    var byFp: [String: RewardEntry]

    func perHour(_ x: Double) -> Double { x * 3600 / period }

    static func num(_ v: Any?) -> Double? {
        let d = (v as? NSNumber)?.doubleValue ?? (v as? String).flatMap(Double.init)
        return d?.isFinite == true ? d : nil
    }
    /// Amounts travel as whole numbers of 10^-18 ANYONE.
    static func tokens(_ v: Any?) -> Double { (num(v) ?? 0) / 1e18 }
    static func object(_ d: Data) -> [String: Any]? { (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] }

    static func parse(header: Data, details: [Data]) -> RewardRound? {
        guard let h = UptimeRound.header(header), let root = object(header) else { return nil }
        var by: [String: RewardEntry] = [:]
        for part in details {
            guard let o = object(part) else { return nil }
            for (fp, v) in o where UptimeDays.isFingerprint(fp) {
                guard let e = v as? [String: Any] else { continue }
                let reward = e["Reward"] as? [String: Any], rating = e["Rating"] as? [String: Any]
                let score = e["Score"] as? [String: Any], vars = e["Variables"] as? [String: Any]
                by[fp.uppercased()] = RewardEntry(
                    address: (e["Address"] as? String ?? "").lowercased(),
                    total: tokens(reward?["Total"]),
                    hardware: rating?["IsHardware"] as? Bool ?? false,
                    exitBonus: score?["ExitBonus"] as? Bool ?? false,
                    streak: num(score?["UptimeStreak"]).map { Int($0) } ?? -1,
                    familySize: Int(num(score?["FamilySize"]) ?? 0), familyMult: num(vars?["FamilyMultiplier"]) ?? 0,
                    locationSize: Int(num(score?["LocationSize"]) ?? 0), locationMult: num(vars?["LocationMultiplier"]) ?? 0,
                    networkRating: num(rating?["Network"]) ?? 0)
            }
        }
        let summary = root["Summary"] as? [String: Any]
        return RewardRound(slot: h.slot, ts: h.ts, period: h.period,
                           networkTotal: tokens((summary?["Rewards"] as? [String: Any])?["Total"]),
                           netNetwork: num((summary?["Ratings"] as? [String: Any])?["Network"]) ?? 0, byFp: by)
    }

    /// The same round as the uptime page needs it.
    func uptime(of fps: Set<String>) -> UptimeRound {
        UptimeRound(slot: slot, ts: ts, period: period,
                    streaks: byFp.filter { fps.contains($0.key) && $0.value.streak >= 0 }.mapValues(\.streak))
    }
}

/// Totals of past rounds. The gateway serves only the latest round, so the
/// charts and averages are made of the rounds this phone saw.
struct RewardHistory: Codable {
    struct Ours: Codable, Equatable { var network: Double; var relays: Int }
    struct Sum: Codable {
        var ts: Double, period: Double
        var totals: [String: Double]
        var net: Double
        var ours: [String: Ours]
    }
    struct Point: Equatable { var ts: Double, period: Double, perHour: Double, net: Double, relays: Int }
    struct Avg { var perHour: Double, hours: Double, complete: Bool }
    struct Day { var total: Double, hours: Double; var estimate: Double { total * 24 / hours } }
    struct Change {
        var perHour: Double, prevPerHour: Double, prevTs: Double
        var net: Double?, ours: Double?
        var relays: Int?, prevRelays: Int?
    }

    static let day = 86_400.0
    static let keep = 31 * day
    static let slack = 300.0
    static let windows = [3.5, 5, 7, 10, 30]

    var rounds: [Int: Sum] = [:]

    mutating func add(_ r: RewardRound, _ wallets: [String]) {
        guard !wallets.isEmpty else { return }
        if let known = rounds[r.slot], wallets.allSatisfy({ known.totals[$0] != nil }), r.netNetwork <= 0 || known.net > 0 { return }
        var totals = Dictionary(uniqueKeysWithValues: Set(wallets).map { ($0, 0.0) })
        var ours = totals.mapValues { _ in Ours(network: 0, relays: 0) }
        for e in r.byFp.values where totals[e.address] != nil {
            totals[e.address]! += e.total
            ours[e.address]!.network += e.networkRating
            ours[e.address]!.relays += 1
        }
        rounds[r.slot] = Sum(ts: r.ts, period: r.period, totals: totals, net: r.netNetwork, ours: ours)
        let newest = rounds.values.map(\.ts).max() ?? r.ts
        rounds = rounds.filter { $0.value.ts >= newest - Self.keep }
    }

    private func mine(_ w: [String]) -> [Sum] {
        w.isEmpty ? [] : rounds.values.filter { s in s.period > 0 && w.allSatisfy { s.totals[$0] != nil } }.sorted { $0.ts < $1.ts }
    }
    private func total(_ s: Sum, _ w: [String]) -> Double { w.reduce(0) { $0 + (s.totals[$1] ?? 0) } }
    private func ours(_ s: Sum, _ w: [String]) -> Ours? {
        guard w.allSatisfy({ s.ours[$0] != nil }) else { return nil }
        return w.reduce(into: Ours(network: 0, relays: 0)) { $0.network += s.ours[$1]!.network; $0.relays += s.ours[$1]!.relays }
    }

    /// Rounds of the last `days`, oldest first.
    func series(_ w: [String], days: Double) -> [Point] {
        let m = mine(w)
        guard let end = m.last?.ts else { return [] }
        return m.filter { $0.ts > end - days * Self.day }.map {
            Point(ts: $0.ts, period: $0.period, perHour: total($0, w) * 3600 / $0.period, net: $0.net, relays: ours($0, w)?.relays ?? 0)
        }
    }

    /// Nil until 6 hours of the last day are known.
    func lastDay(_ w: [String]) -> Day? {
        let m = mine(w)
        guard let end = m.last?.ts else { return nil }
        // Rounds drift a little past the hour, hence the slack.
        let inside = m.filter { $0.ts - $0.period >= end - Self.day - Self.slack }
        let hours = inside.reduce(0) { $0 + $1.period } / 3600
        return hours >= 6 ? Day(total: inside.reduce(0) { $0 + total($1, w) }, hours: hours) : nil
    }

    /// Counted back from now, so days the app was closed lower `hours`
    /// instead of passing an older stretch off as the last days.
    func average(_ w: [String], days: Double, now: Double) -> Avg? {
        let inside = mine(w).filter { $0.ts - $0.period >= now - days * Self.day - Self.slack }
        let secs = inside.reduce(0) { $0 + $1.period }
        guard secs > 0 else { return nil }
        return Avg(perHour: inside.reduce(0) { $0 + total($1, w) } * 3600 / secs, hours: secs / 3600, complete: secs >= days * Self.day * 0.95)
    }

    /// The latest round against the one before it.
    func change(_ w: [String]) -> Change? {
        let m = mine(w)
        guard m.count >= 2 else { return nil }
        let c = m[m.count - 1], p = m[m.count - 2]
        let oc = ours(c, w), op = ours(p, w)
        return Change(perHour: total(c, w) * 3600 / c.period, prevPerHour: total(p, w) * 3600 / p.period, prevTs: p.ts,
                      net: c.net > 0 && p.net > 0 ? c.net / p.net - 1 : nil,
                      ours: oc != nil && (op?.network ?? 0) > 0 ? oc!.network / op!.network - 1 : nil,
                      relays: oc?.relays, prevRelays: op?.relays)
    }

    /// The normal level: median of the rounds in the last 24 h of a series.
    static func normal(_ s: [Point]) -> Double {
        guard let end = s.last?.ts else { return 0 }
        let v = s.filter { $0.ts > end - day }.map(\.perHour).sorted()
        return v.isEmpty ? 0 : v[v.count / 2]
    }
}

/// Why the latest round paid more or less than the one before.
struct RewardWhy {
    var trend: Int
    var head: String
    var reasons: [String]
    var tail: String

    init?(_ x: RewardHistory.Change?, normal: Double, time: (Double) -> String) {
        guard let x, x.prevPerHour > 0 else { return nil }
        func pct(_ f: Double) -> String { String(format: "%.1f%%", abs(f) * 100) }
        let diff = x.perHour - x.prevPerHour
        let small = abs(diff) < max(0.01, x.prevPerHour * 0.004)
        trend = small ? 0 : diff > 0 ? 1 : -1
        head = small ? "About the same as the round before (\(time(x.prevTs)))"
            : "\(diff > 0 ? "+" : "−")\(String(format: "%.2f", abs(diff)))/h against the round before (\(time(x.prevTs)))"
        reasons = []
        let relaysMoved = x.relays != nil && x.prevRelays != nil && x.relays != x.prevRelays
        if relaysMoved, let r = x.relays, let p = x.prevRelays {
            reasons.append(r > p ? "\(r - p) more of your relays were scored (\(p) → \(r))"
                                 : "\(p - r) of your relays were not scored this round (\(p) → \(r)): offline, restarted or not running")
        }
        if let n = x.net, abs(n) >= 0.01 {
            reasons.append(n < 0 ? "the network's total score fell \(pct(n)), so the same pool went to fewer relays"
                                 : "the network's total score rose \(pct(n)): more relays share the same pool")
        }
        if let o = x.ours, !relaysMoved {
            if abs(o) >= 0.01 { reasons.append("your own score \(o > 0 ? "rose" : "fell") \(pct(o)) (relay weights measured again)") }
            else if !small { reasons.append("your own score stayed the same") }
        }
        if reasons.isEmpty && !small { reasons.append("small changes in uptime and exit shares") }
        tail = normal > 0 && !small
            ? "Normal level (median of the last 24 h): \(RewardText.anyone(normal))/h\(x.perHour >= normal * 1.01 ? ", this round is above it" : x.perHour <= normal * 0.99 ? ", this round is below it" : "")."
            : ""
    }
}

/// What a relay earns in an hour, as groups to filter by (same as Android EarnBand.kt).
enum EarnBand: Int, CaseIterable {
    case under01, to03, to05, over05

    /// Judged on the three decimals the card shows, so "0.100" is never under 0.1.
    init(perHour x: Double) {
        let milli = (x * 1000).rounded()
        self = milli < 100 ? .under01 : milli < 300 ? .to03 : milli < 500 ? .to05 : .over05
    }

    var label: String {
        switch self {
        case .under01: return "< 0.1"
        case .to03: return "0.1–0.3"
        case .to05: return "0.3–0.5"
        case .over05: return "0.5+"
        }
    }
}

enum RewardText {
    private static let us = Locale(identifier: "en_US")
    static func num(_ x: Double, _ digits: Int) -> String {
        x.formatted(.number.precision(.fractionLength(digits)).locale(us))
    }
    static func anyone(_ x: Double) -> String { num(x, x >= 100 ? 0 : x >= 1 ? 2 : 3) }
    static func small(_ x: Double) -> String { num(x, x >= 1 ? 2 : x >= 0.01 ? 3 : 4) }
    static func usd(_ anyone: Double, _ price: Double?) -> String {
        guard let price, price > 0 else { return "" }
        let v = anyone * price
        return "≈ $" + num(v, v >= 100 ? 0 : v >= 1 ? 2 : 4)
    }
    static func window(_ d: Double) -> String { d == d.rounded() ? "\(Int(d))" : "\(d)" }
}

struct Stake: Equatable { var family: String, amount: Double, own: Bool }

/// Staking at the latest staking round: a fixed pool an hour, split by tokens.
struct Staking {
    var stakes: [Stake]
    var perHour: Double
    var apr: Double
    var poolPerHour: Double
    var networkStaked: Double
    var eligible: Double
    var perToken: Double
    var running: Double
    var share: Double
    var earned: Double?
    var unclaimed: Double?
    var staked: Double { stakes.reduce(0) { $0 + $1.amount } }
    /// Everyone's stake on the operator's own families; nil = not read.
    var family: FamilyStake?
    /// Estimated operator share of what other people's stakes earn, per hour.
    var commission: Double { (family?.others ?? 0) * perToken * share }
}
struct FamilyStake { var own: Double, others: Double, stakers: Int }

struct Claim: Equatable, Identifiable {
    var ts: Double, block: Int, logIndex: Int
    var total: Double, redeemed: Bool, relay: Double, staking: Double
    var id: String { "\(block)-\(logIndex)" }
}

/// Answers of Ethereum contracts: 32-byte words in hex.
struct EthWords {
    let hex: [UInt8]
    init(_ s: String) { hex = Array((s.hasPrefix("0x") ? String(s.dropFirst(2)) : s).utf8) }
    var bytes: Int { hex.count / 2 }

    static func digit(_ c: UInt8) -> Double? {
        switch c {
        case 48...57: return Double(c - 48)
        case 97...102: return Double(c - 87)
        case 65...70: return Double(c - 55)
        default: return nil
        }
    }
    /// The word at a byte offset, as a number (rounded above 2^53).
    func value(_ at: Int) -> Double? {
        guard at >= 0, at + 32 <= bytes else { return nil }
        var v = 0.0
        for c in hex[(at * 2)..<(at * 2 + 64)] {
            guard let d = Self.digit(c) else { return nil }
            v = v * 16 + d
        }
        return v
    }
    /// A length or offset: must be small enough to be one.
    func int(_ at: Int) -> Int? { value(at).flatMap { $0 < 2_000_000_000 ? Int($0) : nil } }
    func address(_ at: Int) -> String? {
        guard at >= 0, at + 32 <= bytes else { return nil }
        return "0x" + String(decoding: hex[(at * 2 + 24)..<(at * 2 + 64)], as: UTF8.self).lowercased()
    }
    func slice(_ at: Int, _ len: Int) -> String? {
        guard at >= 0, len >= 0, at + len <= bytes else { return nil }
        return String(decoding: hex[(at * 2)..<((at + len) * 2)], as: UTF8.self)
    }

    static func word(_ x: Int) -> String { let s = String(x, radix: 16); return String(repeating: "0", count: max(0, 64 - s.count)) + s }
    static func pad(_ address: String) -> String {
        let a = (address.hasPrefix("0x") ? String(address.dropFirst(2)) : address).lowercased()
        return String(repeating: "0", count: max(0, 64 - a.count)) + a
    }

    /// getStakes(address) -> [(family, amount)]; nil when the answer is short.
    static func stakes(_ hex: String) -> [(String, Double)]? {
        let w = EthWords(hex)
        guard let n = w.int(32), n <= 100_000, w.bytes >= 64 + n * 64 else { return nil }
        return (0..<n).compactMap { i in
            guard let a = w.address(64 + i * 64), let v = w.value(96 + i * 64) else { return nil }
            return (a, v / 1e18)
        }
    }
    /// getHodlerKeys() -> addresses.
    static func addresses(_ hex: String) -> [String]? {
        let w = EthWords(hex)
        guard let n = w.int(32), n <= 50_000, w.bytes >= 64 + n * 32 else { return nil }
        return (0..<n).compactMap { w.address(64 + $0 * 32) }
    }
    /// Multicall3 aggregate3 with failures allowed: many reads in one request.
    static func multicall(_ target: String, _ calls: [String]) -> String {
        var head = "", body = "", off = calls.count * 32
        for d in calls {
            let padded = d + String(repeating: "0", count: (64 - d.count % 64) % 64)
            head += word(off)
            body += pad(target) + word(1) + word(0x60) + word(d.count / 2) + padded
            off += 128 + padded.count / 2
        }
        return "0x82ad56cb" + word(0x20) + word(calls.count) + head + body
    }
    /// Every call's answer; nil when anything is missing, so a partial sum is never shown.
    static func multicallAnswers(_ hex: String) -> [String]? {
        let w = EthWords(hex)
        guard let arr = w.int(0), let n = w.int(arr), n <= 50_000 else { return nil }
        var out: [String] = []
        for i in 0..<n {
            guard let off = w.int(arr + 32 + i * 32) else { return nil }
            let t = arr + 32 + off
            guard w.int(t) == 1, let d = w.int(t + 32), let len = w.int(t + d), let s = w.slice(t + d + 32, len) else { return nil }
            out.append(s)
        }
        return out
    }

    /// One claim: the contract's Rewarded event from a block explorer's log list.
    static func claim(_ o: [String: Any]) -> Claim? {
        func hx(_ k: String) -> Int? { (o[k] as? String).flatMap { Int($0.dropFirst(2).isEmpty ? "0" : $0.dropFirst(2), radix: 16) } }
        guard let data = o["data"] as? String, let ts = hx("timeStamp"), let block = hx("blockNumber"), let li = hx("logIndex") else { return nil }
        let w = EthWords(data)
        guard let total = w.value(0), let red = w.value(32), let relay = w.value(64), let stake = w.value(96) else { return nil }
        return Claim(ts: Double(ts), block: block, logIndex: li, total: total / 1e18, redeemed: red != 0, relay: relay / 1e18, staking: stake / 1e18)
    }
}

/// Everything the reward pages show.
struct Rewards {
    var round: RewardRound
    var wallets: [String]
    var history: RewardHistory
    /// ANYONE in several currencies ("usd": 0.12).
    var prices: [String: Double] = [:]
    /// Fingerprints that are in no wallet yet: not locked, so they earn nothing.
    var notLocked: Set<String> = []
    var claimable: Double?
    var staking: Staking?
    var claims: [Claim]?

    var usd: Double? { prices["usd"] }
    private var mine: [RewardEntry] { let w = Set(wallets); return round.byFp.values.filter { w.contains($0.address) } }
    var relays: Int { mine.count }
    var perHour: Double { round.perHour(mine.reduce(0) { $0 + $1.total }) }
    var share: Double { round.networkTotal > 0 ? mine.reduce(0) { $0 + $1.total } / round.networkTotal : 0 }
    var streakAverage: Double? {
        let s = mine.map(\.streak).filter { $0 >= 0 }
        return s.isEmpty ? nil : Double(s.reduce(0, +)) / Double(s.count)
    }

    /// Per relay per hour.
    func reward(_ fp: String) -> Double? { round.byFp[fp].map { round.perHour($0.total) } }
}

/// Relays the network counts in the same place: the more, the less each earns.
struct LocationGroup: Identifiable {
    var size: Int, mult: Double
    var names: [String], sum: Double
    var blocks: [(block: String, count: Int, average: Double)]
    var id: String { "\(size)-\(mult)" }

    static func make(_ servers: [Server], _ r: Rewards) -> [LocationGroup] {
        var groups: [String: (e: RewardEntry, rows: [(Server, Double)])] = [:]
        for s in servers {
            guard let e = r.round.byFp[s.fingerprint.uppercased()], e.locationSize > 0 else { continue }
            groups["\(e.locationSize)|\(e.locationMult)", default: (e, [])].rows.append((s, r.round.perHour(e.total)))
        }
        // Written out step by step: as one chain the compiler gives up on the types.
        var out: [LocationGroup] = []
        for g in groups.values {
            var byBlock: [String: (count: Int, sum: Double)] = [:]
            var total = 0.0
            for (server, perHour) in g.rows {
                byBlock[SweepOrder.ipBlock(server.host), default: (0, 0)].count += 1
                byBlock[SweepOrder.ipBlock(server.host), default: (0, 0)].sum += perHour
                total += perHour
            }
            var blocks: [(block: String, count: Int, average: Double)] = []
            for (block, v) in byBlock { blocks.append((block: block, count: v.count, average: v.sum / Double(v.count))) }
            blocks.sort { (a, b) -> Bool in
                if a.average != b.average { return a.average < b.average }
                return a.block < b.block
            }
            let names: [String] = g.rows.map { $0.0.name }
            out.append(LocationGroup(size: g.e.locationSize, mult: g.e.locationMult, names: names, sum: total, blocks: blocks))
        }
        out.sort { (a, b) -> Bool in
            if a.mult != b.mult { return a.mult < b.mult }
            return a.size > b.size
        }
        return out
    }
}
