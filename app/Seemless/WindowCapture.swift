import AppKit
import SeemlessKit

/// `--capture-window <png>` (AppLaunchArguments): draws the main window,
/// title bar and toolbar included, into a PNG from inside the app, so a
/// layout can be checked on a Mac that grants no Screen Recording.
@MainActor
enum WindowCapture {
    static func run(_ launch: AppLaunchArguments) {
        guard let out = launch.captureWindow else { return }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(launch.captureAfter))
            let window = NSApp.mainWindow ?? NSApp.keyWindow
                ?? NSApp.windows.first { $0.isVisible && $0.styleMask.contains(.titled) }
            guard let view = window?.contentView?.superview ?? window?.contentView else {
                NSLog("Seemless capture: no window to capture")
                return
            }
            guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
            view.cacheDisplay(in: view.bounds, to: rep)
            do {
                try rep.representation(using: .png, properties: [:])?.write(to: out, options: .atomic)
                NSLog("Seemless capture: wrote %@", out.path)
            } catch {
                NSLog("Seemless capture: %@", String(describing: error))
            }
        }
    }
}
