import Foundation

/// Boot status lines for the Log view (docs/05 "Log/Terminal page"): what
/// the host can see of a VM's start without the guest's help, as lines
/// when something changes. Sans-IO: the app (or `seemlessctl vm boot-log`)
/// polls the facts and appends what `update` returns.
///
/// Steps: QEMU running → firmware and boot manager (only vCPU 0 runs;
/// `BootProbe`) → Windows' kernel started → the agent service answered
/// (Windows services up) → the session agent answered (someone signed in)
/// → ready. Tools updates, Zen, pause and stop are noted too.
public struct BootMonitor: Sendable {
    /// What the agent connection says.
    public enum Agent: Sendable, Equatable {
        case none
        /// Only the service answers (no `windows.v1`): nobody signed in yet.
        case service(build: String)
        /// The session agent answers too.
        case session(build: String)
    }

    public struct Facts: Sendable, Equatable {
        public var state: VMProcess.State
        /// `BootProbe.kernelStarted` (nil: unknown or not asked).
        public var kernelStarted: Bool?
        public var agent: Agent = .none
        /// The tools install or update line while there is one.
        public var tools: String?
        public var toolsFailed = false
        public var zen = false

        public init(state: VMProcess.State, kernelStarted: Bool? = nil, agent: Agent = .none, tools: String? = nil,
                    toolsFailed: Bool = false, zen: Bool = false) {
            self.state = state
            self.kernelStarted = kernelStarted
            self.agent = agent
            self.tools = tools
            self.toolsFailed = toolsFailed
            self.zen = zen
        }
    }

    /// Phases, in order.
    public enum Phase: Int, Sendable, Comparable {
        case stopped, starting, firmware, kernel, services, signedIn
        public static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
    }

    /// Firmware longer than this gets a warning (as the runner's
    /// `showingScreen`).
    public static let firmwareWarning = TimeInterval(BootProbe.screenAfter.components.seconds)

    public private(set) var phase: Phase = .stopped
    private var last: Facts?
    private var bootStarted: Date?
    private var firmwareSince: Date?
    private var firmwareWarned = false

    public init() {}

    /// Whether the kernel probe is worth running (until Windows started).
    public var wantsKernelProbe: Bool { phase == .firmware }

    public mutating func update(_ f: Facts, now: Date = Date()) -> [LogEntry] {
        var out: [LogEntry] = []
        func boot(_ text: String, _ severity: LogSeverity = .information) {
            out.append(LogEntry(date: now, severity: severity, source: .boot, text: text))
        }
        func host(_ text: String, _ severity: LogSeverity = .information) {
            out.append(LogEntry(date: now, severity: severity, source: .seemless, text: text))
        }
        let prev = last
        last = f
        let took: () -> String = { [bootStarted] in
            guard let s = bootStarted else { return "" }
            return " after \(Self.seconds(now.timeIntervalSince(s)))"
        }

        // The VM's own state.
        if prev?.state != f.state {
            switch f.state {
            case .starting:
                phase = .starting
                bootStarted = now
                boot("Starting the VM")
            case .running:
                if prev?.state == .paused {
                    host("Resumed")
                } else if phase < .firmware {
                    if bootStarted == nil { bootStarted = now }
                    phase = .firmware
                    firmwareSince = now
                    firmwareWarned = false
                    // Watching a VM already past the firmware: the agent's lines say where it is.
                    if prev != nil || (f.agent == .none && f.kernelStarted != true) {
                        boot("QEMU is running: firmware and Windows Boot Manager (only the first processor runs)")
                    }
                }
            case .paused: host("Paused")
            case .stopping: host("Shutting down")
            case .stopped:
                if prev != nil { host("Stopped") }
                phase = .stopped
                bootStarted = nil
            case .crashed(let why):
                host(why.isEmpty ? "Stopped unexpectedly" : "Stopped unexpectedly: \(ConsoleText.clean(why, maxBytes: 512, lines: false))", .error)
                phase = .stopped
                bootStarted = nil
            }
        }
        let live = f.state == .running || f.state == .paused
        // A VM already running when watching starts: start from what the agent says.
        if live, phase < .firmware {
            phase = .firmware
            firmwareSince = now
        }

        if live {
            if phase == .firmware, f.kernelStarted == true {
                phase = .kernel
                boot("Windows' kernel started (all processors running)\(took())")
            }
            if phase == .firmware, !firmwareWarned, let since = firmwareSince, now.timeIntervalSince(since) >= Self.firmwareWarning,
               f.agent == .none {
                firmwareWarned = true
                boot("Windows hasn't started after \(Int(Self.firmwareWarning)) s: the VM may be waiting in the firmware or boot manager (Show Display to see)", .warning)
            }
            switch f.agent {
            case .none:
                if prev?.agent != nil, prev?.agent != Agent.none, phase >= .services {
                    host("The Seemless agent stopped answering", .warning)
                    phase = .kernel
                }
            case .service(let build):
                if phase < .services {
                    if phase < .kernel { boot("Windows' kernel started") }
                    phase = .services
                    boot("Windows services are up: the Seemless agent service answered (\(Self.version(build)))\(took())")
                    boot("Waiting for someone to sign in")
                } else if phase == .signedIn {
                    phase = .services
                    host("The session agent left (signed out, or restarting)", .warning)
                }
            case .session(let build):
                if phase < .signedIn {
                    if phase < .kernel { boot("Windows' kernel started") }
                    if phase < .services { boot("Windows services are up (\(Self.version(build)))") }
                    phase = .signedIn
                    boot("Signed in: the session agent answered\(took()). Ready")
                }
            }
            if case .session(let a) = f.agent, case .session(let b)? = prev?.agent, a != b {
                host("Seemless agent now \(Self.version(a))")
            }
        }

        if prev?.tools != f.tools, let t = f.tools {
            host(ConsoleText.clean(t, maxBytes: 512, lines: false), f.toolsFailed ? .error : .information)
        }
        if let prev, prev.zen != f.zen {
            host(f.zen ? "Zen mode started" : "Zen mode ended")
        }
        return out
    }

    /// "0.0.30" from "seemless-agent-svc 0.0.30 (abc+dirty)" (or "0.0.30 (…)").
    static func version(_ build: String) -> String {
        let words = build.split(separator: " ")
        let first = (words.first { $0.first?.isNumber == true } ?? words.first).map(String.init) ?? build
        let v = ConsoleText.clean(first, maxBytes: 64, lines: false)
        return v.isEmpty ? "agent" : "agent \(v)"
    }

    static func seconds(_ t: TimeInterval) -> String {
        t < 10 ? String(format: "%.1f s", t) : "\(Int(t.rounded())) s"
    }
}
