import CoreGraphics
import Foundation

/// Windows' monitor resolution for a VM (`vms/<name>/display.json`
/// `resolution`; VM Settings ▸ Display, `seemlessctl vm set --resolution`).
///
/// `auto` (the default, owner 2026-12-15) follows the Mac's built-in display
/// (`HostDisplay.autoTarget`): its points with standard scaling, its pixels
/// with Retina scaling, so a 1512×982 pt Retina panel gives Windows 1512×982
/// or 3024×1964. `fixed` is a resolution the person picked instead. Applied
/// when the VM starts (the virtual monitor's preferred mode) and by Zen;
/// docs/05 "Monitor resolution".
public enum DisplayResolution: Sendable, Equatable, Hashable, Codable, CustomStringConvertible {
    case auto
    case fixed(width: Int, height: Int)

    public enum ParseError: Error, Equatable, CustomStringConvertible {
        case format(String)
        case outOfRange(width: Int, height: Int)
        case unaligned(width: Int, height: Int)

        public var description: String {
            switch self {
            case .format(let s):
                "“\(s)” is not a resolution: use auto or WIDTHxHEIGHT, e.g. 1920x1080"
            case .outOfRange(let w, let h):
                "\(w)x\(h) is outside \(DisplayResize.minimum.width)x\(DisplayResize.minimum.height)…\(DisplayResize.maximum.width)x\(DisplayResize.maximum.height)"
            case .unaligned(let w, let h):
                "\(w)x\(h): the width must be a multiple of 8 and the height even"
            }
        }
    }

    /// `auto`, or `WIDTHxHEIGHT` (`x`, `X` or `×`). The size must lie within
    /// `DisplayResize`'s limits, width a multiple of 8 and height even (the
    /// rule every guest size request follows).
    public init(parsing text: String) throws {
        let s = text.trimmingCharacters(in: .whitespaces).lowercased()
        if s == "auto" { self = .auto; return }
        let parts = s.split(whereSeparator: { $0 == "x" || $0 == "×" })
        guard parts.count == 2, let w = Int(parts[0]), let h = Int(parts[1]) else { throw ParseError.format(text) }
        guard (DisplayResize.minimum.width...DisplayResize.maximum.width).contains(w),
              (DisplayResize.minimum.height...DisplayResize.maximum.height).contains(h)
        else { throw ParseError.outOfRange(width: w, height: h) }
        guard w % 8 == 0, h % 2 == 0 else { throw ParseError.unaligned(width: w, height: h) }
        self = .fixed(width: w, height: h)
    }

    public var description: String {
        switch self {
        case .auto: "auto"
        case .fixed(let w, let h): "\(w)x\(h)"
        }
    }

    public var isAuto: Bool { self == .auto }

    /// Common resolutions offered in VM Settings besides Auto (all valid).
    public static let presets: [DisplayResolution] = [
        (1280, 720), (1280, 800), (1440, 900), (1600, 900), (1680, 1050), (1920, 1080),
        (1920, 1200), (2560, 1440), (2560, 1600), (3840, 2160),
    ].map { .fixed(width: $0.0, height: $0.1) }

    public init(from decoder: Decoder) throws {
        let s = try decoder.singleValueContainer().decode(String.self)
        self = try DisplayResolution(parsing: s)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(description)
    }
}

/// One Mac display, as `auto` needs it.
public struct HostDisplay: Sendable, Equatable {
    public var id: UInt32
    /// Size in points (the "looks like" resolution).
    public var points: CGSize
    /// Size in backing pixels.
    public var pixels: CGSize
    /// Physical size; zero when the display doesn't report one.
    public var millimetres: CGSize
    public var isBuiltin: Bool
    /// The main display (menu bar).
    public var isMain: Bool

    public init(id: UInt32 = 0, points: CGSize, pixels: CGSize, millimetres: CGSize = .zero,
                isBuiltin: Bool, isMain: Bool) {
        self.id = id
        self.points = points
        self.pixels = pixels
        self.millimetres = millimetres
        self.isBuiltin = isBuiltin
        self.isMain = isMain
    }

    /// Backing pixels per point (2 on Retina panels).
    public var backingScale: CGFloat { points.width > 0 ? max(1, pixels.width / points.width) : 1 }

    /// The display `auto` follows: the built-in one while it is on (lid
    /// open), otherwise the main display, otherwise the first. An external
    /// display never wins over the built-in one; pick a resolution for it.
    public static func autoTarget(_ displays: [HostDisplay]) -> HostDisplay? {
        displays.first(where: \.isBuiltin) ?? displays.first(where: \.isMain) ?? displays.first
    }

    /// The Mac's active displays (CoreGraphics; works in `seemlessctl` too).
    /// Empty without a window server session.
    public static func current() -> [HostDisplay] {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &ids, &count) == .success else { return [] }
        let main = CGMainDisplayID()
        return ids.prefix(Int(count)).compactMap { id in
            // A mirror shows another display's picture: not a display of its own.
            if CGDisplayIsInMirrorSet(id) != 0, CGDisplayMirrorsDisplay(id) != kCGNullDirectDisplay { return nil }
            let bounds = CGDisplayBounds(id).size
            guard bounds.width > 0, bounds.height > 0 else { return nil }
            var pixels = bounds
            if let mode = CGDisplayCopyDisplayMode(id) {
                pixels = CGSize(width: mode.pixelWidth, height: mode.pixelHeight)
            }
            return HostDisplay(id: id, points: bounds, pixels: pixels, millimetres: CGDisplayScreenSize(id),
                               isBuiltin: CGDisplayIsBuiltin(id) != 0, isMain: id == main)
        }
    }
}

/// A guest display size with the physical size for its EDID (zero: unknown).
public struct GuestDisplayTarget: Sendable, Equatable {
    public var width: Int
    public var height: Int
    public var widthMM: Int
    public var heightMM: Int

    public init(width: Int, height: Int, widthMM: Int = 0, heightMM: Int = 0) {
        self.width = width
        self.height = height
        self.widthMM = widthMM
        self.heightMM = heightMM
    }

    public var size: (width: Int, height: Int) { (width, height) }

    /// What `resolution` asks of the guest. `auto`: the target display's
    /// points (standard scaling) or pixels (Retina), aligned like every
    /// request, with the display's physical size, so Windows picks the scale
    /// the panel needs; nil when there is no display to follow (the VM then
    /// starts at QEMU's default). `fixed`: that size, its physical size the
    /// part of the target display it would fill (letterboxed full screen).
    public static func resolve(_ resolution: DisplayResolution, scaling: DisplayScaling,
                               displays: [HostDisplay]) -> GuestDisplayTarget? {
        let display = HostDisplay.autoTarget(displays)
        switch resolution {
        case .auto:
            guard let display else { return nil }
            let s = DisplayResize.guestSize(forContent: display.points,
                                            pixelsPerPoint: scaling.pixelsPerPoint(backingScale: display.backingScale))
            return GuestDisplayTarget(width: s.width, height: s.height,
                                      widthMM: Int(display.millimetres.width.rounded()),
                                      heightMM: Int(display.millimetres.height.rounded()))
        case .fixed(let w, let h):
            guard let display, display.millimetres.width > 0, display.millimetres.height > 0 else {
                return GuestDisplayTarget(width: w, height: h)
            }
            let mmPerPixel = min(display.millimetres.width / CGFloat(w), display.millimetres.height / CGFloat(h))
            return GuestDisplayTarget(width: w, height: h,
                                      widthMM: max(1, Int((CGFloat(w) * mmPerPixel).rounded())),
                                      heightMM: max(1, Int((CGFloat(h) * mmPerPixel).rounded())))
        }
    }

    /// The guest size game mode asks for when it resizes (WP7.1): with
    /// `auto` the size of the screen the game goes full screen on; a picked
    /// resolution is kept (the game is letterboxed instead).
    public static func gameSize(_ resolution: DisplayResolution, screen: CGSize,
                                pointsPerPixel: CGFloat) -> (width: Int, height: Int) {
        switch resolution {
        case .auto: ZenLetterbox.guestDisplaySize(forScreen: screen, pointsPerPixel: pointsPerPixel)
        case .fixed(let w, let h): (w, h)
        }
    }
}

extension ZenGeometry {
    /// The display Zen asks for outside game mode (before atlas growth): the
    /// VM's resolution (auto: the built-in display's full size, docs/05
    /// "Monitor resolution"). With no Mac display to follow, the usable
    /// area plus the taskbar, as before resolutions existed.
    public static func baseDisplay(resolution: DisplayResolution, scaling: DisplayScaling, displays: [HostDisplay],
                                   usableArea: CGSize, pointsPerPixel: CGFloat) -> GuestDisplayTarget {
        if let t = GuestDisplayTarget.resolve(resolution, scaling: scaling, displays: displays) { return t }
        let s = guestDisplaySize(forUsableArea: usableArea, pointsPerPixel: pointsPerPixel)
        return GuestDisplayTarget(width: s.width, height: s.height)
    }
}

/// Asking until Windows takes a size: the VM start's own request
/// (`seemlessctl vm run --export-display`), Zen's request at its start and
/// the desktop window's picked resolution.
/// Windows restores the mode it saved for the monitor at boot and ignores
/// the boot-time preferred mode, and it ignores requests until its session
/// has settled (p2, viogpu3d v0.6, 2026-12-15: requests at the logon screen
/// and 15 s after the agent answered did nothing; one later worked). So once
/// the guest's own driver draws (a GL scanout), the resolution is asked for,
/// and asked again when Windows sets another mode or `retryAfter` passes
/// without the target, at most `maxRequests` times. A guest that sets
/// another size after it took ours (a game, Windows' Settings) is left alone.
public struct DisplayStartSize: Sendable {
    /// Frame source of a scanout the guest's 3D driver draws (`DisplayFrame.source`).
    public static let driverSource: UInt32 = 2
    public static let maxRequests = 6
    public static let retryAfter: TimeInterval = 20

    public let target: GuestDisplayTarget
    public private(set) var requests = 0
    /// Scanout generation and time when we last asked.
    private var askedAt: (generation: UInt32, time: TimeInterval)?
    public private(set) var done = false

    public init(target: GuestDisplayTarget) { self.target = target }

    /// After a request the caller already sent at `generation`, `now`.
    public init(target: GuestDisplayTarget, askedAt generation: UInt32, now: TimeInterval) {
        self.target = target
        requests = 1
        askedAt = (generation, now)
    }

    /// What to send for the current request. QEMU passes a request on only
    /// when it differs from the last one (`dpy_set_ui_info`), so every
    /// second ask announces a physical height 1 mm taller (no visible effect).
    public var request: GuestDisplayTarget {
        var t = target
        if requests % 2 == 0, t.heightMM > 0 { t.heightMM += 1 }
        return t
    }

    /// One look at the display at `now` (seconds): true means send
    /// `request` now. Only the guest driver's scanout counts (firmware and
    /// Windows' basic display driver ignore requests).
    public mutating func observe(frameSource: UInt32?, width: Int, height: Int, generation: UInt32,
                                 now: TimeInterval) -> Bool {
        guard !done, frameSource == Self.driverSource else { return false }
        if (width, height) == target.size { done = true; return false }
        if let last = askedAt, last.generation == generation, now - last.time < Self.retryAfter { return false }
        guard requests < Self.maxRequests else { done = true; return false }
        requests += 1
        askedAt = (generation, now)
        return true
    }

    /// Watches up to `timeout`; returns how many requests were sent and
    /// whether the guest reached the target.
    public static func apply(_ target: GuestDisplayTarget, run: RunPaths, timeout: Duration = .seconds(300),
                             poll: Duration = .seconds(2), log: (String) -> Void = { _ in }) async -> Bool {
        var state = DisplayStartSize(target: target)
        let started = ContinuousClock.now
        let deadline = started + timeout
        var client: DisplayClient?
        defer { client?.close() }
        while ContinuousClock.now < deadline, !Task.isCancelled, !state.done {
            if client == nil { client = try? DisplayClient(run: run) }
            if let c = client, let f = c.latestFrame() {
                let sc = c.scanout()
                if state.observe(frameSource: f.source, width: sc?.width ?? f.width, height: sc?.height ?? f.height,
                                 generation: sc?.generation ?? f.generation,
                                 now: Double((ContinuousClock.now - started).components.seconds)) {
                    do {
                        let r = state.request
                        try c.requestSize(width: r.width, height: r.height, widthMM: r.widthMM, heightMM: r.heightMM)
                        log("display: Windows is at \(sc?.width ?? f.width)x\(sc?.height ?? f.height); asked for \(target.width)x\(target.height)")
                    } catch {
                        log("display: size request failed: \(error)")
                        return false
                    }
                }
            }
            if state.done { break }
            try? await Task.sleep(for: poll)
        }
        if let c = client, let sc = c.scanout(), (sc.width, sc.height) == target.size {
            log("display: Windows is at \(sc.width)x\(sc.height)")
            return true
        }
        return false
    }
}
