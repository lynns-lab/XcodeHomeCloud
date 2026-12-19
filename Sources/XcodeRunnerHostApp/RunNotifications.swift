import AppKit
import UserNotifications

extension HostRun.ID {
    var notificationIdentifier: String { "\(dashboard.uuidString).\(submission.uuidString)" }

    var notificationInfo: [String: String] {
        ["dashboard": dashboard.uuidString, "submission": submission.uuidString]
    }

    init?(notificationInfo info: [AnyHashable: Any]) {
        guard let dashboard = info["dashboard"] as? String, let submission = info["submission"] as? String,
              let dashboardID = UUID(uuidString: dashboard), let submissionID = UUID(uuidString: submission) else { return nil }
        self.init(dashboard: dashboardID, submission: submissionID)
    }
}

struct RunNotification: Equatable, Sendable {
    enum Preference: String, CaseIterable {
        case off, failures, all

        var title: String {
            switch self {
            case .off: "Off"
            case .failures: "Failures and Interruptions"
            case .all: "All Finished Runs"
            }
        }
    }

    let id: HostRun.ID
    let title: String
    let body: String

    init?(preference: Preference, id: HostRun.ID, title: String, action: RunPlan.Action,
          exitCode: Int32?, workflowSkipped: Bool, hasIssue: Bool, isCancelled: Bool, isDetailVisible: Bool) {
        guard preference != .off, action != .archive, !isCancelled, !isDetailVisible else { return nil }
        self.id = id
        self.title = title
        switch exitCode {
        case nil: body = "Could not complete run."
        case 0:
            guard hasIssue || preference == .all else { return nil }
            let outcome = workflowSkipped ? "Skipped" : "Succeeded"
            body = hasIssue ? "\(outcome), but there was a problem with its results." : "\(outcome)."
        case let code?: body = "Failed (exit \(code))."
        }
    }
}

@MainActor
protocol RunNotificationCenter {
    func authorizationStatus() async -> UNAuthorizationStatus
    func requestPermission() async throws -> Bool
    func post(_ notification: RunNotification)
    func deliveredIdentifiers() async -> [String]
    func removeDeliveredNotifications(withIdentifiers identifiers: [String])
}

extension UNUserNotificationCenter: RunNotificationCenter {
    nonisolated func authorizationStatus() async -> UNAuthorizationStatus {
        await notificationSettings().authorizationStatus
    }

    nonisolated func requestPermission() async throws -> Bool {
        try await requestAuthorization(options: [.alert, .sound])
    }

    func post(_ notification: RunNotification) {
        let content = UNMutableNotificationContent()
        content.title = notification.title
        content.body = notification.body
        content.sound = .default
        content.userInfo = notification.id.notificationInfo
        add(UNNotificationRequest(identifier: notification.id.notificationIdentifier, content: content, trigger: nil),
            withCompletionHandler: nil)
    }

    nonisolated func deliveredIdentifiers() async -> [String] {
        await deliveredNotifications().map(\.request.identifier)
    }
}

@MainActor
final class RunNotifications: NSObject, UNUserNotificationCenterDelegate {
    private static let key = "runNotifications"
    private let defaults: UserDefaults
    private let center: any RunNotificationCenter
    private weak var pairing: PairedMacs?
    private var openRun: ((HostRun.ID) -> Void)?
    private var pendingRun: HostRun.ID?
    private var denied = false

    init(center: any RunNotificationCenter, defaults: UserDefaults, pairing: PairedMacs) {
        self.center = center
        self.defaults = defaults
        self.pairing = pairing
    }

    static func install(for pairing: PairedMacs) {
        guard Bundle.main.bundleIdentifier != nil, Bundle.main.bundleURL.pathExtension == "app" else { return }
        let center = UNUserNotificationCenter.current()
        let notifications = RunNotifications(center: center, defaults: .standard, pairing: pairing)
        pairing.dashboardJobs.notifications = notifications
        center.delegate = notifications
    }

    func didFinishLaunching(openRun: @escaping (HostRun.ID) -> Void) {
        self.openRun = openRun
        if let pendingRun {
            self.pendingRun = nil
            openRun(pendingRun)
        }
    }

    var preference: RunNotification.Preference {
        defaults.string(forKey: Self.key).flatMap(RunNotification.Preference.init) ?? .off
    }

    func select(_ preference: RunNotification.Preference) async {
        defaults.set(preference.rawValue, forKey: Self.key)
        guard preference != .off else { return }
        let status = await center.authorizationStatus()
        denied = status == .denied
        if status == .notDetermined, self.preference != .off {
            denied = (try? await center.requestPermission()) == false
        }
    }

    func addMenu(to menu: NSMenu) {
        let submenu = NSMenu(title: "Run Notifications")
        menu.addItem(withTitle: submenu.title, action: nil, keyEquivalent: "").submenu = submenu
        let selected = preference
        for choice in RunNotification.Preference.allCases {
            let item = submenu.addItem(withTitle: choice.title, action: #selector(changePreference(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = choice
            item.state = selected == choice ? .on : .off
        }
        guard selected != .off else { return }
        let separator = NSMenuItem.separator()
        submenu.addItem(separator)
        let message = submenu.addItem(withTitle: "Notifications are off in System Settings.", action: nil, keyEquivalent: "")
        let settings = submenu.addItem(withTitle: "Open Notification Settings…", action: #selector(openSettings), keyEquivalent: "")
        settings.target = self
        let items = [separator, message, settings]
        for item in items { item.isHidden = !denied }
        Task {
            denied = await center.authorizationStatus() == .denied
            for item in items { item.isHidden = !denied }
        }
    }

    @objc private func changePreference(_ item: NSMenuItem) {
        guard let choice = item.representedObject as? RunNotification.Preference else { return }
        Task { await select(choice) }
    }

    @objc private func openSettings() {
        guard let bundleID = Bundle.main.bundleIdentifier,
              let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=\(bundleID)") else { return }
        NSWorkspace.shared.open(url)
    }

    func post(_ notification: RunNotification) async {
        let status = await center.authorizationStatus()
        guard status == .authorized || status == .provisional, shouldPresent(notification.id) else { return }
        center.post(notification)
    }

    func remove(for id: HostRun.ID) {
        center.removeDeliveredNotifications(withIdentifiers: [id.notificationIdentifier])
    }

    func removeAll(for pairingID: HostPairing.ID) {
        Task { [center] in
            let prefix = pairingID.uuidString + "."
            let identifiers = await center.deliveredIdentifiers().filter { $0.hasPrefix(prefix) }
            center.removeDeliveredNotifications(withIdentifiers: identifiers)
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async
        -> UNNotificationPresentationOptions {
        guard let id = HostRun.ID(notificationInfo: notification.request.content.userInfo) else { return [] }
        return await presentationOptions(for: id)
    }

    func presentationOptions(for id: HostRun.ID) -> UNNotificationPresentationOptions {
        shouldPresent(id) ? [.banner, .list] : []
    }

    private func shouldPresent(_ id: HostRun.ID) -> Bool {
        // Unpairing can interrupt a transfer before the host replies to the removal request.
        guard preference != .off, let pairing, !pairing.isShuttingDown, pairing.disconnectingHost != id.dashboard,
              pairing.dashboardHost?.id == id.dashboard || pairing.dashboardJobs.localService?.hostID == id.dashboard else { return false }
        return pairing.dashboardJobs.jobs.first { $0.id == id }?.isDetailVisible == false
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        await respond(to: response.actionIdentifier, userInfo: response.notification.request.content.userInfo)
    }

    nonisolated func respond(to action: String, userInfo: [AnyHashable: Any]) async {
        guard action == UNNotificationDefaultActionIdentifier, let id = HostRun.ID(notificationInfo: userInfo) else { return }
        await open(id)
    }

    private func open(_ id: HostRun.ID) {
        if let openRun { openRun(id) }
        else { pendingRun = id }
    }
}
