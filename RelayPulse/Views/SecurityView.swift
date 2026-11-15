import SwiftUI

/// SSH hardening, like desktop Settings › Security and the Android Security
/// screen: scan every machine once, then pick the servers and the steps.
struct SecurityView: View {
    @EnvironmentObject var fleet: FleetStore
    @Environment(\.colorScheme) private var scheme
    @StateObject private var model = SecurityModel()
    @State private var picked = Set<String>()
    @State private var fail2ban = true
    @State private var limits = true
    @State private var passwordOff = false
    @State private var confirm = false

    private var steps: [String] {
        [fail2ban ? "install fail2ban" : nil, limits ? "tighten SSH limits" : nil,
         passwordOff ? "turn off SSH password login" : nil].compactMap { $0 }
    }

    private var confirmText: String {
        let s = steps.joined(separator: ", ")
        var t = s.prefix(1).uppercased() + String(s.dropFirst()) + "."
        if passwordOff { t += "\n\nPassword login stays on where this phone logs in with a password." }
        return t + "\n\nRelay ports are not touched."
    }

    private func pick(_ which: String) {
        picked = Set(model.rows.filter { $0.probe != nil && (which == "all" || (which == "risky" && $0.probe!.risky)) }.map(\.server.name))
    }

    var body: some View {
        let sorted = model.rows.sorted { a, b in
            func rank(_ r: SecurityModel.Row) -> Int { r.probe == nil ? 0 : (r.probe!.risky ? 1 : 2) }
            return rank(a) != rank(b) ? rank(a) < rank(b) : a.server.name.localizedStandardCompare(b.server.name) == .orderedAscending
        }
        List {
            Section {
                Button(model.busy ? "Working…" : "Scan all servers") { model.scan(fleet.servers) }
                    .disabled(model.busy || fleet.demoMode)
                if model.busy { Button("Stop", role: .destructive) { model.cancel() } }
                if !model.status.isEmpty { Text(model.status).font(.callout) }
            } footer: {
                Text("Checks each server once: fail2ban, banned IPs, SSH password login, MaxStartups and port. Then pick servers and steps. Only SSH is touched, never the relay ports.")
            }

            if model.rows.contains(where: { $0.probe != nil }) {
                Section {
                    check("Install fail2ban", $fail2ban)
                    check("SSH limits (MaxStartups, LoginGraceTime)", $limits)
                    check("Turn off SSH password login", $passwordOff)
                } header: {
                    Text("Steps")
                } footer: {
                    Text("Password login is switched off only on servers this phone reaches with a key. Make sure the key works first.")
                }
                Section {
                    HStack {
                        Button("Risky") { pick("risky") }.buttonStyle(.borderless)
                        Spacer()
                        Button("All") { pick("all") }.buttonStyle(.borderless)
                        Spacer()
                        Button("None") { pick("none") }.buttonStyle(.borderless)
                        Spacer()
                        Text("\(picked.count) selected").font(.caption).foregroundStyle(Theme.muted(scheme))
                    }
                    Button("Harden \(picked.count) selected") { confirm = true }
                        .disabled(model.busy || picked.isEmpty || steps.isEmpty)
                }
            }

            if !sorted.isEmpty {
                Section("Servers") {
                    ForEach(sorted) { row in
                        Button {
                            guard row.probe != nil, !model.busy else { return }
                            if picked.contains(row.server.name) { picked.remove(row.server.name) } else { picked.insert(row.server.name) }
                        } label: { rowView(row) }
                    }
                }
            }
        }
        .navigationTitle("Security")
        .listStyle(.insetGrouped)
        .onChange(of: model.rows.map(\.server.name)) { _ in
            let ok = Set(model.rows.filter { $0.probe != nil }.map(\.server.name))
            picked = picked.intersection(ok)
            if picked.isEmpty { pick("risky") }
        }
        .alert("Harden \(picked.count) server\(picked.count == 1 ? "" : "s")?", isPresented: $confirm) {
            Button("Harden") { model.harden(picked, fail2ban: fail2ban, limits: limits, passwordOff: passwordOff) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(confirmText)
        }
        .onDisappear { model.cancel() }
    }

    private func check(_ label: String, _ on: Binding<Bool>) -> some View {
        Button { on.wrappedValue.toggle() } label: {
            Label(label, systemImage: on.wrappedValue ? "checkmark.square.fill" : "square")
        }
    }

    private func rowView(_ row: SecurityModel.Row) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: picked.contains(row.server.name) ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(row.probe == nil ? Theme.muted(scheme) : Theme.accent(scheme))
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text(row.server.name).foregroundStyle(Theme.text(scheme))
                    Spacer()
                    if let p = row.probe {
                        Text(p.risky ? "Risky" : "OK").font(.caption.weight(.semibold))
                            .foregroundStyle(p.risky ? Theme.warn(scheme) : Theme.ok(scheme))
                    } else {
                        Text("Unreachable").font(.caption.weight(.semibold)).foregroundStyle(Theme.err(scheme))
                    }
                }
                Text(row.server.host + (row.server.sshPort != 22 ? ":\(row.server.sshPort)" : ""))
                    .font(.caption).foregroundStyle(Theme.muted(scheme))
                if let p = row.probe {
                    Text("fail2ban \(p.fail2ban) · banned \(p.banned) · password \(p.password) · MaxStartups \(p.maxStartups) · port \(p.port)")
                        .font(.caption2).foregroundStyle(Theme.muted(scheme))
                } else {
                    Text(row.error).font(.caption2).foregroundStyle(Theme.err(scheme))
                }
                if !row.result.isEmpty {
                    Text(row.result).font(.caption)
                        .foregroundStyle(row.result.hasPrefix("Failed") ? Theme.err(scheme) : Theme.ok(scheme))
                }
            }
        }
    }
}
