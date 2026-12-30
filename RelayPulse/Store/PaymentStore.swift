import Combine
import Foundation

/// The server payments kept on this phone. Nothing is paid from here and
/// nothing leaves the phone.
@MainActor
final class PaymentStore: ObservableObject {
    static let shared = PaymentStore()

    @Published private(set) var items: [ServerPayment] = []
    private let key = "serverPayments.v1"

    private init() {
        if let raw = UserDefaults.standard.data(forKey: key),
           let l = try? JSONDecoder().decode([ServerPayment].self, from: raw) { items = l }
    }

    private func save() {
        if let raw = try? JSONEncoder().encode(items) { UserDefaults.standard.set(raw, forKey: key) }
    }

    func put(_ p: ServerPayment) {
        if let i = items.firstIndex(where: { $0.id == p.id }) { items[i] = p } else { items.append(p) }
        save()
    }

    func remove(_ id: String) { items.removeAll { $0.id == id }; save() }

    /// Paid: the date moves one month on.
    func markPaid(_ id: String) {
        guard let i = items.firstIndex(where: { $0.id == id }), let due = items[i].due,
              let next = PaymentRules.nextMonth(due, day: items[i].day) else { return }
        items[i].due = next
        save()
    }

    func importFrom(_ data: Data, fleet: [Server]) {
        items = PaymentRules.merge(items, with: PaymentRules.fromExport(data),
                                   fleetHosts: Set(fleet.map { PaymentRules.host($0.host) }))
        save()
    }

    func clear() { items = []; UserDefaults.standard.removeObject(forKey: key) }
}
