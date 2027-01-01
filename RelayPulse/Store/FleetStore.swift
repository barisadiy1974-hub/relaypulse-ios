import Foundation
import Network
import SwiftUI
import WidgetKit
import UserNotifications

@MainActor
final class FleetStore: ObservableObject {
    /// Single instance so the background-refresh task registered in
    /// AppDelegate operates on the same store the UI shows.
    static let shared = FleetStore()

    /// Demo modu: gercek filo yerine uydurma veri gosterilir. App Review'in
    /// uygulamayi test edebilmesi ve magaza gorsellerinin gercek filo verisi
    /// icermemesi icin gerekli. Ag baglantisi kurulmaz.
    @Published var demoMode: Bool = UserDefaults.standard.bool(forKey: "demoMode") {
        didSet {
            UserDefaults.standard.set(demoMode, forKey: "demoMode")
            applyDemoMode()
        }
    }

    /// How many relays the app watches before it is paid for. The free tier is
    /// the whole app on a smaller fleet — nothing is switched off, the slice
    /// being monitored is just shorter. Matches the desktop build.
    static let freeRelayLimit = 3

    /// Kept in sync from PurchaseStore by RootView; FleetStore has no business
    /// talking to StoreKit itself. Seeded from the same cache PurchaseStore
    /// writes, because this store is built before StoreKit answers and the
    /// first widget summary would otherwise be published for a 3-relay fleet.
    @Published var isEntitled = UserDefaults.standard.bool(forKey: PurchaseStore.entitledKey)

    /// Everything the operator has configured. Always complete: the limit
    /// applies to what gets polled, never to what they can see or edit, so
    /// nobody's server list is silently truncated.
    @Published private(set) var servers: [Server] = []

    /// The slice actually monitored. Demo fleets are never capped — the point
    /// of the demo is to show what a real fleet looks like.
    var monitoredServers: [Server] {
        (isEntitled || demoMode) ? servers : Array(servers.prefix(Self.freeRelayLimit))
    }

    var isRelayLimited: Bool { monitoredServers.count < servers.count }
    @Published private(set) var statuses: [String: RelayStatus] = [:] { didSet { publishWidgetSummary(sweepDone: false) } }
    @Published private(set) var isPolling = false
    /// Bumped when the server list is replaced. A sweep still running over the
    /// old list (dead hosts, each waiting out an agent timeout and an SSH try)
    /// must neither block the new list's first sweep nor write onto its cards.
    private var sweepGeneration = 0
    /// Set when a whole sweep failed at once — the phone's network, not the fleet.
    @Published private(set) var networkSuspect = false
    /// True while iOS reports this device has no usable network path. A phone in
    /// a tunnel is the commonest cause of "all my servers went down at once".
    @Published private(set) var deviceOffline = false
    /// On mobile data: a 5G <-> LTE hand-over cuts every connection open at
    /// that moment, so fewer are opened at once.
    private var onCellular = false

    private let pathMonitor = NWPathMonitor()
    @Published private(set) var lastSweep: Date? { didSet { publishWidgetSummary(sweepDone: true) } }
    @Published var pollSec: Int = 120
    @Published var offlineAfter: Int = 3
    @Published private(set) var bridge: MacBridge?

    /// Servers seen running relay software at least once. Sticky on purpose: the
    /// relay tools (Nyx, relay config) matter most exactly when the relay is down
    /// and the host stops reporting its unit, so they must not vanish then.
    /// Everyone else — a plain web or database server — never sees them.
    @Published private(set) var relayHosts: Set<String> =
        Set(UserDefaults.standard.stringArray(forKey: "relayHosts") ?? []) {
        didSet { UserDefaults.standard.set(Array(relayHosts), forKey: "relayHosts") }
    }
    var hasRelays: Bool { !demoMode && !relayHosts.isEmpty }

    /// One relay's result from a sweep, plus what the sweep learned on the way:
    /// a token read back off the relay after a 403, and whether a token problem
    /// is still outstanding.
    private struct SweepOutcome {
        let name: String
        let result: Result<AgentMetrics, Error>
        var repairedToken: String? = nil
        var tokenStale: Bool = false
        var certChanged: Bool = false
        /// Second reading taken only for Mbps/CPU; never judged as a failure.
        var rateRead: Bool = false
    }

    /// Previous samples for delta calculations (rx/tx bytes, cpu idle/total, timestamp).
    private struct Sample { var rx: Double; var tx: Double; var cpuIdle: Double; var cpuTotal: Double; var at: Date }
    private var samples: [String: Sample] = [:]

    /// A refused login is not an outage and will not fix itself, and repeating
    /// the same wrong password every sweep is what fail2ban bans for. The card
    /// says so at once and the server is left alone for a while, or until its
    /// login changes (`login` is a hash of the key, password, user and address).
    private struct Refusal { let at: Date; let login: Int }
    private var refusals: [String: Refusal] = [:]
    private static let loginRetry: TimeInterval = 30 * 60

    /// When the app last went to the background: iOS cuts open connections
    /// then, which says nothing about the servers.
    private var backgroundedAt = Date.distantPast

    private var timer: Task<Void, Never>?

    private var demoTimer: Task<Void, Never>?
    private var backgroundCursor = 0

    init() {
        if let export = ServerStorage.load() {
            apply(export, persist: false)
            if !demoMode { restoreFailMemory() }
        }
        // Watch the phone's own connection. Without this the app cannot tell
        // "the servers are down" from "I am in a tunnel", and it wakes the
        // operator for the second one.
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let offline = path.status != .satisfied, cellular = path.usesInterfaceType(.cellular)
            Task { @MainActor in self?.deviceOffline = offline; self?.onCellular = cellular }
        }
        pathMonitor.start(queue: DispatchQueue(label: "relaypulse.path"))
    }

    var isConfigured: Bool { !servers.isEmpty }

    // Summed over the monitored slice, not every status. A relay that drops out
    // of that slice (the free tier keeps the first few by name, so a rename can
    // shuffle it out) stops being polled but keeps its last reading, and summing
    // the dictionary kept counting that frozen number as live bandwidth.
    var totalRxMbps: Double { monitoredServers.reduce(0) { $0 + (statuses[$1.name]?.rxMbps ?? 0) } }
    var totalTxMbps: Double { monitoredServers.reduce(0) { $0 + (statuses[$1.name]?.txMbps ?? 0) } }

    var aggregate: (total: Int, online: Int, stale: Int, offline: Int, warn: Int) {
        let pool = monitoredServers
        var a = (total: pool.count, online: 0, stale: 0, offline: 0, warn: 0)
        for s in pool {
            switch statuses[s.name]?.state ?? .unknown {
            case .online:  a.online += 1
            case .warn:    a.warn += 1
            case .stale:   a.stale += 1
            case .offline: a.offline += 1
            case .unknown: break
            }
        }
        return a
    }

    private var lastWidgetCounts: [Int] = []

    /// Widget'in okudugu ozet. Relay basina son bilinen durum plist'te tutulur:
    /// app arka plana alininca tur yarim kaliyor ve arka plan turu 10 relay
    /// sorguluyor; sorgulanmayanlar `.unknown` kalip sayimi dusuruyordu
    /// (143 filoda 139-141 gorundu). Sayilar degisince hemen yazilir; egriye
    /// nokta yalniz tur sonunda eklenir ki tirmanis kaydedilmesin.
    private func publishWidgetSummary(sweepDone: Bool) {
        let prev = FleetSummary.load()
        let pool = monitoredServers
        // Hatirlanan durum yalnizca relay yapilandirmadan cikinca silinir.
        // Once izlenen dilime gore suzuluyordu; o dilim acilista bir tur kisa
        // kaliyor (hak StoreKit'ten asenkron geliyor), yani her soguk acilis
        // 143 relay'in 140'inin hafizasini siliyor ve widget sayisi arka plan
        // turlariyla onar onar geri tirmaniyordu.
        var states = (prev?.states ?? [:]).filter { st in servers.contains { $0.name == st.key } }
        for srv in pool {
            if let st = statuses[srv.name], st.state != .unknown { states[srv.name] = st.state.rawValue }
        }
        let monitored = Set(pool.map(\.name))
        var s = FleetSummary(total: pool.count)
        for (name, v) in states where monitored.contains(name) {
            switch RelayState(rawValue: v) {
            case .online:  s.online += 1
            case .warn:    s.warn += 1
            case .stale:   s.stale += 1
            case .offline: s.offline += 1
            default: break
            }
        }
        let counts = [s.total, s.online, s.warn, s.stale, s.offline]
        guard sweepDone || counts != lastWidgetCounts else { return }
        lastWidgetCounts = counts
        let worst = pool.compactMap { statuses[$0.name] }
            .filter { $0.state == .offline || $0.state == .warn }
            .sorted { ($0.state == .offline ? 1 : 0, $0.fails) > ($1.state == .offline ? 1 : 0, $1.fails) }
            .first
        if let w = worst {
            s.worstName = w.name
            s.worstError = w.state == .offline ? "No SSH" : w.anonLabel
            s.worstSince = w.lastUpdated
        } else if let n = states.first(where: { $0.value == RelayState.offline.rawValue })?.key {
            s.worstName = n; s.worstError = "No SSH"
        }
        s.states = states
        s.history = prev?.history ?? []
        if sweepDone { s.history = Array((s.history + [s.online]).suffix(48)) }
        s.save()
        WidgetCenter.shared.reloadAllTimelines()
        // Same numbers on the lock screen, with a counter that keeps running
        // between polls.
        if #available(iOS 16.2, *) {
            OutageActivity.sync(worstName: s.worstName, offlineCount: s.offline, since: s.worstSince)
        }
    }

    func status(for server: Server) -> RelayStatus {
        statuses[server.name] ?? RelayStatus(name: server.name)
    }

    // MARK: - Config import

    func apply(_ export: FleetExport, persist: Bool = true) {
        let before = Dictionary(servers.map { ($0.name, $0.host) }, uniquingKeysWith: { a, _ in a })
        servers = export.servers.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        // A relay that moved to another server starts clean: the old machine's
        // state and byte counters say nothing about the new one.
        for s in servers { if let h = before[s.name], h != s.host { forgetReading(s.name) } }
        if let p = export.pollSec { pollSec = max(30, p) }
        if let o = export.offlineAfter { offlineAfter = max(1, o) }
        // iPhone kendi agent baglantilarini kullanir; Mac'in acik olmasina
        // veya yerel bridge API'sine bagimli degildir.
        bridge = nil
        var next: [String: RelayStatus] = [:]
        for s in servers { next[s.name] = statuses[s.name] ?? RelayStatus(name: s.name) }
        statuses = next
        samples = samples.filter { key, _ in next[key] != nil }
        if persist { ServerStorage.save(export) }
    }

    private func forgetReading(_ name: String) {
        statuses[name] = RelayStatus(name: name)
        samples.removeValue(forKey: name)
    }

    func importConfig(from data: Data) throws {
        let export = try JSONDecoder().decode(FleetExport.self, from: data)
        guard !export.servers.isEmpty else {
            throw NSError(domain: "RelayPulse", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "No servers found in file"])
        }
        var fleetFile = export
        // Importing a real fleet is an unambiguous "done looking around".
        // Leaving demo on would show the imported relays next to demo statuses
        // that a ticker keeps overwriting every 5s.
        if demoMode { demoMode = false }
        // An export made while the desktop was still reading fingerprints has
        // none; a server on the same host keeps the one this phone knew.
        let known = Dictionary(servers.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
        fleetFile.servers = export.servers.map { s in
            guard s.fingerprint.isEmpty, let old = known[s.name], old.host == s.host else { return s }
            var kept = s
            kept.fingerprint = old.fingerprint
            return kept
        }
        apply(fleetFile)
        PaymentStore.shared.importFrom(data, fleet: servers)
        restartPolling()
    }

    /// Takes only the agent details from a newer export and leaves everything
    /// else on the phone alone. The desktop gives a reinstalled agent a new
    /// token; replacing the whole list for that would undo edits made here.
    /// Returns how many servers changed.
    func updateTokens(from data: Data) throws -> Int {
        guard !demoMode else { return 0 }
        let export = try JSONDecoder().decode(FleetExport.self, from: data)
        let byName = Dictionary(export.servers.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
        var changed = 0
        for i in servers.indices {
            guard let n = byName[servers[i].name], n.host == servers[i].host else { continue }
            var s = servers[i]
            if s.fingerprint.isEmpty { s.fingerprint = n.fingerprint }
            if !n.agentToken.isEmpty && n.agentPort > 0 {
                s.agentToken = n.agentToken; s.agentPort = n.agentPort; s.agentScheme = n.agentScheme
            }
            if s != servers[i] { servers[i] = s; changed += 1 }
        }
        if changed > 0 { persistCurrent(); restartPolling() }
        return changed
    }

    /// Drops the sweep in flight and reads the new list at once. Before this an
    /// imported fleet sat on "Pending" until the old list's sweep had timed out
    /// host by host, which with a stale list of cancelled boxes took many minutes
    /// and looked like the app could not connect at all (seen 2026-11-15).
    /// A sweep still running belongs to a list that is gone: it may not judge
    /// or save anything any more.
    private func dropSweep() {
        sweepGeneration += 1
        isPolling = false
    }

    private func restartPolling() {
        timer?.cancel(); timer = nil
        dropSweep()
        lastSweep = nil
        startPolling()
    }

    func clearConfig() {
        guard !demoMode else { return }
        timer?.cancel(); timer = nil
        dropSweep()
        for s in servers { SSHKeyStore.setPassword("", for: s.name) }
        servers = []; statuses = [:]; samples = [:]; lastSweep = nil; relayHosts = []; refusals = [:]
        ServerStorage.clear()
        PaymentStore.shared.clear()
        NetworkStore.shared.clear()
        saveFailMemory()
    }

    // MARK: - Add / edit / remove relay

    /// The demo fleet is a display, not a configuration. While it is on,
    /// `servers` holds sample relays, so any edit that reached storage would
    /// write those over the operator's real fleet — and deleting the last
    /// sample relay would call `clearConfig()` and erase it outright. Both are
    /// silent and permanent, and the demo switch sits on the same screen as the
    /// relay list, so this is one swipe away. Settings hides those controls in
    /// demo mode too; this is the backstop.
    private func persistCurrent() {
        guard !demoMode else { return }
        ServerStorage.save(FleetExport(exportedAt: Date().timeIntervalSince1970,
                                       pollSec: pollSec, offlineAfter: offlineAfter, bridge: bridge,
                                       servers: servers))
    }

    /// Adds a relay (name must be unique). Does not overwrite existing names.
    @discardableResult
    func addServer(_ s: Server) -> Bool {
        guard !s.name.trimmingCharacters(in: .whitespaces).isEmpty else { return false }
        guard !servers.contains(where: { $0.name == s.name }) else { return false }
        servers.append(s)
        servers.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        statuses[s.name] = RelayStatus(name: s.name)
        persistCurrent()
        if timer == nil { startPolling() }
        return true
    }

    /// Updates an existing relay. `originalName` carries the old record if the
    /// name changed. Renaming onto a name already in use is refused: `Server.id`
    /// is the name, so two records would share an identity — the list renders
    /// wrong, `removeServer` deletes both, and the other relay's status is
    /// overwritten by the rename below.
    @discardableResult
    func updateServer(_ s: Server, originalName: String) -> Bool {
        guard !s.name.trimmingCharacters(in: .whitespaces).isEmpty else { return false }
        guard let idx = servers.firstIndex(where: { $0.name == originalName }) else { return false }
        if s.name != originalName {
            guard !servers.contains(where: { $0.name == s.name }) else { return false }
            statuses[s.name] = statuses.removeValue(forKey: originalName) ?? RelayStatus(name: s.name)
            samples[s.name] = samples.removeValue(forKey: originalName)
            SSHKeyStore.setPassword(SSHKeyStore.password(for: originalName), for: s.name)
            SSHKeyStore.setPassword("", for: originalName)
        }
        if servers[idx].host != s.host { forgetReading(s.name) }
        servers[idx] = s
        servers.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        persistCurrent()
        return true
    }

    func removeServer(named name: String) {
        SSHKeyStore.setPassword("", for: name)
        servers.removeAll { $0.name == name }
        statuses.removeValue(forKey: name)
        samples.removeValue(forKey: name)
        persistCurrent()
        if servers.isEmpty { clearConfig() }
    }

    func persistSettings() { persistCurrent() }

    // MARK: - Poll loop

    /// Demo acilinca uydurma filo yuklenir; kapaninca kaydedilmis gercek
    /// yapilandirmaya donulur.
    func applyDemoMode() {
        dropSweep()
        if demoMode {
            stopPolling()
            servers = DemoFleet.servers
            statuses = DemoFleet.statuses()
            lastSweep = Date()
            startDemoTicker()
        } else {
            stopDemoTicker()
            statuses = [:]
            servers = []
            if let export = ServerStorage.load() { apply(export, persist: false); restoreFailMemory() }
            startPolling()
        }
    }

    private func startDemoTicker() {
        stopDemoTicker()
        demoTimer = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                await MainActor.run {
                    guard let self, self.demoMode else { return }
                    self.statuses = DemoFleet.statuses()
                    self.lastSweep = Date()
                }
            }
        }
    }

    private func stopDemoTicker() { demoTimer?.cancel(); demoTimer = nil }

    func startPolling() {
        guard !demoMode else { applyDemoMode(); return }
        guard timer == nil, isConfigured else { return }
        timer = Task { [weak self] in
            // Back from the background is not a reason to reconnect to the whole
            // fleet: wait out what is left of the interval. A fresh launch has no
            // last sweep and reads at once (asked for 2026-09-25).
            let last = await MainActor.run { self?.lastSweep }
            if let last {
                let left = Double(await MainActor.run { self?.pollSec ?? 120 }) - Date().timeIntervalSince(last)
                if left > 0 { try? await Task.sleep(nanoseconds: UInt64(left * 1_000_000_000)) }
            }
            while !Task.isCancelled {
                // A sweep cut short by the background can still be winding down;
                // skipping this one would leave the list unread for a whole interval.
                var waited = 0
                while await MainActor.run(body: { self?.isPolling ?? false }), waited < 90, !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    waited += 1
                }
                await self?.sweep()
                let secs = await MainActor.run { self?.pollSec ?? 120 }
                try? await Task.sleep(nanoseconds: UInt64(secs) * 1_000_000_000)
            }
        }
    }

    func stopPolling() {
        timer?.cancel(); timer = nil
        backgroundedAt = Date()
    }

    func sweep() async {
        await sweep(monitoredServers)
    }

    /// Pull-to-refresh. SwiftUI cancels a `.refreshable` task when the view
    /// redraws, which it does the moment a sweep starts; the cancelled requests
    /// then all failed together and read as "network problem here". Running the
    /// sweep as its own task lets it finish.
    func refreshNow() async {
        await Task { await sweep() }.value
    }

    /// iOS arka plan yenilemesi en fazla kisa bir calisma suresi verir. Tum
    /// filoyu yeniden baglamaya calismak yerine her seferinde donusen kucuk bir
    /// grup kontrol edilir; uygulama yeniden one gelince normal tam tur devam eder.
    func refreshInBackground() async {
        let pool = monitoredServers
        guard !pool.isEmpty else { return }
        let batchSize = min(10, pool.count)
        let start = backgroundCursor % pool.count
        let targets = (0..<batchSize).map { pool[(start + $0) % pool.count] }
        backgroundCursor = (start + batchSize) % pool.count
        await sweep(targets)
    }

    private func sweep(_ wanted: [Server]) async {
        guard !demoMode else { return }   // demo veride ag baglantisi kurulmaz
        guard !isPolling, isConfigured else { return }
        // No network here means every request would fail and every relay would
        // march toward red for a reason that has nothing to do with the relays.
        guard !deviceOffline else {
            networkSuspect = true
            return
        }
        isPolling = true
        let generation = sweepGeneration
        let startedAt = Date()
        defer { if generation == sweepGeneration { isPolling = false } }

        // Servers that failed last time go first: each costs up to a minute of
        // timeouts, and at the back of the queue they made one long tail after
        // every healthy card was in. Within each group one provider's servers
        // are spread apart.
        let due = wanted.filter { !isRefused($0) }
        let targets = SweepOrder.spread(due.filter { (statuses[$0.name]?.fails ?? 0) > 0 })
            + SweepOrder.spread(due.filter { (statuses[$0.name]?.fails ?? 0) == 0 })
        let failedBefore = Set(targets.filter { (statuses[$0.name]?.fails ?? 0) > 0 }.map(\.name))

        if let bridge {
            do {
                let payload = try await BridgeClient.fetch(bridge)
                let byName = Dictionary(uniqueKeysWithValues: payload.relays.map { ($0.name, $0) })
                for s in targets {
                    if let r = byName[s.name] { recordBridgeSuccess(r) }
                    else { await recordFailure(s, BridgeClient.BridgeError.decode("relay missing from Mac snapshot"), confirm: false) }
                }
            } catch {
                for s in targets { await recordFailure(s, error, confirm: false) }
            }
            lastSweep = Date()
            return
        }
        // Cap how much SSH fallback this sweep may spend (see SSHMetrics).
        await SSHMetrics.shared.startSweep()
        // Worked out here, on the main actor, before the task group starts: the
        // tasks run off-actor and cannot read `statuses`. A relay is "critical"
        // when one more failure would mark it offline.
        let critical = Set(targets
            .filter { (statuses[$0.name]?.fails ?? 0) + 1 >= offlineAfter }
            .map(\.name))
        // Instance cards (relay 2..16 of a box) and the box row that has the
        // agent, worked out here for the same reason as `critical`.
        let sources = Dictionary(targets.compactMap { s in agentSource(for: s).map { (s.name, $0) } },
                                 uniquingKeysWith: { first, _ in first })
        // On a 403 the token is repaired over SSH and the fetch retried, the way
        // desktop RelayPulse has always done it (monitor.js). `repairedToken`
        // carries the new value back so it can be stored; `tokenStale` marks the
        // relays that could not be repaired, so the SSH fallback does not
        // quietly cover for a dead token forever — the card would look perfect
        // and the relay would vanish the day the SSH key changed.
        let window = onCellular ? 4 : 10
        let hosts = Dictionary(targets.map { ($0.name, $0.host) }, uniquingKeysWith: { a, _ in a })
        let outcomes = await withTaskGroup(of: SweepOutcome.self, returning: [SweepOutcome].self) { group in
            var iterator = targets.makeIterator()
            // Simultaneous TLS handshakes to 143 hosts caused transient errors — window of 10.
            let maxInFlight = window

            func addNext() {
                guard !Task.isCancelled, let s = iterator.next() else { return }
                let isCritical = critical.contains(s.name)
                let src = sources[s.name]
                group.addTask {
                    // No agent of its own (an instance card, or a server without
                    // an agent): its box's agent when that is v2, else SSH.
                    if !s.usesAgent {
                        do { return SweepOutcome(name: s.name, result: .success(try await FleetStore.readOnce(s, source: src))) }
                        catch { return SweepOutcome(name: s.name, result: .failure(error)) }
                    }
                    do { return SweepOutcome(name: s.name, result: .success(try await FleetStore.readOnce(s, source: nil))) }
                    catch {
                        var tokenStale = false
                        // A refused certificate pin must not vanish just because
                        // SSH can still read the metrics: it is the one failure
                        // here that can mean someone is in the middle.
                        var certChanged = false
                        if let e = error as? AgentError, case .certChanged = e { certChanged = true }
                        if let e = error as? AgentError, case .badToken = e {
                            tokenStale = true
                            // Read the relay's real token and try again with it.
                            // The token drifts for ordinary reasons — rebuilding a
                            // relay regenerates it, and a fleet exported to this
                            // phone is a snapshot that ages — so healing beats
                            // asking the operator to go and find the new value.
                            if let fixed = await SSHMetrics.shared.repairToken(s) {
                                var repaired = s
                                repaired.agentToken = fixed
                                if let m = try? await AgentClient.shared.fetch(repaired) {
                                    return SweepOutcome(name: s.name, result: .success(m.ownOf(s.agentInstanceKey)),
                                                        repairedToken: fixed)
                                }
                            }
                        }
                        // Agent unreachable — ask over SSH before calling the relay
                        // down, which is what the desktop app does. Measured
                        // 2026-09-03: ~1% of a 143-host sweep loses its agent reply
                        // purely to transient noise while the box answers SSH fine,
                        // and that was the whole reason the phone showed yellow for
                        // relays the Mac showed green. Costs an SSH round trip on
                        // roughly one or two relays per sweep.
                        if let m = await SSHMetrics.shared.fetch(s, critical: isCritical) {
                            return SweepOutcome(name: s.name, result: .success(m),
                                                tokenStale: tokenStale, certChanged: certChanged)
                        }
                        return SweepOutcome(name: s.name, result: .failure(error),
                                            tokenStale: tokenStale, certChanged: certChanged)
                    }
                }
            }
            for _ in 0..<maxInFlight { addNext() }
            var outcomes: [SweepOutcome] = []
            for await outcome in group {
                // Its address changed while this was asked: the answer is the old machine's.
                if let current = servers.first(where: { $0.name == outcome.name }), current.host != hosts[outcome.name] {
                    addNext()
                    continue
                }
                // Store a repaired token first, so the next sweep uses it.
                if let token = outcome.repairedToken { applyRepairedToken(outcome.name, token) }
                // A reading goes on its card the moment it arrives. Holding them
                // all until the slowest host answered kept a 144-server list
                // empty for over a minute when one host was down (agent timeout
                // plus the SSH try). Failures still wait for the whole sweep:
                // they are judged together below.
                if case .success(let m) = outcome.result {
                    let firstReading = samples[outcome.name] == nil
                    recordSweepSuccess(outcome, m)
                    // Mbps and CPU are the difference between two readings. A
                    // server read for the first time gets its second reading 10 s
                    // later inside this sweep, so its rates show without waiting
                    // for the slowest host to time out or for the next interval.
                    if firstReading, !outcome.rateRead,
                       var server = targets.first(where: { $0.name == outcome.name }) {
                        if let token = outcome.repairedToken { server.agentToken = token }
                        let rateServer = server
                        let rateSrc = sources[server.name]
                        group.addTask {
                            try? await Task.sleep(nanoseconds: 10_000_000_000)
                            let server = rateServer
                            do {
                                let m = try await FleetStore.readOnce(server, source: rateSrc)
                                return SweepOutcome(name: server.name, result: .success(m), rateRead: true)
                            } catch {
                                return SweepOutcome(name: server.name, result: .failure(error), rateRead: true)
                            }
                        }
                    }
                }
                else if !outcome.rateRead, case .failure(let e) = outcome.result {
                    noteNoAnswer(outcome.name, e)
                }
                if !outcome.rateRead { outcomes.append(outcome) }
                addNext()
            }
            return outcomes
        }

        // The list was replaced while this ran: its own sweep judges the new one.
        guard generation == sweepGeneration else { return }
        // A cancelled sweep (app sent to the background, refresh cut short)
        // fails its open requests on purpose: that says nothing about the
        // network or the servers, so it judges and records nothing.
        guard !Task.isCancelled, backgroundedAt < startedAt else { takeBackNoAnswer(); return }

        let recovered = await secondTry(outcomes, targets, failedBefore: failedBefore, sources: sources, window: window)
        guard generation == sweepGeneration else { return }
        guard !Task.isCancelled, backgroundedAt < startedAt else { takeBackNoAnswer(); return }

        let byName = Dictionary(targets.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
        var failures: [(Server, Error)] = []
        var refused = 0
        for o in outcomes {
            guard case .failure(let e) = o.result, !recovered.contains(o.name), let s = byName[o.name] else { continue }
            // A refused login proves the network works: it is no evidence for
            // the phone being offline, and it is recorded whatever the rest says.
            if Self.isLoginError(e) { recordRefusal(s, e); refused += 1 } else { failures.append((s, e)) }
        }
        // Judged over the whole sweep, not relay by relay: when this many
        // hosts fail at once the phone lost its network, not the fleet.
        // Measured 2026-09-13 on the watcher that polls the same fleet from
        // a server: one two-hour network wobble produced 55 false "offline"
        // alarms while every relay was up. Recording those failures would
        // march healthy relays to red and wake the operator for nothing.
        var suspect = Self.fleetWideFailure(failed: failures.count, total: outcomes.count - refused)
        // A provider outage fails a big slice of the fleet too. When the
        // internet answers from here the phone is fine and those are real.
        if suspect, await Self.internetReachable() { suspect = false }
        guard generation == sweepGeneration else { return }
        networkSuspect = suspect
        if suspect {
            takeBackNoAnswer()
        } else {
            // Side by side: a relay about to turn red gets one more try and a
            // look at the relay itself, and one after another those took minutes.
            await withTaskGroup(of: Void.self) { group in
                var it = failures.makeIterator()
                func addNext() {
                    guard let (s, e) = it.next() else { return }
                    let src = sources[s.name]
                    group.addTask { await self.recordFailure(s, e, source: src, confirm: true) }
                }
                for _ in 0..<window { addNext() }
                for await _ in group { addNext() }
            }
        }
        guard generation == sweepGeneration else { return }
        saveFailMemory()
        lastSweep = Date()
        // Not awaited: the cards are done, whatever the uptime days take. Not in
        // the background either: iOS would cut it off half way.
        if UIApplication.shared.applicationState != .background {
            let list = servers
            Task { await NetworkStore.shared.refresh(list) }
        }
    }

    /// Servers that answered last time but not now get one more try once the
    /// network has settled: on a flaky 5G most were a hand-over, not an outage.
    /// Ones already failing are not asked again, nor is a sweep that failed
    /// wholesale. Returns the names that were read.
    private func secondTry(_ outcomes: [SweepOutcome], _ targets: [Server], failedBefore: Set<String>,
                           sources: [String: Server], window: Int) async -> Set<String> {
        let failed = outcomes.compactMap { o -> (String, Error)? in
            if case .failure(let e) = o.result { return (o.name, e) }
            return nil
        }
        let retry = Set(failed.filter { name, e in
            if failedBefore.contains(name) || Self.isLoginError(e) { return false }
            switch e as? AgentError {
            case .badToken?, .certChanged?: return false
            default: return true
            }
        }.map { $0.0 })
        guard !retry.isEmpty, !deviceOffline,
              !Self.fleetWideFailure(failed: failed.count, total: outcomes.count) else { return [] }
        try? await Task.sleep(nanoseconds: 3_000_000_000)
        let again = targets.filter { retry.contains($0.name) }
        return await withTaskGroup(of: (String, AgentMetrics?).self, returning: Set<String>.self) { group in
            var it = again.makeIterator()
            func addNext() {
                guard !Task.isCancelled, let s = it.next() else { return }
                let src = sources[s.name]
                group.addTask { (s.name, try? await FleetStore.readOnce(s, source: src)) }
            }
            for _ in 0..<window { addNext() }
            var got = Set<String>()
            for await (name, m) in group {
                if let m, servers.contains(where: { $0.name == name }) { recordSuccess(name, m); got.insert(name) }
                addNext()
            }
            return got
        }
    }

    /// "Check now" on one server: read at once, whatever the sweep is doing.
    func checkNow(_ server: Server) async {
        guard !demoMode, let s = servers.first(where: { $0.name == server.name }) else { return }
        refusals[s.name] = nil
        let src = agentSource(for: s)
        let generation = sweepGeneration
        do {
            let m = try await FleetStore.readOnce(s, source: src)
            guard generation == sweepGeneration, servers.contains(where: { $0.name == s.name }) else { return }
            recordSuccess(s.name, m)
        } catch {
            var viaSSH: AgentMetrics?
            if s.usesAgent, SSHKeyStore.canLogin(s) { viaSSH = try? await SSHMetrics.shared.fetchDirect(s) }
            guard generation == sweepGeneration, servers.contains(where: { $0.name == s.name }) else { return }
            if let m = viaSSH {
                recordSuccess(s.name, m)
                switch error as? AgentError {
                case .badToken?: markTokenStale(s.name)
                case .certChanged?: markCertChanged(s.name)
                default: break
                }
            } else if Self.isLoginError(error) {
                recordRefusal(s, error)
            } else if !deviceOffline {
                await recordFailure(s, error, source: src, confirm: false)
            }
        }
    }

    // MARK: - Refused logins

    nonisolated private static func isLoginError(_ e: Error) -> Bool {
        switch e as? SSHError {
        case .auth?, .noKey?: return true
        default: return false
        }
    }

    private func loginHash(_ s: Server) -> Int {
        var h = Hasher()
        h.combine(SSHKeyStore.pem); h.combine(SSHKeyStore.password(for: s.name))
        h.combine(s.sshUser); h.combine(s.sshPort); h.combine(s.host); h.combine(s.agentPort); h.combine(s.agentToken)
        return h.finalize()
    }

    private func isRefused(_ s: Server) -> Bool {
        guard let r = refusals[s.name] else { return false }
        if Date().timeIntervalSince(r.at) < Self.loginRetry, r.login == loginHash(s) { return true }
        refusals[s.name] = nil
        return false
    }

    private func recordRefusal(_ s: Server, _ error: Error) {
        guard servers.contains(where: { $0.name == s.name }) else { return }
        var st = statuses[s.name] ?? RelayStatus(name: s.name)
        st.state = .warn
        st.lastError = (error as? LocalizedError)?.errorDescription ?? SSHRunner.describe(error)
        // Without a key or password nothing was sent, so there is nothing to hold back.
        if case .auth? = error as? SSHError {
            refusals[s.name] = Refusal(at: Date(), login: loginHash(s))
            st.lastError! += " · tried again in 30 min, or once the login is changed"
        }
        statuses[s.name] = st
    }

    // MARK: - Failure memory

    private struct FailMemory: Codable { var fails: Int; var state: String; var lastUpdated: Date? }

    private func saveFailMemory() {
        let m = statuses.filter { $0.value.fails > 0 }
            .mapValues { FailMemory(fails: $0.fails, state: $0.state.rawValue, lastUpdated: $0.lastUpdated) }
        if let raw = try? JSONEncoder().encode(m) { UserDefaults.standard.set(raw, forKey: "failMemory") }
    }

    /// Failure counts survive a relaunch: a server down for days must not come
    /// back grey, nor ring again as if it had just gone down.
    private func restoreFailMemory() {
        guard let raw = UserDefaults.standard.data(forKey: "failMemory"),
              let m = try? JSONDecoder().decode([String: FailMemory].self, from: raw) else { return }
        var next = statuses
        for (name, f) in m {
            guard var st = next[name], st.state == .unknown else { continue }
            st.fails = f.fails
            st.state = RelayState(rawValue: f.state) ?? .unknown
            st.lastUpdated = f.lastUpdated
            next[name] = st
        }
        statuses = next
    }

    // MARK: - Is it us or them?

    /// Apple's own connectivity page, asked only when much of a fleet failed at once.
    nonisolated private static func internetReachable() async -> Bool {
        guard let body = await quickGet("https://captive.apple.com/hotspot-detect.html", timeout: 6) else { return false }
        return body.contains("Success")
    }

    /// Asks the relay AS a relay, on its directory port. SSH and the agent only
    /// measure whether WE reach the box: a relay with a wedged sshd kept serving
    /// while the app called it offline. Used to hold back a verdict, never to make one.
    nonisolated private static func stillServes(_ host: String) async -> Bool {
        let h = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
        return await quickGet("http://\(h)/tor/server/authority", timeout: 6)?.hasPrefix("router ") ?? false
    }

    nonisolated private static func quickGet(_ url: String, timeout: TimeInterval) async -> String? {
        guard let u = URL(string: url) else { return nil }
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = timeout
        c.timeoutIntervalForResource = timeout + 2
        let session = URLSession(configuration: c)
        defer { session.finishTasksAndInvalidate() }
        guard let (d, r) = try? await session.data(from: u), (r as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return String(decoding: d.prefix(8192), as: UTF8.self)
    }

    /// The row whose agent reads this card's box: itself when it has an agent
    /// of its own, else another row on the same host that has one. Nil = SSH.
    private func agentSource(for s: Server) -> Server? {
        guard !s.usesAgent else { return nil }
        if s.agentPort > 0 && !s.agentToken.isEmpty {
            var own = s
            own.instance = ""
            return own
        }
        let host = s.host.trimmingCharacters(in: .whitespaces)
        return servers.first { $0.name != s.name && $0.usesAgent && !$0.agentToken.isEmpty
            && $0.host.trimmingCharacters(in: .whitespaces) == host }
    }

    /// One reading of a card. A box with agent.py v2 answers for all of its
    /// relays at once (BoxReadings shares that answer between the cards); an
    /// instance card on a box without one is read over SSH. Runs off the main actor.
    nonisolated static func readOnce(_ s: Server, source: Server?) async throws -> AgentMetrics {
        if s.usesAgent {
            return try await BoxReadings.shared.reading(s).ownOf(s.agentInstanceKey)
        }
        if let src = source {
            do {
                if let one = try await BoxReadings.shared.reading(src).forInstance(s.agentInstanceKey) { return one }
            } catch {
                // The box's agent missed one answer. On a phone that has no SSH
                // login there, "login refused" would blame the wrong thing.
                do { return try await SSHMetrics.shared.fetchDirect(s) }
                catch let ssh { throw isLoginError(ssh) ? error : ssh }
            }
        }
        return try await SSHMetrics.shared.fetchDirect(s)
    }

    /// True when so much of one sweep failed that the network here is the
    /// likelier explanation. Pure so the check is testable without a fleet.
    /// Two rules, because fleets come in two shapes.
    /// - Every server failing at once (two or more) is almost never the servers;
    ///   a customer watching three machines loses all three when the phone drops
    ///   its connection, and the old "at least five" rule never covered them.
    /// - On a large fleet a tenth failing in one sweep is the same signal.
    static func fleetWideFailure(failed: Int, total: Int) -> Bool {
        guard total > 0, failed > 0 else { return false }
        if total >= 2 && failed == total { return true }
        return failed >= max(5, Int((Double(total) * 0.10).rounded(.up)))
    }

    // MARK: - Result processing + flap dampening

    private func recordSweepSuccess(_ outcome: SweepOutcome, _ m: AgentMetrics) {
        // A late answer from a sweep over a list that has since been replaced.
        guard servers.contains(where: { $0.name == outcome.name }) else { return }
        recordSuccess(outcome.name, m)
        // Readings are real — SSH fetched them — but the token could not be
        // repaired, so say so rather than showing green.
        if outcome.tokenStale && outcome.repairedToken == nil { markTokenStale(outcome.name) }
        if outcome.certChanged { markCertChanged(outcome.name) }
    }

    private func recordSuccess(_ name: String, _ m: AgentMetrics) {
        var st = statuses[name] ?? RelayStatus(name: name)
        // Only .offline: that is the state that woke the operator up, so that is
        // the one worth telling them is over. A stale relay never notified.
        let wasOffline = st.state == .offline
        let now = Date()

        // rx/tx Mbps + cpu% delta — same logic as monitor.js
        if let net = m.net, let prev = samples[name] {
            let dt = now.timeIntervalSince(prev.at)
            if dt > 0 {
                st.rxMbps = max(0, (net.rx - prev.rx) * 8 / 1_000_000 / dt)
                st.txMbps = max(0, (net.tx - prev.tx) * 8 / 1_000_000 / dt)
            }
        }
        if let cpu = m.cpu, let prev = samples[name] {
            let di = cpu.idle - prev.cpuIdle
            let dtot = cpu.total - prev.cpuTotal
            if dtot > 0 { st.cpuPct = max(0, min(100, (dtot - di) / dtot * 100)) }
        }
        samples[name] = Sample(rx: m.net?.rx ?? 0, tx: m.net?.tx ?? 0,
                               cpuIdle: m.cpu?.idle ?? 0, cpuTotal: m.cpu?.total ?? 0, at: now)

        st.fails = 0
        st.lastError = nil
        st.lastUpdated = now
        if m.runsRelay && !relayHosts.contains(name) { relayHosts.insert(name) }
        let healthy = m.anonHealthy(expectService: relayHosts.contains(name))
        st.anonHealthy = healthy
        st.anonLabel = m.anonLabel
        st.conn = m.conn.map { Int($0) }
        st.memPct = m.mem?.pct
        st.load = m.load
        st.diskPct = m.disk?.usedPct
        st.uptime = m.uptime
        st.publicIp = m.publicIp
        st.cpuCount = m.cpuCount
        st.state = healthy ? .online : .warn
        statuses[name] = st
        // VPS Info: the box's month of traffic, keyed by its public IP so the
        // rows of one box count it once.
        if let host = servers.first(where: { $0.name == name })?.host {
            VpsUsage.shared.note(m.publicIp?.isEmpty == false ? m.publicIp! : host,
                                 rx: m.net?.rx, tx: m.net?.tx, uptime: m.uptime,
                                 memTotalMB: m.mem?.totalMB, memUsedMB: m.mem?.usedMB)
        }
        if wasOffline { notifyRecovered(name, anonHealthy: healthy, anonLabel: m.anonLabel) }
    }

    private func recordBridgeSuccess(_ r: BridgeClient.Relay) {
        var st = statuses[r.name] ?? RelayStatus(name: r.name)
        st.fails = 0
        st.lastError = r.error
        st.lastUpdated = r.ts.map { Date(timeIntervalSince1970: $0 / 1000) } ?? Date()
        st.anonLabel = r.anon ?? "—"
        st.anonHealthy = r.anon == "active" || r.anon == "activating"
        st.conn = r.conn.map { Int($0) }; st.rxMbps = r.rxMbps; st.txMbps = r.txMbps
        st.memPct = r.memPct; st.cpuPct = r.cpuPct; st.publicIp = r.publicIp
        st.uptime = r.uptimeSec.map { String(format: "%.0fs", $0) }
        st.state = RelayState(rawValue: r.state) ?? (st.anonHealthy ? .online : .warn)
        statuses[r.name] = st
    }

    /// Stores a token read back off the relay after a 403. Runs on the main
    /// actor, which is what keeps concurrent repairs from overwriting each
    /// other — the desktop needed an explicit save queue for exactly this, since
    /// several relays can answer 403 in the same sweep.
    private func applyRepairedToken(_ name: String, _ token: String) {
        guard let idx = servers.firstIndex(where: { $0.name == name }),
              servers[idx].agentToken != token else { return }
        servers[idx].agentToken = token
        persistCurrent()
    }

    /// SSH covered for the agent, but the agent's certificate no longer matches
    /// the pinned key. Yellow rather than green — the readings are real, the
    /// agent connection is not to be trusted until the operator says why.
    private func markCertChanged(_ name: String) {
        guard var st = statuses[name] else { return }
        st.state = .warn
        st.lastError = AgentError.certChanged.errorDescription
        statuses[name] = st
    }

    /// Keeps the metrics SSH just fetched, but flags the out-of-date agent token
    /// so it gets fixed instead of being silently carried by the fallback.
    private func markTokenStale(_ name: String) {
        guard var st = statuses[name] else { return }
        st.state = .warn
        st.lastError = AgentError.badToken.errorDescription
        statuses[name] = st
    }

    /// Widget'taki "Onar" dugmesinin biraktigi istegi calistirir. Uygulama one
    /// geldiginde cagrilir: SSH oturumu ve filo anahtari burada, widget'ta degil.
    func runPendingFix() async {
        guard let req = PendingFix.take(),
              let srv = servers.first(where: { $0.name == req.relay }),
              let cmd = AppSettings.loadCommands().first else { return }
        do {
            let r = try await SSHRunner.shared.run(cmd.script, on: srv, timeout: 60)
            let ok = (r.exitStatus ?? 0) == 0
            let text = r.combined.isEmpty ? "(no output)" : r.combined
            AILog.shared.add(kind: .command, relay: srv.name, title: cmd.name, detail: text, ok: ok)
            notifyFix(srv.name, ok ? text : "Komut hata dondurdu", ok: ok)
            await sweep()
        } catch {
            AILog.shared.add(kind: .error, relay: srv.name, title: cmd.name,
                             detail: error.localizedDescription, ok: false)
            notifyFix(srv.name, error.localizedDescription, ok: false)
        }
    }

    /// Onarim sonucu: tetikleyen dokunus widget'ta oldugu icin kullanici
    /// uygulamanin neresine dustugunu bilmiyor; sonucu bildirimle soyle.
    private func notifyFix(_ name: String, _ detail: String, ok: Bool) {
        let c = UNMutableNotificationContent()
        c.title = String(format: NSLocalizedString(ok ? "relay.fixed" : "relay.fixFailed", comment: ""), name)
        c.body = String(detail.prefix(180))
        c.sound = ok ? nil : .default
        c.threadIdentifier = "relay-fix"
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: "fix-\(name)", content: c, trigger: nil))
    }

    /// Sadece stale -> offline gecisinde; her basarisiz poll'da degil.
    private func notifyOffline(_ name: String, _ error: String?) {
        let c = UNMutableNotificationContent()
        c.title = String(format: NSLocalizedString("relay.offline.title", comment: ""), name)
        c.body = error ?? NSLocalizedString("relay.offline.body", comment: "")
        c.sound = .default
        c.threadIdentifier = "relay-offline"
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: "offline-\(name)", content: c, trigger: nil))
    }

    /// Relay cevap verdi. Alarmi kapatan bildirim: gece kalkan operator
    /// telefona bakip bittigini gorebilsin diye — ve kilit ekranindaki eski
    /// cevrimdisi bildirimi de birakmasin.
    private func notifyRecovered(_ name: String, anonHealthy: Bool, anonLabel: String) {
        UNUserNotificationCenter.current()
            .removeDeliveredNotifications(withIdentifiers: ["offline-\(name)"])
        let c = UNMutableNotificationContent()
        c.title = String(format: NSLocalizedString("relay.recovered.title", comment: ""), name)
        // Ulasilabilir olmak saglikli olmak degil: SSH doner ama anon hala
        // kapali olabilir, ve o zaman "her sey yolunda" demek yanlis olur.
        c.body = anonHealthy
            ? NSLocalizedString("relay.recovered.body", comment: "")
            : String(format: NSLocalizedString("relay.recovered.anonDown", comment: ""), anonLabel)
        c.sound = nil
        c.threadIdentifier = "relay-offline"
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: "recovered-\(name)", content: c, trigger: nil))
    }

    /// A server never read since launch says why at once instead of sitting on
    /// a bare "Pending" until the whole sweep is over. Only the text: the state
    /// is judged with the rest of the sweep.
    private static let noAnswer = "No answer yet"
    private func noteNoAnswer(_ name: String, _ error: Error) {
        guard var st = statuses[name], st.state == .unknown, !Self.isLoginError(error) else { return }
        st.lastError = Self.noAnswer + " · " + Self.message(error)
        statuses[name] = st
    }

    /// It was the phone's network after all.
    private func takeBackNoAnswer() {
        var next = statuses // one write: every change of `statuses` updates the widget
        for (name, st) in statuses where st.state == .unknown && st.lastError?.hasPrefix(Self.noAnswer) == true {
            next[name]?.lastError = nil
        }
        statuses = next
    }

    /// Our own errors carry English text; anything else is described rather
    /// than localized, so the card never shows a translated system string.
    nonisolated private static func message(_ error: Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? SSHRunner.describe(error)
    }

    private func recordFailure(_ server: Server, _ error: Error, source: Server? = nil, confirm: Bool) async {
        let name = server.name
        guard servers.contains(where: { $0.name == name }) else { return }
        var st = statuses[name] ?? RelayStatus(name: name)
        let text = Self.message(error)

        // A 403 is not an outage. The agent answered — so the host is up, the
        // network path is fine, and only the stored token is out of date.
        // Counting it toward the offline threshold painted a perfectly healthy
        // relay red and sent the operator debugging a machine that was working;
        // it also let one mis-configured relay accumulate failures forever.
        // Warn instead, and hold the counter so it never decays to offline.
        if let e = error as? AgentError, case .badToken = e {
            st.state = .warn
            st.fails = 0
            st.lastError = text
            statuses[name] = st
            return
        }

        let fails = st.fails + 1
        var serving = false
        if confirm, fails >= offlineAfter {
            // One more try before the card turns red and the phone rings.
            // Measured 2026-09-14 on a 140-relay fleet: every single-relay
            // alarm that night cleared on the next poll, i.e. none were real.
            // A confirmation costs one request; a false alarm costs sleep.
            if st.state != .offline, let m = try? await FleetStore.readOnce(server, source: source) {
                if servers.contains(where: { $0.name == name }) { recordSuccess(name, m) }
                return
            }
            // Port 80 is the host's FIRST relay: it would answer for a dead second one.
            if server.instanceUnit == nil, relayHosts.contains(name) { serving = await Self.stillServes(server.host) }
            guard servers.contains(where: { $0.name == name }) else { return }
            st = statuses[name] ?? st
        }
        st.fails = fails
        st.lastError = text
        // lastUpdated deliberately untouched: it is the last time the relay was
        // actually reached, and the card shows it as "x ago". Stamping it here
        // made a host that had been unreachable for hours read "2s ago" — the
        // failure resetting the very clock that measures how stale the reading is.
        // Red after offlineAfter misses, yellow one miss earlier but never for a
        // SINGLE missed poll: measured 2026-09-03, ~1% of a 143-host sweep fails
        // transiently while those same hosts answer fine when asked on their own.
        if fails >= offlineAfter {
            if serving {
                st.state = .stale
                st.lastError = text + " · the relay itself still answers"
            } else {
                if st.state != .offline { notifyOffline(name, text) }
                st.state = .offline
            }
        } else if fails >= max(2, offlineAfter - 1) || st.state == .unknown {
            // Never read since launch: there is no good reading to keep, and
            // "Pending" would say it was not tried yet.
            st.state = .stale
        }
        // Below the threshold the state is left alone rather than set to
        // .online. Writing green there meant a failed poll could *raise* a
        // relay's status: a warn (anon service down) went green until the next
        // success, and a brand-new relay with a wrong IP showed green for its
        // first poll before decaying to yellow and red.
        statuses[name] = st
    }
}
