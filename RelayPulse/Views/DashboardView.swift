import SwiftUI

/// Relays tab — fleet summary + filter + relay card list.
struct DashboardView: View {
    @EnvironmentObject var fleet: FleetStore
    @Environment(\.colorScheme) private var scheme
    @State private var query = ""
    @State private var filter: RelayFilter = .all
    @State private var showAdd = false
    @State private var showUnlock = false

    @ObservedObject private var uptime = NetworkStore.shared
    @State private var pick: UptimePick?
    /// Earnings chip in use (ANYONE per hour in the latest round).
    @State private var band: EarnBand?

    enum RelayFilter { case all, online, attention, pending }
    /// The uptime chip in use: relays with this many points, or about to step up.
    enum UptimePick: Equatable { case points(Int), levelingUp }

    private func inFilter(_ s: RelayState, _ f: RelayFilter) -> Bool {
        switch f {
        case .all: return true
        case .online: return s == .online
        case .attention: return s == .warn || s == .stale || s == .offline
        // Its own chip: counted as "needs attention" it said hundreds while
        // the first sweep was still running and two were really down.
        case .pending: return s == .unknown
        }
    }

    private func matches(_ line: UptimeLine?, _ p: UptimePick) -> Bool {
        guard let line else { return false }
        switch p {
        case .points(let n): return line.points == n
        case .levelingUp: return line.leftDays != nil
        }
    }

    /// Trouble first, then name order. The fleet is already sorted by name with
    /// numbers counted as numbers, so this only pulls the troubled ones forward.
    private func visible(_ pool: [Server], _ lines: [String: UptimeLine], _ pick: UptimePick?,
                         _ bands: [String: EarnBand], _ band: EarnBand?) -> [Server] {
        // Only the monitored slice: showing a card whose numbers are never
        // refreshed would read as a broken relay rather than a paywalled one.
        // "10-25" keeps relays 10 to 25 (RelayQuery); plain text as before.
        let search = RelayQuery(query)
        var groups: [[Server]] = [[], [], []]
        for s in pool {
            let state = fleet.status(for: s).state
            guard inFilter(state, filter),
                  search.matches(name: s.name, host: s.note.isEmpty ? s.host : s.host + " " + s.note),
                  pick.map({ matches(lines[s.name], $0) }) ?? true,
                  band == nil || bands[s.name] == band else { continue }
            groups[state == .offline ? 0 : state == .warn || state == .stale ? 1 : 2].append(s)
        }
        return Array(groups.joined())
    }

    var body: some View {
        let pool = fleet.monitoredServers
        let lines = Dictionary(pool.compactMap { s in UptimeLine(s, uptime).map { (s.name, $0) } }, uniquingKeysWith: { a, _ in a })
        // A picked group that emptied (its relays moved up) shows everything again.
        let picked = pick.flatMap { p in lines.values.contains { matches($0, p) } ? p : nil }
        let bands = earnBands(pool)
        let earning = band.flatMap { b in bands.values.contains(b) ? b : nil }
        return NavStack {
            ScrollView {
                LazyVStack(spacing: 8, pinnedViews: [.sectionHeaders]) {
                    DemoBanner(showsTurnOff: true)

                    // Say plainly which relays are being watched and which are
                    // not. Quietly monitoring three of a hundred would look like
                    // the app had lost the rest.
                    if fleet.isRelayLimited {
                        HStack(spacing: 8) {
                            Image(systemName: "lock.fill")
                            Text("Watching \(fleet.monitoredServers.count) of \(fleet.servers.count) servers")
                                .font(.footnote.weight(.semibold))
                            Spacer()
                            Button("Unlock") { showUnlock = true }
                                .font(.footnote.weight(.semibold))
                        }
                        .padding(10)
                        .background(Theme.accent(scheme).opacity(0.15))
                        .foregroundStyle(Theme.accent(scheme))
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                    }

                    // A whole sweep failing at once is almost always this
                    // phone's connection. Say so, rather than letting the cards
                    // decay to red and implying the fleet went down.
                    // Demo mode polls nothing, so a flag left over from the real
                    // fleet would claim a network problem over sample data.
                    if fleet.networkSuspect && !fleet.demoMode {
                        HStack(spacing: 8) {
                            Image(systemName: "wifi.exclamationmark")
                            Text("Network problem here — readings paused, server states kept")
                                .font(.footnote.weight(.semibold))
                            Spacer()
                        }
                        .padding(10)
                        .background(Theme.warn(scheme).opacity(0.15))
                        .foregroundStyle(Theme.warn(scheme))
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                    }

                    FleetSummaryCard(agg: fleet.aggregate, totalRx: fleet.totalRxMbps, totalTx: fleet.totalTxMbps,
                                     uptimeDays: average(lines))

                    // Offered once, where the relays are; it stays off until tapped.
                    if fleet.hasRelays && !uptime.isOn && !hideUptimeOffer { NetworkOffer { hideUptimeOffer = true } }
                    if let r = uptime.rewards {
                        NavigationLink { RewardsView() } label: {
                            PanelCard(stateColor: Theme.warn(scheme)) {
                                VStack(alignment: .leading, spacing: 6) {
                                    HStack {
                                        Text("ANYONE rewards").font(.footnote.weight(.semibold)).foregroundStyle(Theme.text(scheme))
                                        Spacer()
                                        Image(systemName: "chevron.right").font(.caption).foregroundStyle(Theme.muted(scheme))
                                    }
                                    RewardSummary(r: r)
                                }
                            }
                        }
                        .buttonStyle(.plain)
                    }
                    if uptime.isOn {
                        let resets = resetList(pool)
                        if !resets.isEmpty { StreakResetBanner(resets: resets) }
                    }

                    // Bosken CTA: reviewer / yeni kullanici hemen bir demo goruyor.
                    // Ret gerekcesi 2.1: "bos ekran gorduk, app'i test edemedik".
                    if fleet.servers.isEmpty && !fleet.demoMode {
                        VStack(spacing: 14) {
                            Image(systemName: "server.rack")
                                .font(.system(size: 44))
                                .foregroundStyle(Theme.accent(scheme))
                            Text("No servers yet")
                                .font(.title3.weight(.semibold))
                            Text("Add your own server from the + button, or explore a sample fleet to see how RelayPulse works.")
                                .font(.footnote)
                                .foregroundStyle(Theme.muted(scheme))
                                .multilineTextAlignment(.center)
                                .padding(.horizontal, 8)
                            Button(action: { fleet.demoMode = true }) {
                                Label("Try Demo Fleet", systemImage: "eye.fill")
                                    .font(.body.weight(.semibold))
                                    .padding(.horizontal, 20).padding(.vertical, 12)
                                    .background(Theme.accent(scheme))
                                    .foregroundStyle(.white)
                                    .clipShape(Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 30)
                    }
                    Section {
                    ForEach(visible(pool, lines, picked, bands, earning)) { server in
                        // Destination inline rather than value-based navigation:
                        // NavigationLink(value:) + navigationDestination are iOS 16+.
                        NavigationLink {
                            RelayDetailView(server: server)
                        } label: {
                            RelayCardView(server: server, status: fleet.status(for: server), uptime: lines[server.name],
                                          reward: RewardLine(server, uptime.rewards))
                        }
                        .buttonStyle(.plain)
                    }
                    } header: {
                        if !pool.isEmpty { chips(pool, lines, picked, bands, earning) }
                    }

                    if let t = fleet.lastSweep {
                        Text("Last sweep: \(t.formatted(date: .omitted, time: .standard))")
                            .font(.caption2)
                            .foregroundStyle(Theme.muted(scheme))
                            .frame(maxWidth: .infinity)
                            .padding(.top, 4)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.top, 6)
            }
            .background(Theme.bg(scheme))
            .searchable(text: $query, prompt: "Name, IP or range like 10-25")
            .navigationTitle("Servers (\(fleet.servers.count))")
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    if fleet.isPolling { ProgressView() }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button { showAdd = true } label: { Image(systemName: "plus") }
                }
            }
            .refreshable { await fleet.refreshNow() }
            .sheet(isPresented: $showAdd) {
                ServerEditView(mode: .add)
            }
            .sheet(isPresented: $showUnlock) {
                UnlockView()
            }
            .task {
                fleet.startPolling()
                if fleet.lastSweep == nil { await fleet.sweep() }
                await uptime.refresh(fleet.servers)
            }
        }
    }

    @AppStorage("hideUptimeOffer") private var hideUptimeOffer = false

    /// A relay the latest round paid nothing counts as 0. Without a round, or
    /// without a fingerprint, nothing is known and the server has no group.
    private func earnBands(_ pool: [Server]) -> [String: EarnBand] {
        guard let round = uptime.rewards?.round else { return [:] }
        var out: [String: EarnBand] = [:]
        for s in pool {
            let fp = s.fingerprint.uppercased()
            guard UptimeDays.isFingerprint(fp) else { continue }
            out[s.name] = EarnBand(perHour: round.byFp[fp].map { round.perHour($0.total) } ?? 0)
        }
        return out
    }

    private func average(_ lines: [String: UptimeLine]) -> Double? {
        let d = lines.values.compactMap(\.days)
        return d.isEmpty ? nil : Double(d.reduce(0, +)) / Double(d.count)
    }

    private func resetList(_ pool: [Server]) -> [(name: String, reset: StreakReset)] {
        let recent = uptime.state.recentResets()
        guard !recent.isEmpty else { return [] }
        let names = Dictionary(pool.map { ($0.fingerprint.uppercased(), $0.name) }, uniquingKeysWith: { a, _ in a })
        return recent.compactMap { r in names[r.fp].map { ($0, r) } }
    }

    /// Stay on top while the list scrolls, so a filter is one tap away from the
    /// bottom of a long fleet.
    private func chips(_ pool: [Server], _ lines: [String: UptimeLine], _ picked: UptimePick?,
                       _ bands: [String: EarnBand], _ earning: EarnBand?) -> some View {
        let states = pool.map { fleet.status(for: $0).state }
        func count(_ f: RelayFilter) -> Int { states.filter { inFilter($0, f) }.count }
        let attention = count(.attention), pending = count(.pending)
        let points = Dictionary(grouping: lines.values, by: \.points).mapValues(\.count).sorted { $0.key < $1.key }
        let soon = lines.values.filter { $0.leftDays != nil }.count
        let earners = Dictionary(grouping: bands.values, by: { $0 }).mapValues(\.count)
        return VStack(alignment: .leading, spacing: 6) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    FilterPill(text: "All \(pool.count)", on: filter == .all) { filter = .all }
                    FilterPill(text: "Online \(count(.online))", on: filter == .online, tint: Theme.ok(scheme)) { filter = .online }
                    FilterPill(text: "Needs attention \(attention)", on: filter == .attention, tint: Theme.warn(scheme)) { filter = .attention }
                    if pending > 0 || filter == .pending {
                        FilterPill(text: "Pending \(pending)", on: filter == .pending) { filter = .pending }
                    }
                }
                .padding(.vertical, 1)
            }
            if !points.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        Text("Uptime").font(.caption).foregroundStyle(Theme.muted(scheme))
                        ForEach(points, id: \.key) { p, n in
                            let on = picked == .points(p)
                            FilterPill(text: "\(p) pt\(p == 1 ? "" : "s"): \(n)", on: on) { pick = on ? nil : .points(p) }
                        }
                        if soon > 0 {
                            let on = picked == .levelingUp
                            FilterPill(text: "Leveling up: \(soon)", on: on, tint: Theme.ok(scheme)) { pick = on ? nil : .levelingUp }
                        }
                    }
                    .padding(.vertical, 1)
                }
            }
            if !earners.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        Text("Earns / h").font(.caption).foregroundStyle(Theme.muted(scheme))
                        ForEach(EarnBand.allCases.filter { earners[$0] != nil }, id: \.self) { b in
                            let on = earning == b
                            FilterPill(text: "\(b.label): \(earners[b] ?? 0)", on: on, tint: Theme.ok(scheme)) { band = on ? nil : b }
                        }
                    }
                    .padding(.vertical, 1)
                }
            }
        }
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.bg(scheme))
    }
}

/// Fleet summary card — four state counters plus total bandwidth.
struct FleetSummaryCard: View {
    @Environment(\.colorScheme) private var scheme
    let agg: (total: Int, online: Int, stale: Int, offline: Int, warn: Int)
    let totalRx: Double
    let totalTx: Double
    /// Average official uptime of the relays scored in the last round.
    var uptimeDays: Double? = nil

    var body: some View {
        PanelCard {
            VStack(spacing: 10) {
                HStack(spacing: 8) {
                    stat("\(agg.online)", "Online", Theme.ok(scheme))
                    stat("\(agg.warn)", "Warning", Theme.warn(scheme))
                    stat("\(agg.stale)", "Stale", Theme.warn(scheme))
                    stat("\(agg.offline)", "Offline", Theme.err(scheme))
                }
                Divider().overlay(Theme.border(scheme))
                HStack {
                    Label(String(format: "%.1f Mbps", totalRx), systemImage: "arrow.down")
                        .foregroundStyle(Theme.rx(scheme))
                    Spacer()
                    Text("\(agg.total) servers")
                        .foregroundStyle(Theme.muted(scheme))
                    Spacer()
                    Label(String(format: "%.1f Mbps", totalTx), systemImage: "arrow.up")
                        .foregroundStyle(Theme.tx(scheme))
                }
                .font(.system(size: 12, weight: .medium).monospacedDigit())
                if let uptimeDays {
                    HStack {
                        Text("Average official uptime").foregroundStyle(Theme.muted(scheme))
                        Spacer()
                        Text(String(format: "%.1f days", uptimeDays)).foregroundStyle(Theme.text(scheme))
                    }
                    .font(.system(size: 12, weight: .medium).monospacedDigit())
                }
            }
        }
    }

    private func stat(_ value: String, _ label: String, _ color: Color) -> some View {
        VStack(spacing: 2) {
            Text(value).font(.system(size: 20, weight: .bold).monospacedDigit()).foregroundStyle(color)
            Text(label).font(.system(size: 10)).foregroundStyle(Theme.muted(scheme))
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
        .background(color.opacity(0.10))
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }
}

/// Says, on every screen that shows it, that the numbers are fabricated.
///
/// There is deliberately no way to suppress this: no launch argument, no build
/// setting, no hidden gesture. An earlier version hid it when the app was
/// launched with `-screenshot` so that App Store images would look tidy, which
/// meant the store showed invented relays with no indication that they were
/// invented. App Review flagged that under guideline 5.6 and they were right.
struct DemoBanner: View {
    @EnvironmentObject var fleet: FleetStore
    @Environment(\.colorScheme) private var scheme
    var showsTurnOff = false

    var body: some View {
        if fleet.demoMode {
            HStack(spacing: 8) {
                Image(systemName: "eye.fill")
                Text(DemoFleet.bannerText).font(.footnote.weight(.semibold))
                Spacer()
                if showsTurnOff {
                    Button("Turn off") { fleet.demoMode = false }
                        .font(.footnote.weight(.semibold))
                }
            }
            .padding(10)
            .background(Theme.warn(scheme).opacity(0.15))
            .foregroundStyle(Theme.warn(scheme))
            .clipShape(RoundedRectangle(cornerRadius: 12))
        }
    }
}
