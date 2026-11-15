import Foundation
import Security

/// "Add boxes": a pasted list of servers becomes one row per relay, with the
/// phone's SSH key only. Same rules as desktop src/box-import.js and the Android
/// app's BoxImport. The scan (box_scan.sh) only reads.
enum BoxImport {
    static let maxBoxes = 500
    static let agentPort = 19191

    struct BoxList { var hosts: [String]; var invalid: [String]; var tooMany: Int }

    struct ScannedRelay: Hashable {
        var instance: String
        var nickname: String
        var ip: String
        var state: String
        var enabled: Bool
        var fingerprint: String
        var existing: String = ""
        /// Stopped and not enabled at boot: offered, but not ticked.
        var isOn: Bool { state == "active" || state == "activating" || state == "failed" || enabled }
    }

    struct Scan { var relays: [ScannedRelay]; var agent: Bool }

    private static func matches(_ pattern: String, _ s: String) -> Bool {
        s.range(of: pattern, options: .regularExpression) != nil
    }

    static func isIPv4(_ h: String) -> Bool {
        guard matches(#"^\d{1,3}\.\d{1,3}\.\d{1,3}\.\d{1,3}$"#, h) else { return false }
        return h.split(separator: ".").allSatisfy { (Int($0) ?? 999) <= 255 }
    }

    /// The value becomes the SSH host, so nothing that could read as something else.
    static func isValidHost(_ h: String) -> Bool {
        if isIPv4(h) { return true }
        if !h.isEmpty && h.allSatisfy({ $0.isNumber || $0 == "." }) { return false }
        if h.contains(":") { return matches("^[0-9a-fA-F:]+$", h) && h.filter { $0 == ":" }.count >= 2 }
        return h.count <= 253 && matches(#"^[A-Za-z0-9](?:[A-Za-z0-9.-]*[A-Za-z0-9])?$"#, h)
    }

    /// One address per line; commas and spaces work too.
    static func parseList(_ text: String) -> BoxList {
        var seen = Set<String>()
        var hosts: [String] = []
        var invalid: [String] = []
        let parts = text.components(separatedBy: CharacterSet(charactersIn: " \t\n\r,;"))
        for raw in parts {
            let h = raw.trimmingCharacters(in: .whitespaces)
            guard !h.isEmpty, seen.insert(h.lowercased()).inserted else { continue }
            if isValidHost(h) { hosts.append(h) } else { invalid.append(h) }
        }
        return BoxList(hosts: Array(hosts.prefix(maxBoxes)), invalid: invalid, tooMany: max(0, hosts.count - maxBoxes))
    }

    private static func isPublicIPv4(_ ip: String) -> Bool {
        guard isIPv4(ip) else { return false }
        let p = ip.split(separator: ".").compactMap { Int($0) }
        let a = p[0], b = p[1]
        if a == 0 || a == 10 || a == 127 || a >= 224 { return false }
        if a == 169 && b == 254 { return false }
        if a == 172 && (16...31).contains(b) { return false }
        if a == 192 && b == 168 { return false }
        if a == 100 && (64...127).contains(b) { return false }
        return true
    }

    /// A row connects to the relay's own IP; without a public one, to the typed address.
    private static func relayIp(_ address: String, _ orPort: String, _ boxHost: String) -> String {
        if isPublicIPv4(address) { return address }
        if let i = orPort.lastIndex(of: ":") {
            let ip = String(orPort[..<i])
            if isPublicIPv4(ip) { return ip }
        }
        return boxHost
    }

    private static func instanceOrder(_ a: ScannedRelay, _ b: ScannedRelay) -> Bool {
        if a.instance.isEmpty || b.instance.isEmpty { return a.instance.count < b.instance.count }
        switch (Int(a.instance), Int(b.instance)) {
        case let (x?, y?): return x < y
        case (_?, nil): return true
        case (nil, _?): return false
        default: return a.instance < b.instance
        }
    }

    /// Output of box_scan.sh. A masked or missing unit is a leftover: not offered.
    static func parseScan(_ stdout: String, boxHost: String) throws -> Scan {
        let lines = stdout.replacingOccurrences(of: "\r", with: "").components(separatedBy: "\n")
        guard lines.contains("RPDONE") else {
            throw NSError(domain: "RelayPulse", code: 2, userInfo: [NSLocalizedDescriptionKey: "The server did not finish the relay check."])
        }
        var relays: [ScannedRelay] = []
        var agent = false
        for line in lines {
            let p = line.components(separatedBy: "|")
            if p[0] == "RPAGENT" { agent = p.count > 1 && p[1] == "active"; continue }
            guard p[0] == "RPRELAY", p.count == 9 else { continue }
            let instance = p[1]
            if !instance.isEmpty && !matches("^[A-Za-z0-9._-]{1,64}$", instance) { continue }
            if p[5].isEmpty || p[5] == "masked" || p[5] == "not-found" { continue }
            relays.append(ScannedRelay(
                instance: instance,
                nickname: matches("^[A-Za-z0-9]{1,19}$", p[2]) ? p[2] : "",
                ip: relayIp(p[3], p[4], boxHost),
                state: matches("^[a-z-]+$", p[6]) ? p[6] : "unknown",
                enabled: p[7] == "enabled",
                fingerprint: matches("^[A-Fa-f0-9]{40}$", p[8]) ? p[8].uppercased() : ""))
        }
        return Scan(relays: relays.sorted(by: instanceOrder), agent: agent)
    }

    /// The saved row of this relay, if it has one.
    static func findExisting(_ servers: [Server], _ relay: ScannedRelay, boxHost: String, boxIps: [String]) -> Server? {
        let ips = Set((boxIps + [boxHost, relay.ip]).map { $0.lowercased() })
        return servers.first { s in
            (!relay.fingerprint.isEmpty && s.fingerprint.caseInsensitiveCompare(relay.fingerprint) == .orderedSame) ||
                (ips.contains(s.host.trimmingCharacters(in: .whitespaces).lowercased()) &&
                    (s.agentInstanceKey == relay.instance || (!relay.nickname.isEmpty && s.name == relay.nickname)))
        }
    }

    static func markExisting(_ scan: Scan, boxHost: String, servers: [Server]) -> [ScannedRelay] {
        let ips = scan.relays.map(\.ip)
        return scan.relays.map { r in
            var r = r
            r.existing = findExisting(servers, r, boxHost: boxHost, boxIps: ips)?.name ?? ""
            return r
        }
    }

    static func displayName(_ r: ScannedRelay, boxHost: String) -> String {
        r.nickname.isEmpty ? "relay-\(boxHost)" + (r.instance.isEmpty ? "" : "-\(r.instance)") : r.nickname
    }

    /// Rows to save, worked out on the list as it is now. agentPort 0 = read over SSH.
    static func planRows(boxHost: String, user: String, port: Int, relays: [ScannedRelay], servers: [Server],
                         agentPort: Int = 0, agentToken: String = "") -> [Server] {
        var taken = Set(servers.map(\.name))
        let ips = relays.map(\.ip)
        var rows: [Server] = []
        for r in relays where findExisting(servers, r, boxHost: boxHost, boxIps: ips) == nil {
            let wanted = displayName(r, boxHost: boxHost)
            var name = wanted
            var i = 2
            while taken.contains(name) { name = "\(wanted)-\(i)"; i += 1 }
            taken.insert(name)
            rows.append(Server(name: name, host: r.ip, agentPort: agentPort, agentScheme: "https", agentToken: agentToken,
                               sshUser: user, sshPort: port, instance: r.instance, fingerprint: r.fingerprint))
        }
        return rows
    }

    static func newToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 20)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return bytes.map { String(format: "%02x", $0) }.joined()
    }
}

extension SSHResult {
    var ok: Bool { (exitStatus ?? 0) == 0 }
}

/// Add boxes screen state and work. Several boxes: no more than ten new logins
/// a minute, like the desktop and Android apps.
@MainActor
final class BoxImportModel: ObservableObject {
    struct ScannedBox: Identifiable {
        var host: String
        var user: String
        var port: Int
        var relays: [BoxImport.ScannedRelay] = []
        var error = ""
        var id: String { host }
    }

    @Published var busy = false
    @Published var status = ""
    @Published var boxes: [ScannedBox] = []
    @Published var invalid: [String] = []
    @Published var problems: [String] = []
    private var job: Task<Void, Never>?

    nonisolated private static func startDelay(_ i: Int, _ total: Int) -> UInt64 { total > 10 ? UInt64(i) * 6_000_000_000 : 0 }

    nonisolated private static func target(_ host: String, _ user: String, _ port: Int) -> Server {
        Server(name: "box \(host)", host: host, agentPort: 0, sshUser: user, sshPort: port)
    }

    func cancel() {
        job?.cancel(); job = nil
        if busy { busy = false; status = "Stopped." }
    }

    func scan(_ text: String, user: String, port: Int, servers: [Server]) {
        let cleanUser = user.trimmingCharacters(in: .whitespaces).isEmpty ? "root" : user.trimmingCharacters(in: .whitespaces)
        let list = BoxImport.parseList(text)
        guard cleanUser.range(of: "^[A-Za-z_][A-Za-z0-9_.-]{0,31}$", options: .regularExpression) != nil,
              (1...65535).contains(port) else { status = "Check the user and port."; return }
        guard !list.hosts.isEmpty else { status = "Paste at least one IP address."; invalid = list.invalid; return }
        job?.cancel()
        busy = true; status = "Connecting…"; boxes = []; invalid = list.invalid
        problems = list.tooMany > 0 ? ["Only the first \(BoxImport.maxBoxes) addresses were read. \(list.tooMany) left out."] : []
        job = Task {
            var done = 0
            var found: [Int: ScannedBox] = [:]
            await withTaskGroup(of: (Int, ScannedBox).self) { g in
                for (i, host) in list.hosts.enumerated() {
                    g.addTask {
                        try? await Task.sleep(nanoseconds: Self.startDelay(i, list.hosts.count))
                        var box = ScannedBox(host: host, user: cleanUser, port: port)
                        do {
                            let r = try await SSHRunner.shared.run(FleetScripts.boxScan, on: Self.target(host, cleanUser, port),
                                                                   timeout: 30, usePassword: false)
                            if !r.ok && !r.stdout.contains("RPDONE") {
                                box.error = r.combined.isEmpty ? "The server did not answer." : r.combined
                            } else {
                                let scan = try BoxImport.parseScan(r.stdout, boxHost: host)
                                box.relays = BoxImport.markExisting(scan, boxHost: host, servers: servers)
                            }
                        } catch {
                            box.error = (error as? LocalizedError)?.errorDescription ?? SSHRunner.describe(error)
                        }
                        return (i, box)
                    }
                }
                for await (i, box) in g {
                    found[i] = box
                    done += 1
                    self.status = "Reading \(done) of \(list.hosts.count)…"
                }
            }
            if Task.isCancelled { return }
            let ordered = (0..<list.hosts.count).compactMap { found[$0] }
            let relays = ordered.map(\.relays.count).reduce(0, +)
            let reached = ordered.filter { $0.error.isEmpty }.count
            boxes = ordered
            status = "\(relays) relay\(relays == 1 ? "" : "s") on \(reached) of \(ordered.count) box\(ordered.count == 1 ? "" : "es")."
            busy = false
        }
    }

    /// One agent and one token per box, before the rows are saved.
    nonisolated private static func installAgent(_ box: ScannedBox) async throws -> String {
        let target = Self.target(box.host, box.user, box.port)
        let asked = BoxImport.newToken()
        guard let cmd = FleetScripts.agentInstall(token: asked, port: BoxImport.agentPort, scheme: "https") else {
            throw NSError(domain: "RelayPulse", code: 3, userInfo: [NSLocalizedDescriptionKey: "bad token"])
        }
        let r = try await SSHRunner.shared.run(cmd, on: target, timeout: 90, usePassword: false)
        let last = r.stdout.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "\n").last ?? ""
        guard r.ok, last.trimmingCharacters(in: .whitespaces) == "active" else {
            throw NSError(domain: "RelayPulse", code: 4, userInfo: [NSLocalizedDescriptionKey: r.combined.isEmpty ? "The agent did not start." : String(r.combined.suffix(300))])
        }
        var token = asked
        for line in r.stdout.components(separatedBy: "\n") where line.hasPrefix("RP_AGENT_TOKEN=") {
            let t = String(line.dropFirst("RP_AGENT_TOKEN=".count)).trimmingCharacters(in: .whitespaces)
            if t.range(of: "^[A-Za-z0-9]+$", options: .regularExpression) != nil { token = t }
        }
        let probe = Server(name: target.name, host: box.host, agentPort: BoxImport.agentPort, agentScheme: "https",
                           agentToken: token, sshUser: box.user, sshPort: box.port)
        do {
            _ = try await AgentClient.shared.fetch(probe)
        } catch {
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            do { _ = try await AgentClient.shared.fetch(probe) } catch {
                throw NSError(domain: "RelayPulse", code: 5, userInfo: [NSLocalizedDescriptionKey:
                    "Port \(BoxImport.agentPort) is not reachable. Open it in the provider's firewall; until then these relays are read over SSH."])
            }
        }
        return token
    }

    func add(_ selected: [(ScannedBox, [BoxImport.ScannedRelay])], installAgent: Bool, fleet: FleetStore) {
        guard !selected.isEmpty else { return }
        job?.cancel()
        busy = true; status = "Adding…"; problems = []
        job = Task {
            var added = 0
            var done = 0
            var probs: [String] = []
            await withTaskGroup(of: (ScannedBox, [BoxImport.ScannedRelay], String, String?).self) { g in
                for (i, pair) in selected.enumerated() {
                    g.addTask {
                        try? await Task.sleep(nanoseconds: Self.startDelay(i, selected.count))
                        var token = ""
                        var problem: String?
                        if installAgent {
                            do { token = try await Self.installAgent(pair.0) } catch {
                                problem = "\(pair.0.host): " + ((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
                            }
                        }
                        return (pair.0, pair.1, token, problem)
                    }
                }
                for await (box, relays, token, problem) in g {
                    if let problem { probs.append(problem) }
                    for row in BoxImport.planRows(boxHost: box.host, user: box.user, port: box.port, relays: relays,
                                                  servers: fleet.servers,
                                                  agentPort: token.isEmpty ? 0 : BoxImport.agentPort, agentToken: token) {
                        if fleet.addServer(row) { added += 1 }
                    }
                    done += 1
                    self.status = "Adding \(done) of \(selected.count)…"
                }
            }
            await fleet.refreshNow()
            problems = probs
            boxes = []
            status = "Added \(added) relay\(added == 1 ? "" : "s")." +
                (probs.isEmpty ? "" : " Agent problem on \(probs.count) box\(probs.count == 1 ? "" : "es"): these relays are read over SSH.")
            busy = false
        }
    }
}
