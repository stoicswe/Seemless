import Foundation

/// `seemless: vm: …` progress lines (runner contract §2A.12, additive,
/// 2026-12-15): what FineWine's loading window shows while a run command
/// starts Seemless and the VM. Owner: "if the VM is not running, FineWine
/// can request the VM to start. There will be a loading window to indicate
/// that the VM is launching".
///
/// The phases come in this order, any may be skipped; `ready` comes once,
/// before any program output, and is the only line when the VM was already
/// up. There is no percentage: boot has no honest one. A failure prints no
/// `ready`; the final line is `seemless: failed vm: …` (exit 125).
public enum RunnerVMProgress: Sendable, Equatable {
    case startingSeemless
    case starting(vm: String)
    case resuming(vm: String)
    case waitingForWindows
    /// Windows hasn't started (still in the firmware or boot manager): the
    /// VM's screen is shown, as something there may need the user.
    case showingScreen(vm: String)
    /// Still not started: the VM is forced off and started again (once).
    case restarting(vm: String)
    case updatingTools(from: String, to: String)
    case ready

    /// The text after `seemless: ` (the broker's progress text).
    public var text: String {
        switch self {
        case .startingSeemless: return "vm: starting Seemless"
        case .starting(let vm): return "vm: starting \(Self.quoted(vm))"
        case .resuming(let vm): return "vm: resuming \(Self.quoted(vm))"
        case .waitingForWindows: return "vm: waiting for Windows"
        case .showingScreen(let vm): return "vm: Windows hasn't started; showing the screen of \(Self.quoted(vm))"
        case .restarting(let vm): return "vm: Windows didn't start; restarting \(Self.quoted(vm))"
        case .updatingTools(let a, let b): return "vm: updating Seemless Tools \(Self.version(a)) → \(Self.version(b))"
        case .ready: return "vm: ready"
        }
    }

    /// Parses a broker's progress text back (nil: not a pinned `vm:` line).
    public init?(text: String) {
        guard text.hasPrefix("vm: ") else { return nil }
        let rest = String(text.dropFirst(4))
        if rest == "starting Seemless" { self = .startingSeemless; return }
        if rest == "waiting for Windows" { self = .waitingForWindows; return }
        if rest == "ready" { self = .ready; return }
        func vmName(_ prefix: String) -> String? {
            guard rest.hasPrefix(prefix + "\""), rest.hasSuffix("\""), rest.count >= prefix.count + 2 else { return nil }
            return String(rest.dropFirst(prefix.count + 1).dropLast())
        }
        if let v = vmName("starting ") { self = .starting(vm: v); return }
        if let v = vmName("resuming ") { self = .resuming(vm: v); return }
        if let v = vmName("Windows hasn't started; showing the screen of ") { self = .showingScreen(vm: v); return }
        if let v = vmName("Windows didn't start; restarting ") { self = .restarting(vm: v); return }
        let up = "updating Seemless Tools "
        if rest.hasPrefix(up) {
            let parts = rest.dropFirst(up.count).components(separatedBy: " → ")
            if parts.count == 2 { self = .updatingTools(from: parts[0], to: parts[1]); return }
        }
        return nil
    }

    /// The whole stderr line.
    public var line: String { "seemless: \(text)" }

    /// The phase's place in the order, 1–5 (starting and resuming are both 2).
    public var step: Int {
        switch self {
        case .startingSeemless: return 1
        case .starting, .resuming: return 2
        case .waitingForWindows, .showingScreen, .restarting: return 3
        case .updatingTools: return 4
        case .ready: return 5
        }
    }

    /// The VM name in double quotes, one line, at most 128 characters.
    public static func quoted(_ vm: String) -> String {
        "\"\(String(RunnerContract.oneLine(vm).replacingOccurrences(of: "\"", with: "'").prefix(128)))\""
    }

    /// A tools version without its build hash: "0.0.21 (75cd9cd94f06)" → "0.0.21".
    static func version(_ v: String) -> String {
        String(v.split(separator: " ").first ?? Substring(v))
    }

    /// Keeps the order and prints each phase once per invocation (a retry
    /// loop may report "waiting" many times, and a command that asks for the
    /// agent twice reports `ready` twice), and nothing after `ready`.
    public struct Tracker: Sendable {
        private var printed: [RunnerVMProgress] = []
        public private(set) var lastStep = 0
        public init() {}

        /// The text to print for `p` (nil: already said, or out of order).
        public mutating func note(_ p: RunnerVMProgress) -> String? {
            guard lastStep < RunnerVMProgress.ready.step else { return nil }
            guard !printed.contains(p), p.step >= lastStep else { return nil }
            printed.append(p)
            lastStep = p.step
            return p.text
        }

        public var isReady: Bool { lastStep == RunnerVMProgress.ready.step }
    }
}

/// The one-line reasons of `seemless: failed vm: …` when the VM can't start
/// (§2A.12). FineWine shows them in its loading window as they are.
public enum RunnerVMFailure {
    public static func startFailed(vm: String, error: Error) -> String {
        let q = RunnerVMProgress.quoted(vm)
        switch error {
        case VMProcess.ProcessError.alreadyRunning, VMManager.ManagerError.running, VMManager.ManagerError.notOwned:
            return "\(q) is already running in another Seemless or seemlessctl"
        case VMProcess.ProcessError.stackIncomplete:
            return "couldn't start \(q): Seemless is incomplete (\(RunnerContract.oneLine("\(error)")))"
        case VMManager.ManagerError.mediaMissing(let paths):
            return "couldn't start \(q): attached media not found: \(RunnerContract.oneLine(paths.joined(separator: ", ")))"
        case VMProcess.ProcessError.childFailed(let what, let log):
            if log.contains("\"write\" lock") {
                return "couldn't start \(q): its disk is in use by another program"
            }
            let first = log.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
                .last { !$0.isEmpty } ?? ""
            return "couldn't start \(q): \(what) failed" + (first.isEmpty ? "" : ": " + RunnerContract.oneLine(first))
        default:
            return "couldn't start \(q): \(RunnerContract.oneLine("\(error)"))"
        }
    }
}
