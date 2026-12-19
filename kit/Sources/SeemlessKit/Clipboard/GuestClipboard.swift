import Foundation
import ImageIO
import UniformTypeIdentifiers

/// What the Mac clipboard holds, read once (`MacPasteboard.read`), so the
/// rules below can be tested without `NSPasteboard`.
public struct PasteboardContents: Sendable, Equatable {
    /// Every type on the pasteboard's items (UTIs), for the privacy markers.
    public var types: [String]
    /// `public.utf8-plain-text`.
    public var text: String?
    /// `public.png`.
    public var png: Data?
    /// `public.tiff` (screenshots and many apps copy only TIFF).
    public var tiff: Data?

    public init(types: [String] = [], text: String? = nil, png: Data? = nil, tiff: Data? = nil) {
        self.types = types
        self.text = text
        self.png = png
        self.tiff = tiff
    }
}

/// Mac → Windows clipboard rules (clipboard.v1, WP4.5a; docs/06 "Session
/// agent: clipboard"). The same caps as the agent's `clip` crate.
public enum GuestClipboard {
    public static let maxItems = 4
    public static let maxTextBytes = 512 * 1024
    public static let maxPNGBytes = 768 * 1024
    public static let maxTotalBytes = 960 * 1024
    public static let maxImageSide = 16384

    /// nspasteboard.org markers: never sent (password managers).
    public static let concealedType = "org.nspasteboard.ConcealedType"
    public static let transientType = "org.nspasteboard.TransientType"

    /// The decision for one clipboard state.
    public enum Decision: Sendable, Equatable {
        case send([Seemless_V1_ClipboardItem])
        /// Nothing to send, and why (for logs; never the data).
        case skip(String)
    }

    /// What to send for `contents`: text and a PNG within the caps, or why
    /// nothing is sent. Over-long text is left out whole, never cut; an image
    /// that is too big is left out and the text still goes.
    public static func decide(_ contents: PasteboardContents) -> Decision {
        if contents.types.contains(concealedType) { return .skip("concealed (password manager)") }
        if contents.types.contains(transientType) { return .skip("transient") }
        var items: [Seemless_V1_ClipboardItem] = []
        var notes: [String] = []
        if let text = contents.text {
            let bytes = Data(text.utf8)
            if bytes.count > maxTextBytes {
                notes.append("text of \(bytes.count) bytes is over \(maxTextBytes)")
            } else {
                items.append(.with { $0.format = .text; $0.data = bytes })
            }
        }
        if let png = image(contents, notes: &notes) {
            if items.reduce(0, { $0 + $1.data.count }) + png.count <= maxTotalBytes {
                items.append(.with { $0.format = .png; $0.data = png })
            } else {
                notes.append("text and image together are over \(maxTotalBytes) bytes")
            }
        }
        if items.isEmpty { return .skip(notes.isEmpty ? "no text or image" : notes.joined(separator: "; ")) }
        return .send(items)
    }

    /// The PNG to send: the pasteboard's own, else its TIFF converted.
    private static func image(_ contents: PasteboardContents, notes: inout [String]) -> Data? {
        let png: Data
        if let p = contents.png {
            png = p
        } else if let tiff = contents.tiff {
            guard let converted = pngFromImage(tiff) else { notes.append("image not readable"); return nil }
            png = converted
        } else {
            return nil
        }
        guard png.count <= maxPNGBytes else { notes.append("image of \(png.count) bytes is over \(maxPNGBytes)"); return nil }
        guard isWholePNG(png), let size = imageSize(png), size.width <= maxImageSide, size.height <= maxImageSide else {
            notes.append("image is not a usable PNG")
            return nil
        }
        return png
    }

    static let pngSignature = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
    static let pngEnd = Data([0, 0, 0, 0, 0x49, 0x45, 0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82])

    /// A PNG signature at the start and the `IEND` chunk at the end.
    public static func isWholePNG(_ data: Data) -> Bool {
        data.count >= pngSignature.count + pngEnd.count && data.starts(with: pngSignature) && data.suffix(pngEnd.count) == pngEnd
    }

    static func imageSize(_ data: Data) -> (width: Int, height: Int)? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int, let h = props[kCGImagePropertyPixelHeight] as? Int else { return nil }
        return (w, h)
    }

    /// Any image ImageIO reads (TIFF from screenshots), as PNG.
    public static func pngFromImage(_ data: Data) -> Data? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
        guard image.width <= maxImageSide, image.height <= maxImageSide else { return nil }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out as Data
    }

    /// The message for `items`.
    public static func message(serial: UInt64, items: [Seemless_V1_ClipboardItem]) -> Seemless_V1_ClipboardData {
        .with { $0.serial = serial; $0.items = items }
    }

    /// The agent's checks (the mock agent uses them, and tests keep the two
    /// sides alike): nil when `data` would be accepted, else why not.
    public static func refusal(_ data: Seemless_V1_ClipboardData) -> String? {
        if data.serial == 0 { return "serial 0" }
        if data.items.isEmpty { return "no items" }
        if data.items.count > maxItems { return "\(data.items.count) items (at most \(maxItems))" }
        let total = data.items.reduce(0) { $0 + $1.data.count }
        if total > maxTotalBytes { return "\(total) bytes (at most \(maxTotalBytes))" }
        var seen = Set<Int>()
        for item in data.items {
            guard seen.insert(item.format.rawValue).inserted else { return "format \(item.format) twice" }
            switch item.format {
            case .text:
                if item.data.count > maxTextBytes { return "text of \(item.data.count) bytes" }
                if String(data: item.data, encoding: .utf8) == nil { return "text is not UTF-8" }
            case .png:
                if item.data.count > maxPNGBytes { return "image of \(item.data.count) bytes" }
                if !isWholePNG(item.data) { return "image is not a whole PNG" }
            default:
                return "format \(item.format) not supported"
            }
        }
        return nil
    }

    /// For logs: the formats and sizes, never the data.
    public static func describe(_ items: [Seemless_V1_ClipboardItem]) -> String {
        items.map { item in
            switch item.format {
            case .text: "text (\(item.data.count) bytes)"
            case .png: "image (\(item.data.count / 1024) KiB PNG)"
            default: "\(item.format)"
            }
        }.joined(separator: " + ")
    }

    /// Sends `items` to the agent (`ClipboardData` → `Ack`). Throws the
    /// agent's error, or `UNSUPPORTED` when it does not list clipboard.v1.
    public static func send(_ client: AgentClient, serial: UInt64, items: [Seemless_V1_ClipboardItem],
                            timeout: Duration = .seconds(5)) async throws {
        guard await client.negotiated?.capabilities.contains(AgentHandshake.Capability.clipboard) == true else {
            throw AgentError.remote(.unsupported,
                                    "the agent does not offer clipboard.v1 (guest tools older than 0.0.29, or nobody signed in)")
        }
        let reply = try await client.request(.clipboardData(message(serial: serial, items: items)), timeout: timeout)
        guard case .ack = reply.body else { throw AgentError.unexpectedReply(expected: "ack", got: reply.bodyName) }
    }
}

/// When the Mac clipboard goes to which VM (docs/06 "Session agent:
/// clipboard"). Sans-IO: the bridge feeds it the pasteboard's `changeCount`
/// and the VM whose window is frontmost.
///
/// A VM gets a Mac clipboard state once: when it changes while one of the
/// VM's windows is frontmost, or when such a window comes to the front
/// after a change. What the user copied in Windows meanwhile is never
/// overwritten by an older Mac clipboard.
public struct ClipboardWatch: Sendable {
    /// The `changeCount` last delivered to each VM.
    private var delivered: [String: Int] = [:]
    /// Serials for `ClipboardData`, ≠ 0.
    private var serial: UInt64 = 0
    /// What the host wrote to the pasteboard itself (Windows → Mac, later):
    /// never sent back.
    private var ownChange: Int?

    public init() {}

    /// Whether `vm` should get the clipboard at `changeCount` now.
    public func due(vm: String, changeCount: Int) -> Bool {
        guard changeCount != ownChange else { return false }
        return delivered[vm] != changeCount
    }

    /// `vm` got (or is not to get) the clipboard at `changeCount`.
    public mutating func delivered(vm: String, changeCount: Int) {
        delivered[vm] = changeCount
    }

    /// The first time a VM is seen: the clipboard as it is now counts as
    /// delivered only if `sendExisting` is false.
    public mutating func firstSeen(vm: String, changeCount: Int, sendExisting: Bool) {
        guard delivered[vm] == nil, !sendExisting else { return }
        delivered[vm] = changeCount
    }

    /// The host wrote the pasteboard (its new `changeCount`).
    public mutating func wroteOwn(changeCount: Int) {
        ownChange = changeCount
    }

    /// A VM stopped: forget it.
    public mutating func forget(vm: String) {
        delivered[vm] = nil
    }

    public mutating func nextSerial() -> UInt64 {
        serial &+= 1
        if serial == 0 { serial = 1 }
        return serial
    }
}
