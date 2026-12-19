import AppKit
import ArgumentParser
import Foundation
import SeemlessKit

/// `seemlessctl agent clipboard`: puts text or an image on the guest's
/// clipboard (clipboard.v1, WP4.5a; docs/06 "Session agent: clipboard"),
/// as the app does while a VM window is frontmost.
struct AgentClipboardCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "clipboard",
        abstract: "Put text or a PNG on the guest's clipboard (Mac → Windows, as the app does), or the Mac clipboard as it is now.")
    @OptionGroup var target: AgentTarget
    @Option(help: "Text to put on the guest's clipboard.") var text: String?
    @Option(help: ArgumentHelp("A PNG (or any image ImageIO reads) to put on the guest's clipboard.", valueName: "file")) var png: String?
    @Flag(help: "Send the Mac clipboard as it is now, with the app's rules (concealed and transient items are refused).")
    var fromPasteboard = false

    func validate() throws {
        let sources = [text != nil || png != nil, fromPasteboard].filter { $0 }.count
        guard sources == 1 else { throw ValidationError("give --text and/or --png, or --from-pasteboard") }
    }

    func run() async throws {
        if target.socket == nil,
           let data = try? Data(contentsOf: target.vm.files.config),
           let config = try? JSONDecoder().decode(VMConfig.self, from: data), !config.allows(.clipboardToGuest) {
            throw ValidationError("VM '\(target.vm.name)' is quarantined without Clipboard Mac → Windows (vm quarantine set clipboardToGuest on)")
        }
        var contents = PasteboardContents()
        if fromPasteboard {
            contents = MacPasteboard.read()
        } else {
            contents.text = text
            if let png {
                let data = try Data(contentsOf: URL(filePath: png))
                if GuestClipboard.isWholePNG(data) { contents.png = data } else { contents.tiff = data }
            }
        }
        guard case .send(let items) = GuestClipboard.decide(contents) else {
            if case .skip(let why) = GuestClipboard.decide(contents) { throw ValidationError("nothing sent: \(why)") }
            return
        }
        let client = try await target.connect()
        defer { Task { await client.close() } }
        let serial = UInt64(Date().timeIntervalSince1970 * 1000)
        let start = ContinuousClock.now
        try await GuestClipboard.send(client, serial: serial, items: items)
        let took = ContinuousClock.now - start
        print("clipboard \(serial): \(GuestClipboard.describe(items)) set in \(took.formatted(.units(allowed: [.milliseconds])))")
    }
}
