import AppKit
import Metal
import MetalFX
import QuartzCore
import SeemlessKit

extension NSScreen {
    /// What a full-screen window gets on this screen: the part below the
    /// camera housing, if there is one (`ZenLetterbox.fullScreenArea`).
    var fullScreenArea: CGSize {
        ZenLetterbox.fullScreenArea(frame: frame, visibleFrame: visibleFrame, safeAreaTop: safeAreaInsets.top)
    }
}

/// One Windows top-level window shown as a chrome-less Mac window
/// (docs/05 "The Zen window"): no title bar, no traffic lights; the Windows
/// app's own frame and buttons are the window.
final class ZenWindow: NSWindow {
    /// macOS-style window corners (owner, 2026-11-24): the Mac look, not
    /// Windows 11's 8 px. Large enough to hide the guest's own rounded corners.
    static let cornerRadius: CGFloat = 16

    let guestID: UInt64
    let view: ZenCropView
    private(set) var info: ZenWindowInfo
    /// Set while the frame follows the guest, so our own move/resize
    /// notifications are not echoed back to it.
    private(set) var applyingGuestFrame = false
    weak var behavior: ZenWindowBehavior?
    /// Where the window is on the Mac relative to its guest position (Mac
    /// points). Moving the window on the Mac changes only this (owner,
    /// 2026-11-24); input is mapped back through it.
    var offset: CGVector = .zero

    init(info: ZenWindowInfo, frame: CGRect, renderer: ZenRenderer, input: ZenInputSink) {
        self.guestID = info.id
        self.info = info
        view = ZenCropView(renderer: renderer, input: input)
        // Borderless, but resizable and miniaturizable: macOS's own edge
        // resizing and Dock minimise apply. There is still no title bar and
        // no traffic lights; the Windows frame is the window (docs/05).
        super.init(contentRect: frame, styleMask: [.borderless, .resizable, .miniaturizable],
                   backing: .buffered, defer: false)
        // A plain container rounds and clips: a Metal backing layer is not
        // clipped by its own corner radius when it is the window's top view.
        let container = ZenRoundedContainer(radius: Self.cornerRadius)
        view.frame = container.bounds
        view.autoresizingMask = [.width, .height]
        container.addSubview(view)
        contentView = container
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true                       // DWM's own shadow is never captured (docs/05)
        isReleasedWhenClosed = false
        acceptsMouseMovedEvents = true
        collectionBehavior = [.managed, .participatesInCycle, .fullScreenNone]
        isMovable = true                       // only performDrag moves it: there is no title bar to grab
        animationBehavior = .documentWindow
        minSize = Self.baseMinSize
        if info.isTransient { becomeTransient() }
    }

    /// A menu, tooltip or popup (`ZenWindowInfo.isTransient`): above app
    /// windows, never key or main (its owner keeps the Mac focus and the
    /// guest foreground; a menu closes when its owner loses it), not in the
    /// window cycle or Mission Control, and not resizable or minimisable.
    private(set) var transient = false
    private func becomeTransient() {
        transient = true
        styleMask = [.borderless]
        level = .popUpMenu
        collectionBehavior = [.transient, .ignoresCycle, .fullScreenAuxiliary]
        animationBehavior = .none
        minSize = CGSize(width: 1, height: 1)
        // Windows draws the menu's corners and its shadow sits in the margin
        // the view keys out (ZenTransientKey): no Mac corner clip or shadow.
        hasShadow = false
        (contentView as? ZenRoundedContainer)?.radius = 0
        view.keysBlack = true
    }

    static let baseMinSize = CGSize(width: 160, height: 80)

    /// The app's minimum size as learned from the guest (`ZenMinimumSize`).
    var appMinimum = ZenMinimumSize()

    // A borderless window cannot become key unless it says so.
    override var canBecomeKey: Bool { !transient }
    override var canBecomeMain: Bool { !transient }

    // MARK: Game mode (WP7.1, docs/05 "Game mode")

    /// The window shows a full-screen game: macOS full screen, the whole
    /// guest display letterboxed (`ZenLetterbox`), input mapped through it.
    private(set) var gameMode = false
    /// Zen itself is taking the window into or out of full screen, so the
    /// delegate doesn't read it as the user's action.
    private(set) var zenTogglingFullScreen = false
    var isFullScreen: Bool { styleMask.contains(.fullScreen) }
    private var radiusBeforeGame: CGFloat = 0
    /// The user took this full-screen game out of full screen: it may go
    /// back in (Control-Command-F) while the game stays full screen.
    var gameCandidate = false {
        didSet { if !gameMode, gameCandidate != oldValue { collectionBehavior = Self.behavior(fullScreen: gameCandidate) } }
    }
    static func behavior(fullScreen: Bool) -> NSWindow.CollectionBehavior {
        [.managed, .participatesInCycle, fullScreen ? .fullScreenPrimary : .fullScreenNone]
    }

    /// Shows the window as a full-screen game. `goFullScreen`: Zen enters
    /// macOS full screen itself (false when the user just did).
    func enterGameMode(goFullScreen: Bool) {
        if !gameMode {
            gameMode = true
            collectionBehavior = Self.behavior(fullScreen: true)
            maxSize = CGSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
            if level != .normal { level = .normal }
            if let c = contentView as? ZenRoundedContainer { radiusBeforeGame = c.radius; c.radius = 0 }
            backgroundColor = .black
            view.gameMode = true
        }
        guard goFullScreen, !isFullScreen else { return }
        if isMiniaturized { deminiaturize(nil) }
        if !isVisible { orderFront(nil) }
        zenTogglingFullScreen = true
        toggleFullScreen(nil)
    }

    /// Back to an ordinary Zen window (`geometry` re-applies the guest
    /// frame). Leaves macOS full screen if Zen or the user hasn't already.
    func leaveGameMode(geometry: ZenGeometry) {
        guard gameMode else { return }
        if isFullScreen {
            zenTogglingFullScreen = true
            toggleFullScreen(nil)              // `fullScreenDidEnd` finishes the job
            return
        }
        finishLeavingGameMode(geometry: geometry)
    }

    /// The full-screen transition finished (either way).
    func fullScreenDidEnd() { zenTogglingFullScreen = false }

    func finishLeavingGameMode(geometry: ZenGeometry) {
        guard gameMode, !isFullScreen else { return }
        gameMode = false
        view.gameMode = false
        collectionBehavior = Self.behavior(fullScreen: gameCandidate)
        if let c = contentView as? ZenRoundedContainer { c.radius = radiusBeforeGame }
        backgroundColor = .clear
        apply(info, geometry: geometry)
        // The window the game has now (it went windowed, or the user left
        // full screen): an app window's Mac frame never follows the guest
        // otherwise, and the frame macOS restores after full screen is the
        // one from before it, or worse (the whole grown display, 1512x1964
        // at y −982, with a game gone windowed through the runner on
        // 2026-12-20).
        offset = .zero
        followGuestFrame(geometry)
    }

    func apply(_ info: ZenWindowInfo, geometry: ZenGeometry) {
        self.info = info
        title = info.title                     // Mission Control, Window menu, Dock
        // In game mode the window is the screen: the guest frame and its
        // limits don't apply (the view draws the whole display).
        view.guestDisplaySize = (geometry.guestWidth, geometry.guestHeight)
        guard !gameMode, !isFullScreen else { return }
        view.contentSize = CGSize(width: CGFloat(info.rect.width) * geometry.pointsPerPixel,
                                  height: CGFloat(info.rect.height) * geometry.pointsPerPixel)
        view.textureRect = geometry.textureRect(for: info.rect)
        // No larger than the guest can show (its work area).
        let area = geometry.assumedWorkArea
        maxSize = CGSize(width: CGFloat(area.width) * geometry.pointsPerPixel, height: CGFloat(area.height) * geometry.pointsPerPixel)
        let wanted: NSWindow.Level = transient ? .popUpMenu : info.topmost ? .floating : .normal
        if level != wanted { level = wanted }
        // A menu or popup goes wherever Windows puts it, at its owner's
        // offset (an app window keeps the place the user gave it).
        if transient { followGuestFrame(geometry) }
    }

    private func followGuestFrame(_ geometry: ZenGeometry) {
        let frame = geometry.macFrame(for: info.rect, offset: offset)
        guard frame != self.frame else { return }
        applyingGuestFrame = true
        setFrame(frame, display: true, animate: false)
        // AppKit moves child windows (owned dialogs) along with their parent,
        // but in Windows they stay where they are: put them back.
        for child in childWindows ?? [] { (child as? ZenWindow)?.followGuestFrame(geometry) }
        applyingGuestFrame = false
    }

    /// The guest minimised or restored the window: mirror it in the Dock.
    func applyGuestMinimized(_ minimized: Bool) {
        guard minimized != isMiniaturized else { return }
        minimized ? miniaturize(nil) : deminiaturize(nil)
    }

    // Cmd-W / File ▸ Close and Cmd-M act on the Windows app, which decides
    // (unsaved-changes prompts work). The Mac window follows the guest.
    override func performClose(_ sender: Any?) { behavior?.requestClose(self) }
    override func performMiniaturize(_ sender: Any?) { behavior?.requestMinimize(self) }
    override func performZoom(_ sender: Any?) { behavior?.requestToggleMaximize(self) }
}

/// Rounds and clips its content to macOS window corners.
final class ZenRoundedContainer: NSView {
    var radius: CGFloat {
        get { layer?.cornerRadius ?? 0 }
        set { layer?.cornerRadius = newValue; window?.invalidateShadow() }
    }

    init(radius: CGFloat) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = radius
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        layer?.backgroundColor = NSColor.clear.cgColor
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.invalidateShadow()  // the shadow follows the rounded shape
    }
}

/// Window actions the Mac side asks of the guest (docs/05 "The Zen window").
@MainActor
protocol ZenWindowBehavior: AnyObject {
    func requestClose(_ window: ZenWindow)
    func requestMinimize(_ window: ZenWindow)
    func requestToggleMaximize(_ window: ZenWindow)
}

/// Where a Zen window's input goes, already converted to guest terms.
@MainActor
protocol ZenInputSink: AnyObject {
    /// `hover`: a plain move (not a drag), which may ask the guest for a hit test.
    func pointer(atMac point: CGPoint, in window: ZenWindow, hover: Bool)
    func button(_ number: Int, down: Bool, atMac point: CGPoint, in window: ZenWindow)
    func scroll(deltaX: Double, deltaY: Double, precise: Bool, newGesture: Bool)
    func key(code: UInt16, down: Bool)
    func modifiers(code: UInt16, flags: NSEvent.ModifierFlags)
    /// A Command shortcut while a Zen window is key (docs/07 "Keyboard"):
    /// true when the guest took it, false to leave it to the menus.
    func keyEquivalent(_ e: NSEvent) -> Bool
    func lostFocus()
    /// What a mouse-down here should do, from the last hit test (synchronous:
    /// the hover hit test ran while the pointer moved here).
    func hitArea(atMac point: CGPoint, in window: ZenWindow) -> ZenHitArea
    /// Shows the guest's pointer shape as the Mac cursor (`CursorShape`).
    func applyCursor()
}

extension ZenInputSink {
    /// Default: Command shortcuts stay with the menus (the User Account
    /// Control window types raw keys only).
    func keyEquivalent(_ e: NSEvent) -> Bool { false }
}

/// Shared Metal state and the current scanout texture. All Zen windows
/// sample the same IOSurface (tier 2 crop, docs/05).
final class ZenRenderer {
    let device: MTLDevice
    let queue: MTLCommandQueue
    let pipeline: MTLRenderPipelineState
    /// Transients: near-black drawn transparent (`ZenTransientKey`).
    let keyPipeline: MTLRenderPipelineState
    /// Compares a window's crop of the frame with the pixels it last
    /// presented (`ZenCropView` change check).
    let compare: MTLComputePipelineState
    private let display: DisplayClient
    /// Textures for the current surface ring only: a new ring (display
    /// resize) drops the old one, so its IOSurfaces are released.
    private var textures: [IOSurfaceID: MTLTexture] = [:]
    private var texturesGeneration: UInt32?

    init?(display: DisplayClient) {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else { return nil }
        self.device = device
        self.queue = queue
        self.display = display
        let src = """
        #define KEY_CLEAR \(ZenTransientKey.clear)
        #define KEY_OPAQUE \(ZenTransientKey.opaque)
        #include <metal_stdlib>
        using namespace metal;
        struct V { float4 p [[position]]; float2 uv; };
        vertex V vmain(uint i [[vertex_id]]) {
            float2 uv = float2((i << 1) & 2, i & 2);
            V v; v.p = float4(uv * float2(2, -2) + float2(-1, 1), 0, 1); v.uv = uv; return v;
        }
        // crop = (u, v, width, height) of this window in the scanout, 0...1.
        fragment float4 fmain(V v [[stage_in]], texture2d<float> t [[texture(0)]],
                              constant float4 &crop [[buffer(0)]]) {
            constexpr sampler s(filter::linear, address::clamp_to_edge);
            return float4(t.sample(s, crop.xy + v.uv * crop.zw).rgb, 1);
        }
        // A menu or popup: its black (alpha-less) margin becomes transparent
        // (ZenTransientKey); premultiplied for the non-opaque layer.
        fragment float4 fkey(V v [[stage_in]], texture2d<float> t [[texture(0)]],
                             constant float4 &crop [[buffer(0)]]) {
            constexpr sampler s(filter::linear, address::clamp_to_edge);
            float3 c = t.sample(s, crop.xy + v.uv * crop.zw).rgb;
            float a = saturate((max(c.r, max(c.g, c.b)) - KEY_CLEAR) / (KEY_OPAQUE - KEY_CLEAR));
            return float4(c * a, a);
        }
        // r = (x, y, width, height) of the crop in `cur`, in pixels; `last`
        // holds what the window presented. Any difference sets *changed.
        kernel void cmain(texture2d<float, access::read> cur [[texture(0)]],
                          texture2d<float, access::read> last [[texture(1)]],
                          constant uint4 &r [[buffer(0)]],
                          device atomic_uint *changed [[buffer(1)]],
                          uint2 g [[thread_position_in_grid]]) {
            if (g.x >= r.z || g.y >= r.w) return;
            if (any(cur.read(uint2(r.x + g.x, r.y + g.y)).rgb != last.read(g).rgb))
                atomic_store_explicit(changed, 1u, memory_order_relaxed);
        }
        """
        guard let lib = try? device.makeLibrary(source: src, options: nil) else { return nil }
        let pd = MTLRenderPipelineDescriptor()
        pd.vertexFunction = lib.makeFunction(name: "vmain")
        pd.fragmentFunction = lib.makeFunction(name: "fmain")
        pd.colorAttachments[0].pixelFormat = .bgra8Unorm
        let kd = pd.copy() as! MTLRenderPipelineDescriptor
        kd.fragmentFunction = lib.makeFunction(name: "fkey")
        guard let p = try? device.makeRenderPipelineState(descriptor: pd),
              let k = try? device.makeRenderPipelineState(descriptor: kd),
              let cf = lib.makeFunction(name: "cmain"),
              let c = try? device.makeComputePipelineState(function: cf) else { return nil }
        pipeline = p
        keyPipeline = k
        compare = c
    }

    // MARK: Game mode upscaling (owner, 2026-12-15: MetalFX when the game
    // renders below the screen's resolution)

    /// Spatial scaler and its textures for one input/output size.
    final class Upscaler {
        let scaler: MTLFXSpatialScaler
        /// The frame copied here first: an IOSurface texture is shader-read
        /// only, and MetalFX asks for its own usage.
        let input: MTLTexture
        let output: MTLTexture
        init(scaler: MTLFXSpatialScaler, input: MTLTexture, output: MTLTexture) {
            self.scaler = scaler
            self.input = input
            self.output = output
        }
    }
    private var upscaler: (key: [Int], value: Upscaler?)?
    /// False when this Mac has no MetalFX spatial scaling: game mode samples
    /// directly (linear) instead.
    lazy var metalFXAvailable = MTLFXSpatialScalerDescriptor.supportsDevice(device)

    /// The scaler for `input` → `width`×`height` (created once per size).
    func upscaler(for input: MTLTexture, width: Int, height: Int) -> Upscaler? {
        guard metalFXAvailable else { return nil }
        let key = [input.width, input.height, Int(input.pixelFormat.rawValue), width, height]
        if let u = upscaler, u.key == key { return u.value }
        let d = MTLFXSpatialScalerDescriptor()
        d.inputWidth = input.width
        d.inputHeight = input.height
        d.outputWidth = width
        d.outputHeight = height
        d.colorTextureFormat = input.pixelFormat
        d.outputTextureFormat = .bgra8Unorm
        d.colorProcessingMode = .perceptual       // the guest's frames are sRGB-encoded 8-bit
        var made: Upscaler?
        if let scaler = d.makeSpatialScaler(device: device) {
            let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: input.pixelFormat, width: input.width,
                                                              height: input.height, mipmapped: false)
            td.usage = scaler.colorTextureUsage.union(.shaderRead)
            td.storageMode = .private
            let od = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
            od.usage = scaler.outputTextureUsage.union(.shaderRead)
            od.storageMode = .private
            if let i = device.makeTexture(descriptor: td), let o = device.makeTexture(descriptor: od) {
                made = Upscaler(scaler: scaler, input: i, output: o)
            }
        }
        if made == nil { NSLog("Zen: MetalFX upscaler %dx%d → %dx%d not available: drawing directly", input.width, input.height, width, height) }
        upscaler = (key, made)
        return made
    }

    /// The latest scanout frame as a texture (cached per IOSurface of the ring).
    func currentTexture() -> (MTLTexture, UInt64)? {
        guard let frame = display.latestFrame() else { return nil }
        if frame.generation != texturesGeneration {
            textures.removeAll()
            texturesGeneration = frame.generation
        }
        let id = IOSurfaceGetID(frame.surface)
        if let t = textures[id], t.width == frame.width, t.height == frame.height { return (t, frame.serial) }
        let rgba = frame.fourcc == 0x5247_4241  // 'RGBA'
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: rgba ? .rgba8Unorm : .bgra8Unorm,
                                                         width: frame.width, height: frame.height, mipmapped: false)
        d.usage = .shaderRead
        guard let t = device.makeTexture(descriptor: d, iosurface: frame.surface, plane: 0) else { return nil }
        if textures.count > 8 { textures.removeAll() }  // a ring is a few surfaces; never grow unbounded
        textures[id] = t
        return (t, frame.serial)
    }
}

/// Draws one window's part of the scanout and forwards input. The Windows
/// pointer is never drawn: only the Mac pointer shows (docs/05 "Pointer");
/// virtio-gpu keeps the guest cursor out of the scanout.
///
/// There is no display link per window: the session draws every visible
/// window when QEMU delivers a frame (`render()`), and a view draws itself
/// when its crop or size changes. An idle guest costs nothing (testing:
/// ten windows took 16% CPU with a 120 Hz link each).
final class ZenCropView: NSView {
    private let renderer: ZenRenderer
    private weak var input: ZenInputSink?
    private var lastSerial: UInt64 = 0
    /// Something was presented since the last size change.
    var hasDrawn: Bool { lastSerial != 0 }
    /// Frames drawn so far (Zen diagnostics).
    private(set) var framesDrawn = 0
    /// Frames the change check found identical to what this view shows.
    private(set) var framesSkipped = 0
    /// What the view last presented: its crop of the frame at frame
    /// resolution, for the change check (`need()`).
    private var shown: MTLTexture?
    private var shownRect: PixelRect?

    /// A crop in frame pixels.
    struct PixelRect: Equatable {
        var x: Int, y: Int, width: Int, height: Int
    }

    /// What the view needs for the latest frame.
    enum Need {
        case nothing
        /// Draw: new crop or size, nothing shown yet.
        case draw
        /// Same crop as last time: draw only if its pixels changed.
        case check(MTLTexture, UInt64, PixelRect)
    }
    private var lastCrop = (u: 0.0, v: 0.0, width: 0.0, height: 0.0)
    private var tracking: NSTrackingArea?

    typealias Crop = (u: Double, v: Double, width: Double, height: Double)
    /// The window's desktop rectangle (tier 2), set from the window model.
    var textureRect: Crop = (u: 0.0, v: 0.0, width: 0.0, height: 0.0) {
        didSet { if textureRect != oldValue { render() } }
    }
    /// Picks the crop at each draw (the session: the window's atlas slot,
    /// its desktop rectangle, or nil to keep the last picture, WP5.4).
    /// Without one, `textureRect`.
    var cropProvider: (() -> Crop?)?
    /// The guest window's size in Mac points. The crop is drawn at this size
    /// from the top-left, never stretched to the view: during a live resize
    /// the view leads and the guest catches up (the gap is background).
    var contentSize: CGSize = .zero {
        didSet { if contentSize != oldValue { lastSerial = 0; render() } }
    }
    /// Shown where the guest window has not caught up with a resize yet:
    /// close to Windows' own window background in the current appearance
    /// (the guest follows the Mac's light/dark setting), so the growing edge
    /// does not flash (testing 2026-12-13: light grey against a dark app).
    private var gapColor: MTLClearColor {
        let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        return dark ? MTLClearColor(red: 0.125, green: 0.125, blue: 0.125, alpha: 1)
                    : MTLClearColor(red: 0.95, green: 0.95, blue: 0.95, alpha: 1)
    }
    /// Game mode (WP7.1): the whole display, letterboxed on black, upscaled
    /// with MetalFX when the game renders below the screen's resolution.
    var gameMode = false {
        didSet { if gameMode != oldValue { lastSerial = 0; shown = nil; shownRect = nil; render() } }
    }
    /// A transient's view: near-black is transparent, no gap colour.
    var keysBlack = false {
        didSet { if keysBlack != oldValue { lastSerial = 0; render() } }
    }
    /// The guest display in pixels (the letterbox's input).
    var guestDisplaySize: (width: Int, height: Int) = (0, 0)
    /// The scaling last used, for diagnostics.
    private(set) var gameScaling: ZenLetterbox.Scaling?
    /// The letterbox for the current view size.
    var letterbox: ZenLetterbox {
        ZenLetterbox(guestWidth: guestDisplaySize.width, guestHeight: guestDisplaySize.height, view: bounds.size)
    }
    /// True while macOS drags the window (started from the Windows title bar).
    private(set) var isDragging = false
    var cornerRadius: CGFloat = 0 {
        didSet {
            layer?.cornerRadius = cornerRadius
            window?.invalidateShadow()  // the shadow follows the rounded shape
        }
    }

    private var metalLayer: CAMetalLayer { layer as! CAMetalLayer }

    init(renderer: ZenRenderer, input: ZenInputSink) {
        self.renderer = renderer
        self.input = input
        super.init(frame: .zero)
        wantsLayer = true
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func makeBackingLayer() -> CALayer {
        let l = CAMetalLayer()
        l.device = renderer.device
        l.pixelFormat = .bgra8Unorm
        l.isOpaque = false            // rounded corners show what is behind
        l.masksToBounds = true
        l.cornerCurve = .continuous
        l.cornerRadius = cornerRadius  // may be set before the layer exists
        l.displaySyncEnabled = true
        l.framebufferOnly = true
        return l
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window else { return }
        if tracking == nil {  // once: this runs again whenever the view changes window
            let t = NSTrackingArea(rect: .zero, options: [.mouseMoved, .cursorUpdate, .activeAlways, .inVisibleRect], owner: self, userInfo: nil)
            addTrackingArea(t)
            tracking = t
        }
        window.acceptsMouseMovedEvents = true
        layer?.cornerRadius = cornerRadius
        window.invalidateShadow()
    }

    override func layout() {
        super.layout()
        let scale = window?.backingScaleFactor ?? 2
        metalLayer.contentsScale = scale
        metalLayer.drawableSize = CGSize(width: max(1, bounds.width * scale), height: max(1, bounds.height * scale))
        lastSerial = 0  // redraw at the new size
        render()
    }

    /// The crop for this draw: the provider's, or `textureRect`; nil holds
    /// the last picture.
    private func currentCrop() -> Crop? {
        if let cropProvider { return cropProvider() }
        return textureRect
    }

    /// `crop` (0…1) in pixels of `t`, clamped to it.
    static func pixelRect(_ crop: Crop, in t: MTLTexture) -> PixelRect? {
        let w = Double(t.width), h = Double(t.height)
        let x0 = max(0, min(w, (crop.u * w).rounded())), y0 = max(0, min(h, (crop.v * h).rounded()))
        let x1 = max(0, min(w, ((crop.u + crop.width) * w).rounded())), y1 = max(0, min(h, ((crop.v + crop.height) * h).rounded()))
        guard x1 > x0, y1 > y0 else { return nil }
        return PixelRect(x: Int(x0), y: Int(y0), width: Int(x1 - x0), height: Int(y1 - y0))
    }

    /// What this view needs for the latest frame (the session's per-frame pass).
    func need() -> Need {
        guard window != nil, let (texture, serial) = renderer.currentTexture(),
              let rect = currentCrop(), rect.width > 0, rect.height > 0 else { return .nothing }
        if serial == lastSerial && rect == lastCrop { return .nothing }
        if gameMode { return .draw }           // a game changes every frame: no check pass
        if rect == lastCrop, lastSerial != 0, let shown, let pr = Self.pixelRect(rect, in: texture), pr == shownRect,
           shown.pixelFormat == texture.pixelFormat {
            return .check(texture, serial, pr)
        }
        return .draw
    }

    /// Encodes the change check: sets `changed` (at `offset`) if the crop
    /// differs from what the view shows.
    func encodeCheck(_ texture: MTLTexture, _ r: PixelRect, into enc: MTLComputeCommandEncoder,
                     changed: MTLBuffer, offset: Int) {
        guard let shown else { return }
        enc.setTexture(texture, index: 0)
        enc.setTexture(shown, index: 1)
        var rect = SIMD4<UInt32>(UInt32(r.x), UInt32(r.y), UInt32(r.width), UInt32(r.height))
        enc.setBytes(&rect, length: MemoryLayout<SIMD4<UInt32>>.size, index: 0)
        enc.setBuffer(changed, offset: offset, index: 1)
        enc.dispatchThreads(MTLSize(width: r.width, height: r.height, depth: 1),
                            threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
    }

    /// The check found this frame identical to what the view shows.
    func unchanged(serial: UInt64) {
        lastSerial = serial
        framesSkipped += 1
    }

    /// Keeps a copy of the crop just drawn, for the next change check.
    private func keepShown(_ texture: MTLTexture, _ rect: Crop, into cb: MTLCommandBuffer) {
        guard let r = Self.pixelRect(rect, in: texture) else { shown = nil; shownRect = nil; return }
        if shown == nil || shown!.width != r.width || shown!.height != r.height || shown!.pixelFormat != texture.pixelFormat {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: texture.pixelFormat, width: r.width,
                                                             height: r.height, mipmapped: false)
            d.usage = .shaderRead
            d.storageMode = .private
            shown = renderer.device.makeTexture(descriptor: d)
        }
        guard let shown, let blit = cb.makeBlitCommandEncoder() else { self.shown = nil; shownRect = nil; return }
        blit.copy(from: texture, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: r.x, y: r.y, z: 0),
                  sourceSize: MTLSize(width: r.width, height: r.height, depth: 1),
                  to: shown, destinationSlice: 0, destinationLevel: 0, destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
        blit.endEncoding()
        shownRect = r
    }

    /// Draws the latest frame if it, the crop or the size changed.
    func render() {
        guard let cb = renderer.queue.makeCommandBuffer() else { return }
        if encode(into: cb) { cb.commit() }
    }

    /// Encodes this window's draw into `cb` (the session batches every
    /// window of one frame into a single command buffer). False if nothing
    /// needed drawing.
    @discardableResult
    func encode(into cb: MTLCommandBuffer) -> Bool {
        guard let window, let (texture, serial) = renderer.currentTexture() else { return false }
        guard let rect = currentCrop() else { return false }
        guard serial != lastSerial || rect != lastCrop, rect.width > 0, rect.height > 0 else { return false }
        if gameMode { return encodeGame(texture, serial: serial, crop: rect, into: cb, window: window) }
        let fit = ZenGeometry.fit(crop: rect, content: contentSize, view: bounds.size)
        guard fit.size.width > 0, fit.size.height > 0, let drawable = metalLayer.nextDrawable() else { return false }
        lastSerial = serial
        lastCrop = rect
        framesDrawn += 1
        let crop = fit.crop
        let rp = MTLRenderPassDescriptor()
        rp.colorAttachments[0].texture = drawable.texture
        rp.colorAttachments[0].loadAction = .clear
        rp.colorAttachments[0].clearColor = keysBlack ? MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0) : gapColor
        rp.colorAttachments[0].storeAction = .store
        guard let enc = cb.makeRenderCommandEncoder(descriptor: rp) else { return false }
        let scale = Double(window.backingScaleFactor)
        enc.setViewport(MTLViewport(originX: 0, originY: 0,
                                    width: min(Double(fit.size.width) * scale, Double(drawable.texture.width)),
                                    height: min(Double(fit.size.height) * scale, Double(drawable.texture.height)),
                                    znear: 0, zfar: 1))
        enc.setRenderPipelineState(keysBlack ? renderer.keyPipeline : renderer.pipeline)
        enc.setFragmentTexture(texture, index: 0)
        var c = SIMD4<Float>(Float(crop.u), Float(crop.v), Float(crop.width), Float(crop.height))
        enc.setFragmentBytes(&c, length: MemoryLayout<SIMD4<Float>>.size, index: 0)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
        cb.present(drawable)
        keepShown(texture, rect, into: cb)
        return true
    }

    /// Game mode's draw: the display into the letterbox, through MetalFX
    /// when that upscales (`ZenLetterbox.scaling`).
    private func encodeGame(_ texture: MTLTexture, serial: UInt64, crop rect: Crop, into cb: MTLCommandBuffer,
                            window: NSWindow) -> Bool {
        let scale = window.backingScaleFactor
        let box = ZenLetterbox(guestWidth: texture.width, guestHeight: texture.height, view: bounds.size)
        let picture = box.picture
        guard picture.width > 0, picture.height > 0, let drawable = metalLayer.nextDrawable() else { return false }
        lastSerial = serial
        lastCrop = rect
        framesDrawn += 1
        var source = texture
        let scaling = box.scaling(backingScale: scale)
        var used = ZenLetterbox.Scaling.direct
        if case .metalFX(let w, let h) = scaling, let up = renderer.upscaler(for: texture, width: w, height: h),
           let blit = cb.makeBlitCommandEncoder() {
            blit.copy(from: texture, to: up.input)
            blit.endEncoding()
            up.scaler.colorTexture = up.input
            up.scaler.outputTexture = up.output
            up.scaler.inputContentWidth = texture.width
            up.scaler.inputContentHeight = texture.height
            up.scaler.encode(commandBuffer: cb)
            source = up.output
            used = scaling
        }
        if gameScaling != used {
            gameScaling = used
            NSLog("Zen: game picture %dx%d → %.0fx%.0f px: %@", texture.width, texture.height,
                  picture.width * scale, picture.height * scale, String(describing: used))
        }
        let rp = MTLRenderPassDescriptor()
        rp.colorAttachments[0].texture = drawable.texture
        rp.colorAttachments[0].loadAction = .clear
        rp.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        rp.colorAttachments[0].storeAction = .store
        guard let enc = cb.makeRenderCommandEncoder(descriptor: rp) else { return false }
        let dw = Double(drawable.texture.width), dh = Double(drawable.texture.height)
        let x = min(Double(picture.minX * scale), dw), y = min(Double(picture.minY * scale), dh)
        enc.setViewport(MTLViewport(originX: x, originY: y, width: min(Double(picture.width * scale), dw - x),
                                    height: min(Double(picture.height * scale), dh - y), znear: 0, zfar: 1))
        enc.setRenderPipelineState(renderer.pipeline)
        enc.setFragmentTexture(source, index: 0)
        var c = SIMD4<Float>(0, 0, 1, 1)
        enc.setFragmentBytes(&c, length: MemoryLayout<SIMD4<Float>>.size, index: 0)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
        cb.present(drawable)
        return true
    }

    // MARK: Input

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private func macPoint(_ e: NSEvent) -> CGPoint {
        guard let window else { return .zero }
        return window.convertPoint(toScreen: e.locationInWindow)
    }

    private var zenWindow: ZenWindow? { window as? ZenWindow }

    // The Mac pointer takes the guest's shape (I-beam over text, arrows on
    // edges), never Windows' bitmap (docs/05 "Pointer").
    override func cursorUpdate(with event: NSEvent) { input?.applyCursor() }

    override func mouseMoved(with e: NSEvent) { guard e.admittedForGuest else { return }; if let w = zenWindow { input?.pointer(atMac: macPoint(e), in: w, hover: true) } }
    override func mouseDragged(with e: NSEvent) { drag(e) }
    override func rightMouseDragged(with e: NSEvent) { drag(e) }
    override func otherMouseDragged(with e: NSEvent) { drag(e) }
    private func drag(_ e: NSEvent) { guard e.admittedForGuest else { return }; if let w = zenWindow { input?.pointer(atMac: macPoint(e), in: w, hover: false) } }

    override func mouseDown(with e: NSEvent) {
        guard e.admittedForGuest, let w = zenWindow else { return }
        let p = macPoint(e)
        // A single click-and-drag on the Windows title bar moves the Mac
        // window natively (no lag, Mac snapping and tiling); the guest window
        // stays put. Double-clicks still go to Windows, which maximises or restores.
        if e.clickCount == 1, !gameMode, input?.hitArea(atMac: p, in: w) == .caption {
            isDragging = true
            w.performDrag(with: e)  // returns when the drag ends
            isDragging = false
            return
        }
        input?.button(0, down: true, atMac: p, in: w)
    }

    private func button(_ n: Int, _ down: Bool, _ e: NSEvent) {
        guard e.admittedForGuest else { return }; if let w = zenWindow { input?.button(n, down: down, atMac: macPoint(e), in: w) }
    }
    override func mouseUp(with e: NSEvent) { button(0, false, e) }
    override func rightMouseDown(with e: NSEvent) { button(1, true, e) }
    override func rightMouseUp(with e: NSEvent) { button(1, false, e) }
    override func otherMouseDown(with e: NSEvent) { button(e.buttonNumber, true, e) }
    override func otherMouseUp(with e: NSEvent) { button(e.buttonNumber, false, e) }
    override func scrollWheel(with e: NSEvent) {
        guard e.admittedForGuest else { return }
        input?.scroll(deltaX: e.scrollingDeltaX, deltaY: e.scrollingDeltaY, precise: e.hasPreciseScrollingDeltas,
                      newGesture: e.phase == .began || e.phase == .mayBegin)
    }
    override func keyDown(with e: NSEvent) { guard e.admittedForGuest else { return }; if !e.isARepeat { input?.key(code: e.keyCode, down: true) } }
    override func keyUp(with e: NSEvent) { guard e.admittedForGuest else { return }; input?.key(code: e.keyCode, down: false) }
    override func flagsChanged(with e: NSEvent) { guard e.admittedForGuest else { return }; input?.modifiers(code: e.keyCode, flags: e.modifierFlags) }
    /// Command shortcuts reach the view before the menus: Mac-style ones
    /// (⌘C, ⌘V, …) go to Windows as Ctrl shortcuts, macOS's own (⌘Q, ⌘H,
    /// ⌘M, ⌘W, ⌘`, ⌃⌘F, …) to the menus.
    override func performKeyEquivalent(with e: NSEvent) -> Bool {
        guard e.type == .keyDown, e.modifierFlags.contains(.command), window?.firstResponder === self,
              e.admittedForGuest, let input else { return super.performKeyEquivalent(with: e) }
        return input.keyEquivalent(e) || super.performKeyEquivalent(with: e)
    }
    override func resignFirstResponder() -> Bool { input?.lostFocus(); return true }
}
