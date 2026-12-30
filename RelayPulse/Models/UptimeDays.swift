import Foundation

/// Official uptime of a relay: the streak in days that Anyone's network counts
/// for it, and the uptime points that streak is worth. Pure rules, no network
/// and no UI, so scripts/uptime-selfcheck.swift can run them on their own.
/// Same rules as desktop src/streak-watch.js and Android StreakWatch.kt.
enum UptimeDays {
    /// 0 days -> 1 point, 3 -> 2, 14 -> 3, 45 -> 5.
    static func points(_ days: Int) -> Int {
        days >= 45 ? 5 : days >= 14 ? 3 : days >= 3 ? 2 : 1
    }

    /// The next step up from here; nil at the top.
    static func next(_ days: Int) -> (at: Int, points: Int)? {
        days >= 45 ? nil : days >= 14 ? (45, 5) : days >= 3 ? (14, 3) : (3, 2)
    }

    /// Days left when 3 or fewer remain. From day 1 on: 0 has just started or
    /// been reset, and "leveling up" would be the wrong thing to say about it.
    static func daysToLevelUp(_ days: Int) -> Int? {
        guard days >= 1, let n = next(days), n.at - days <= 3 else { return nil }
        return n.at - days
    }

    static func isFingerprint(_ s: String) -> Bool {
        s.count == 40 && s.allSatisfy { $0.isASCII && $0.isHexDigit }
    }
}

/// One hourly round as the gateway serves it: when it ended and each relay's
/// streak. Amounts in the same answer are deliberately not read.
struct UptimeRound: Equatable {
    var slot: Int
    /// Seconds since 1970 (the gateway sends milliseconds).
    var ts: Double
    var period: Double
    var streaks: [String: Int]

    /// `as/last_round`: slot, time and length only.
    static func header(_ data: Data) -> (slot: Int, ts: Double, period: Double)? {
        guard let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let slot = (o["Slot"] as? NSNumber)?.intValue,
              let ts = (o["Timestamp"] as? NSNumber)?.doubleValue, ts > 0,
              let period = (o["Period"] as? NSNumber)?.doubleValue, period > 0 else { return nil }
        return (slot, ts / 1000, period)
    }

    /// `as/last_round_details?address=`: fingerprint -> streak. A relay without
    /// a streak in the data is left out: read as 0 it looked like a reset of
    /// every relay at once.
    static func streaks(_ data: Data) -> [String: Int]? {
        guard let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        var out: [String: Int] = [:]
        for (fp, v) in o where UptimeDays.isFingerprint(fp) {
            guard let score = (v as? [String: Any])?["Score"] as? [String: Any],
                  let s = (score["UptimeStreak"] as? NSNumber)?.intValue, s >= 0 else { continue }
            out[fp.uppercased()] = s
        }
        return out
    }

    /// The first round after 00:00 UTC scores the whole network with streak 0;
    /// at any other hour a 0 is a real reset.
    var isMidnight: Bool {
        guard !streaks.isEmpty else { return false }
        let zeros = streaks.values.filter { $0 == 0 }.count
        return Double(zeros) >= Double(streaks.count) * 0.9 && Int(ts / 3600) % 24 == 0
    }
}

/// A relay whose streak went back from `from` to `to` days in the round at `at`.
struct StreakReset: Codable, Equatable, Identifiable {
    var fp: String
    var at: Double
    var from: Int
    var to: Int
    var id: String { "\(fp)-\(Int(at))" }
}

/// What the phone knows from the rounds it saw. Kept between launches.
struct UptimeState: Codable, Equatable {
    private struct Seen: Codable, Equatable { var days: Int; var ts: Double }

    var slot = 0
    var ts = 0.0
    var period = 3600.0
    /// The latest streak of every relay scored in the latest round.
    var days: [String: Int] = [:]
    private var seen: [String: Seen] = [:]
    private(set) var resets: [StreakReset] = []

    static let keep = 3.0 * 86_400

    var isEmpty: Bool { slot == 0 }

    /// Points in the latest round; 0 = the relay was not scored in it.
    func points(_ fp: String) -> Int { days[fp].map(UptimeDays.points) ?? 0 }

    mutating func take(_ round: UptimeRound) {
        guard round.ts >= ts else { return }
        slot = round.slot; ts = round.ts; period = round.period
        if round.isMidnight {
            // Nobody has a streak in this round: keep what each had before.
            days = days.filter { round.streaks[$0.key] != nil }
            return
        }
        observe(round)
        days = round.streaks
    }

    private mutating func observe(_ round: UptimeRound) {
        var found: [StreakReset] = []
        var back = Set<String>()
        for (fp, s) in round.streaks {
            let prev = seen[fp]
            if let prev, prev.ts >= round.ts { continue }
            if let prev, s < prev.days { found.append(.init(fp: fp, at: round.ts, from: prev.days, to: s)) }
            // Back where it was before the "reset": one round read it wrong,
            // the streak never really broke.
            if resets.contains(where: { $0.fp == fp && $0.at < round.ts && s >= $0.from - 1 }) { back.insert(fp) }
            seen[fp] = Seen(days: s, ts: round.ts)
        }
        resets.removeAll { back.contains($0.fp) && $0.at < round.ts }
        resets += found
        resets.removeAll { $0.at < round.ts - Self.keep }
        // Relays gone for a month are forgotten, so the store cannot grow forever.
        seen = seen.filter { $0.value.ts > round.ts - 30 * 86_400 }
    }

    /// Resets of the last 48 h, newest first.
    func recentResets(_ now: Double = Date().timeIntervalSince1970) -> [StreakReset] {
        resets.filter { $0.at >= now - 48 * 3600 }.sorted { ($0.at, $1.fp) > ($1.at, $0.fp) }
    }
}
