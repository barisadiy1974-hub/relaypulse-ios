import SwiftUI

/// Root menu. Mirrors the Mac app's sidebar: Relays · Nyx · Htop · Fleet Health ·
/// Tools · Relay Config · Settings · Help.
///
/// The Mac opens Nyx/Htop in a Terminal window (they are curses programs). iOS
/// has no terminal, so those two run the same checks natively via ToolRunnerView.
struct MainTabView: View {
    @EnvironmentObject var fleet: FleetStore
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        NavStack {
            List {
                Section {
                    row("Servers", "server.rack",
                        badge: fleet.servers.count) { DashboardView() }
                    // Desktop's VPS Info: one row per machine, RAM and monthly traffic.
                    row("VPS Info", "externaldrive.connected.to.line.below") { VpsInfoView() }
                    row("Payments", "creditcard") { PaymentsView() }
                    if fleet.hasRelays || fleet.demoMode {
                        row("Rewards", "chart.bar") { RewardsView() }
                        row("Profit / Cost", "chart.pie") { ProfitView() }
                    }
                }

                Section {
                    // Relay tools only for fleets that actually run relay software.
                    if fleet.hasRelays {
                        row("Nyx", "chart.xyaxis.line") { ToolRunnerView(kind: .nyx) }
                    }
                    row("Htop", "cpu") { ToolRunnerView(kind: .htop) }
                    row("Fleet Health", "waveform.path.ecg") { FleetHealthView() }
                    row("Tools", "wrench.and.screwdriver") { ToolsView() }
                }

                Section {
                    if fleet.hasRelays {
                        row("Relay Config", "doc.badge.gearshape") { RelayConfigView() }
                        row("MyFamily", "person.3") { FamilyView() }
                    }
                    row("Add boxes", "plus.rectangle.on.rectangle") { BoxImportView() }
                    row("Security", "lock.shield") { SecurityView() }
                    row("Settings", "gearshape") { SettingsView() }
                    row("Help", "questionmark.circle") { HelpView() }
                }
            }
            .navigationTitle("RelayPulse")
            .listStyle(.insetGrouped)
            .hideScrollBackground()
            .background(Theme.bg(scheme))
        }
    }

    @ViewBuilder
    private func row<D: View>(_ title: String, _ icon: String, badge: Int? = nil,
                              @ViewBuilder destination: @escaping () -> D) -> some View {
        NavigationLink { destination() } label: {
            HStack {
                Label(title, systemImage: icon)
                if let badge {
                    Spacer()
                    Text("\(badge)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(Theme.muted(scheme))
                }
            }
        }
    }
}
