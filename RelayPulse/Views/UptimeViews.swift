import SwiftUI

/// The official uptime of one relay as its card says it.
struct UptimeLine {
    /// Nil = the relay was not scored in the latest round.
    let days: Int?
    let points: Int
    /// Days to the next step when 3 or fewer remain.
    let leftDays: Int?

    /// Nil when there is nothing to say: turned off, no round read yet, or a
    /// server that is not a relay.
    @MainActor
    init?(_ server: Server, _ store: NetworkStore) {
        let fp = server.fingerprint.uppercased()
        let state = store.state
        guard store.isOn, !state.isEmpty, !state.days.isEmpty, UptimeDays.isFingerprint(fp) else { return nil }
        days = state.days[fp]
        points = state.points(fp)
        leftDays = days.flatMap(UptimeDays.daysToLevelUp)
    }

    var text: String {
        guard let days else { return "Not scored in the network's last round" }
        var t = "Official uptime \(days) d · \(points) pt\(points == 1 ? "" : "s")"
        if let leftDays, let n = UptimeDays.next(days) { t += " · \(n.points) pts in \(leftDays) d" }
        return t
    }
}

/// What one relay earned in the latest round, as its card says it.
struct RewardLine {
    let text: String
    let earns: Bool
    let multipliers: String?
    let crowded: Bool

    init?(_ server: Server, _ r: Rewards?) {
        let fp = server.fingerprint.uppercased()
        guard let r, UptimeDays.isFingerprint(fp) else { return nil }
        guard let e = r.round.byFp[fp] else {
            text = r.notLocked.contains(fp) ? "No rewards: not locked on the Anyone dashboard" : "No rewards in the latest round"
            earns = false; multipliers = nil; crowded = false
            return
        }
        let x = r.round.perHour(e.total)
        text = "\(RewardText.anyone(x)) ANYONE/h \(RewardText.usd(x, r.usd))" + (e.hardware ? " · hardware" : e.exitBonus ? " · exit" : "")
        earns = x > 0
        crowded = e.locationMult > 0 && e.locationMult < 0.8
        let m = [e.familyMult > 0 ? "Family ×\(RewardText.num(e.familyMult, 2)) (\(e.familySize))" : nil,
                 e.locationMult > 0 ? "Location ×\(RewardText.num(e.locationMult, 2)) (\(e.locationSize))" : nil].compactMap { $0 }
        multipliers = m.isEmpty ? nil : m.joined(separator: " · ")
    }
}

/// A chip with a count, tapped to filter and tapped again to let go.
struct FilterPill: View {
    @Environment(\.colorScheme) private var scheme
    let text: String
    let on: Bool
    var tint: Color?
    let action: () -> Void

    var body: some View {
        let c = tint ?? Theme.accent(scheme)
        Button(action: action) {
            Text(text)
                .font(.system(size: 13, weight: .semibold).monospacedDigit())
                .lineLimit(1)
                .padding(.horizontal, 12).padding(.vertical, 7)
                .background(Capsule().fill(on ? c.opacity(0.22) : Theme.panel(scheme)))
                .overlay(Capsule().stroke(on ? c : Theme.border(scheme), lineWidth: 1))
                .foregroundStyle(on ? c : Theme.text(scheme))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

/// Relays whose streak started over in the last 48 h. Folded by default: one
/// restarted box can be dozens of relays.
struct StreakResetBanner: View {
    @Environment(\.colorScheme) private var scheme
    let resets: [(name: String, reset: StreakReset)]
    @State private var open = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button { withAnimation { open.toggle() } } label: {
                HStack(spacing: 8) {
                    Image(systemName: "arrow.counterclockwise.circle.fill")
                    Text("Official uptime started over: \(resets.count) relay\(resets.count == 1 ? "" : "s")")
                        .font(.footnote.weight(.semibold))
                    Spacer()
                    Image(systemName: open ? "chevron.up" : "chevron.down").font(.caption)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if open {
                ForEach(resets.prefix(60), id: \.reset.id) { r in
                    HStack {
                        Text(r.name).lineLimit(1)
                        Spacer()
                        Text("\(r.reset.from) → \(r.reset.to) d · \(Date(timeIntervalSince1970: r.reset.at).formatted(date: .abbreviated, time: .shortened))")
                            .monospacedDigit()
                    }
                    .font(.caption)
                }
                if resets.count > 60 { Text("and \(resets.count - 60) more").font(.caption) }
            }
        }
        .padding(10)
        .background(Theme.warn(scheme).opacity(0.15))
        .foregroundStyle(Theme.warn(scheme))
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }
}
