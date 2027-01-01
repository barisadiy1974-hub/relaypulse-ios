// Logic checks for the reward pages: parsing, averages, reasons, contract data.
import Foundation

@main
enum RewardsSelfCheck {
    static var failures = 0
    static func check(_ ok: Bool, _ what: String) {
        if ok { print("ok   \(what)") } else { print("FAIL \(what)"); failures += 1 }
    }
    static func near(_ a: Double?, _ b: Double) -> Bool { a.map { abs($0 - b) < 1e-6 } ?? false }

    static func main() {
        let fp = String(repeating: "A", count: 40), w = "0x" + String(repeating: "1", count: 40), other = "0x" + String(repeating: "2", count: 40)
        let head = #"{"Slot":7,"Timestamp":1798700000000,"Period":1800,"Summary":{"Rewards":{"Total":"208000000000000000000"},"Ratings":{"Network":"1000"}}}"#
        let body = #"{"\#(fp)":{"Address":"\#(w.uppercased().replacingOccurrences(of: "X", with: "x"))","Reward":{"Total":"52000000000000000000"},"Rating":{"IsHardware":true,"Network":"250"},"Score":{"UptimeStreak":45,"ExitBonus":false,"FamilySize":3,"LocationSize":140},"Variables":{"FamilyMultiplier":1.06,"LocationMultiplier":0.72}}}"#
        guard let r = RewardRound.parse(header: Data(head.utf8), details: [Data(body.utf8)]), let e = r.byFp[fp] else {
            print("FAIL round not parsed"); exit(1)
        }
        check(near(e.total, 52) && e.hardware && !e.exitBonus && e.streak == 45 && e.address == w, "one relay of a round")
        check(near(r.perHour(e.total), 104), "a half-hour round counts double per hour")
        check(e.locationSize == 140 && near(e.locationMult, 0.72) && r.netNetwork == 1000, "multipliers and network score")
        check(RewardRound.parse(header: Data(head.utf8), details: [Data("<html>".utf8)]) == nil, "an error page is not a round")
        let all = Rewards(round: r, wallets: [w], history: RewardHistory())
        check(near(all.share, 0.25) && all.relays == 1 && all.streakAverage == 45, "wallet totals")

        var h = RewardHistory()
        let t0 = 1_798_700_000.0
        func add(_ i: Int, _ x: Double, net: Double = 1000, relays: Int = 1) {
            var by: [String: RewardEntry] = [:]
            for k in 0..<relays {
                by["R\(k)"] = RewardEntry(address: w, total: x / Double(relays), hardware: false, exitBonus: false, streak: 1, familySize: 0, familyMult: 0,
                                          locationSize: 0, locationMult: 0, networkRating: 100 / Double(relays))
            }
            by["other"] = RewardEntry(address: other, total: 99, hardware: false, exitBonus: false, streak: 1, familySize: 0, familyMult: 0, locationSize: 0, locationMult: 0, networkRating: 9)
            h.add(RewardRound(slot: i, ts: t0 + Double(i) * 3600, period: 3600, networkTotal: 200, netNetwork: net, byFp: by), [w])
        }
        for i in 0..<5 { add(i, 10) }
        check(h.lastDay([w]) == nil, "five hours are too few for a day")
        for i in 5..<30 { add(i, 10) }
        check(near(h.lastDay([w])?.total, 240) && near(h.lastDay([w])?.hours, 24), "a full day is 24 rounds")
        check(h.series([w], days: 1).count == 24 && h.series([other], days: 1).isEmpty, "series only for known wallets")
        check(near(h.average([w], days: 5, now: t0 + 29 * 3600)?.perHour, 10) && h.average([w], days: 5, now: t0 + 29 * 3600)?.complete == false, "average over an incomplete window")
        check(h.average([w], days: 5, now: t0 + 40 * 86_400) == nil, "old rounds are not passed off as the last days")
        add(30, 11, net: 900)
        let time: (Double) -> String = { _ in "12:00" }
        let why = RewardWhy(h.change([w]), normal: RewardHistory.normal(h.series([w], days: 7)), time: time)
        check(why?.trend == 1 && why?.reasons.first?.contains("fell 10.0%") == true && why?.tail.contains("above") == true, "a higher round explained by the network")
        add(31, 11, net: 900)
        check(RewardWhy(h.change([w]), normal: 10, time: time)?.trend == 0, "an equal round is about the same")
        add(32, 14, net: 900, relays: 2)
        check(RewardWhy(h.change([w]), normal: 10, time: time)?.reasons.first?.hasPrefix("1 more") == true, "more relays scored")
        let back = try! JSONDecoder().decode(RewardHistory.self, from: try! JSONEncoder().encode(h))
        check(back.series([w], days: 7) == h.series([w], days: 7), "history survives a save")
        add(33 + 32 * 24, 1)
        check(h.rounds.count == 1, "older than 31 days is dropped")

        // Contract data
        func hex(_ x: Int) -> String { EthWords.word(x) }
        let amount = "0000000000000000000000000000000000000000000000056bc75e2d63100000" // 100 tokens
        let stakes = "0x" + hex(32) + hex(1) + EthWords.pad(w) + amount
        check(EthWords.stakes(stakes)?.first?.0 == w && near(EthWords.stakes(stakes)?.first?.1, 100), "stakes of a wallet")
        check(EthWords.stakes("0x" + hex(32) + hex(2) + EthWords.pad(w) + amount) == nil, "a cut answer is refused")
        check(EthWords.addresses("0x" + hex(32) + hex(2) + EthWords.pad(w) + EthWords.pad(other)) ?? [] == [w, other], "list of addresses")
        let answer = "0x" + hex(32) + hex(2) + hex(64) + hex(192) + hex(1) + hex(64) + hex(32) + hex(5) + hex(1) + hex(64) + hex(32) + hex(6)
        check(EthWords.multicallAnswers(answer) ?? [] == [hex(5), hex(6)], "several answers in one")
        check(EthWords.multicallAnswers(answer.replacingOccurrences(of: hex(192) + hex(1), with: hex(192) + hex(0))) == nil, "one failed read fails all")
        let call = EthWords.multicall(w, ["7ba6f458" + EthWords.pad(w)])
        check(call.count == 2 + 8 + 64 * (2 + 1 + 4 + 2), "multicall request size")
        let log: [String: Any] = ["data": "0x" + amount + hex(1) + amount + hex(0), "timeStamp": "0x10", "blockNumber": "0xff", "logIndex": "0x"]
        check(EthWords.claim(log) == Claim(ts: 16, block: 255, logIndex: 0, total: 100, redeemed: true, relay: 100, staking: 0), "a claim record")
        check(RewardText.anyone(1234.5) == "1,234" || RewardText.anyone(1234.5) == "1,235", "number format")
        check([0, 0.0994, 0.0996, 0.1, 0.2994, 0.3, 0.4994, 0.5, 3].map { EarnBand(perHour: $0) }
            == [.under01, .under01, .to03, .to03, .to03, .to05, .to05, .over05, .over05], "earnings groups")
        if failures > 0 { print("\(failures) FAILED"); exit(1) }
        print("all ok")
    }
}
