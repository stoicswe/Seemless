import Foundation

/// Where a Zen window's pixels come from in the current display frame.
public enum ZenPixelSource: Equatable, Sendable {
    /// Tier 1: this part of the guest display (normalised texture
    /// coordinates) is the window's slot in the atlas overlay.
    case atlas(u: Double, v: Double, width: Double, height: Double)
    /// Tier 2: the window's own rectangle of the guest desktop (correct
    /// only where nothing covers it in the guest).
    case desktop
    /// Neither is right now (the overlay is up but the window is not in it
    /// yet, or the display is changing size): keep the last picture.
    case hold
}

/// Tier 1 (WP5.4, docs/05): the newest validated atlas layout from the
/// agent's `AtlasFrame`s. Each frame is a full layout. The guest is
/// untrusted: a frame with anything out of bounds is refused whole.
public struct ZenAtlas: Sendable, Equatable {
    public struct Slot: Sendable, Equatable {
        /// The slot in the atlas (guest display pixels).
        public var rect: GuestRect
        /// The window's captured content (its frame bounds), at `rect`'s origin.
        public var contentWidth: Int
        public var contentHeight: Int
    }

    /// The overlay is on screen: the scanout shows the atlas, not the desktop.
    public private(set) var shown = false
    public private(set) var width = 0
    public private(set) var height = 0
    public private(set) var slots: [UInt64: Slot] = [:]
    /// Windows the agent could not fit in the atlas.
    public private(set) var dropped: Set<UInt64> = []
    public private(set) var serial: UInt64 = 0
    /// Frames refused as invalid (diagnostics).
    public private(set) var refused = 0

    /// The largest atlas accepted (QEMU's display export and D3D11 FL 11 limit).
    public static let maxSize = 16384

    public init() {}

    public enum Refusal: Error, Equatable {
        case stale, badSize, tooMany, badEntry(UInt64), duplicate(UInt64)
    }

    /// Applies one frame. Throws (and changes nothing) when it is refused.
    public mutating func apply(_ f: Seemless_V1_AtlasFrame) throws(Refusal) {
        do throws(Refusal) {
            guard f.serial >= serial else { throw .stale }
            let w = Int(f.atlasSize.width), h = Int(f.atlasSize.height)
            if !f.shown {
                serial = f.serial
                shown = false
                slots = [:]
                dropped = []
                return
            }
            guard (1...Self.maxSize).contains(w), (1...Self.maxSize).contains(h) else { throw .badSize }
            guard f.entries.count <= ZenWindowModel.maxWindows, f.dropped.count <= ZenWindowModel.maxWindows else { throw .tooMany }
            var next: [UInt64: Slot] = [:]
            for e in f.entries {
                let r = e.atlasRect
                let x = Int(r.x), y = Int(r.y), rw = Int(r.width), rh = Int(r.height)
                let cw = Int(e.contentSize.width), ch = Int(e.contentSize.height)
                guard x >= 0, y >= 0, rw > 0, rh > 0, x + rw <= w, y + rh <= h,
                      cw > 0, ch > 0, cw <= rw, ch <= rh else { throw .badEntry(e.id) }
                guard next[e.id] == nil else { throw .duplicate(e.id) }
                next[e.id] = Slot(rect: GuestRect(x: x, y: y, width: rw, height: rh), contentWidth: cw, contentHeight: ch)
            }
            serial = f.serial
            shown = true
            width = w
            height = h
            slots = next
            dropped = Set(f.dropped)
        } catch {
            refused += 1
            throw error
        }
    }

    /// The window is gone.
    public mutating func remove(_ id: UInt64) {
        slots[id] = nil
        dropped.remove(id)
    }

    /// A new agent (serials start again): back to "no atlas".
    public mutating func reset() {
        self = ZenAtlas()
    }

    /// Where to read `info`'s visible part (`rect`, clipped to the display)
    /// from in a display frame of `guestWidth`×`guestHeight`.
    public func source(for info: ZenWindowInfo, guestWidth: Int, guestHeight: Int) -> ZenPixelSource {
        guard shown else { return .desktop }
        // The overlay follows the display size a moment later: until the
        // sizes agree the frame is neither the old atlas nor the new one.
        guard width == guestWidth, height == guestHeight, let s = slots[info.id] else { return .hold }
        let full = info.fullRect, r = info.rect
        guard !full.isEmpty, !r.isEmpty else { return .hold }
        // The content is the window's frame bounds; scale in case it lags a resize.
        let sx = Double(s.contentWidth) / Double(full.width)
        let sy = Double(s.contentHeight) / Double(full.height)
        let x0 = Double(s.rect.x) + Double(r.x - full.x) * sx
        let y0 = Double(s.rect.y) + Double(r.y - full.y) * sy
        let x1 = min(x0 + Double(r.width) * sx, Double(s.rect.x + s.contentWidth))
        let y1 = min(y0 + Double(r.height) * sy, Double(s.rect.y + s.contentHeight))
        let cx0 = max(x0, Double(s.rect.x)), cy0 = max(y0, Double(s.rect.y))
        guard x1 > cx0, y1 > cy0 else { return .hold }
        let gw = Double(guestWidth), gh = Double(guestHeight)
        return .atlas(u: cx0 / gw, v: cy0 / gh, width: (x1 - cx0) / gw, height: (y1 - cy0) / gh)
    }
}

/// The lease on the agent's atlas (atlas.v1): `SetAtlas{enabled: true}`
/// at least every `renew`; the agent takes the overlay down 6 s after the
/// last one.
public enum ZenAtlasLease {
    public static let renew: Duration = .seconds(2)
}

/// Growing the guest display when the atlas cannot hold every window
/// (S5: the atlas is the size of the guest display). The display keeps the
/// Mac's width and gets taller in steps of the base height; it never
/// shrinks while Zen runs (no oscillation).
public struct ZenAtlasGrowth: Sendable, Equatable {
    /// Display heights as multiples of the base height.
    public private(set) var rows = 1
    public static let maxRows = 4
    /// The guest accepts up to 8192×8192 (S5).
    public static let maxHeight = 8192

    public init() {}

    /// The display size to ask for, from the base (Mac usable area) size.
    public func size(base: (width: Int, height: Int)) -> (width: Int, height: Int) {
        (base.width, min(base.height * rows, Self.maxHeight))
    }

    /// An atlas frame arrived. True when the display should grow: windows
    /// were dropped from an atlas already the size of the current request.
    public mutating func update(_ atlas: ZenAtlas, base: (width: Int, height: Int)) -> Bool {
        guard atlas.shown, !atlas.dropped.isEmpty, rows < Self.maxRows else { return false }
        let now = size(base: base)
        guard atlas.width == now.width, atlas.height == now.height, now.height < Self.maxHeight else { return false }
        rows += 1
        return true
    }
}

/// Checks what an atlas slot really holds in a display frame
/// (`seemlessctl agent atlas --check-pixels`, WP5.4): a few points across
/// the middle of each window's content, each named by its colour. A window
/// drawn in one flat colour must always read as that colour; anything else
/// means the host sampled another window's pixels (docs/05, per-app hosts
/// item 3).
public enum ZenAtlasProbe {
    /// Five points across the middle row of the slot's content.
    public static func points(_ s: ZenAtlas.Slot) -> [(x: Int, y: Int)] {
        let y = s.rect.y + s.contentHeight / 2
        return (1...5).map { (s.rect.x + s.contentWidth * $0 / 6, y) }
    }

    /// A coarse colour name for one pixel.
    public static func name(r: UInt8, g: UInt8, b: UInt8) -> String {
        switch (Int(r), Int(g), Int(b)) {
        case let (r, g, b) where r > 150 && g < 90 && b < 90: "red"
        case let (r, g, b) where b > 150 && r < 90 && g < 90: "blue"
        case let (r, g, b) where r > 200 && g > 200 && b > 200: "white"
        case let (r, g, b) where r < 40 && g < 40 && b < 40: "black"
        default: "other"
        }
    }

    /// One reading of a slot: the colour all points agree on, or "mixed".
    public static func reading(_ names: [String]) -> String {
        guard let first = names.first, names.allSatisfy({ $0 == first }) else { return "mixed" }
        return first
    }
}
