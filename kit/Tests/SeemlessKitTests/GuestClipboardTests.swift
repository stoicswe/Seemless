import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import SeemlessKit

// Mac → Windows clipboard (clipboard.v1, WP4.5a; docs/06 "Session agent: clipboard").

private func image(width: Int, height: Int, type: UTType) -> Data {
    let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
    let out = NSMutableData()
    let dest = CGImageDestinationCreateWithData(out, type.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, ctx.makeImage()!, nil)
    CGImageDestinationFinalize(dest)
    return out as Data
}

private func items(_ d: GuestClipboard.Decision) -> [Seemless_V1_ClipboardItem] {
    if case .send(let i) = d { return i }
    return []
}

private func skipped(_ d: GuestClipboard.Decision) -> String? {
    if case .skip(let why) = d { return why }
    return nil
}

/// A mock agent on a short socket path, and a client that speaks clipboard.v1.
private func withMock(capabilities: [String] = ["core.v1", "clipboard.v1"],
                      _ body: (AgentClient, MockAgent) async throws -> Void) async throws {
    let dir = URL(filePath: "/tmp/slc-\(UUID().uuidString.prefix(6))", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let socket = dir.appending(path: "agent.sock")
    var script = MockAgentScript()
    script.capabilities = capabilities
    let mock = MockAgent(script: script)
    let server = Task { try await mock.serve(socket: socket) }
    var opts = AgentClient.Options(capabilities: ["core.v1", "clipboard.v1"])
    opts.helloTimeout = .seconds(5)
    let client: AgentClient
    do {
        client = try await AgentClient.connect(socket: socket, options: opts, connectTimeout: .seconds(5))
    } catch {
        server.cancel()
        throw error
    }
    do {
        try await body(client, mock)
    } catch {
        await client.close()
        _ = try? await server.value
        throw error
    }
    await client.close()
    try await server.value
}

@Suite struct GuestClipboardTests {
    @Test func textIsSentWhole() {
        let i = items(GuestClipboard.decide(PasteboardContents(types: ["public.utf8-plain-text"], text: "héllo\nwörld")))
        #expect(i.count == 1)
        #expect(i[0].format == .text)
        #expect(String(data: i[0].data, encoding: .utf8) == "héllo\nwörld")
        #expect(GuestClipboard.refusal(GuestClipboard.message(serial: 1, items: i)) == nil)
        #expect(GuestClipboard.describe(i) == "text (13 bytes)")
    }

    @Test func passwordManagersAreNeverSent() {
        let secret = PasteboardContents(types: ["public.utf8-plain-text", GuestClipboard.concealedType], text: "hunter2")
        #expect(skipped(GuestClipboard.decide(secret)) == "concealed (password manager)")
        let transient = PasteboardContents(types: [GuestClipboard.transientType, "public.utf8-plain-text"], text: "otp 123456")
        #expect(skipped(GuestClipboard.decide(transient)) == "transient")
    }

    @Test func overLongTextIsLeftOutNotCut() {
        let long = String(repeating: "a", count: GuestClipboard.maxTextBytes + 1)
        #expect(skipped(GuestClipboard.decide(PasteboardContents(text: long)))?.contains("is over 524288") == true)
        let max = String(repeating: "é", count: GuestClipboard.maxTextBytes / 2)
        #expect(items(GuestClipboard.decide(PasteboardContents(text: max))).first?.data.count == GuestClipboard.maxTextBytes)
        // The image still goes when the text is too long.
        let png = image(width: 4, height: 4, type: .png)
        #expect(items(GuestClipboard.decide(PasteboardContents(text: long, png: png))).map(\.format) == [.png])
    }

    @Test func imagesArePNG() throws {
        let png = image(width: 20, height: 10, type: .png)
        let i = items(GuestClipboard.decide(PasteboardContents(text: "caption", png: png)))
        #expect(i.map(\.format) == [.text, .png])
        #expect(i[1].data == png)
        // TIFF only (screenshots): converted.
        let tiff = image(width: 20, height: 10, type: .tiff)
        let converted = try #require(items(GuestClipboard.decide(PasteboardContents(tiff: tiff))).first)
        #expect(converted.format == .png)
        #expect(GuestClipboard.isWholePNG(converted.data))
        #expect(GuestClipboard.imageSize(converted.data)! == (20, 10))
        #expect(GuestClipboard.refusal(GuestClipboard.message(serial: 2, items: [converted])) == nil)
        // Not an image, or a cut PNG: nothing.
        #expect(skipped(GuestClipboard.decide(PasteboardContents(tiff: Data("nope".utf8)))) == "image not readable")
        #expect(skipped(GuestClipboard.decide(PasteboardContents(png: png.dropLast(3)))) == "image is not a usable PNG")
        #expect(skipped(GuestClipboard.decide(PasteboardContents(types: ["public.url"]))) == "no text or image")
    }

    @Test func bigImagesAreLeftOut() {
        // Noise does not compress: well over 768 KiB as PNG.
        let side = 600
        var bytes = [UInt8](repeating: 0, count: side * side * 4)
        var x: UInt32 = 1
        for i in bytes.indices { x = x &* 1_664_525 &+ 1_013_904_223; bytes[i] = UInt8(truncatingIfNeeded: x >> 24) }
        let ctx = CGContext(data: &bytes, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        let out = NSMutableData()
        let dest = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, ctx.makeImage()!, nil)
        CGImageDestinationFinalize(dest)
        let png = out as Data
        #expect(png.count > GuestClipboard.maxPNGBytes)
        let d = GuestClipboard.decide(PasteboardContents(text: "still here", png: png))
        #expect(items(d).map(\.format) == [.text])
        #expect(skipped(GuestClipboard.decide(PasteboardContents(png: png)))?.contains("is over 786432") == true)
    }

    @Test func refusalMatchesTheAgent() {
        let text = Seemless_V1_ClipboardItem.with { $0.format = .text; $0.data = Data("x".utf8) }
        #expect(GuestClipboard.refusal(.with { $0.serial = 0; $0.items = [text] }) == "serial 0")
        #expect(GuestClipboard.refusal(.with { $0.serial = 1 }) == "no items")
        #expect(GuestClipboard.refusal(.with { $0.serial = 1; $0.items = [text, text] }) == "format text twice")
        #expect(GuestClipboard.refusal(.with { $0.serial = 1; $0.items = Array(repeating: text, count: 5) }) == "5 items (at most 4)")
        let bad = Seemless_V1_ClipboardItem.with { $0.format = .text; $0.data = Data([0xFF, 0xFE]) }
        #expect(GuestClipboard.refusal(.with { $0.serial = 1; $0.items = [bad] }) == "text is not UTF-8")
        let html = Seemless_V1_ClipboardItem.with { $0.format = .html; $0.data = Data("<b>".utf8) }
        #expect(GuestClipboard.refusal(.with { $0.serial = 1; $0.items = [html] }) == "format html not supported")
    }

    @Test func watchSendsEachMacClipboardOncePerVM() {
        var w = ClipboardWatch()
        // A VM seen for the first time gets what was copied before it started only if asked.
        w.firstSeen(vm: "a", changeCount: 10, sendExisting: false)
        #expect(!w.due(vm: "a", changeCount: 10))
        w.firstSeen(vm: "b", changeCount: 10, sendExisting: true)
        #expect(w.due(vm: "b", changeCount: 10))
        w.delivered(vm: "b", changeCount: 10)
        #expect(!w.due(vm: "b", changeCount: 10), "coming back to the VM does not resend")
        // A copy on the Mac: each VM gets it once, when its window is in front.
        #expect(w.due(vm: "a", changeCount: 11) && w.due(vm: "b", changeCount: 11))
        w.delivered(vm: "a", changeCount: 11)
        #expect(!w.due(vm: "a", changeCount: 11))
        #expect(w.due(vm: "b", changeCount: 11))
        // What the host wrote itself (Windows → Mac, later) never goes back.
        w.wroteOwn(changeCount: 12)
        #expect(!w.due(vm: "a", changeCount: 12))
        w.forget(vm: "a")
        #expect(w.due(vm: "a", changeCount: 11))
        #expect(w.nextSerial() == 1 && w.nextSerial() == 2)
    }

    @Test func displayPreferenceDefaultsOn() throws {
        #expect(DisplayPreferences().clipboard)
        let old = try JSONDecoder().decode(DisplayPreferences.self, from: Data(#"{"notifications": false}"#.utf8))
        #expect(old.clipboard)
        var p = DisplayPreferences()
        p.clipboard = false
        let back = try JSONDecoder().decode(DisplayPreferences.self, from: JSONEncoder().encode(p))
        #expect(!back.clipboard)
    }

    @Test func roundTripThroughTheMockAgent() async throws {
        try await withMock { client, mock in
            let i = items(GuestClipboard.decide(PasteboardContents(text: "from the Mac")))
            try await GuestClipboard.send(client, serial: 9, items: i)
            let got = await mock.clipboard
            #expect(got?.serial == 9)
            #expect(got?.items.first.map { String(decoding: $0.data, as: UTF8.self) } == "from the Mac")
            // The agent refuses a bad message and keeps its clipboard.
            await #expect(throws: AgentError.self) {
                try await GuestClipboard.send(client, serial: 0, items: i)
            }
            #expect(await mock.clipboard?.serial == 9)
        }
    }

    @Test func oldAgentsAreNotAsked() async throws {
        try await withMock(capabilities: ["core.v1"]) { client, mock in
            await #expect(throws: AgentError.self) {
                try await GuestClipboard.send(client, serial: 1, items: [.with { $0.format = .text; $0.data = Data("x".utf8) }])
            }
            #expect(await mock.clipboard == nil)
        }
    }
}
