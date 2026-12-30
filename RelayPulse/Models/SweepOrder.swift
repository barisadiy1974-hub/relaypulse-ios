import Foundation

/// In which order a sweep asks the servers. Same rules as Android Monitor.kt.
enum SweepOrder {
    /// The network a host sits in: a /24 for IPv4, a /64 for IPv6, else the name.
    static func ipBlock(_ host: String) -> String {
        let h = host.trimmingCharacters(in: CharacterSet(charactersIn: "[] \t")).lowercased()
        let v4 = h.split(separator: ".", omittingEmptySubsequences: false)
        if v4.count == 4, v4.allSatisfy({ (Int($0) ?? -1) >= 0 && $0.count <= 3 }) {
            return v4.prefix(3).joined(separator: ".")
        }
        if h.contains(":") { return h.split(separator: ":", omittingEmptySubsequences: false).prefix(4).joined(separator: ":") }
        return h
    }

    /// Round-robin over IP blocks, each keeping its own order. A fleet in name
    /// order has dozens of one provider's servers in a row, and asking a block
    /// all at once can look like a scan to that provider.
    static func spread(_ servers: [Server]) -> [Server] {
        var order: [String] = []
        var queues: [String: [Server]] = [:]
        for s in servers {
            let b = ipBlock(s.host)
            if queues[b] == nil { order.append(b) }
            queues[b, default: []].append(s)
        }
        var out: [Server] = []
        out.reserveCapacity(servers.count)
        var i = 0
        while out.count < servers.count {
            for b in order { if let q = queues[b], i < q.count { out.append(q[i]) } }
            i += 1
        }
        return out
    }
}
