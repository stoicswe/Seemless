import AppKit
import SeemlessKit
@preconcurrency import UserNotifications

/// Posts Windows toasts as Mac notifications (notifications.v1, docs/05
/// "Notifications") from this process: the Seemless app, or a per-app host
/// (whose bundle is named after its program, so the banner shows under
/// `notepad.exe`). Clicks and dismissals come back through `onClick` and
/// `onDismiss` with the toast's VM and id.
@MainActor
final class GuestNotificationPoster: NSObject, UNUserNotificationCenterDelegate {
    static let shared = GuestNotificationPoster()

    struct Ref: Sendable, Equatable {
        var vm: String
        var id: UInt64
        var programKey: String
    }

    var onClick: ((Ref) -> Void)?
    var onDismiss: ((Ref) -> Void)?

    private static let category = "app.seemless.windows-notification"
    private var authorization: Task<Bool, Never>?
    private var installed = false

    /// Makes this the notification centre's delegate (early, so a click that
    /// launched or woke the process is not lost).
    func install() {
        guard !installed else { return }
        installed = true
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        // A custom dismiss action reports dismissals (the guest drops the toast too).
        center.setNotificationCategories([UNNotificationCategory(identifier: Self.category, actions: [], intentIdentifiers: [],
                                                                 options: [.customDismissAction])])
    }

    /// Asks once per process; macOS asks the user the first time per app.
    private func authorized() async -> Bool {
        if let authorization { return await authorization.value }
        let task = Task { @MainActor in
            do {
                let ok = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
                if !ok { NSLog("Seemless: notifications not allowed for %@ (System Settings ▸ Notifications)", Bundle.main.bundleIdentifier ?? "?") }
                return ok
            } catch {
                NSLog("Seemless: notification authorization failed: %@", String(describing: error))
                return false
            }
        }
        authorization = task
        return await task.value
    }

    static func identifier(vm: String, id: UInt64) -> String { "\(vm)\u{1F}\(id)" }

    /// Posts a validated toast. `icon`: a PNG shown beside the text (the
    /// program's icon when Seemless posts; a host's own icon is its app's).
    func post(_ n: GuestNotification, vm: String, icon: Data?) async {
        install()
        guard await authorized() else { return }
        let content = UNMutableNotificationContent()
        content.title = n.programName
        if !n.body.isEmpty {
            content.subtitle = n.title
            content.body = n.body
        } else {
            content.body = n.title
        }
        content.sound = .default
        content.categoryIdentifier = Self.category
        content.threadIdentifier = "\(vm)\u{1F}\(n.programKey.isEmpty ? n.appKey : n.programKey)"
        content.userInfo = ["vm": vm, "id": String(n.id), "programKey": n.programKey]
        if let icon, let attachment = Self.attachment(icon, name: "\(n.id)") {
            content.attachments = [attachment]
        }
        let request = UNNotificationRequest(identifier: Self.identifier(vm: vm, id: n.id), content: content, trigger: nil)
        do {
            try await UNUserNotificationCenter.current().add(request)
        } catch {
            NSLog("Seemless: couldn't post notification %llu: %@", n.id, String(describing: error))
        }
    }

    /// The toast left Windows.
    func withdraw(vm: String, id: UInt64) {
        let ident = Self.identifier(vm: vm, id: id)
        let center = UNUserNotificationCenter.current()
        center.removeDeliveredNotifications(withIdentifiers: [ident])
        center.removePendingNotificationRequests(withIdentifiers: [ident])
    }

    /// A copy of the PNG in a private temporary folder (macOS moves
    /// attachment files into its own store).
    private static func attachment(_ png: Data, name: String) -> UNNotificationAttachment? {
        let dir = FileManager.default.temporaryDirectory.appending(path: "seemless-notification-icons", directoryHint: .isDirectory)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let file = dir.appending(path: "\(UUID().uuidString)-\(name).png")
            try png.write(to: file, options: .atomic)
            return try UNNotificationAttachment(identifier: name, url: file, options: [UNNotificationAttachmentOptionsTypeHintKey: "public.png"])
        } catch {
            return nil
        }
    }

    // MARK: UNUserNotificationCenterDelegate

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        // Show the banner even while this app is in front (a host's window often is).
        completionHandler([.banner, .list, .sound])
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        let info = response.notification.request.content.userInfo
        let action = response.actionIdentifier
        guard let vm = info["vm"] as? String, let idText = info["id"] as? String, let id = UInt64(idText) else {
            completionHandler()
            return
        }
        let ref = Ref(vm: vm, id: id, programKey: info["programKey"] as? String ?? "")
        completionHandler()
        Task { @MainActor in
            switch action {
            case UNNotificationDefaultActionIdentifier: self.onClick?(ref)
            case UNNotificationDismissActionIdentifier: self.onDismiss?(ref)
            default: break
            }
        }
    }
}
