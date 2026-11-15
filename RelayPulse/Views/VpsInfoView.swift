import SwiftUI

/// VPS Info, like desktop: one row per server (not per relay) — RAM, traffic
/// this billing month against its quota, and a month-end projection.
struct VpsInfoView: View {
    @EnvironmentObject var fleet: FleetStore
    @Environment(\.colorScheme) private var scheme
    @State private var sort = "quota"
    @State private var editing: Box?
    @State private var tick = 0

    struct Box: Identifiable {
        let key: String
        let servers: [Server]
        var id: String { key }
        var name: String { servers.first?.name ?? key }
    }

    private var boxes: [Box] {
        var by: [String: [Server]] = [:]
        for s in fleet.servers where !s.host.isEmpty {
            let ip = fleet.status(for: s).publicIp ?? ""
            by[ip.isEmpty ? VpsUsage.norm(s.host) : VpsUsage.norm(ip), default: []].append(s)
        }
        return by.map { k, v in
            Box(key: k, servers: v.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending })
        }
    }

    private func sorted(_ list: [(Box, VpsUsage.Report)]) -> [(Box, VpsUsage.Report)] {
        list.sorted { a, b in
            switch sort {
            case "ram":
                return ramPct(a.1) > ramPct(b.1)
            case "name":
                return a.0.name.localizedStandardCompare(b.0.name) == .orderedAscending
            default:
                let x = a.1.projectedPct ?? a.1.pct ?? -1, y = b.1.projectedPct ?? b.1.pct ?? -1
                return x != y ? x > y : a.1.counted > b.1.counted
            }
        }
    }

    private func ramPct(_ r: VpsUsage.Report) -> Double {
        guard let t = r.memTotalMB, t > 0, let u = r.memUsedMB else { return -1 }
        return u / t * 100
    }

    var body: some View {
        let rows = sorted(boxes.map { ($0, VpsUsage.shared.report($0.key)) })
        let ramUsed = rows.compactMap { $0.1.memUsedMB }.reduce(0, +)
        let ramTotal = rows.compactMap { $0.1.memTotalMB }.reduce(0, +)
        let traffic = rows.map { $0.1.counted }.reduce(0, +)
        List {
            Section {
                LabeledRow("Servers", value: "\(rows.count) (\(fleet.servers.count) relays)")
                LabeledRow("RAM used", value: ramTotal > 0 ? "\(Self.gb(ramUsed * 1_048_576)) of \(Self.gb(ramTotal * 1_048_576))" : "—")
                LabeledRow("Traffic this month", value: Self.bytes(traffic))
                Picker("Sort", selection: $sort) {
                    Text("Quota").tag("quota")
                    Text("RAM").tag("ram")
                    Text("Name").tag("name")
                }
                .pickerStyle(.segmented)
            } footer: {
                Text("Servers are found from your relay list; rows on the same machine count as one. Traffic is counted from this phone's polls (in + out by default), so it starts when the app first sees a server. Tap a server to set its quota and renewal day.")
            }
            Section {
                ForEach(rows, id: \.0.key) { box, r in
                    Button { editing = box } label: { row(box, r) }
                }
            }
        }
        .id(tick)
        .navigationTitle("VPS Info")
        .listStyle(.insetGrouped)
        .refreshable { await fleet.refreshNow(); tick += 1 }
        .sheet(item: $editing, onDismiss: { tick += 1 }) { box in
            QuotaSheet(box: box)
        }
    }

    private func row(_ box: Box, _ r: VpsUsage.Report) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(box.name).font(.headline).foregroundStyle(Theme.text(scheme))
                Spacer()
                Text("\(box.servers.count) relay\(box.servers.count == 1 ? "" : "s")")
                    .font(.caption).foregroundStyle(Theme.muted(scheme))
            }
            Text(box.key).font(.caption.monospaced()).foregroundStyle(Theme.muted(scheme))
            HStack {
                Text("RAM " + (r.memTotalMB.map { t in "\(Self.gb((r.memUsedMB ?? 0) * 1_048_576)) / \(Self.gb(t * 1_048_576))" } ?? "—"))
                    .foregroundStyle(ramPct(r) >= 90 ? Theme.err(scheme) : Theme.text(scheme))
                Spacer()
                Text(Self.bytes(r.counted)).foregroundStyle(Theme.text(scheme))
            }
            .font(.subheadline)
            if let q = r.quota {
                let pct = r.pct ?? 0
                ProgressView(value: min(1, pct / 100))
                    .tint(color(r.projectedPct ?? pct))
                Text(String(format: "%.1f%% of %@ TB%@", pct, Self.num(q.tb), q.outOnly ? " (out only)" : "")
                     + (r.projectedPct.map { String(format: " · month-end %.0f%%", $0) } ?? " · month-end after 24 h"))
                    .font(.caption).foregroundStyle(color(r.projectedPct ?? pct))
            } else {
                Text("No quota set" + (r.partial ? " · counted since \(r.since.map(Self.date) ?? "—")" : ""))
                    .font(.caption).foregroundStyle(Theme.muted(scheme))
            }
        }
        .padding(.vertical, 2)
    }

    private func color(_ pct: Double) -> Color {
        pct >= 100 ? Theme.err(scheme) : pct >= 80 ? Theme.warn(scheme) : Theme.ok(scheme)
    }

    static func bytes(_ b: Double) -> String {
        if b >= 1e12 { return String(format: "%.2f TB", b / 1e12) }
        if b >= 1e9 { return String(format: "%.1f GB", b / 1e9) }
        if b >= 1e6 { return String(format: "%.0f MB", b / 1e6) }
        return b > 0 ? String(format: "%.0f KB", b / 1e3) : "0"
    }
    static func gb(_ b: Double) -> String { String(format: "%.1f G", b / 1_073_741_824) }
    static func num(_ d: Double) -> String { d == d.rounded() ? String(Int(d)) : String(d) }
    static func date(_ d: Date) -> String { d.formatted(date: .abbreviated, time: .omitted) }
}

private struct QuotaSheet: View {
    let box: VpsInfoView.Box
    @Environment(\.dismiss) private var dismiss
    @State private var tb = ""
    @State private var outOnly = false
    @State private var resetDay = 1

    private var hosts: [String] { [box.key] + box.servers.map(\.host) }

    var body: some View {
        NavStack {
            Form {
                Section {
                    TextField("Quota in TB (0 = none)", text: $tb).keyboardType(.decimalPad)
                    Picker("Counts", selection: $outOnly) {
                        Text("In + out").tag(false)
                        Text("Out only").tag(true)
                    }
                    .pickerStyle(.segmented)
                    Stepper("Renews on day \(resetDay)", value: $resetDay, in: 1...28)
                } header: {
                    Text(box.name)
                } footer: {
                    Text("Providers bill differently: some count in + out and stop the server at the quota, some count out only. The month starts on the renewal day.")
                }
            }
            .navigationTitle("Quota")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        let v = Double(tb.replacingOccurrences(of: ",", with: ".")) ?? 0
                        VpsUsage.shared.setQuota(hosts, .init(tb: v, outOnly: outOnly, resetDay: resetDay))
                        dismiss()
                    }
                }
            }
            .onAppear {
                if let q = VpsUsage.shared.quota(box.key) {
                    tb = VpsInfoView.num(q.tb); outOnly = q.outOnly; resetDay = q.resetDay
                }
            }
        }
    }
}
