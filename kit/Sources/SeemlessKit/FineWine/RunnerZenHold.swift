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
///
/// It also holds while a runner request uses the VM (staging a launch
/// drive, preparing a channel, mounting a game disk: no program yet) and
/// for `linger` after the last one, whoever entered Zen: FineWine sends
/// `channel`, `run-file`, `channel`, `play` one after another, and Zen
/// giving way in between closed the agent connection a request held
/// (owner's Rainbow Six Siege Play, 2026-12-19; `RunnerAgentLoss`).
public struct RunnerZenHold: Sendable, Equatable {
    /// VMs the runner started (the VM stays running, Zen with it).
    public private(set) var startedVMs: Set<String> = []
    /// VMs whose Zen the runner entered (quietly, with no window to show).
    public private(set) var enteredZen: Set<String> = []
    /// VMs a runner request uses now (`RunnerBroker.vmsInUse`).
    public private(set) var inUse: Set<String> = []
    /// Until when each VM stays held after its last request ended.
    public private(set) var lingerUntil: [String: ContinuousClock.Instant] = [:]

    /// How long Zen stays held after a VM's last runner request: the gap
    /// between FineWine's commands (a new runner process each).
    public static let linger: Duration = .seconds(10)

    public init() {}

    /// The broker's VMs in use changed. Returns the VMs no longer in use
    /// (check their Zen again after `linger`).
    @discardableResult
    public mutating func runnerUsing(_ vms: Set<String>, now: ContinuousClock.Instant = .now) -> Set<String> {
        let left = inUse.subtracting(vms)
        for vm in left { lingerUntil[vm] = now + Self.linger }
        for vm in vms { lingerUntil[vm] = nil }
        inUse = vms
        return left
    }

    public mutating func runnerStarted(_ vm: String) { startedVMs.insert(vm) }
    public mutating func runnerEnteredZen(_ vm: String) { enteredZen.insert(vm) }

    /// The user asked for the desktop window or left Zen.
    public mutating func userTookOver(_ vm: String) { enteredZen.remove(vm) }

    /// The VM stopped: a later start is not the runner's.
    public mutating func vmStopped(_ vm: String) {
        startedVMs.remove(vm)
        enteredZen.remove(vm)
        lingerUntil[vm] = nil
    }

    /// True: Zen stays with no window instead of showing the desktop.
    public func keepsZen(_ vm: String, runnerProgramRunning: Bool, now: ContinuousClock.Instant = .now) -> Bool {
        runnerProgramRunning || startedVMs.contains(vm) || enteredZen.contains(vm)
            || inUse.contains(vm) || lingerUntil[vm].map { now < $0 } == true
    }
}
