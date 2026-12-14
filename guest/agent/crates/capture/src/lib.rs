//! Windows.Graphics.Capture per-window capture and the D3D11 atlas (docs/05,
//! tier 1; WP5.4).
//!
//! The atlas is a click-through topmost overlay window covering the guest
//! display (spike S5: viogpu3d has one scanout). Each captured window's
//! newest WGC frame is copied into its slot of the overlay's swapchain, so
//! the host reads every window's pixels from scanout 0, unoccluded, and
//! learns where each one is from `AtlasFrame`.
//!
//! [`layout`] and [`model`] are sans-IO and tested on the Mac; [`win`] is
//! the Windows side: one thread owning the D3D11 device, the WGC sessions
//! and the overlay.

pub mod layout;
pub mod model;
#[cfg(windows)]
pub mod win;

/// A window the atlas should capture: the agent's id and its HWND.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Target {
    pub id: u64,
    pub hwnd: u64,
}

/// From the session agent to the atlas thread.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Command {
    /// Show the overlay and capture these windows (back to front).
    Show(Vec<Target>),
    /// The windows to capture changed (only acted on while shown).
    Targets(Vec<Target>),
    /// Take the overlay down and stop capturing.
    Hide,
    /// A new host: report the layout in full again.
    Resend,
}

/// From the atlas thread to the session agent.
#[derive(Debug)]
pub enum Event {
    Frame(proto::v1::AtlasFrame),
    Log(String),
}
