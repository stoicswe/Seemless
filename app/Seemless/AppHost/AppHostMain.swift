import AppKit
import SeemlessKit

/// Host mode (WP6.8, docs/05 "Per-app host processes"): the same binary as
/// Seemless, started from a generated bundle named after one Windows program
/// (`notepad.exe`). It shows that program's Zen windows as its own, so the
/// program has its own Cmd-Tab entry, Dock tile and icon. Frames come from
/// its own `DisplayClient`; the agent and input go through the main app's
/// relays. It quits when its session ends (the main app closed the relay,
/// the VM stopped, or the main app went away).
enum AppHostMain {
    /// True when this process was started from a generated host bundle.
    static var isHostBundle: Bool {
        Bundle.main.object(forInfoDictionaryKey: AppHostBundle.marker) as? Bool == true
    }

    @MainActor
    static func run() -> Never {
        // Started from Finder or Spotlight, without the main app: nothing to show.
        guard let launch = try? AppHostLaunch.parse(CommandLine.arguments) else {
            NSLog("SeemlessAppHost: started without launch arguments; quitting")
            exit(0)
        }
        ZenDiagnostics.stats = launch.zenStats
        ZenDiagnostics.benchOut = launch.zenBenchOut.map { URL(filePath: $0, directoryHint: .isDirectory) }
        let app = NSApplication.shared
        let delegate = AppHostDelegate(launch: launch)
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        app.run()
        exit(0)
    }
}

@MainActor
final class AppHostDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let launch: AppHostLaunch
    private var session: ZenSession?
    private var ending = false
    private var parentWatch: DispatchSourceProcess?
    private let windowMenu = NSMenu(title: "Window")
    private var name: String { AppHostIdentity.displayName(forAppKey: launch.appKey) }

    init(launch: AppHostLaunch) {
        self.launch = launch
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Before anything else, so a click on one of this host's banners is not lost.
        let poster = GuestNotificationPoster.shared
        poster.install()
        poster.onClick = { [weak self] ref in self?.notificationClicked(ref) }
        poster.onDismiss = { [weak self] ref in self?.notificationDismissed(ref) }
        NSApp.mainMenu = makeMenu()
        NSApp.windowsMenu = windowMenu
        watchParent()
        Task { await start() }
    }

    private func start() async {
        var options = ZenSession.Options()
        options.showOnly = launch.appKey
        options.qmpSocket = URL(filePath: launch.qmpSocket)
        options.drivesDisplaySize = false
        options.activateOnFirstWindow = launch.activate
        options.keyboard = launch.keyboard ?? .mac
        options.windowsKey = launch.windowsKey ?? false
        do {
            let s = try await ZenSession.start(vm: launch.vm, run: RunPaths(directory: URL(filePath: launch.runDirectory, directoryHint: .isDirectory)),
                                               agentSocket: URL(filePath: launch.agentSocket),
                                               pointsPerPixel: CGFloat(launch.pointsPerPixel), options: options)
            s.onNotificationEvent = { [weak self] body in self?.notificationEvent(body) }
            s.onEnd = { [weak self] _, reason in
                if let reason { NSLog("SeemlessAppHost %@: %@", self?.name ?? "", reason) }
                self?.quitNow()
            }
            session = s
            Task { await minimizeTest(s) }
            await fetchIcon(s)
        } catch {
            NSLog("SeemlessAppHost %@: couldn't start: %@", name, String(describing: error))
            quitNow()
        }
    }

    /// The main app is gone (crashed or quit): so is Zen.
    private func watchParent() {
        let source = DispatchSource.makeProcessSource(identifier: launch.parentPID, eventMask: .exit, queue: .main)
        source.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.quitNow() } }
        source.resume()
        parentWatch = source
        if kill(launch.parentPID, 0) != 0 && errno == ESRCH { quitNow() }
    }

    private func quitNow() {
        guard !ending else { return }
        ending = true
        session?.stop()
        NSApp.terminate(nil)
    }

    /// Developer check without UI automation: Settings ▸ Developer ▸
    /// "Minimise test" (s seconds, `launch.minimizeTest`) Dock-minimises the
    /// host's first window after s seconds and restores it s seconds later
    /// (the Mac-side path: `windowDidMiniaturize` → `WindowCommand`).
    private func minimizeTest(_ s: ZenSession) async {
        guard let delay = launch.minimizeTest else { return }
        try? await Task.sleep(for: .seconds(delay))
        guard let w = s.zenWindows.filter({ $0.isVisible && $0.info.ownerID == 0 }).min(by: { $0.guestID < $1.guestID }) else { return }
        NSLog("SeemlessAppHost %@: test: minimising window %llu", name, w.guestID)
        w.miniaturize(nil)
        try? await Task.sleep(for: .seconds(delay))
        NSLog("SeemlessAppHost %@: test: restoring window %llu (minimised: %d)", name, w.guestID, w.isMiniaturized ? 1 : 0)
        w.deminiaturize(nil)
    }

    // MARK: Notifications (notifications.v1, docs/05 "Notifications")

    /// The main app gives this host only its own program's toasts, already
    /// validated; they are checked again before macOS shows them under
    /// this host's name and icon.
    private func notificationEvent(_ body: Seemless_V1_Envelope.OneOf_Body) {
        switch body {
        case .notification(let raw):
            guard let n = try? GuestNotifications.validate(raw) else { return }
            Task { await GuestNotificationPoster.shared.post(n, vm: launch.vm, icon: nil) }
        case .notificationRemoved(let r):
            GuestNotificationPoster.shared.withdraw(vm: launch.vm, id: r.id)
        default:
            break
        }
    }

    /// One of this host's banners was clicked: its window comes forward and
    /// the guest opens the toast's sender.
    private func notificationClicked(_ ref: GuestNotificationPoster.Ref) {
        guard ref.vm == launch.vm, let session else { return }
        session.bringForward(appKey: launch.appKey)
        Task {
            do { _ = try await session.agentRequest(.activateNotification(.with { $0.id = ref.id })) } catch {
                NSLog("SeemlessAppHost %@: ActivateNotification %llu: %@", name, ref.id, String(describing: error))
            }
        }
    }

    private func notificationDismissed(_ ref: GuestNotificationPoster.Ref) {
        guard ref.vm == launch.vm, let session else { return }
        Task { _ = try? await session.agentRequest(.dismissNotification(.with { $0.id = ref.id })) }
    }

    // MARK: Icon

    /// The program's icon from the agent (`GetIcon` → `IconImage`), checked
    /// by `AppHostIcon`. Kept beside the bundle for the next launch (the
    /// broker usually fetched it before the first one). Without an answer
    /// (an agent before 0.0.11) the bundle's icon stays.
    private func fetchIcon(_ s: ZenSession) async {
        var iconID: UInt64 = 0
        for _ in 0..<40 where iconID == 0 {
            iconID = s.zenWindows.first(where: { $0.info.iconID != 0 })?.info.iconID ?? 0
            if iconID == 0 { try? await Task.sleep(for: .milliseconds(250)) }
        }
        guard iconID != 0 else { return }
        do {
            let reply = try await s.agentRequest(.getIcon(.with { $0.iconID = iconID; $0.size = AppHostIcon.requestSize }))
            guard case .iconImage(let icon) = reply.body, icon.iconID == iconID else { return }
            let layout = StorageLayout(root: storageRoot())
            let cache = AppHostBundle.iconCache(AppHostIdentity(vm: launch.vm, appKey: launch.appKey), layout: layout)
            let image = try AppHostIcon.save(png: icon.png, to: cache)
            NSApp.applicationIconImage = NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
        } catch {
            NSLog("SeemlessAppHost %@: no icon from the agent: %@", name, String(describing: error))
        }
    }

    /// The storage root: the bundle lives at `<root>/app-hosts/<vm>/<hash>/<name>.app`.
    private func storageRoot() -> URL {
        var url = Bundle.main.bundleURL
        for _ in 0..<4 { url.deleteLastPathComponent() }
        return url
    }

    // MARK: App behaviour

    /// Clicking the Dock tile with every window minimised restores the front one.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        let windows = session?.zenWindows ?? []
        if !windows.contains(where: { $0.isVisible && !$0.isMiniaturized }),
           let w = NSApp.orderedWindows.compactMap({ $0 as? ZenWindow }).first(where: \.isMiniaturized)
            ?? windows.first(where: \.isMiniaturized) {
            w.deminiaturize(nil)
        }
        return false
    }

    /// Quit asks the program to close each of its windows (`WM_CLOSE`, so
    /// save prompts appear). The host quits when the main app sees them gone.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !ending, let session, !session.zenWindows.isEmpty else { return .terminateNow }
        for w in session.zenWindows where w.info.ownerID == 0 { w.performClose(nil) }
        return .terminateCancel
    }

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let menu = NSMenu()
        addWindowItems(to: menu)
        return menu
    }

    // MARK: Menus

    private func makeMenu() -> NSMenu {
        let main = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu(title: name)
        appMenu.addItem(withTitle: "Hide \(name)", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let others = appMenu.addItem(withTitle: "Hide Others", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        others.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(withTitle: "Show All", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit \(name)", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        main.addItem(appItem)

        let fileItem = NSMenuItem()
        let file = NSMenu(title: "File")
        file.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        fileItem.submenu = file
        main.addItem(fileItem)

        // Game mode (WP7.1): the usual way out of (and back into) full
        // screen. NSWindow enables it only for a game's window and names it
        // Enter/Exit Full Screen itself.
        let viewItem = NSMenuItem()
        let view = NSMenu(title: "View")
        let full = view.addItem(withTitle: "Enter Full Screen", action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "f")
        full.keyEquivalentModifierMask = [.command, .control]
        viewItem.submenu = view
        main.addItem(viewItem)

        let windowItem = NSMenuItem()
        windowMenu.delegate = self
        windowItem.submenu = windowMenu
        main.addItem(windowItem)
        return main
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === windowMenu else { return }
        menu.removeAllItems()
        menu.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        menu.addItem(withTitle: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        menu.addItem(.separator())
        addWindowItems(to: menu)
        menu.addItem(.separator())
        menu.addItem(withTitle: "Bring All to Front", action: #selector(NSApplication.arrangeInFront(_:)), keyEquivalent: "")
    }

    private func addWindowItems(to menu: NSMenu) {
        for w in (session?.zenWindows ?? []).sorted(by: { $0.guestID < $1.guestID }) where w.isVisible || w.isMiniaturized {
            let item = NSMenuItem(title: w.title.isEmpty ? name : w.title, action: #selector(showWindow(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = w
            item.state = w.isKeyWindow ? .on : .off
            menu.addItem(item)
        }
    }

    @objc private func showWindow(_ sender: NSMenuItem) {
        guard let w = sender.representedObject as? ZenWindow else { return }
        if w.isMiniaturized { w.deminiaturize(nil) }
        NSApp.activate()
        w.makeKeyAndOrderFront(nil)
    }
}
