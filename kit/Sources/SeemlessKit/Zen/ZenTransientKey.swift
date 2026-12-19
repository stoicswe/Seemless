import Foundation

/// How Zen draws a transient (menu, popup, tooltip; `ZenWindowInfo.isTransient`).
///
/// A WinUI menu is a larger `PopupWindowSiteBridge` window with a fully
/// transparent margin for its shadow and rounded corners. The atlas loses
/// alpha (DWM composes the overlay opaque, docs/05 "Design: capture to an
/// atlas"), so that margin arrives black: owner, 2026-12-19, Notepad's File
/// menu inside a thick black frame. Transients therefore draw near-black as
/// transparent: menus, tooltips and popups are never that dark (Windows'
/// dark-mode menu background is about 0.17), their shadow is. The ramp keeps
/// the darker part of the shadow as a soft edge. Zen's own 16 pt corner clip
/// and Mac shadow are off for them: Windows draws its own corners.
///
/// The app's Metal shader uses these numbers (`ZenRenderer`); `alpha` is
/// the same function on the CPU, for tests.
public enum ZenTransientKey {
    /// At or below this brightness (largest of r, g, b; 0...1) a pixel is transparent.
    public static let clear: Float = 0.03
    /// At or above this one it is opaque; linear in between.
    public static let opaque: Float = 0.09

    /// Coverage for a pixel drawn into a transient window.
    public static func alpha(r: Float, g: Float, b: Float) -> Float {
        let m = max(r, max(g, b))
        return min(1, max(0, (m - clear) / (opaque - clear)))
    }
}
