// Logic checks for 1.0.18: uptime points and resets, payment dates and imports,
// the order of a sweep. Built with swiftc -Onone (see audit.yml).
import Foundation

@main
enum UptimeSelfCheck {
    static var failures = 0
    static func check(_ ok: Bool, _ what: String) {
        if ok { print("ok   \(what)") } else { print("FAIL \(what)"); failures += 1 }
    }
    static func fp(_ c: Character) -> String { String(repeating: c, count: 40) }

    static func main() {
        // Points and steps
        check([0, 2, 3, 13, 14, 44, 45, 300].map(UptimeDays.points) == [1, 1, 2, 2, 3, 3, 5, 5], "points per day count")
        check([0, 1, 2, 3, 10, 11, 13, 14, 41, 42, 44, 45].map { UptimeDays.daysToLevelUp($0) ?? -1 }
              == [-1, 2, 1, -1, -1, 3, 1, -1, -1, 3, 1, -1], "days to the next step")
        check(UptimeDays.next(45) == nil, "45 days is the top")

        // Gateway answers
        let head = UptimeRound.header(Data(#"{"Slot":12,"Timestamp":1798700000000,"Period":3600}"#.utf8))
        check(head?.slot == 12 && head?.ts == 1_798_700_000 && head?.period == 3600, "round header, ms to s")
        check(UptimeRound.header(Data("<html>".utf8)) == nil, "an error page is not a round")
        let body = #"{"\#(fp("a"))":{"Score":{"UptimeStreak":7}},"\#(fp("b"))":{"Score":{}},"x":{"Score":{"UptimeStreak":3}}}"#
        check(UptimeRound.streaks(Data(body.utf8)) == [fp("A"): 7], "a relay without a streak is left out, not read as 0")

        // Rounds: 2026-12-30 05:00 UTC and on
        let t0 = 1_798_606_800.0
        check(Int(t0 / 3600) % 24 == 5, "the sample starts at 05:00 UTC")
        func round(_ h: Int, _ s: [String: Int]) -> UptimeRound {
            UptimeRound(slot: h + 1, ts: t0 + Double(h) * 3600, period: 3600, streaks: s)
        }
        let a = fp("A"), b = fp("B")
        var st = UptimeState()
        st.take(round(0, [a: 50, b: 20]))
        check(st.recentResets(t0).isEmpty && st.points(a) == 5 && st.points(b) == 3, "first round: no resets")
        check(st.points(fp("C")) == 0, "not in the round: 0 points")
        st.take(round(1, [a: 50, b: 0]))
        check(st.recentResets(t0 + 3600) == [StreakReset(fp: b, at: t0 + 3600, from: 20, to: 0)], "a streak that went down is a reset")
        st.take(round(1, [a: 50, b: 0]))
        check(st.recentResets(t0 + 3600).count == 1, "the same round twice counts once")
        st.take(round(0, [a: 1, b: 1]))
        check(st.slot == 2, "an older round is ignored")
        st.take(round(2, [a: 50, b: 20]))
        check(st.recentResets(t0 + 7200).isEmpty, "a streak that came back was never broken")
        // 19 h later is 00:00 UTC
        st.take(round(19, [a: 0, b: 0]))
        check(st.days == [a: 50, b: 20] && st.recentResets(t0 + 19 * 3600).isEmpty, "midnight round keeps the days and resets nothing")
        st.take(round(20, [a: 51, b: 0]))
        check(st.recentResets(t0 + 20 * 3600).map(\.fp) == [b], "a real reset after midnight is seen")
        check(st.recentResets(t0 + 80 * 3600).isEmpty, "gone from the banner after 48 h")
        let again = try! JSONDecoder().decode(UptimeState.self, from: try! JSONEncoder().encode(st))
        check(again == st, "state survives a save")

        // Payment dates
        check(PaymentRules.nextMonth("2027-01-31", day: 31) == "2027-02-28", "31 Jan -> 28 Feb")
        check(PaymentRules.nextMonth("2027-02-28", day: 31) == "2027-03-31", "and back on the 31st")
        check(PaymentRules.nextMonth("2027-12-15", day: 15) == "2028-01-15", "over the new year")
        check(PaymentRules.nextMonth("2028-01-30", day: 30) == "2028-02-29", "leap year")
        check(PaymentRules.validDay("2027-02-30") == nil && PaymentRules.validDay("soon") == nil, "impossible dates refused")
        let now = PaymentRules.date("2027-03-27")!
        check(PaymentRules.daysTo("2027-03-29", now: now) == 2, "days across the clock change")
        check(PaymentRules.daysTo("2027-03-26", now: now) == -1, "late by one day")

        // Payments in an export
        let file = #"{"currency":"eur","vps":[{"name":"web","hosts":["203.0.113.1","203.0.113.2"],"price":12.5,"provider":"North"},{"name":"bad","hosts":[]},{"name":7},{"name":"db","hosts":["203.0.113.9"],"price":-4}]}"#
        let got = PaymentRules.fromExport(Data(file.utf8))
        check(got.map(\.name) == ["web", "db"] && got[0].currency == "eur" && got[1].price == 0, "export list, bad rows skipped")
        check(PaymentRules.fromExport(Data("{}".utf8)).isEmpty, "an export without prices is fine")
        let old = [ServerPayment(id: "1", name: "web", hosts: ["203.0.113.2"], price: 10, due: "2027-01-31"),
                   ServerPayment(id: "2", name: "own", hosts: ["203.0.113.50"], price: 3),
                   ServerPayment(id: "3", name: "gone", hosts: ["203.0.113.60"], price: 3)]
        let merged = PaymentRules.merge(old, with: got, fleetHosts: ["203.0.113.50"])
        check(merged.map(\.name) == ["web", "db", "own"], "import keeps what the fleet still has")
        check(merged[0].id == "1" && merged[0].price == 12.5 && merged[0].due == "2027-01-31" && merged[0].day == 31, "import keeps the typed date")
        check(PaymentRules.totals(merged).map(\.currency) == ["eur", "usd"], "totals per currency")

        // Sweep order
        let hosts = ["203.0.113.1", "203.0.113.2", "203.0.113.3", "198.51.100.1", "2001:db8:1:2::5", "2001:db8:1:2::6"]
        let order = SweepOrder.spread(hosts.map { Server(name: $0, host: $0) }).map(\.host)
        check(order == [hosts[0], hosts[3], hosts[4], hosts[1], hosts[5], hosts[2]], "one provider's servers are spread apart")
        check(SweepOrder.spread([]).isEmpty, "empty list")

        if failures > 0 { print("\(failures) FAILED"); exit(1) }
        print("all ok")
    }
}
