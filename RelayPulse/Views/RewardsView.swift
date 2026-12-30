import SwiftUI

/// The offer to read the public network data, shown wherever that data would be.
struct NetworkOffer: View {
    @EnvironmentObject var fleet: FleetStore
    @ObservedObject private var net = NetworkStore.shared
    @Environment(\.colorScheme) private var scheme
    var onHide: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if fleet.demoMode {
                Text("Running Anyone relays?").font(.footnote.weight(.semibold))
                Text("RelayPulse can also show their official uptime and rewards. See it here with sample numbers.")
                    .font(.caption).foregroundStyle(Theme.muted(scheme))
            } else {
                Text("Show your relays' official uptime and rewards?").font(.footnote.weight(.semibold))
                Text("Reads public data once an hour from the Anyone network, a price service and the Ethereum blockchain. To ask, the app sends your relays' fingerprints and the public wallet address they are listed under. It holds no wallet and cannot move anything. You can turn it off in Settings.")
                    .font(.caption).foregroundStyle(Theme.muted(scheme))
            }
            HStack {
                Button(fleet.demoMode ? "Show sample relays" : "Turn on") {
                    net.setEnabled(true)
                    Task { await net.refresh(fleet.servers, force: true) }
                }
                .buttonStyle(.borderedProminent)
                if let onHide { Button("Not now", action: onHide).buttonStyle(.bordered) }
            }
            .font(.footnote.weight(.semibold))
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.accent(scheme).opacity(0.10))
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }
}

/// Per hour, last day and 30 days, on the server list and on top of the page.
struct RewardSummary: View {
    @Environment(\.colorScheme) private var scheme
    let r: Rewards

    var body: some View {
        let day = r.history.lastDay(r.wallets)
        let perDay = day?.estimate ?? r.perHour * 24
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top) {
                cell("Per hour", r.perHour)
                Spacer()
                cell(day != nil ? "Last 24 h" : "Per day", perDay)
                Spacer()
                cell("30 days", perDay * 30)
            }
        }
    }

    private func cell(_ label: String, _ x: Double) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label).font(.caption2).foregroundStyle(Theme.muted(scheme))
            Text(RewardText.anyone(x)).font(.headline.monospacedDigit()).foregroundStyle(Theme.warn(scheme))
            Text(RewardText.usd(x, r.usd)).font(.caption2.monospacedDigit()).foregroundStyle(Theme.muted(scheme))
        }
    }
}

struct RewardsView: View {
    @EnvironmentObject var fleet: FleetStore
    @ObservedObject private var net = NetworkStore.shared
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        ScrollView {
            VStack(spacing: 10) {
                if fleet.demoMode { DemoBanner() }
                if !net.isOn {
                    NetworkOffer()
                } else if let r = net.rewards {
                    content(r)
                } else {
                    HStack(spacing: 10) {
                        if net.error == nil { ProgressView() }
                        Text(net.error ?? "Loading the latest reward round…").font(.footnote).foregroundStyle(Theme.muted(scheme))
                    }
                    .frame(maxWidth: .infinity).padding(.vertical, 40)
                }
            }
            .padding(12)
        }
        .background(Theme.bg(scheme))
        .navigationTitle("Rewards")
        .refreshable { await net.refresh(fleet.servers, force: true) }
        .task { await net.refresh(fleet.servers) }
    }

    @ViewBuilder
    private func content(_ r: Rewards) -> some View {
        let series = r.history.series(r.wallets, days: 7)
        let normal = RewardHistory.normal(series)
        if let e = net.error { Text(e).font(.caption).foregroundStyle(Theme.warn(scheme)) }
        card {
            Text("ANYONE rewards").font(.subheadline.weight(.semibold))
            RewardSummary(r: r)
            if r.relays > 0 {
                HStack {
                    pair("Per relay / hour", RewardText.num(r.perHour / Double(r.relays), 4))
                    Spacer()
                    pair("Average uptime", r.streakAverage.map { RewardText.num($0, 1) + " days" } ?? "—")
                }
            }
            muted("\(RewardText.num(r.share * 100, 2))% of the network · \(r.relays) relays scored · round \(r.round.slot), \(clock(r.round.ts))")
            if let c = r.claimable { muted("Waiting to be claimed: \(RewardText.anyone(c)) ANYONE \(RewardText.usd(c, r.usd))") }
        }
        if let why = RewardWhy(r.history.change(r.wallets), normal: normal, time: clock) {
            let c = why.trend > 0 ? Theme.ok(scheme) : why.trend < 0 ? Theme.err(scheme) : Theme.muted(scheme)
            VStack(alignment: .leading, spacing: 4) {
                Text((why.trend > 0 ? "▲ " : why.trend < 0 ? "▼ " : "= ") + why.head).font(.footnote.weight(.semibold)).foregroundStyle(c)
                if !why.reasons.isEmpty { Text(why.reasons.joined(separator: "; ") + ".").font(.footnote) }
                if !why.tail.isEmpty { muted(why.tail) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
            .background(c.opacity(0.10))
            .clipShape(RoundedRectangle(cornerRadius: 12))
        }
        if series.count >= 2 { card { RewardsChart(all: series, normal: normal) } }
        let day = Array(series.filter { $0.ts > (series.last?.ts ?? 0) - RewardHistory.day }.reversed())
        if day.count >= 2 {
            Fold("Round by round", "\(day.count) rounds in 24 h") {
                ForEach(Array(day.enumerated()), id: \.offset) { i, p in
                    let d = i + 1 < day.count ? p.perHour - day[i + 1].perHour : 0
                    HStack {
                        Text(clock(p.ts)).foregroundStyle(Theme.muted(scheme))
                        Spacer()
                        Text(abs(d) >= 0.005 ? "\(d > 0 ? "▲" : "▼") \(RewardText.anyone(abs(d)))" : "")
                            .foregroundStyle(d > 0 ? Theme.ok(scheme) : Theme.err(scheme))
                        Text("\(RewardText.anyone(p.perHour))/h").frame(width: 84, alignment: .trailing)
                    }
                    .font(.footnote.monospacedDigit())
                }
                muted("The rounds this phone saw while the app was open.")
            }
        }
        Group {
        LocationsFold(groups: LocationGroup.make(fleet.servers, r))
        if let s = r.staking, s.staked > 0 || (s.earned ?? 0) > 0 || (s.family?.others ?? 0) > 0 { staking(s, r.usd) }
        if let c = r.claims, !c.isEmpty { ClaimsFold(r: r, claims: c) }
        NavigationLink { ProfitView() } label: {
            HStack { Label("Profit / Cost", systemImage: "chart.pie"); Spacer(); Image(systemName: "chevron.right").font(.caption) }
                .padding(12)
                .background(Theme.panel(scheme))
                .clipShape(RoundedRectangle(cornerRadius: 12))
        }
        ClaimLinks()
        muted("Estimates from public network data. RelayPulse is not a wallet and gives no financial advice.")
        }
    }

    private func staking(_ s: Staking, _ usd: Double?) -> some View {
        Fold("Staking", "\(RewardText.num(s.staked, 0)) ANYONE · +\(RewardText.small(s.perHour))/h") {
            line("Per day", "\(RewardText.small(s.perHour * 24)) \(RewardText.usd(s.perHour * 24, usd))")
            line("Per month", "\(RewardText.small(s.perHour * 720)) \(RewardText.usd(s.perHour * 720, usd))")
            line("A year at this rate", "\(RewardText.num(s.apr * 100, 1))%")
            ForEach(Array(s.stakes.enumerated()), id: \.offset) { _, e in
                line(e.own ? "On your own relays" : "On \(e.family.prefix(8))…\(e.family.suffix(4))", RewardText.num(e.amount, 0))
            }
            if let f = s.family {
                line("By others on your relays (\(f.stakers))", RewardText.num(f.others, 0))
                line("Your share of that, estimated (\(Int(s.share * 100))%)", "+\(RewardText.small(s.commission * 24)) / day")
            }
            if let e = s.earned { line("Earned so far", RewardText.num(e, 2)) }
            if let u = s.unclaimed { line("Not yet claimed", RewardText.num(u, 2)) }
            muted("The network splits \(RewardText.num(s.poolPerHour, 0)) ANYONE an hour over \(RewardText.num(s.eligible / 1e6, 1)) M staked. A stake earns only in hours when at least \(Int(s.running * 100))% of that family's relays run.")
        }
    }

    private func card<C: View>(@ViewBuilder _ c: () -> C) -> some View {
        PanelCard { VStack(alignment: .leading, spacing: 8) { c() }.frame(maxWidth: .infinity, alignment: .leading) }
    }
    private func pair(_ a: String, _ b: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(a).font(.caption2).foregroundStyle(Theme.muted(scheme))
            Text(b).font(.subheadline.weight(.semibold).monospacedDigit())
        }
    }
    private func line(_ a: String, _ b: String) -> some View {
        HStack(alignment: .top) {
            Text(a).foregroundStyle(Theme.muted(scheme))
            Spacer()
            Text(b).fontWeight(.semibold).monospacedDigit().multilineTextAlignment(.trailing)
        }
        .font(.footnote)
    }
    private func muted(_ s: String) -> some View {
        Text(s).font(.caption).foregroundStyle(Theme.muted(scheme)).frame(maxWidth: .infinity, alignment: .leading)
    }
    private func clock(_ ts: Double) -> String { Date(timeIntervalSince1970: ts).formatted(date: .omitted, time: .shortened) }
}

/// A panel that opens with one tap.
struct Fold<C: View>: View {
    @Environment(\.colorScheme) private var scheme
    private let title: String, note: String
    private let content: C
    @State private var open = false

    init(_ title: String, _ note: String, @ViewBuilder _ content: () -> C) {
        self.title = title; self.note = note; self.content = content()
    }

    var body: some View {
        PanelCard {
            VStack(alignment: .leading, spacing: 8) {
                Button { withAnimation { open.toggle() } } label: {
                    HStack {
                        Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(Theme.text(scheme))
                        Spacer(minLength: 8)
                        Text(note).font(.caption.monospacedDigit()).foregroundStyle(Theme.muted(scheme)).lineLimit(1)
                        Image(systemName: open ? "chevron.up" : "chevron.down").font(.caption).foregroundStyle(Theme.muted(scheme))
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                if open { content }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private struct LocationsFold: View {
    @Environment(\.colorScheme) private var scheme
    let groups: [LocationGroup]

    var body: some View {
        let crowded = groups.filter { $0.mult < 0.8 }.reduce(0) { $0 + $1.names.count }
        if !groups.isEmpty {
            Fold("Locations", crowded > 0 ? "\(crowded) relays in crowded places" : "\(groups.count) groups") {
                Text("Relays the network counts in the same place share a group; a crowded one pays less.")
                    .font(.caption).foregroundStyle(Theme.muted(scheme))
                ForEach(groups) { g in
                    let c = g.mult < 0.8 ? Theme.err(scheme) : g.mult < 0.95 ? Theme.warn(scheme) : Theme.ok(scheme)
                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            Text("×\(RewardText.num(g.mult, 3))").fontWeight(.bold).foregroundStyle(c)
                            Text("group of \(g.size)").foregroundStyle(Theme.muted(scheme))
                            Spacer()
                            Text("yours \(g.names.count) · \(RewardText.anyone(g.sum / Double(g.names.count)))/h each")
                        }
                        ForEach(g.blocks, id: \.block) { b in
                            HStack {
                                Text(b.block).foregroundStyle(Theme.muted(scheme))
                                Spacer()
                                Text("\(b.count) · \(RewardText.anyone(b.average))/h").foregroundStyle(Theme.muted(scheme))
                            }
                            .font(.caption)
                        }
                    }
                    .font(.footnote.monospacedDigit())
                    .padding(8)
                    .background(c.opacity(0.08))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                }
            }
        }
    }
}

private struct ClaimsFold: View {
    @Environment(\.colorScheme) private var scheme
    let r: Rewards
    let claims: [Claim]
    @State private var picked: Int?

    private static let relay = Theme.hex(0x2EC49F), stake = Theme.hex(0xC084FC)

    var body: some View {
        let total = claims.reduce(0) { $0 + $1.total }
        let waiting = r.claimable.map { $0 + (r.staking?.unclaimed ?? 0) }
        let days = (Date().timeIntervalSince1970 - claims[0].ts) / 86_400
        let i = picked.flatMap { claims.indices.contains($0) ? $0 : nil } ?? claims.count - 1
        return Fold("Claim history", "\(RewardText.num(total, 0)) ANYONE in \(claims.count)") {
            chart(i)
            Text("\(date(claims[i].ts)): \(RewardText.num(claims[i].total, 1)) · relays \(RewardText.num(claims[i].relay, 1)) · staking \(RewardText.num(claims[i].staking, 2))")
                .font(.footnote.weight(.semibold).monospacedDigit())
            if let waiting {
                Text("Waiting now: \(RewardText.num(waiting, 1)) · earned in all: \(RewardText.num(total + waiting, 1)) ANYONE").font(.footnote)
                // The first claim paid for the time before it, so it is left out.
                if days >= 1 {
                    let perDay = (total - claims[0].total + waiting) / days
                    Text("Average per day since the first claim: \(RewardText.num(perDay, 1)) ANYONE \(RewardText.usd(perDay, r.usd))").font(.footnote)
                }
            }
            Divider()
            ForEach(claims.reversed()) { c in
                HStack {
                    Text(date(c.ts)).foregroundStyle(Theme.muted(scheme))
                    Spacer()
                    Text(RewardText.num(c.total, 1)).fontWeight(.semibold)
                }
                .font(.footnote.monospacedDigit())
            }
            Text("Read from the public claim records on Ethereum.").font(.caption).foregroundStyle(Theme.muted(scheme))
        }
    }

    private func chart(_ sel: Int) -> some View {
        let top = max(claims.map { $0.relay + $0.staking }.max() ?? 1, 0.0001)
        return HStack(alignment: .bottom, spacing: claims.count > 40 ? 1 : 3) {
            ForEach(Array(claims.enumerated()), id: \.offset) { i, c in
                VStack(spacing: 0) {
                    Spacer(minLength: 0)
                    Rectangle().fill(Self.stake).frame(height: 110 * c.staking / top)
                    Rectangle().fill(Self.relay).frame(height: 110 * c.relay / top)
                }
                .opacity(i == sel ? 1 : 0.55)
                .frame(maxWidth: .infinity)
                .contentShape(Rectangle())
                .onTapGesture { picked = i }
            }
        }
        .frame(height: 112)
        .accessibilityLabel("Chart of \(claims.count) claims")
    }

    private func date(_ ts: Double) -> String { Date(timeIntervalSince1970: ts).formatted(date: .abbreviated, time: .omitted) }
}

/// Claiming, locking and staking happen on Anyone's own dashboard, with the
/// operator's own wallet app. RelayPulse only opens it.
struct ClaimLinks: View {
    @Environment(\.openURL) private var openURL
    @Environment(\.colorScheme) private var scheme
    @AppStorage("walletApp") private var wallet = "metamask"

    static func url(_ wallet: String) -> URL {
        switch wallet {
        case "metamask": return URL(string: "https://metamask.app.link/dapp/dashboard.anyone.io")!
        case "trust": return URL(string: "https://link.trustwallet.com/open_url?coin_id=60&url=https%3A%2F%2Fdashboard.anyone.io%2F")!
        default: return URL(string: "https://dashboard.anyone.io/")!
        }
    }

    var body: some View {
        PanelCard {
            VStack(alignment: .leading, spacing: 8) {
                Text("Claim or lock").font(.subheadline.weight(.semibold))
                Picker("Open with", selection: $wallet) {
                    Text("MetaMask").tag("metamask")
                    Text("Trust").tag("trust")
                    Text("Browser").tag("browser")
                }
                .pickerStyle(.segmented)
                Button { openURL(Self.url(wallet)) } label: {
                    Label("Open the Anyone Dashboard", systemImage: "arrow.up.right.square").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                Text("Opens Anyone's own site, outside this app; you approve everything there with your own wallet. Another wallet, such as Rabby: choose Browser, then Connect wallet › WalletConnect.")
                    .font(.caption).foregroundStyle(Theme.muted(scheme))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// ANYONE per hour, round by round. Green within 1% of the normal level, amber
/// above, red below; the network's total score has its own strip underneath.
struct RewardsChart: View {
    @Environment(\.colorScheme) private var scheme
    let all: [RewardHistory.Point]
    let normal: Double
    @State private var days = 1.0

    private static let purple = Theme.hex(0xC084FC)

    var body: some View {
        let end = all.last?.ts ?? 0, start = end - days * RewardHistory.day
        let pts = all.filter { $0.ts > start }
        let last = all.last?.perHour ?? 0
        let q = normal > 0 ? (last / normal - 1) * 100 : 0
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Per hour, round by round").font(.subheadline.weight(.semibold))
                Spacer()
                FilterPill(text: "24 h", on: days == 1) { days = 1 }
                FilterPill(text: "7 d", on: days == 7) { days = 7 }
            }
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(RewardText.anyone(last)).font(.title3.weight(.bold).monospacedDigit())
                Text(abs(q) < 0.05 ? "at normal" : "\(RewardText.num(abs(q), 2))% \(q > 0 ? "above" : "below") normal")
                    .font(.caption.weight(.semibold)).foregroundStyle(color(last))
            }
            Canvas { ctx, size in draw(ctx, size, pts, start, end) }
                .frame(height: pts.contains { $0.net > 0 } ? 180 : 132)
                .accessibilityLabel("Chart of \(pts.count) rounds")
            HStack(spacing: 10) {
                key(Theme.ok(scheme), "within 1%"); key(Theme.warn(scheme), "above"); key(Theme.err(scheme), "below"); key(Self.purple, "network score")
            }
        }
    }

    private func key(_ c: Color, _ s: String) -> some View {
        HStack(spacing: 4) {
            RoundedRectangle(cornerRadius: 2).fill(c).frame(width: 8, height: 8)
            Text(s).font(.caption2).foregroundStyle(Theme.muted(scheme))
        }
    }

    private func color(_ v: Double) -> Color {
        normal > 0 && v >= normal * 1.01 ? Theme.warn(scheme) : normal > 0 && v <= normal * 0.99 ? Theme.err(scheme) : Theme.ok(scheme)
    }

    private func draw(_ ctx: GraphicsContext, _ size: CGSize, _ pts: [RewardHistory.Point], _ start: Double, _ end: Double) {
        let net = pts.filter { $0.net > 0 }
        let strip: CGFloat = net.count >= 3 ? 40 : 0
        let left: CGFloat = 38, bottom = size.height - 16 - (strip > 0 ? strip + 8 : 0), top: CGFloat = 8
        let width = size.width - left - 2
        guard width > 20, bottom > top + 20, end > start else { return }
        // Zoomed in, because rounds differ by about 1%.
        let vals = pts.map(\.perHour) + (normal > 0 ? [normal] : [])
        var lo = vals.min() ?? 0, hi = vals.max() ?? 1
        let pad = max(hi - lo, hi * 0.02, 0.0001) * 0.25
        lo = max(0, lo - pad); hi += pad
        func y(_ v: Double) -> CGFloat { bottom - CGFloat((v - lo) / (hi - lo)) * (bottom - top) }
        let bar = min(max(width * CGFloat(3600 / (end - start)) * 0.72, 1.5), 18)
        func x(_ t: Double) -> CGFloat { left + bar / 2 + CGFloat((t - start) / (end - start)) * (width - bar) }
        func label(_ s: String, _ p: CGPoint, _ anchor: UnitPoint, _ c: Color) {
            ctx.draw(Text(s).font(.system(size: 9).monospacedDigit()).foregroundColor(c), at: p, anchor: anchor)
        }
        let digits = hi - lo < 0.05 ? 3 : hi < 100 ? 2 : 0
        for v in [lo, hi] {
            var l = Path(); l.move(to: CGPoint(x: left, y: y(v))); l.addLine(to: CGPoint(x: left + width, y: y(v)))
            ctx.stroke(l, with: .color(Theme.border(scheme)), lineWidth: 1)
            label(RewardText.num(v, digits), CGPoint(x: left - 4, y: y(v)), .trailing, Theme.muted(scheme))
        }
        for (i, p) in pts.enumerated() {
            let r = CGRect(x: x(p.ts) - bar / 2, y: y(p.perHour), width: bar, height: max(1, bottom - y(p.perHour)))
            ctx.fill(Path(roundedRect: r, cornerRadius: 1.5), with: .color(color(p.perHour).opacity(0.85)))
            if i == pts.count - 1 && bar >= 3 {
                ctx.stroke(Path(roundedRect: r.insetBy(dx: -2, dy: -2), cornerRadius: 3), with: .color(Theme.accent(scheme)), lineWidth: 1.5)
            }
        }
        if normal > 0 {
            var l = Path(); l.move(to: CGPoint(x: left, y: y(normal))); l.addLine(to: CGPoint(x: left + width, y: y(normal)))
            ctx.stroke(l, with: .color(Theme.text(scheme).opacity(0.55)), style: StrokeStyle(lineWidth: 1, dash: [6, 5]))
            label(RewardText.num(normal, digits), CGPoint(x: left - 4, y: y(normal)), .trailing, Theme.text(scheme))
        }
        if strip > 0 {
            let box = CGRect(x: left, y: bottom + 8, width: width, height: strip)
            ctx.fill(Path(roundedRect: box, cornerRadius: 4), with: .color(Theme.panel3(scheme)))
            let nlo = net.map(\.net).min()!, nhi = net.map(\.net).max()!, span = max(nhi - nlo, nhi * 0.002)
            var line = Path()
            for (i, p) in net.enumerated() {
                let at = CGPoint(x: x(p.ts), y: box.maxY - 5 - CGFloat((p.net - nlo) / span) * (strip - 10))
                // The line breaks where rounds are missing.
                if i == 0 || p.ts - net[i - 1].ts > 5400 { line.move(to: at) } else { line.addLine(to: at) }
            }
            ctx.stroke(line, with: .color(Self.purple), lineWidth: 1.6)
            label("\(RewardText.num(nhi / 1e6, 1))M", CGPoint(x: left - 4, y: box.minY + 6), .trailing, Self.purple)
        }
        for i in 0...3 {
            let t = start + (end - start) * Double(i) / 3
            let d = Date(timeIntervalSince1970: t)
            let s = days == 1 ? d.formatted(date: .omitted, time: .shortened) : d.formatted(.dateTime.day().month(.abbreviated))
            label(s, CGPoint(x: left + width * CGFloat(i) / 3, y: size.height - 2), i == 0 ? .bottomLeading : i == 3 ? .bottomTrailing : .bottom, Theme.muted(scheme))
        }
    }
}
