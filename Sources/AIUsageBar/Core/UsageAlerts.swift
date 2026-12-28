import Foundation
import UserNotifications

/// One "you're close to a limit" message.
struct UsageAlert: Equatable {
    let id: String
    let title: String
    let body: String
}

/// Decides when a limit deserves an alert: once at each threshold per window,
/// and again only after that window resets or usage drops well below the threshold.
struct AlertTracker: Codable, Equatable {
    static let thresholds: [Double] = [80, 90]

    private struct Seen: Codable, Equatable {
        var threshold: Double
        var resetsAt: Date?
    }

    private var seen: [String: Seen] = [:]

    mutating func newAlerts(for snapshot: ProviderSnapshot, now: Date = Date()) -> [UsageAlert] {
        var alerts: [UsageAlert] = []
        for window in snapshot.windows {
            let key = "\(snapshot.provider.rawValue)|\(window.label)"
            let expired = seen[key]?.resetsAt.map { $0 <= now } ?? false
            // The 5-point gap stops a reading that hovers around 80% from alerting repeatedly.
            if expired || window.usedPercent < Self.thresholds[0] - 5 { seen[key] = nil }

            if let reset = window.resetsAt, reset <= now { continue }
            guard let reached = Self.thresholds.last(where: { window.usedPercent >= $0 }) else { continue }

            let previous = seen[key]?.threshold ?? 0
            seen[key] = Seen(threshold: max(reached, previous), resetsAt: window.resetsAt)
            guard reached > previous else { continue }

            alerts.append(UsageAlert(
                id: key,
                title: "\(snapshot.provider.displayName): \(Int(window.usedPercent.rounded(.down)))% used",
                body: "\(window.label) limit"
                    + (window.resetsAt.map { ", resets \(ResetFormat.string($0))" } ?? "")
            ))
        }
        return alerts
    }
}

/// Shows the alerts as macOS notifications.
@MainActor
final class UsageNotifier: NSObject, UNUserNotificationCenterDelegate {
    nonisolated static let enabledKey = "alerts.enabled"
    private static let trackerKey = "alerts.tracker"
    private static let expiredKey = "alerts.expiredSignIns"
    private static let signInPrefix = "signin|"

    private var tracker: AlertTracker

    /// UNUserNotificationCenter crashes outside a real .app bundle (`swift run`, tests).
    private var center: UNUserNotificationCenter? {
        Bundle.main.bundleURL.pathExtension == "app" ? .current() : nil
    }

    private var isEnabled: Bool {
        UserDefaults.standard.object(forKey: Self.enabledKey) as? Bool ?? true
    }

    override init() {
        // Saved so a restart doesn't repeat alerts you've already had.
        tracker = UserDefaults.standard.data(forKey: Self.trackerKey)
            .flatMap { try? JSONDecoder().decode(AlertTracker.self, from: $0) } ?? AlertTracker()
        super.init()
        center?.delegate = self
        if isEnabled {
            Task { _ = await requestPermission() }
        }
    }

    /// Asks macOS the first time; afterwards just reports whether notifications are allowed.
    func requestPermission() async -> Bool {
        guard let center else { return false }
        return await withCheckedContinuation { continuation in
            center.requestAuthorization(options: [.alert, .sound]) { @Sendable granted, _ in
                continuation.resume(returning: granted)
            }
        }
    }

    func check(_ snapshots: [ProviderSnapshot]) {
        guard isEnabled, let center else { return }
        let before = tracker
        for snapshot in snapshots where snapshot.status == .ok {
            for alert in tracker.newAlerts(for: snapshot) {
                let content = UNMutableNotificationContent()
                content.title = alert.title
                content.body = alert.body
                content.sound = .default
                center.add(UNNotificationRequest(identifier: alert.id, content: content, trigger: nil),
                           withCompletionHandler: nil)
            }
        }
        if tracker != before {
            UserDefaults.standard.set(try? JSONEncoder().encode(tracker), forKey: Self.trackerKey)
        }
    }

    /// Says once that a website sign-in has expired, and not again until you've signed in.
    func checkSignIn(_ provider: ProviderID, connection: WebSession.Connection) {
        guard isEnabled, let center else { return }
        var told = UserDefaults.standard.stringArray(forKey: Self.expiredKey) ?? []
        if connection == .signedIn, told.contains(provider.rawValue) {
            told.removeAll { $0 == provider.rawValue }
        } else if connection == .expired, !told.contains(provider.rawValue) {
            told.append(provider.rawValue)
            let content = UNMutableNotificationContent()
            content.title = "\(provider.displayName) needs you to sign in again"
            content.body = "Click to open the sign-in window."
            center.add(UNNotificationRequest(identifier: Self.signInPrefix + provider.rawValue,
                                             content: content, trigger: nil),
                       withCompletionHandler: nil)
        } else {
            return
        }
        UserDefaults.standard.set(told, forKey: Self.expiredKey)
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let id = response.notification.request.identifier
        Task { @MainActor in
            guard id.hasPrefix(Self.signInPrefix),
                  let provider = ProviderID(rawValue: String(id.dropFirst(Self.signInPrefix.count))) else { return }
            WebLoginWindow.forProvider(provider)?.show()
        }
        completionHandler()
    }

    /// Show the banner even while the menu or settings window is active.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound])
    }
}
