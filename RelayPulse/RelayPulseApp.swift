import BackgroundTasks
import SwiftUI
import UserNotifications

private enum RelayBackgroundRefresh {
    static let identifier = "com.baris.relaypulse.refresh"

    static func schedule() {
        let request = BGAppRefreshTaskRequest(identifier: identifier)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
        try? BGTaskScheduler.shared.submit(request)
    }
}

/// APNs cihaz token'i. Nobetci (VPS) bunu bilmeden push atamaz, o yuzden
/// Documents'a da yazilir: `devicectl device copy from` ile kablosuz cekilebilir,
/// kullanici ekrandan elle kopyalamak zorunda kalmaz.
enum APNSToken {
    static let key = "apnsDeviceToken"

    static var current: String? { UserDefaults.standard.string(forKey: key) }
    static var lastError: String? { UserDefaults.standard.string(forKey: key + "Error") }

    static func store(_ hex: String) {
        UserDefaults.standard.set(hex, forKey: key)
        UserDefaults.standard.removeObject(forKey: key + "Error")
        let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("apns_token.txt")
        try? hex.write(to: url, atomically: true, encoding: .utf8)
    }

    static func store(error: String) {
        UserDefaults.standard.set(error, forKey: key + "Error")
    }
}

/// Registers the background refresh task the pre-SwiftUI way.
///
/// `.backgroundTask(.appRefresh:)` would be tidier but it is iOS 16+, and
/// `SceneBuilder` does not accept an `if #available` around a scene modifier, so
/// there is no way to apply it conditionally. Registering here works from iOS 13
/// on — one code path, and the iPhone 7 on iOS 15 still gets background refresh.
final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        BGTaskScheduler.shared.register(
            forTaskWithIdentifier: RelayBackgroundRefresh.identifier,
            using: nil
        ) { task in
            let work = Task { @MainActor in
                await FleetStore.shared.refreshInBackground()
                RelayBackgroundRefresh.schedule()
                task.setTaskCompleted(success: true)
            }
            task.expirationHandler = { work.cancel() }
        }
        // Relay dustugunde yerel bildirim (ses + titresim). iPhone kilitliyken
        // ayni bildirim eslesmis Apple Watch'a otomatik yansir.
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, _ in
            // Uzak bildirim kaydi izin verilmeden yapilirsa token gelir ama
            // hicbir sey gosterilmez; izne bagla.
            guard granted else { return }
            DispatchQueue.main.async { application.registerForRemoteNotifications() }
        }
        UNUserNotificationCenter.current().delegate = self
        return true
    }

    func application(
        _ application: UIApplication,
        didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data
    ) {
        APNSToken.store(deviceToken.map { String(format: "%02x", $0) }.joined())
    }

    func application(
        _ application: UIApplication,
        didFailToRegisterForRemoteNotificationsWithError error: Error
    ) {
        APNSToken.store(error: error.localizedDescription)
    }

    /// Uygulama ondeyken de goster. Once sadece "relay-fix" gecerdi; alarmlar
    /// bastiriliyordu (kart zaten kirmiziya doner diye). Ama poll YALNIZCA
    /// uygulama ondeyken calisiyor — yani bastirilan tek durum, bildirimin
    /// uretilebildigi tek durumdu ve kullanici hicbir alarm gormuyordu.
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler handler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        handler([.banner, .sound])
    }
}

@main
struct RelayPulseApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    // Shared instance so the background task handler can reach the same store.
    @StateObject private var fleet = FleetStore.shared
    @StateObject private var ai = AppSettings()
    @Environment(\.scenePhase) private var scenePhase
    /// Settings › Appearance: "auto" follows the phone, "light" / "dark" override it.
    @AppStorage("appearance") private var appearance = "auto"

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(fleet)
                .environmentObject(ai)
                .tint(Color(.sRGB, red: 0.184, green: 0.49, blue: 0.965)) // matches Mac --accent
                .preferredColorScheme(appearance == "light" ? .light : appearance == "dark" ? .dark : nil)
                .task {
                    SSHKeyStore.importSeedFileIfPresent()
                    ai.importSeedKeyIfPresent()
                }
                // Single-parameter form: the (old, new) closure is iOS 17+ and the
                // app supports iOS 15 so an iPhone 7 can run it.
                .onReceive(NotificationCenter.default.publisher(for: .relayFixRequested)) { _ in
                    Task { await fleet.runPendingFix() }
                }
                .onChange(of: scenePhase) { phase in
                    switch phase {
                    case .active:
                        fleet.startPolling()
                        // Widget'tan gelen onarim istegi varsa hemen calistir.
                        Task { await fleet.runPendingFix() }
                    case .background:
                        fleet.stopPolling()
                        RelayBackgroundRefresh.schedule()
                    case .inactive:
                        break
                    @unknown default: break
                    }
                }
        }
    }
}

struct RootView: View {
    @EnvironmentObject var fleet: FleetStore
    @StateObject private var purchases = PurchaseStore()
    /// A fleet file opened from Mail, Files or another app ("Open in RelayPulse").
    @State private var incomingData: Data?
    @State private var incomingCount = 0
    @State private var showIncoming = false
    @State private var incomingError: String?

    /// Reads the file now (the URL may stop working later), asks before replacing.
    private func open(_ url: URL) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer {
            if scoped { url.stopAccessingSecurityScopedResource() }
            // iOS copies an opened attachment to Documents/Inbox; it can hold
            // agent tokens, so the copy does not stay on the phone.
            if url.path.contains("/Inbox/") { try? FileManager.default.removeItem(at: url) }
        }
        do {
            let data = try Data(contentsOf: url)
            let export = try JSONDecoder().decode(FleetExport.self, from: data)
            guard !export.servers.isEmpty else {
                throw NSError(domain: "RelayPulse", code: 1, userInfo: [NSLocalizedDescriptionKey: "No servers found in file"])
            }
            incomingData = data
            incomingCount = export.servers.count
            showIncoming = true
        } catch {
            incomingError = "This is not a RelayPulse fleet file: \(SSHRunner.describe(error))"
        }
    }

    var body: some View {
        // A seven-day full-fleet preview falls back to the permanent free
        // three-relay tier, so no purchase decision can lock an operator out.
        Group {
            if fleet.isConfigured {
                MainTabView()
            } else {
                ImportView()
            }
        }
        .environmentObject(purchases)
        .onOpenURL { open($0) }
        .alert("Replace your server list?", isPresented: $showIncoming) {
            Button("Import \(incomingCount) servers") {
                if let d = incomingData {
                    do { try fleet.importConfig(from: d) } catch { incomingError = SSHRunner.describe(error) }
                }
                incomingData = nil
            }
            Button("Cancel", role: .cancel) { incomingData = nil }
        } message: {
            Text("The file has \(incomingCount) servers. They replace the \(fleet.servers.count) on this phone. Delete the file from your mail afterwards: it can hold agent tokens.")
        }
        .alert("Import failed", isPresented: Binding(get: { incomingError != nil }, set: { if !$0 { incomingError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(incomingError ?? "")
        }
        .onAppear { fleet.isEntitled = purchases.hasFullFleetAccess }
        .onChange(of: purchases.isEntitled) { _ in fleet.isEntitled = purchases.hasFullFleetAccess }
        .onChange(of: purchases.trialEndsAt) { _ in fleet.isEntitled = purchases.hasFullFleetAccess }
        .task { await purchases.start() }
    }
}
