import Foundation

/// Reads the official uptime streaks from Anyone's public gateway.
///
/// Off until the operator turns it on: it is the one thing in the app that
/// talks to somebody other than their own servers. What goes out is public
/// already — relay fingerprints and the wallet address the network lists them
/// under. No amounts, balances or prices are read, shown or stored.
@MainActor
final class UptimeStore: ObservableObject {
    static let shared = UptimeStore()

    @Published private(set) var enabled = UserDefaults.standard.bool(forKey: "uptimeDaysOn")
    @Published private var stored = UptimeState()
    @Published private(set) var loading = false
    @Published private(set) var error: String?

    private static let hb = "https://hb.anyone.tech"
    private static let dashboard = "https://dashboard.anyone.io/"
    /// Used when the dashboard cannot be read (ids of 15 Nov 2026).
    private static let fallback = (rounds: "bA5PYeZLKAxoPu9z9UTSLvVQoABg5arnc12Q2h35_bc",
                                   registry: "Cftytu-mhtn3OiI-xG1QZ9mhmg-x7tm01vgeIkp5Nbk")
    private var ids: (rounds: String, registry: String)?
    private var idsAt = Date.distantPast
    /// fingerprint -> wallet the network verified it for ("" = none).
    private var wallets: [String: String] = [:]
    private var walletsAt = Date.distantPast
    private var askedFor = Set<String>()
    private var askedAt = Date.distantPast

    private let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 25
        c.timeoutIntervalForResource = 60
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: c)
    }()

    private init() {
        if let raw = UserDefaults.standard.data(forKey: "uptimeDays.v1"),
           let s = try? JSONDecoder().decode(UptimeState.self, from: raw) { stored = s }
    }

    /// Sample relays never show a real fleet's numbers.
    var state: UptimeState {
        UserDefaults.standard.bool(forKey: "demoMode") ? DemoFleet.uptime : stored
    }
    var isOn: Bool { UserDefaults.standard.bool(forKey: "demoMode") ? DemoFleet.showsRelays : enabled }

    func setEnabled(_ on: Bool) {
        enabled = on
        UserDefaults.standard.set(on, forKey: "uptimeDaysOn")
        error = nil
        if !on { clear() }
    }

    func clear() {
        stored = UptimeState()
        wallets = [:]; askedFor = []; askedAt = .distantPast
        UserDefaults.standard.removeObject(forKey: "uptimeDays.v1")
    }

    /// Called after every sweep. A round comes once an hour, so most calls end
    /// here without touching the network.
    func refresh(_ servers: [Server], force: Bool = false) async {
        guard enabled, !loading, !UserDefaults.standard.bool(forKey: "demoMode") else { return }
        let fps = Set(servers.map { $0.fingerprint.uppercased() }.filter(UptimeDays.isFingerprint))
        guard !fps.isEmpty else { error = "Your relays have no fingerprints yet. Export the fleet again from the desktop app and import it here."; return }
        let now = Date()
        if !force {
            guard now.timeIntervalSince(askedAt) > 45 else { return }
            let due = stored.ts + stored.period + 60
            if !stored.isEmpty, fps == askedFor, now.timeIntervalSince1970 < due { return }
        }
        loading = true
        askedAt = now
        defer { loading = false }
        do {
            let (rounds, registry) = try await processIds()
            let owners = try await owners(of: fps, registry: registry)
            guard !owners.isEmpty else {
                error = "The network does not list these relays under a wallet yet."
                return
            }
            let h = try await get("\(Self.hb)/\(rounds)~process@1.0/as/last_round")
            guard let head = UptimeRound.header(h) else { throw URLError(.cannotParseResponse) }
            if head.slot == stored.slot, fps == askedFor { error = nil; return }
            var streaks: [String: Int] = [:]
            for a in owners {
                let d = try await get("\(Self.hb)/\(rounds)~process@1.0/as/last_round_details?address=\(a)")
                guard let part = UptimeRound.streaks(d) else { throw URLError(.cannotParseResponse) }
                streaks.merge(part) { x, _ in x }
            }
            // Turned off, or the list replaced, while the answer was on its way.
            guard enabled else { return }
            var next = stored
            next.take(UptimeRound(slot: head.slot, ts: head.ts, period: head.period,
                                  streaks: streaks.filter { fps.contains($0.key) }))
            stored = next
            askedFor = fps
            error = nil
            if let raw = try? JSONEncoder().encode(next) { UserDefaults.standard.set(raw, forKey: "uptimeDays.v1") }
        } catch {
            if !Task.isCancelled { self.error = "Could not read the network's uptime days. The last known ones are shown." }
        }
    }

    private func get(_ url: String) async throws -> Data {
        guard let u = URL(string: url) else { throw URLError(.badURL) }
        var req = URLRequest(url: u)
        req.setValue("RelayPulse-iOS", forHTTPHeaderField: "User-Agent")
        let (data, resp) = try await session.data(for: req)
        guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { throw URLError(.badServerResponse) }
        return data
    }

    /// Anyone replaces these processes now and then; its own dashboard names
    /// the current ones.
    private func processIds() async throws -> (rounds: String, registry: String) {
        if let ids, Date().timeIntervalSince(idsAt) < 6 * 3600 { return ids }
        var found = Self.fallback
        var fresh = false
        if let html = try? await get(Self.dashboard) {
            let text = String(decoding: html, as: UTF8.self)
            if let r = Self.id("relayRewardsHyperbeamProcessId", in: text),
               let o = Self.id("operatorRegistryHyperbeamProcessId", in: text) {
                found = (r, o); fresh = true
            }
        }
        ids = found
        // The fallback is asked about again after an hour.
        idsAt = fresh ? Date() : Date().addingTimeInterval(-5 * 3600)
        return found
    }

    private static func id(_ key: String, in text: String) -> String? {
        guard let r = text.range(of: key + ":\"[A-Za-z0-9_-]{43}\"", options: .regularExpression) else { return nil }
        return String(text[r].dropFirst(key.count + 2).dropLast())
    }

    /// The wallets these relays are listed under.
    private func owners(of fps: Set<String>, registry: String) async throws -> [String] {
        if Date().timeIntervalSince(walletsAt) > 1800 { wallets = [:]; walletsAt = Date() }
        let missing = fps.filter { wallets[$0] == nil }.sorted()
        var i = 0
        while i < missing.count {
            let batch = Array(missing[i..<min(i + 100, missing.count)])
            i += 100
            let d = try await get("\(Self.hb)/\(registry)~process@1.0/as/fingerprints?ids=" + batch.joined(separator: ","))
            guard let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] else { throw URLError(.cannotParseResponse) }
            for fp in batch {
                let a = ((o[fp] as? [String: Any])?["verified"] as? String ?? "").lowercased()
                wallets[fp] = a.range(of: "^0x[0-9a-f]{40}$", options: .regularExpression) != nil ? a : ""
            }
        }
        return Set(fps.compactMap { wallets[$0] }.filter { !$0.isEmpty }).sorted()
    }
}
