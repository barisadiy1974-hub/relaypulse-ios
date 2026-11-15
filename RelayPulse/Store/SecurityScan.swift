import Foundation

/// SSH hardening scan and its parsing, same rules as desktop Settings › Security
/// and the Android Security screen.
enum SecurityScan {
    struct Probe {
        var fail2ban: String
        var banned: String
        var password: String
        var maxStartups: String
        var port: String
        /// fail2ban not running or SSH password login on.
        var risky: Bool { fail2ban != "active" || password == "yes" }
    }

    static func parse(_ out: String) -> Probe {
        func g(_ k: String) -> String {
            for line in out.replacingOccurrences(of: "\r", with: "").components(separatedBy: "\n") where line.hasPrefix(k + "=") {
                return String(line.dropFirst(k.count + 1)).trimmingCharacters(in: .whitespaces)
            }
            return ""
        }
        func or(_ v: String, _ d: String) -> String { v.isEmpty ? d : v }
        return Probe(fail2ban: or(g("F2B"), "?"), banned: or(g("BAN"), "0"), password: or(g("PW"), "?"),
                     maxStartups: or(g("MS"), "?"), port: or(g("PORT"), "22"))
    }

    /// fail2ban and sshd are per machine: one row per user@host:port, the box's
    /// main card (no instance) when there is one.
    static func machines(_ servers: [Server]) -> [Server] {
        var by: [String: Server] = [:]
        var order: [String] = []
        for s in servers where !s.host.isEmpty {
            let k = "\(s.sshUser)@\(s.host):\(s.sshPort)"
            if let cur = by[k] {
                if !cur.instance.isEmpty && s.instance.isEmpty { by[k] = s }
            } else { by[k] = s; order.append(k) }
        }
        return order.compactMap { by[$0] }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    static func doneSteps(_ out: String) -> [String] {
        let rolledBack = out.contains("SSHD_TEST_FAILED")
        var d: [String] = []
        if out.contains("STEP_FAIL2BAN_OK") { d.append("fail2ban") }
        if !rolledBack && out.contains("STEP_LIMITS_OK") { d.append("SSH limits") }
        if !rolledBack && out.contains("STEP_PASSWORD_OK") { d.append("password login off") }
        return d
    }

    static func error(_ out: String) -> String? {
        guard let r = out.range(of: "SSHD_TEST_FAILED[^\n]*|FAIL2BAN_INSTALL_FAILED", options: .regularExpression) else { return nil }
        return String(out[r])
    }
}

@MainActor
final class SecurityModel: ObservableObject {
    struct Row: Identifiable {
        var server: Server
        var probe: SecurityScan.Probe?
        var error = ""
        var result = ""
        var id: String { server.name }
    }

    @Published var busy = false
    @Published var status = ""
    @Published var rows: [Row] = []
    private var job: Task<Void, Never>?

    nonisolated private static func startDelay(_ i: Int, _ total: Int) -> UInt64 { total > 10 ? UInt64(i) * 6_000_000_000 : 0 }

    nonisolated private static func probe(_ s: Server) async -> Row {
        do {
            let r = try await SSHRunner.shared.run(FleetScripts.secProbe, on: s, timeout: 25)
            if !r.ok && r.stdout.isEmpty { return Row(server: s, error: r.combined.isEmpty ? "No answer." : r.combined) }
            return Row(server: s, probe: SecurityScan.parse(r.stdout))
        } catch {
            return Row(server: s, error: (error as? LocalizedError)?.errorDescription ?? SSHRunner.describe(error))
        }
    }

    func cancel() {
        job?.cancel(); job = nil
        if busy { busy = false; status = "Stopped." }
    }

    func scan(_ servers: [Server]) {
        let machines = SecurityScan.machines(servers)
        guard !machines.isEmpty else { status = "No servers yet."; return }
        job?.cancel()
        busy = true; status = "Scanning…"
        job = Task {
            var done = 0
            var got: [Int: Row] = [:]
            await withTaskGroup(of: (Int, Row).self) { g in
                for (i, s) in machines.enumerated() {
                    g.addTask {
                        try? await Task.sleep(nanoseconds: Self.startDelay(i, machines.count))
                        return (i, await Self.probe(s))
                    }
                }
                for await (i, r) in g {
                    got[i] = r; done += 1
                    self.status = "Scanning \(done) of \(machines.count)…"
                }
            }
            if Task.isCancelled { return }
            rows = (0..<machines.count).compactMap { got[$0] }
            status = summary()
            busy = false
        }
    }

    private func summary() -> String {
        let risky = rows.filter { $0.probe?.risky == true }.count
        let bad = rows.filter { $0.probe == nil }.count
        return "\(rows.count) server\(rows.count == 1 ? "" : "s"): \(risky) risky, \(bad) unreachable, \(rows.count - risky - bad) OK. Risky = fail2ban not running or SSH password login on."
    }

    /// Only the picked steps on only the picked machines, one after another, then read again.
    func harden(_ names: Set<String>, fail2ban: Bool, limits: Bool, passwordOff: Bool) {
        let targets = rows.filter { $0.probe != nil && names.contains($0.server.name) }
        guard !targets.isEmpty, fail2ban || limits || passwordOff else { return }
        job?.cancel()
        busy = true; status = "Hardening…"
        job = Task {
            var failed = 0
            for (i, t) in targets.enumerated() {
                if Task.isCancelled { return }
                let s = t.server
                status = "Hardening \(i + 1) of \(targets.count): \(s.name)…"
                if i > 0 && targets.count > 10 { try? await Task.sleep(nanoseconds: 6_000_000_000) }
                // Password login goes off only where this phone logs in with a key.
                let pwOff = passwordOff && SSHKeyStore.hasKey && SSHKeyStore.password(for: s.name).isEmpty
                let note = passwordOff && !pwOff ? " (password login kept: this server logs in with a password)" : ""
                var result: String
                if !fail2ban && !limits && !pwOff {
                    result = "Nothing to do\(note)"
                } else {
                    do {
                        let r = try await SSHRunner.shared.run(FleetScripts.harden(fail2ban: fail2ban, limits: limits, passwordOff: pwOff),
                                                               on: s, timeout: 180)
                        let done = SecurityScan.doneSteps(r.stdout)
                        if let err = SecurityScan.error(r.stdout) {
                            result = "Failed: \(err)" + (done.isEmpty ? "" : " · done: " + done.joined(separator: ", "))
                        } else if r.ok && r.stdout.contains("HARDEN_DONE") {
                            result = "Done: \(done.isEmpty ? "nothing" : done.joined(separator: ", "))\(note)"
                        } else {
                            result = "Failed: " + (r.combined.isEmpty ? "no answer" : String(r.combined.prefix(300)))
                        }
                    } catch {
                        result = "Failed: " + ((error as? LocalizedError)?.errorDescription ?? SSHRunner.describe(error))
                    }
                }
                if result.hasPrefix("Failed") { failed += 1 }
                let again = await Self.probe(s)
                if let idx = rows.firstIndex(where: { $0.server.name == s.name }) {
                    if again.probe != nil { rows[idx].probe = again.probe }
                    rows[idx].result = result
                }
            }
            status = "Hardened \(targets.count - failed) of \(targets.count)." + (failed > 0 ? " \(failed) failed, see the rows." : "")
            busy = false
        }
    }
}
