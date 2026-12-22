import SwiftUI
import UserNotifications
import UIKit

@main
struct ChessDuoApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var settings = AppSettings.shared
    @StateObject private var history = HistoryStore.shared
    @StateObject private var router = AppRouter.shared
    @StateObject private var account = AccountStore.shared
    @StateObject private var cloud = CloudSync.shared
    @Environment(\.scenePhase) private var scenePhase

    init() {
        CloudSync.shared.start()
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(settings)
                .environmentObject(history)
                .environmentObject(router)
                .environmentObject(account)
                .environmentObject(cloud)
                .preferredColorScheme(settings.appearance.colorScheme)
                .tint(Duo.accent)
                .onOpenURL { url in router.handle(url: url) }
        }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .active:
                cloud.syncSoon(delay: 0)
                PushManager.shared.clearBadge()
            case .background: cloud.flushInBackground()
            default: break
            }
        }
    }
}

/// Simple navigation router so deep links and notifications can drive the UI.
@MainActor
final class AppRouter: ObservableObject {
    static let shared = AppRouter()
    @Published var pendingRoomCode: String?
    @Published var openOnlineFromNotification = false
    /// Goes up when the saved online seat no longer belongs to whoever is signed in.
    @Published var seatRemoved = 0

    func handle(url: URL) {
        let scheme = url.scheme?.lowercased()
        guard scheme == "chessduo" || (scheme == "https" && url.host != nil) else { return }
        let path = url.pathComponents.dropFirst()
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
        if scheme == "chessduo", url.host?.lowercased() == "room", let code = path.first {
            openRoom(code)
        } else if scheme == "https", path.count == 2, path.first == "r", let code = path.last {
            openRoom(code)
        } else if let code = items?.first(where: {
            $0.name.lowercased() == "room" || (scheme == "chessduo" && $0.name.lowercased() == "code")
        })?.value {
            openRoom(code)
        }
    }

    func openRoom(_ value: String) {
        let code = value.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard (1...8).contains(code.count), code.allSatisfy({ $0.isLetter || $0.isNumber }) else { return }
        pendingRoomCode = code
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        let token = deviceToken.map { String(format: "%02x", $0) }.joined()
        Task { @MainActor in PushManager.shared.didReceive(token: token) }
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        Task { @MainActor in PushManager.shared.registrationFailed() }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let payload = response.notification.request.content.userInfo
        let code = payload["roomCode"] as? String
        let url = (payload["url"] as? String).flatMap(URL.init(string:))
        await MainActor.run {
            if let code, !code.isEmpty { AppRouter.shared.openRoom(code) }
            else if let url { AppRouter.shared.handle(url: url) }
            else { AppRouter.shared.openOnlineFromNotification = true }
        }
    }
}

/// Handles APNs registration and forwards the token to the game server for the active room.
@MainActor
final class PushManager: ObservableObject {
    static let shared = PushManager()
    @Published private(set) var token: String?
    @Published private(set) var authorization: UNAuthorizationStatus = .notDetermined
    private var pendingSession: OnlineSessionInfo?
    private let api = OnlineAPI()
    private var needsDevice = false
    private var needsSend = false
    private var sending = false

    func refreshStatus() {
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            Task { @MainActor in self.authorization = settings.authorizationStatus }
        }
    }

    func register(session: OnlineSessionInfo) {
        pendingSession = session.role == .spectator ? nil : session
        needsDevice = false
        needsSend = false
        guard pendingSession != nil, AppSettings.shared.turnNotifications else { return }
        requestDevice()
    }

    func correctSession(from old: OnlineSessionInfo, to new: OnlineSessionInfo) {
        if pendingSession == old { pendingSession = new }
    }

    func detach(session: OnlineSessionInfo) {
        if pendingSession == session {
            pendingSession = nil
            needsDevice = false
            needsSend = false
        }
    }

    private func requestDevice() {
        guard let seat = pendingSession else { return }
        needsDevice = false
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { granted, error in
            Task { @MainActor in
                self.refreshStatus()
                guard self.pendingSession?.playerToken == seat.playerToken, AppSettings.shared.turnNotifications else { return }
                guard granted else { self.needsDevice = error != nil; return }
                UIApplication.shared.registerForRemoteNotifications()
                if self.token != nil { self.queueSend() }
            }
        }
    }

    func registrationFailed() {
        needsDevice = pendingSession != nil && AppSettings.shared.turnNotifications
    }

    func retryIfNeeded(for session: OnlineSessionInfo) {
        guard pendingSession == session, session.role != .spectator else { return }
        if needsDevice && AppSettings.shared.turnNotifications { requestDevice() }
        if needsSend { send() }
    }

    /// Pushes set badge 1 and the app has no inbox, so opening the app means they've been seen.
    func clearBadge() {
        let center = UNUserNotificationCenter.current()
        center.setBadgeCount(0)
        center.removeAllDeliveredNotifications()
    }

    func didReceive(token: String) {
        self.token = token
        needsDevice = false
        queueSend()
    }

    func updatePreference() {
        guard let session = pendingSession, session.role != .spectator else { return }
        if AppSettings.shared.turnNotifications { requestDevice() }
        else {
            needsDevice = false
            queueSend()
        }
    }

    private func queueSend() {
        needsSend = true
        send()
    }

    // Serialize preference changes, so a slow registration cannot overwrite a later toggle.
    private func send() {
        guard !sending, let token, let session = pendingSession, session.role != .spectator else { return }
        let enabled = AppSettings.shared.turnNotifications
        needsSend = false
        sending = true
        Task {
            do {
                try await api.registerPush(session, token: token, turnAlerts: enabled)
            } catch {
                if !needsSend, pendingSession?.playerToken == session.playerToken {
                    needsSend = true
                    sending = false
                    return // Retry after a successful poll.
                }
            }
            sending = false
            if needsSend { send() }
        }
    }
}
