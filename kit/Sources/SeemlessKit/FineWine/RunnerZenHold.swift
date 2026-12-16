import Foundation

/// Whether Zen, while FineWine's runner uses a VM, may give way to the
/// desktop window when no program window is open (docs/05 "Mode
/// transitions", docs/spikes/finewine-runner.md §2.6).
///
/// Zen shows the whole desktop when its last window closes, and right
/// after entering with nothing open. Runner work in between programs
/// (`run-file` copying, `channel`, `play` mounting, a launcher between
/// windows) has no window, so without this hold the app flipped between
/// the desktop window and Zen every couple of seconds: Zen gave way after
/// 1 s, and the runner's next poll entered Zen again and closed the
/// desktop window (owner's first real Play, 2026-12-15). The runner never
/// caught Zen's agent in between either, so its request waited.
///
/// Zen holds, empty, while the runner started the VM, entered Zen for it
/// or runs a program in it. The user taking over (Show Display, Exit Zen)
/// ends the hold for Zen the runner entered; a stopped VM ends both.
public struct RunnerZenHold: Sendable, Equatable {
    /// VMs the runner started (the VM stays running, Zen with it).
    public private(set) var startedVMs: Set<String> = []
    /// VMs whose Zen the runner entered (quietly, with no window to show).
    public private(set) var enteredZen: Set<String> = []

    public init() {}

    public mutating func runnerStarted(_ vm: String) { startedVMs.insert(vm) }
    public mutating func runnerEnteredZen(_ vm: String) { enteredZen.insert(vm) }

    /// The user asked for the desktop window or left Zen.
    public mutating func userTookOver(_ vm: String) { enteredZen.remove(vm) }

    /// The VM stopped: a later start is not the runner's.
    public mutating func vmStopped(_ vm: String) {
        startedVMs.remove(vm)
        enteredZen.remove(vm)
    }

    /// True: Zen stays with no window instead of showing the desktop.
    public func keepsZen(_ vm: String, runnerProgramRunning: Bool) -> Bool {
        runnerProgramRunning || startedVMs.contains(vm) || enteredZen.contains(vm)
    }
}
