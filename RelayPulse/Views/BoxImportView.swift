import SwiftUI

/// Paste the servers' IP addresses; every relay on them is found over SSH with
/// the phone's key. Same screen as Android "Add boxes".
struct BoxImportView: View {
    @EnvironmentObject var fleet: FleetStore
    @Environment(\.colorScheme) private var scheme
    @StateObject private var model = BoxImportModel()
    @State private var list = ""
    @State private var user = "root"
    @State private var port = "22"
    @State private var installAgent = true
    @State private var picked: [String: Bool] = [:]

    private func key(_ b: BoxImportModel.ScannedBox, _ r: BoxImport.ScannedRelay) -> String { "\(b.host)|\(r.instance)" }

    private var selected: [(BoxImportModel.ScannedBox, [BoxImport.ScannedRelay])] {
        model.boxes.compactMap { b in
            let rs = b.relays.filter { $0.existing.isEmpty && picked[key(b, $0)] == true }
            return rs.isEmpty ? nil : (b, rs)
        }
    }

    var body: some View {
        let count = selected.map { $0.1.count }.reduce(0, +)
        Form {
            Section {
                TextEditor(text: $list)
                    .font(.system(.footnote, design: .monospaced))
                    .frame(minHeight: 110)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .keyboardType(.URL)
                HStack {
                    TextField("User", text: $user)
                        .autocorrectionDisabled().textInputAutocapitalization(.never)
                    TextField("SSH port", text: $port).keyboardType(.numberPad).frame(width: 90)
                }
            } header: {
                Text("IP addresses, one per line")
            } footer: {
                Text("RelayPulse logs in once to each server with this phone's SSH key, reads which relays run there and changes nothing. You pick what to add. The public key must already be on the servers; passwords are not used here.")
            }

            Section {
                if SSHKeyStore.hasKey {
                    Button(model.busy ? "Working…" : "Find relays") {
                        model.scan(list, user: user, port: Int(port) ?? 22, servers: fleet.servers)
                    }
                    .disabled(model.busy)
                } else {
                    Text("No SSH key on this phone yet. Add one first.").foregroundStyle(Theme.err(scheme))
                    NavigationLink("SSH key") { SSHSettingsView() }
                }
                if model.busy { Button("Stop", role: .destructive) { model.cancel() } }
                if !model.status.isEmpty { Text(model.status).font(.callout) }
                if !model.invalid.isEmpty {
                    Text("Not an address, skipped: " + model.invalid.joined(separator: ", "))
                        .font(.footnote).foregroundStyle(Theme.err(scheme))
                }
                ForEach(model.problems, id: \.self) { p in
                    Text(p).font(.footnote).foregroundStyle(Theme.err(scheme))
                }
            }

            ForEach(model.boxes) { box in
                Section(box.host) {
                    if !box.error.isEmpty {
                        Text(box.error).font(.footnote).foregroundStyle(Theme.err(scheme))
                    } else if box.relays.isEmpty {
                        Text("No relay found in /etc/anon.").font(.footnote).foregroundStyle(Theme.muted(scheme))
                    } else {
                        ForEach(box.relays, id: \.self) { r in
                            let k = key(box, r)
                            Button {
                                if r.existing.isEmpty { picked[k] = !(picked[k] ?? false) }
                            } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: picked[k] == true ? "checkmark.circle.fill" : "circle")
                                        .foregroundStyle(r.existing.isEmpty ? Theme.accent(scheme) : Theme.muted(scheme))
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(BoxImport.displayName(r, boxHost: box.host)).foregroundStyle(Theme.text(scheme))
                                        Text(([r.ip,
                                               r.instance.isEmpty ? nil : "instance \(r.instance)",
                                               r.existing.isEmpty ? r.state : "already added as \(r.existing)"] as [String?])
                                                .compactMap { $0 }.joined(separator: " · "))
                                            .font(.caption).foregroundStyle(Theme.muted(scheme))
                                    }
                                }
                            }
                        }
                    }
                }
            }

            if model.boxes.contains(where: { $0.relays.contains { $0.existing.isEmpty } }) {
                Section {
                    Button {
                        installAgent.toggle()
                    } label: {
                        Label("Install the HTTPS agent, one per box",
                              systemImage: installAgent ? "checkmark.square.fill" : "square")
                    }
                    Button(count == 0 ? "Add selected" : "Add \(count) relay\(count == 1 ? "" : "s")") {
                        model.add(selected, installAgent: installAgent, fleet: fleet)
                    }
                    .disabled(model.busy || count == 0)
                } footer: {
                    Text("The agent runs on the server and uses port 19191. The relays are not restarted or changed. Without it, relays are read over SSH.")
                }
            }
        }
        .navigationTitle("Add boxes")
        .onChange(of: model.boxes.map(\.host)) { _ in
            var p: [String: Bool] = [:]
            for b in model.boxes { for r in b.relays { p[key(b, r)] = r.existing.isEmpty && r.isOn } }
            picked = p
        }
        .onDisappear { model.cancel() }
    }
}
