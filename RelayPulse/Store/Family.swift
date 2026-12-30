import Foundation

/// MyFamily — ported line for line from desktop main.js via the Android app's
/// Family.kt, so all three apps write identical lines.
enum Family {
    private static func re(_ p: String, _ o: NSRegularExpression.Options = []) -> NSRegularExpression {
        try! NSRegularExpression(pattern: p, options: o)
    }
    private static func group(_ r: NSRegularExpression, _ s: String, _ g: Int = 1) -> String? {
        let ns = s as NSString
        guard let m = r.firstMatch(in: s, range: NSRange(location: 0, length: ns.length)),
              m.range(at: g).location != NSNotFound else { return nil }
        return ns.substring(with: m.range(at: g))
    }
    private static let exact = re("^[A-Fa-f0-9]{40}$")
    private static let any = re("\\$?([A-Fa-f0-9]{40})")

    static func normalize(_ value: String?) -> String {
        var c = (value ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if c.hasPrefix("$") { c.removeFirst() }
        if group(exact, c, 0) != nil { return c.uppercased() }
        return group(any, c)?.uppercased() ?? ""
    }

    static func distinct(_ a: [String]) -> [String] {
        var seen = Set<String>()
        return a.filter { seen.insert($0).inserted }
    }

    static func formatLine(_ fps: [String]) -> String {
        let clean = distinct(fps.map { normalize($0) }.filter { !$0.isEmpty })
        return clean.isEmpty ? "" : "MyFamily " + clean.map { "$" + $0 }.joined(separator: ",")
    }

    static func parseLines(_ lines: [String]) -> [String] {
        let head = re("^MyFamily\\s+", .caseInsensitive)
        let parts = lines.flatMap { line -> [String] in
            let ns = line as NSString
            let stripped = head.stringByReplacingMatches(in: line, range: NSRange(location: 0, length: ns.length), withTemplate: "")
            return stripped.components(separatedBy: CharacterSet(charactersIn: ", \t\n\r"))
        }
        return distinct(parts.map { normalize($0) }.filter { !$0.isEmpty })
    }

    /// Every MyFamily line goes, the one new line is appended. Everything else stays.
    static func buildBody(_ content: String, _ familyLine: String) -> String {
        let line = familyLine.trimmingCharacters(in: .whitespacesAndNewlines)
        let isFamily = re("^\\s*MyFamily(?:\\s|$)", .caseInsensitive)
        var body = content.components(separatedBy: "\n")
            .filter { group(isFamily, $0, 0) == nil }
            .joined(separator: "\n")
        body = body.replacingOccurrences(of: "\n{3,}", with: "\n\n", options: .regularExpression)
        body = body.replacingOccurrences(of: "\n+$", with: "", options: .regularExpression)
        if !line.isEmpty { body += (body.isEmpty ? "" : "\n") + line + "\n" }
        else if !body.isEmpty { body += "\n" }
        return body
    }

    struct Audit {
        var name: String
        var ok: Bool
        var auditOk: Bool
        var fingerprint: String
        var nickname = ""
        var myFamilyLines: [String] = []
        var error = ""
    }

    struct Row: Identifiable {
        var name: String
        var ok: Bool
        var fingerprint: String
        var familyFingerprints: [String] = []
        var currentFamilyFingerprints: [String] = []
        var familyLine = ""
        var familyUpToDate = false
        var added: [String] = []
        var removed: [String] = []
        var nickname = ""
        var error = ""
        var id: String { name }
    }

    struct Plan {
        var familySize: Int
        var extra: [String]
        var familyLine: String
        var rows: [Row]
        /// A relay publishes its family inside its descriptor, and the network
        /// refuses descriptors over 21,000 bytes; each member takes 42. Same
        /// numbers as desktop src/family-guard.js.
        static let maxSize = 430
        static let nearSize = 415
        var tooLarge: Bool { familySize > Self.maxSize }
        var nearLimit: Bool { familySize > Self.nearSize && !tooLarge }
        /// Two relays reporting one fingerprint: one of them reads the other's
        /// config, so its own relay would be left out of everybody's family.
        var duplicates: [[String]] {
            Dictionary(grouping: rows.filter(\.ok), by: \.fingerprint).values
                .filter { $0.count > 1 }.map { $0.map(\.name) }.sorted { $0[0] < $1[0] }
        }
        var canApply: Bool { behindCount > 0 && failedCount == 0 && !tooLarge && duplicates.isEmpty }
        var failedCount: Int { rows.filter { !$0.ok }.count }
        var behindCount: Int { rows.filter { $0.ok && !$0.familyUpToDate }.count }
    }

    /// Each relay lists every OTHER member. Members outside this fleet come
    /// from `extra`; without them Apply would drop those from every relay.
    static func plan(_ audits: [Audit], extra: [String]) -> Plan {
        let extraClean = distinct(extra.map { normalize($0) }.filter { !$0.isEmpty })
        let all = distinct((audits.filter { $0.ok && !$0.fingerprint.isEmpty }.map { normalize($0.fingerprint) } + extraClean)
            .filter { !$0.isEmpty })
        let rows: [Row] = audits.map { a in
            let me = normalize(a.fingerprint)
            if !a.ok || me.isEmpty {
                return Row(name: a.name, ok: false, fingerprint: a.fingerprint, error: a.error.isEmpty ? "no fingerprint" : a.error)
            }
            let family = all.filter { $0 != me }
            let currentLines = a.myFamilyLines.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            let current = parseLines(currentLines)
            let line = formatLine(family)
            let expected = line.replacingOccurrences(of: "^MyFamily\\s+", with: "", options: [.regularExpression, .caseInsensitive])
            let currentClean = currentLines.map { l in parseLines([l]).map { "$" + $0 }.joined(separator: ",") }
            let syntaxOk = currentLines.count == (line.isEmpty ? 0 : 1) && (line.isEmpty || currentClean.first == expected)
            return Row(name: a.name, ok: true, fingerprint: me, familyFingerprints: family,
                       currentFamilyFingerprints: current, familyLine: line,
                       familyUpToDate: family.sorted() == current.sorted() && syntaxOk,
                       added: family.filter { !current.contains($0) },
                       removed: current.filter { !family.contains($0) && $0 != me },
                       nickname: a.nickname)
        }
        return Plan(familySize: all.count, extra: extraClean, familyLine: formatLine(all), rows: rows)
    }

    /// The audit script's output (KEY=value lines plus raw anonrc lines).
    static func parseAudit(name: String, out: String) -> Audit {
        var parsed: [String: String] = [:]
        let lines = out.replacingOccurrences(of: "\r", with: "").components(separatedBy: "\n")
        for l in lines {
            if let i = l.firstIndex(of: "="), i != l.startIndex {
                let k = String(l[..<i])
                if parsed[k] == nil { parsed[k] = String(l[l.index(after: i)...]).trimmingCharacters(in: .whitespaces) }
            }
        }
        let famRe = re("^MyFamily\\s+(.+)$")
        let familyLines = lines.compactMap { group(famRe, $0) }
        let nickRe = re("^Nickname\\s+(.+)$")
        let nick = lines.compactMap { group(nickRe, $0) }.first?.trimmingCharacters(in: .whitespaces) ?? ""
        let fp = normalize(parsed["FINGERPRINT"])
        return Audit(name: name, ok: !fp.isEmpty, auditOk: true, fingerprint: fp, nickname: nick,
                     myFamilyLines: familyLines, error: fp.isEmpty ? "no fingerprint found on the relay" : "")
    }

    /// Members outside this fleet, kept on the phone.
    static var extra: [String] {
        get { UserDefaults.standard.stringArray(forKey: "familyExtra") ?? [] }
        set { UserDefaults.standard.set(newValue, forKey: "familyExtra") }
    }
}

/// The SSH side of MyFamily — desktop semantics: read every relay's anonrc
/// first; if one fails, nothing is written anywhere. Then verify + reload,
/// never a restart.
@MainActor
final class FamilyModel: ObservableObject {
    @Published var checking = false
    @Published var applying = false
    @Published var checked = 0
    @Published var total = 0
    @Published var plan: Family.Plan?
    @Published var phase: [String: String] = [:]
    @Published var results: [String: (ok: Bool, detail: String)] = [:]
    @Published var message: String?

    nonisolated private static func audit(_ s: Server) async -> Family.Audit {
        do {
            let r = try await SSHRunner.shared.run(FleetScripts.audit(s), on: s, timeout: 22)
            return Family.parseAudit(name: s.name, out: r.stdout)
        } catch {
            return Family.Audit(name: s.name, ok: false, auditOk: false, fingerprint: "",
                                error: (error as? LocalizedError)?.errorDescription ?? SSHRunner.describe(error))
        }
    }

    func check(_ servers: [Server]) {
        guard !servers.isEmpty, !checking, !applying else { return }
        checking = true; checked = 0; total = servers.count; plan = nil; phase = [:]; results = [:]; message = nil
        Task {
            var rows: [Family.Audit] = []
            var start = 0
            while start < servers.count {
                let batch = Array(servers[start..<min(start + 6, servers.count)])
                let got = await withTaskGroup(of: (Int, Family.Audit).self) { g -> [Family.Audit] in
                    for (i, s) in batch.enumerated() { g.addTask { (i, await Self.audit(s)) } }
                    var out = [Family.Audit?](repeating: nil, count: batch.count)
                    for await (i, a) in g { out[i] = a; self.checked += 1 }
                    return out.compactMap { $0 }
                }
                rows += got
                start += 6
            }
            for _ in 0..<2 {
                let retry = rows.indices.filter { !rows[$0].auditOk }
                if retry.isEmpty { break }
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                for i in retry {
                    if let s = servers.first(where: { $0.name == rows[i].name }) { rows[i] = await Self.audit(s) }
                }
            }
            plan = Family.plan(rows, extra: Family.extra)
            checking = false
        }
    }

    func apply(_ servers: [Server]) {
        guard let plan, !applying, plan.canApply else { return }
        applying = true; phase = [:]; results = [:]; message = nil
        Task {
            let byName = Dictionary(servers.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
            var ready: [(Family.Row, Server, String)] = []
            var blocked: [String: (ok: Bool, detail: String)] = [:]
            for row in plan.rows {
                phase[row.name] = "check"
                guard let s = byName[row.name], row.ok else {
                    blocked[row.name] = (false, byName[row.name] == nil ? "server not found" : row.error); continue
                }
                var content: String?
                var err = ""
                for attempt in 0..<3 {
                    do {
                        let r = try await SSHRunner.shared.run(FleetScripts.readAnonrc(s), on: s, timeout: 25)
                        let clean = r.stdout.replacingOccurrences(of: "\r", with: "")
                        if let b = clean.range(of: "===ANONRC_BEGIN===\n"), let e = clean.range(of: "\n===ANONRC_END===", range: b.upperBound..<clean.endIndex) {
                            content = String(clean[b.upperBound..<e.lowerBound]); break
                        }
                        err = String(r.combined.prefix(200)).isEmpty ? "could not parse remote output" : String(r.combined.prefix(200))
                    } catch {
                        err = (error as? LocalizedError)?.errorDescription ?? SSHRunner.describe(error)
                    }
                    if attempt < 2 { try? await Task.sleep(nanoseconds: 1_500_000_000) }
                }
                if let content { ready.append((row, s, content)) } else { blocked[row.name] = (false, "precheck: \(err)") }
            }
            if !blocked.isEmpty {
                results = blocked
                phase = [:]
                message = "\(blocked.count) relay(s) failed the SSH/config precheck. No relays were changed."
                applying = false
                return
            }
            var ok = 0
            for (row, s, content) in ready {
                if row.familyUpToDate {
                    results[row.name] = (true, "up to date"); phase[row.name] = "skipped"; ok += 1; continue
                }
                phase[row.name] = "writing"
                guard let cmd = FleetScripts.writeAnonrc(s, content: Family.buildBody(content, row.familyLine)) else {
                    results[row.name] = (false, "Invalid anonrc content — write cancelled"); phase[row.name] = "failed"; continue
                }
                do {
                    let r = try await SSHRunner.shared.run(cmd, on: s, timeout: 35)
                    let out = r.combined
                    func field(_ k: String) -> String {
                        guard let m = out.range(of: "\(k)=\\S+", options: .regularExpression) else { return "" }
                        return String(out[m].dropFirst(k.count + 1))
                    }
                    let failed = !r.ok || out.contains("VERIFY_FAILED")
                    let before = field("PID_BEFORE"), after = field("PID_AFTER")
                    let pidChanged = !before.isEmpty && !after.isEmpty && before != after
                    let reloaded = field("RESTARTED")
                    if failed {
                        results[row.name] = (false, String(out.prefix(400)))
                    } else if pidChanged {
                        results[row.name] = (false, "\(reloaded) was restarted instead of reloaded (PID changed)")
                    } else {
                        results[row.name] = (true, "\(row.familyFingerprints.count) members · verify \(field("VERIFY").isEmpty ? "skipped" : field("VERIFY")) · reloaded \(reloaded.isEmpty ? "none" : reloaded)")
                        ok += 1
                    }
                } catch {
                    results[row.name] = (false, (error as? LocalizedError)?.errorDescription ?? SSHRunner.describe(error))
                }
                phase[row.name] = results[row.name]?.ok == true ? "done" : "failed"
            }
            message = "Done: \(ok) of \(ready.count) relays up to date."
            applying = false
        }
    }
}
