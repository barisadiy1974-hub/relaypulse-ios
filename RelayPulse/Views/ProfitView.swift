import SwiftUI

/// What the servers cost against what the relays earned, over a chosen number
/// of days. Income changes every hour, so everything here is an estimate.
struct ProfitView: View {
    @EnvironmentObject var fleet: FleetStore
    @ObservedObject private var net = NetworkStore.shared
    @ObservedObject private var store = PaymentStore.shared
    @Environment(\.colorScheme) private var scheme
    @AppStorage("profitDays") private var days = 7.0

    private struct Slice: Identifiable { var id: String; var value: Double; var color: Color; var note: String }
    private static let costColors = [0xEFB048, 0xD96443, 0xE8845A, 0xF2C86B, 0xC96A8A, 0xB4874A].map { Theme.hex(UInt32($0)) }

    /// The currency most prices are in; the rest is converted with the same
    /// price list the ANYONE amounts use.
    private func mainCurrency(_ list: [ServerPayment]) -> String {
        Dictionary(grouping: list, by: \.currency).max { ($0.value.count, $1.key) < ($1.value.count, $0.key) }?.key ?? "usd"
    }

    var body: some View {
        let list = (fleet.demoMode ? DemoFleet.payments : store.items).filter { $0.price > 0 }
        let cur = mainCurrency(list)
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                if fleet.demoMode { DemoBanner() }
                if !net.isOn { NetworkOffer() }
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(RewardHistory.windows, id: \.self) { d in
                            FilterPill(text: "\(RewardText.window(d)) days", on: days == d) { days = d }
                        }
                    }
                    .padding(.vertical, 1)
                }
                if let r = net.rewards, let price = r.prices[cur] {
                    result(r, price, cur, list)
                } else if net.isOn {
                    Text(net.error ?? "Waiting for the reward round and the price…").font(.footnote).foregroundStyle(Theme.muted(scheme))
                }
                NavigationLink { PaymentsView() } label: {
                    HStack { Label("Server prices", systemImage: "creditcard"); Spacer(); Image(systemName: "chevron.right").font(.caption) }
                        .padding(12)
                        .background(Theme.panel(scheme))
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                }
            }
            .padding(12)
        }
        .background(Theme.bg(scheme))
        .navigationTitle("Profit / Cost")
        .task { await net.refresh(fleet.servers) }
    }

    @ViewBuilder
    private func result(_ r: Rewards, _ price: Double, _ cur: String, _ list: [ServerPayment]) -> some View {
        let now = Date()
        let month = Double(PaymentRules.calendar.range(of: .day, in: .month, for: now)?.count ?? 30)
        let avg = r.history.average(r.wallets, days: days, now: now.timeIntervalSince1970)
        let relayA = (avg?.perHour ?? r.perHour) * 24 * days
        let stakeA = (r.staking?.perHour ?? 0) * 24 * days
        let commA = (r.staking?.commission ?? 0) * 24 * days
        // ANYONE in two currencies gives the rate between them.
        let usable = list.filter { $0.currency == cur || r.prices[$0.currency] != nil }
        let providers = Dictionary(grouping: usable) { $0.provider.isEmpty ? "Other" : $0.provider }.map { name, rows in
            (name: name, count: rows.count, cost: rows.reduce(0) { $0 + $1.price / (r.prices[$1.currency] ?? price) * price } * days / month)
        }.sorted { $0.cost != $1.cost ? $0.cost > $1.cost : $0.name < $1.name }
        let costs = providers.enumerated().map { i, p in
            Slice(id: "c-" + p.name, value: p.cost, color: Self.costColors[i % Self.costColors.count], note: "\(p.name) (\(p.count))")
        }
        let income = [Slice(id: "relay", value: relayA * price, color: Theme.hex(0x2EC49F), note: "Relay rewards"),
                      Slice(id: "stake", value: stakeA * price, color: Theme.hex(0xC084FC), note: "Staking"),
                      Slice(id: "comm", value: commA * price, color: Theme.hex(0x5B9CFF), note: "Operator share (est.)")].filter { $0.value > 0 }
        let cost = costs.reduce(0) { $0 + $1.value }, inc = income.reduce(0) { $0 + $1.value }, left = inc - cost
        let good = left >= 0 ? Theme.ok(scheme) : Theme.err(scheme)

        PanelCard {
            VStack(spacing: 10) {
                ZStack {
                    Donut(parts: (costs + income).map { ($0.value, $0.color) })
                    VStack(spacing: 2) {
                        Text("Net / \(RewardText.window(days)) days").font(.caption).foregroundStyle(Theme.muted(scheme))
                        Text((left >= 0 ? "+" : "−") + PaymentRules.money(abs(left), cur)).font(.title3.weight(.bold).monospacedDigit()).foregroundStyle(good)
                        Text("≈ \(left >= 0 ? "+" : "−")\(PaymentRules.money(abs(left) * month / days, cur)) a month").font(.caption2).foregroundStyle(Theme.muted(scheme))
                    }
                }
                .frame(height: 220)
                head("Costs", cost, cur)
                ForEach(costs) { row($0, cur) }
                head("Income", inc, cur)
                ForEach(income) { row($0, cur) }
                if cost > 0, relayA + stakeA + commA > 0 {
                    Divider()
                    HStack {
                        Text("Break-even price").foregroundStyle(Theme.muted(scheme))
                        Spacer()
                        Text("\(RewardText.num(cost / (relayA + stakeA + commA), 4)) \(cur.uppercased()) · now \(RewardText.num(price, 4))")
                    }
                    .font(.footnote.monospacedDigit())
                }
            }
        }
        if let avg, !avg.complete {
            note("Only \(RewardText.num(avg.hours / 24, 1)) of \(RewardText.window(days)) days of rounds seen yet: the phone records rounds while the app runs. Their average is used for the whole period.")
        } else if avg == nil {
            note("No rounds recorded for this period yet: the latest round is used.")
        }
        if usable.count < list.count { note("\(list.count - usable.count) prices are in a currency that could not be converted and are left out.") }
        if list.isEmpty { note("No server prices yet. Set them under Server prices.") }
        note("An estimate from public network data and the prices entered here; not financial advice.")
    }

    private func head(_ s: String, _ v: Double, _ cur: String) -> some View {
        HStack { Text(s); Spacer(); Text(PaymentRules.money(v, cur)).monospacedDigit() }.font(.subheadline.weight(.semibold))
    }
    private func row(_ s: Slice, _ cur: String) -> some View {
        HStack(spacing: 8) {
            Circle().fill(s.color).frame(width: 9, height: 9)
            Text(s.note).lineLimit(1)
            Spacer()
            Text(PaymentRules.money(s.value, cur)).monospacedDigit()
        }
        .font(.footnote)
    }
    private func note(_ s: String) -> some View { Text(s).font(.caption).foregroundStyle(Theme.muted(scheme)) }
}

private struct Donut: View {
    let parts: [(Double, Color)]

    var body: some View {
        Canvas { ctx, size in
            let total = parts.reduce(0) { $0 + $1.0 }
            guard total > 0 else { return }
            let c = CGPoint(x: size.width / 2, y: size.height / 2), r = min(size.width, size.height) / 2 - 14
            var a = -90.0
            for (v, color) in parts {
                let sweep = v / total * 360
                var p = Path()
                p.addArc(center: c, radius: r, startAngle: .degrees(a), endAngle: .degrees(a + max(sweep - min(1.2, sweep / 3), 0.1)), clockwise: false)
                ctx.stroke(p, with: .color(color), lineWidth: 24)
                a += sweep
            }
        }
        .accessibilityHidden(true)
    }
}
