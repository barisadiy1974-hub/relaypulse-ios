import Combine
import Foundation

/// Reads the operator's relays back from the Anyone network: official uptime,
/// the hourly rewards, staking and past claims. Everything here is public data
/// and only read: the app holds no wallet, no key, and cannot move a token.
///
/// Off until the operator turns it on: it is the one part of the app that talks
/// to somebody other than their own servers. What goes out is public already —
/// relay fingerprints and the wallet address the network lists them under.
@MainActor
final class NetworkStore: ObservableObject {
    static let shared = NetworkStore()

    @Published private(set) var enabled = UserDefaults.standard.bool(forKey: "uptimeDaysOn")
    @Published private var stored = UptimeState()
    @Published private var live: Rewards?
    @Published private(set) var loading = false
    @Published private(set) var error: String?
    /// The sample fleet starts as plain servers; this shows it as relays.
    @Published private var demoOn = UserDefaults.standard.bool(forKey: "demoRelays")

    private static let hb = "https://hb.anyone.tech"
    private static let dashboard = "https://dashboard.anyone.io/"
    /// The staking and reward contract on Ethereum, and Multicall3.
    private static let hodler = "0x0d9a1ca7bc756ae009672db626cde3c9bef583ef"
    private static let multicall3 = "0xca11bde05977b3631167028862be2a173976ca11"
    private static let rpcs = ["https://ethereum-rpc.publicnode.com", "https://eth.drpc.org", "https://1rpc.io/eth"]
    /// keccak-256("Rewarded(address,uint256,bool,uint256,uint256)")
    private static let rewardedTopic = "0x1895df88e3f3c3b3622138be4ceaf5bd597184d276bac78207e58a2c741eec42"

    private struct Ids { var rounds: String, registry: String, staking: String }
    /// Used when the dashboard cannot be read (ids of 15 Nov 2026).
    private var ids = Ids(rounds: "bA5PYeZLKAxoPu9z9UTSLvVQoABg5arnc12Q2h35_bc",
                          registry: "Cftytu-mhtn3OiI-xG1QZ9mhmg-x7tm01vgeIkp5Nbk",
                          staking: "6-NI2hqBaAuPjOdhdFWHy-nu2uo46qSpCxSCBPQEdQA")
    private var idsUntil = Date.distantPast
    /// fingerprint -> wallet the network verified it for ("" = none).
    private var owners: [String: String] = [:]
    private var ownersAt = Date.distantPast
    private var askedFor = Set<String>()
    private var askedAt = Date.distantPast
    private var history = RewardHistory()
    private var priceAt = Date.distantPast, stakingAt = Date.distantPast, familyAt = Date.distantPast, claimsAt = Date.distantPast
    /// Raised when the data is cleared or switched off: an answer still on its
    /// way may not bring it back.
    private var epoch = 0

    private let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 25
        c.timeoutIntervalForResource = 60
        return URLSession(configuration: c)
    }()

    private static let file: URL = {
        let d = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d.appendingPathComponent("reward-history.json")
    }()

    private init() {
        if let raw = UserDefaults.standard.data(forKey: "uptimeDays.v1"),
           let s = try? JSONDecoder().decode(UptimeState.self, from: raw) { stored = s }
        if let raw = try? Data(contentsOf: Self.file),
           let h = try? JSONDecoder().decode(RewardHistory.self, from: raw) { history = h }
    }

    private var demo: Bool { UserDefaults.standard.bool(forKey: "demoMode") }
    var isOn: Bool { demo ? demoOn : enabled }
    /// Sample relays never show a real fleet's numbers.
    var state: UptimeState { demo ? (demoOn ? DemoFleet.uptime : UptimeState()) : stored }
    var rewards: Rewards? { demo ? (demoOn ? DemoFleet.rewards : nil) : enabled ? live : nil }

    func setEnabled(_ on: Bool) {
        if demo {
            demoOn = on
            UserDefaults.standard.set(on, forKey: "demoRelays")
            return
        }
        enabled = on
        UserDefaults.standard.set(on, forKey: "uptimeDaysOn")
        error = nil
        if !on { clear() }
    }

    func clear() {
        epoch += 1
        stored = UptimeState(); live = nil; history = RewardHistory()
        owners = [:]; askedFor = []; askedAt = .distantPast
        priceAt = .distantPast; stakingAt = .distantPast; familyAt = .distantPast; claimsAt = .distantPast
        UserDefaults.standard.removeObject(forKey: "uptimeDays.v1")
        try? FileManager.default.removeItem(at: Self.file)
    }

    /// Called after every sweep. A round comes once an hour, so most calls end
    /// here without touching the network.
    func refresh(_ servers: [Server], force: Bool = false) async {
        guard enabled, !loading, !demo else { return }
        let fps = Set(servers.map { $0.fingerprint.uppercased() }.filter(UptimeDays.isFingerprint))
        guard !fps.isEmpty else {
            error = "Your relays have no fingerprints yet. Export the fleet again from the desktop app and import it here."
            return
        }
        let now = Date()
        guard force || now.timeIntervalSince(askedAt) > 45 else { return }
        loading = true
        askedAt = now
        let started = epoch
        defer { loading = false }
        do {
            if force || live == nil || fps != askedFor || now.timeIntervalSince1970 >= stored.ts + stored.period + 60 {
                try await loadRound(fps, started)
            }
            guard started == epoch else { return }
            error = nil
            await loadExtras(started)
        } catch {
            if !Task.isCancelled, started == epoch {
                self.error = error is NoWallet
                    ? "The network lists none of these relays under a wallet yet: they have to be locked on Anyone's dashboard first."
                    : "Could not read the network's latest round. The last known numbers are shown."
            }
        }
    }

    // MARK: - Rounds

    private struct NoWallet: Error {}

    private func loadRound(_ fps: Set<String>, _ started: Int) async throws {
        await findIds()
        let wallets = try await walletsOf(fps)
        guard started == epoch else { return }
        guard !wallets.isEmpty else { throw NoWallet() }
        let head = try await get(view(ids.rounds, "last_round"))
        guard let h = UptimeRound.header(head) else { throw URLError(.cannotParseResponse) }
        if let live, live.round.slot == h.slot, live.wallets == wallets, fps == askedFor { return }
        var parts: [Data] = []
        var waiting: Double? = 0
        for a in wallets {
            parts.append(try await get(view(ids.rounds, "last_round_details?address=\(a)")))
            let e = await amount(view(ids.rounds, "rewards?address=\(a)"), "reward")
            let c = await amount(view(ids.rounds, "claimed?address=\(a)"), "claimed")
            // Without the claimed part the sum would count old claims again.
            if let e, let c, let w = waiting { waiting = w + e - c } else { waiting = nil }
        }
        guard let round = RewardRound.parse(header: head, details: parts) else { throw URLError(.cannotParseResponse) }
        guard started == epoch else { return }
        history.add(round, wallets)
        var next = live ?? Rewards(round: round, wallets: wallets, history: history)
        if next.wallets != wallets {
            next.staking = nil; next.claims = nil
            stakingAt = .distantPast; familyAt = .distantPast; claimsAt = .distantPast
        }
        next.round = round; next.wallets = wallets; next.history = history
        next.claimable = waiting.map { max(0, $0) }
        next.notLocked = fps.filter { owners[$0] == "" }
        live = next
        var up = stored
        up.take(round.uptime(of: fps))
        stored = up
        askedFor = fps
        if let raw = try? JSONEncoder().encode(up) { UserDefaults.standard.set(raw, forKey: "uptimeDays.v1") }
        if let raw = try? JSONEncoder().encode(history) { try? raw.write(to: Self.file, options: .atomic) }
    }

    private func view(_ process: String, _ what: String) -> String { "\(Self.hb)/\(process)~process@1.0/as/\(what)" }

    private func get(_ url: String, body: String? = nil) async throws -> Data {
        guard let u = URL(string: url) else { throw URLError(.badURL) }
        var req = URLRequest(url: u)
        req.setValue("RelayPulse-iOS", forHTTPHeaderField: "User-Agent")
        if let body {
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = Data(body.utf8)
        }
        let (data, resp) = try await session.data(for: req)
        guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { throw URLError(.badServerResponse) }
        return data
    }

    private func amount(_ url: String, _ field: String) async -> Double? {
        guard let d = try? await get(url), let o = RewardRound.object(d), o[field] != nil else { return nil }
        return RewardRound.tokens(o[field])
    }

    /// Anyone replaces these processes now and then; its own dashboard names
    /// the current ones.
    private func findIds() async {
        guard Date() >= idsUntil else { return }
        idsUntil = Date().addingTimeInterval(3600)
        guard let html = try? await get(Self.dashboard) else { return }
        let text = String(decoding: html, as: UTF8.self)
        func id(_ key: String) -> String? {
            guard let r = text.range(of: key + ":\"[A-Za-z0-9_-]{43}\"", options: .regularExpression) else { return nil }
            return String(text[r].dropFirst(key.count + 2).dropLast())
        }
        guard let r = id("relayRewardsHyperbeamProcessId"), let o = id("operatorRegistryHyperbeamProcessId") else { return }
        ids = Ids(rounds: r, registry: o, staking: id("stakingRewardsHyperbeamProcessId") ?? ids.staking)
        idsUntil = Date().addingTimeInterval(6 * 3600)
    }

    /// The wallets these relays are listed under.
    private func walletsOf(_ fps: Set<String>) async throws -> [String] {
        if Date().timeIntervalSince(ownersAt) > 1800 { owners = [:]; ownersAt = Date() }
        let missing = fps.filter { owners[$0] == nil }.sorted()
        for i in stride(from: 0, to: missing.count, by: 100) {
            let batch = missing[i..<min(i + 100, missing.count)]
            guard let o = RewardRound.object(try await get(view(ids.registry, "fingerprints?ids=" + batch.joined(separator: ",")))) else {
                throw URLError(.cannotParseResponse)
            }
            for fp in batch {
                let a = ((o[fp] as? [String: Any])?["verified"] as? String ?? "").lowercased()
                owners[fp] = a.range(of: "^0x[0-9a-f]{40}$", options: .regularExpression) != nil ? a : ""
            }
        }
        return Set(fps.compactMap { owners[$0] }.filter { !$0.isEmpty }).sorted()
    }

    // MARK: - Price, staking, claims

    /// Each on its own clock; one that fails keeps its last value and is
    /// asked again five minutes later.
    private func loadExtras(_ started: Int) async {
        guard let wallets = live?.wallets, !wallets.isEmpty else { return }
        let retry = -5.0 * 60
        if Date().timeIntervalSince(priceAt) > 600 {
            priceAt = Date()
            if let d = try? await get("https://api.coingecko.com/api/v3/simple/price?ids=airtor-protocol&vs_currencies=usd,eur,gbp,nok,sek,dkk,chf,try"),
               let p = RewardRound.object(d)?["airtor-protocol"] as? [String: Any], started == epoch {
                live?.prices = p.compactMapValues { RewardRound.num($0) }.filter { $0.value > 0 }
            }
        }
        if Date().timeIntervalSince(stakingAt) > 600 {
            stakingAt = Date()
            if var s = await staking(wallets) {
                guard started == epoch else { return }
                s.family = live?.staking?.family
                live?.staking = s
            } else if started == epoch { stakingAt = Date().addingTimeInterval(retry) }
        }
        if live?.staking != nil, Date().timeIntervalSince(familyAt) > 1800 {
            familyAt = Date()
            if let f = await familyStake(Set(wallets)) {
                guard started == epoch else { return }
                live?.staking?.family = f
            } else if started == epoch { familyAt = Date().addingTimeInterval(retry - 1200) }
        }
        if Date().timeIntervalSince(claimsAt) > 1800 {
            claimsAt = Date()
            if let c = await claims(wallets) {
                guard started == epoch else { return }
                live?.claims = c
            } else if started == epoch { claimsAt = Date().addingTimeInterval(retry - 1200) }
        }
    }

    private func rpc(_ url: String, _ method: String, _ params: String) async -> String? {
        guard let d = try? await get(url, body: #"{"jsonrpc":"2.0","id":1,"method":"\#(method)","params":\#(params)}"#),
              let r = RewardRound.object(d)?["result"] as? String, r.hasPrefix("0x") else { return nil }
        return r
    }

    private func staking(_ wallets: [String]) async -> Staking? {
        guard let d = try? await get(view(ids.staking, "last_round")), let o = RewardRound.object(d),
              let sum = o["Summary"] as? [String: Any] else { return nil }
        let period = RewardRound.num(o["Period"]) ?? 3600
        let pool = RewardRound.tokens(sum["Rewards"]) * 3600 / max(1, period)
        let eligible = RewardRound.tokens(sum["Ratings"])
        let perToken = eligible > 0 ? pool / eligible : 0
        let conf = o["Configuration"] as? [String: Any]
        var stakes: [Stake] = []
        var earned: Double? = 0, claimed = 0.0
        for a in wallets {
            var list: [(String, Double)]?
            for url in Self.rpcs where list == nil {
                if let hex = await rpc(url, "eth_call", #"[{"to":"\#(Self.hodler)","data":"0x7ba6f458\#(EthWords.pad(a))"},"latest"]"#) { list = EthWords.stakes(hex) }
            }
            guard let list else { return nil }
            stakes += list.filter { $0.1 > 0 }.map { Stake(family: $0.0, amount: $0.1, own: wallets.contains($0.0)) }
            if let d = try? await get(view(ids.staking, "rewards?address=\(a)")), let r = RewardRound.object(d) {
                func total(_ k: String) -> Double { (r[k] as? [String: Any])?.values.reduce(0) { $0 + RewardRound.tokens($1) } ?? 0 }
                earned = earned.map { $0 + total("Rewarded") }
                claimed += total("Claimed")
            } else { earned = nil }
        }
        let staked = stakes.reduce(0) { $0 + $1.amount }
        return Staking(stakes: stakes, perHour: staked * perToken, apr: perToken * 24 * 365, poolPerHour: pool,
                       networkStaked: RewardRound.tokens(sum["Stakes"]), eligible: eligible, perToken: perToken,
                       running: RewardRound.num((conf?["Requirements"] as? [String: Any])?["Running"]) ?? 0.5,
                       share: RewardRound.num((conf?["Shares"] as? [String: Any])?["Default"]) ?? 0.05,
                       earned: earned, unclaimed: earned.map { max(0, $0 - claimed) })
    }

    /// Everyone's stake on these wallets' relay families, read at one block.
    private func familyStake(_ ops: Set<String>) async -> FamilyStake? {
        for url in Self.rpcs {
            if let f = await familyStake(ops, url) { return f }
        }
        return nil
    }

    private func familyStake(_ ops: Set<String>, _ url: String) async -> FamilyStake? {
        guard let bn = await rpc(url, "eth_blockNumber", "[]"), let n = Int(bn.dropFirst(2), radix: 16) else { return nil }
        let block = "0x" + String(n - 2, radix: 16)
        func call(_ to: String, _ data: String) async -> String? {
            await rpc(url, "eth_call", #"[{"to":"\#(to)","data":"\#(data)"},"\#(block)"]"#)
        }
        guard let h = await call(Self.hodler, "0xe08e07c4"), let keys = EthWords.addresses(h) else { return nil }
        var own = 0.0, others = 0.0, people = Set<String>()
        for i in stride(from: 0, to: keys.count, by: 200) {
            let part = Array(keys[i..<min(i + 200, keys.count)])
            guard let raw = await call(Self.multicall3, EthWords.multicall(Self.hodler, part.map { "7ba6f458" + EthWords.pad($0) })),
                  let rows = EthWords.multicallAnswers(raw), rows.count == part.count else { return nil }
            for (who, row) in zip(part, rows) {
                guard let list = EthWords.stakes(row) else { return nil }
                for (op, x) in list where ops.contains(op) && x > 0 {
                    if ops.contains(who) { own += x } else { others += x; people.insert(who) }
                }
            }
        }
        return FamilyStake(own: own, others: others, stakers: people.count)
    }

    /// Every claim these wallets made, oldest first, from a public block explorer.
    private func claims(_ wallets: [String]) async -> [Claim]? {
        var out: [Claim] = []
        for a in wallets {
            var seen: [String: Claim] = [:]
            var from = 0
            for page in 0... {
                let url = "https://eth.blockscout.com/api?module=logs&action=getLogs&fromBlock=\(from)&toBlock=latest&address=\(Self.hodler)"
                    + "&topic0=\(Self.rewardedTopic)&topic1=0x\(EthWords.pad(a))&topic0_1_opr=and"
                guard page < 20, let d = try? await get(url), let o = RewardRound.object(d) else { return nil }
                let list = o["result"] as? [[String: Any]] ?? []
                let msg = (o["message"] as? String ?? "").lowercased()
                guard o["status"] as? String == "1" || (list.isEmpty && (msg.contains("no logs") || msg.contains("no records"))) else { return nil }
                for l in list {
                    guard let c = EthWords.claim(l) else { return nil }
                    seen[c.id] = c
                }
                if list.count < 1000 { break }
                guard let last = seen.values.map(\.block).max(), last > from else { return nil }
                from = last
            }
            out += seen.values
        }
        return out.sorted { ($0.block, $0.logIndex) < ($1.block, $1.logIndex) }
    }
}
