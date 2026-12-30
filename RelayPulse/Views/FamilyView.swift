import SwiftUI

/// MyFamily, same screen as Android: read every relay's fingerprint over SSH,
/// show what would change, write the same family to all — verified, reloaded.
struct FamilyView: View {
    @EnvironmentObject var fleet: FleetStore
    @Environment(\.colorScheme) private var scheme
    @StateObject private var model = FamilyModel()
    @State private var extraText = Family.extra.joined(separator: "\n")
    @State private var confirm = false
    @State private var copied = false

    var body: some View {
        let parsed = Family.parseLines(extraText.components(separatedBy: "\n"))
        List {
            Section {
                Text("Every relay you run must list all the others in MyFamily. This reads each relay's fingerprint over SSH, shows what would change, and writes the same line to all of them — verified, and reloaded without a restart so no relay loses its uptime.")
                    .font(.footnote).foregroundStyle(Theme.muted(scheme))
            }
            Section {
                TextEditor(text: $extraText)
                    .font(.system(.caption, design: .monospaced))
                    .frame(minHeight: 80)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.characters)
                if parsed != Family.extra {
                    Button("Save \(parsed.count) fingerprint(s)") { Family.extra = parsed; extraText = parsed.joined(separator: "\n") }
                }
            } header: {
                Text("Members outside this fleet")
            } footer: {
                Text("One fingerprint per line (a home box, a friend's relay).")
            }
            Section {
                Button(model.checking ? "Reading fingerprints \(model.checked)/\(model.total)…" : "Check family (\(fleet.servers.count) relays)") {
                    model.check(fleet.servers)
                }
                .disabled(model.checking || model.applying || fleet.servers.isEmpty || fleet.demoMode)
                if model.checking && model.total > 0 {
                    ProgressView(value: Double(model.checked), total: Double(model.total))
                }
            }
            if let plan = model.plan {
                Section {
                    LabeledRow("Family size", value: "\(plan.familySize) of about \(Family.Plan.maxSize)")
                    LabeledRow("Up to date", value: "\(plan.rows.filter { $0.ok && $0.familyUpToDate }.count)")
                    LabeledRow("Need an update", value: "\(plan.behindCount)")
                    LabeledRow("Could not be read", value: "\(plan.failedCount)")
                    if plan.tooLarge {
                        Text("Too large: above about \(Family.Plan.maxSize) members a relay can pass the network's 21,000-byte limit, and its new descriptor is then refused. Take \(plan.familySize - Family.Plan.maxSize) or more relays out first.")
                            .font(.footnote).foregroundStyle(Theme.err(scheme))
                    } else if plan.nearLimit {
                        Text("Close to the limit: room for about \(Family.Plan.maxSize - plan.familySize) more.")
                            .font(.footnote).foregroundStyle(Theme.warn(scheme))
                    }
                    ForEach(plan.duplicates, id: \.self) { names in
                        Text("\(names.joined(separator: " and ")) report the same fingerprint: one of them reads the wrong relay's config, so its own relay would be left out.")
                            .font(.footnote).foregroundStyle(Theme.err(scheme))
                    }
                    Button(copied ? "Copied" : "Copy MyFamily") { UIPasteboard.general.string = plan.familyLine; copied = true }
                        .disabled(plan.tooLarge || !plan.duplicates.isEmpty)
                    Button(model.applying ? "Applying…" : "Apply to \(plan.behindCount)") { confirm = true }
                        .disabled(!plan.canApply || model.applying)
                } footer: {
                    if plan.failedCount > 0 {
                        Text("Apply is all-or-nothing: fix the relays that could not be read first, or the family would be written without them.")
                            .foregroundStyle(Theme.err(scheme))
                    }
                }
                if let m = model.message {
                    Section { Text(m).foregroundStyle(model.results.values.allSatisfy { $0.ok } ? Theme.ok(scheme) : Theme.warn(scheme)) }
                }
                Section("Relays") {
                    ForEach(plan.rows) { row in rowView(row) }
                }
            }
        }
        .navigationTitle("MyFamily")
        .listStyle(.insetGrouped)
        .alert("Write MyFamily to \(model.plan?.behindCount ?? 0) relays?", isPresented: $confirm) {
            Button("Write and reload") { model.apply(fleet.servers) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Every relay's anonrc is read first; if any one fails, nothing is written. Then each relay that is behind gets the new MyFamily line (\(max(0, (model.plan?.familySize ?? 1) - 1)) members), verify-config, and a reload. Relays already up to date are not touched.")
        }
    }

    private func rowView(_ row: Family.Row) -> some View {
        let res = model.results[row.name]
        let ph = model.phase[row.name]
        let (label, color): (String, Color) = {
            if res?.ok == true { return ("done", Theme.ok(scheme)) }
            if res?.ok == false { return ("failed", Theme.err(scheme)) }
            if ph == "writing" { return ("writing", Theme.accent(scheme)) }
            if ph == "check" { return ("checking", Theme.accent(scheme)) }
            if !row.ok { return ("unreadable", Theme.err(scheme)) }
            if row.familyUpToDate { return ("up to date", Theme.ok(scheme)) }
            return ("update", Theme.warn(scheme))
        }()
        return VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(row.name).font(.subheadline.weight(.semibold)).foregroundStyle(Theme.text(scheme))
                Spacer()
                Text(label).font(.caption.weight(.semibold)).foregroundStyle(color)
            }
            if row.ok {
                Text(row.fingerprint).font(.system(.caption2, design: .monospaced)).foregroundStyle(Theme.muted(scheme))
                if !row.familyUpToDate {
                    Text("+\(row.added.count) to add · −\(row.removed.count) to remove · \(row.familyFingerprints.count) members after")
                        .font(.caption).foregroundStyle(Theme.muted(scheme))
                    if !row.removed.isEmpty {
                        Text("Removes: " + row.removed.map { String($0.prefix(8)) }.joined(separator: ", "))
                            .font(.caption).foregroundStyle(Theme.warn(scheme))
                    }
                }
            } else {
                Text(row.error).font(.caption).foregroundStyle(Theme.err(scheme))
            }
            if let d = res?.detail, !d.isEmpty {
                Text(d).font(.caption).foregroundStyle(Theme.muted(scheme))
            }
        }
    }
}
