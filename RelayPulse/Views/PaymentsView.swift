import SwiftUI

/// Server payments: what each machine costs and when it is due. A list to look
/// at, not a till — nothing is paid from the app.
struct PaymentsView: View {
    @EnvironmentObject var fleet: FleetStore
    @ObservedObject private var store = PaymentStore.shared
    @Environment(\.colorScheme) private var scheme
    @State private var editing: ServerPayment?
    @State private var paying: ServerPayment?

    /// A renewal is offered as "Paid" from two weeks before it is due.
    private static let payWindow = 14

    private var saved: [ServerPayment] { fleet.demoMode ? DemoFleet.payments : store.items }

    /// Machines in the server list that have no entry yet, one per public IP.
    private var unlisted: [ServerPayment] {
        let known = Set(saved.flatMap(\.hosts))
        var order: [String] = []
        var by: [String: [Server]] = [:]
        for s in fleet.servers where !s.host.isEmpty {
            let host = PaymentRules.host(s.host)
            let ip = PaymentRules.host(fleet.status(for: s).publicIp ?? "")
            if known.contains(host) || known.contains(ip) { continue }
            let key = ip.isEmpty ? host : ip
            if by[key] == nil { order.append(key) }
            by[key, default: []].append(s)
        }
        return order.compactMap { key in
            guard let rows = by[key], let first = rows.first else { return nil }
            return ServerPayment(id: "new:" + key, name: first.name,
                                 hosts: Array(Set([key] + rows.map { PaymentRules.host($0.host) })).sorted(),
                                 provider: rows.first { !$0.note.isEmpty }?.note ?? "")
        }
    }

    private func sorted(_ l: [ServerPayment]) -> [ServerPayment] {
        l.sorted { a, b in
            if (a.due ?? "9999") != (b.due ?? "9999") { return (a.due ?? "9999") < (b.due ?? "9999") }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
    }

    private func sums(_ l: [ServerPayment]) -> String {
        let t = PaymentRules.totals(l)
        return t.isEmpty ? "—" : t.map { PaymentRules.money($0.sum, $0.currency) }.joined(separator: " + ")
    }

    var body: some View {
        let list = sorted(saved)
        let open = unlisted
        let soon = list.filter { (PaymentRules.daysTo($0.due) ?? 999) <= 30 }
        let providers = Dictionary(grouping: list.filter { $0.price > 0 }) { $0.provider.isEmpty ? "No provider" : $0.provider }
            .sorted { ($0.value.count, $1.key) > ($1.value.count, $0.key) }
        List {
            if fleet.demoMode { Section { DemoBanner() } }
            Section {
                LabeledRow("Per month", value: sums(list))
                LabeledRow("Due in the next 30 days", value: sums(soon))
                if let next = list.first(where: { $0.due != nil }), let d = PaymentRules.daysTo(next.due) {
                    LabeledRow("Next", value: "\(next.name), \(PaymentRules.when(d))")
                }
            } footer: {
                Text("Prices come along with a fleet file from the desktop app. Tap a server to change its price or date. This page is a reminder: paying happens at your provider.")
            }
            if providers.count > 1 {
                Section("By provider") {
                    ForEach(providers, id: \.key) { name, rows in
                        LabeledRow("\(name) (\(rows.count))", value: sums(rows))
                    }
                }
            }
            if !list.isEmpty {
                Section("Servers") { ForEach(list) { row($0) } }
            }
            if !open.isEmpty {
                Section("No price yet") { ForEach(open) { row($0) } }
            }
            if list.isEmpty && open.isEmpty {
                Section { Text("Add a server first; its price can be set here afterwards.").foregroundStyle(Theme.muted(scheme)) }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Payments")
        .sheet(item: $editing) { PaymentSheet(payment: $0, isNew: $0.id.hasPrefix("new:")) }
        .alert("Mark as paid?", isPresented: Binding(get: { paying != nil }, set: { if !$0 { paying = nil } })) {
            Button("Paid") { if let p = paying { store.markPaid(p.id) }; paying = nil }
            Button("Cancel", role: .cancel) { paying = nil }
        } message: {
            if let p = paying, let due = p.due, let next = PaymentRules.nextMonth(due, day: p.day) {
                Text("\(p.name): the next date becomes \(Self.nice(next)). This only updates the reminder; it does not pay your provider.")
            }
        }
    }

    private func row(_ p: ServerPayment) -> some View {
        let days = PaymentRules.daysTo(p.due)
        let relays = fleet.servers.filter {
            p.hosts.contains(PaymentRules.host($0.host)) || p.hosts.contains(PaymentRules.host(fleet.status(for: $0).publicIp ?? ""))
        }.count
        return HStack(spacing: 10) {
            Button { if !fleet.demoMode { editing = p } } label: {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(p.name).font(.subheadline.weight(.semibold)).foregroundStyle(Theme.text(scheme))
                        Text([p.provider, relays > 1 ? "\(relays) relays" : ""].filter { !$0.isEmpty }.joined(separator: " · "))
                            .font(.caption).foregroundStyle(Theme.muted(scheme))
                    }
                    Spacer()
                    VStack(alignment: .trailing, spacing: 2) {
                        Text(p.price > 0 ? PaymentRules.money(p.price, p.currency) : "Set price")
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(p.price > 0 ? Theme.text(scheme) : Theme.accent(scheme))
                        if let due = p.due, let days {
                            Text("\(Self.nice(due)) · \(PaymentRules.when(days))")
                                .font(.caption.weight(days <= 7 ? .semibold : .regular))
                                .foregroundStyle(days <= 2 ? Theme.err(scheme) : days <= 7 ? Theme.warn(scheme) : Theme.muted(scheme))
                        } else if p.price > 0 {
                            Text("no date").font(.caption).foregroundStyle(Theme.muted(scheme))
                        }
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            if !fleet.demoMode, let days, days <= Self.payWindow {
                Button("Paid") { paying = p }
                    .font(.footnote.weight(.semibold))
                    .buttonStyle(.bordered)
            }
        }
    }

    static func nice(_ day: String) -> String {
        PaymentRules.date(day)?.formatted(date: .abbreviated, time: .omitted) ?? day
    }
}

private struct PaymentSheet: View {
    let payment: ServerPayment
    let isNew: Bool
    @Environment(\.dismiss) private var dismiss
    @State private var price = ""
    @State private var currency = "usd"
    @State private var provider = ""
    @State private var hasDate = false
    @State private var date = Date()

    /// The currencies offered; one that came with an import is added.
    private var currencies: [String] {
        let base = ["usd", "eur", "gbp", "nok", "sek", "dkk", "chf", "try"]
        return base.contains(payment.currency) ? base : base + [payment.currency]
    }

    var body: some View {
        NavStack {
            Form {
                Section {
                    HStack {
                        TextField("Price per month", text: $price).keyboardType(.decimalPad)
                        Picker("Currency", selection: $currency) {
                            ForEach(currencies, id: \.self) { Text($0.uppercased()).tag($0) }
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                    }
                    TextField("Provider", text: $provider)
                } header: {
                    Text(payment.name)
                }
                Section {
                    if hasDate {
                        DatePicker("Next payment", selection: $date, displayedComponents: .date)
                        Button("Remove the date", role: .destructive) { hasDate = false }
                    } else {
                        Button("Set the next payment date") { hasDate = true }
                    }
                } footer: {
                    Text("After you mark it as paid, the date moves to the same day next month.")
                }
                if !isNew {
                    Section {
                        Button("Forget this server's price", role: .destructive) {
                            PaymentStore.shared.remove(payment.id)
                            dismiss()
                        }
                    }
                }
            }
            .navigationTitle("Payment")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("Save") { save() } }
            }
            .onAppear {
                price = payment.price > 0 ? VpsInfoView.num(payment.price) : ""
                currency = payment.currency
                provider = payment.provider
                if let d = payment.due.flatMap(PaymentRules.date) { date = d; hasDate = true }
            }
        }
    }

    private func save() {
        let due = hasDate ? PaymentRules.day(date) : nil
        PaymentStore.shared.put(ServerPayment(
            id: isNew ? UUID().uuidString : payment.id, name: payment.name, hosts: payment.hosts,
            price: Double(price.replacingOccurrences(of: ",", with: ".")) ?? 0, currency: currency, provider: provider,
            // An untouched date keeps its own day (the 31st stays the 31st after February).
            due: due, day: due != nil && due == payment.due ? payment.day : nil))
        dismiss()
    }
}
