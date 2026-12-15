import Foundation

/// `seemlessctl bench zen` (docs/testing/zen-bench.md): what Zen costs on the
/// Mac per display frame and per window, with 1, 2 and 4+ guest windows.
///
/// The app measures; the bench drives it. Started with
/// `--zen-bench-out <dir>`, every Zen process (the app, and each per-app
/// host) appends one `ZenBenchSample` line per display frame to
/// `<dir>/zen-<pid>.jsonl`. The bench adds process CPU (the Seemless
/// processes and WindowServer, which composites every present) and turns it
/// all into a `BenchReport` of kind "zen".

/// One display frame in one Zen process.
public struct ZenBenchSample: Codable, Sendable, Equatable {
    public var pid: Int32
    /// The display frame's serial.
    public var serial: UInt64
    /// Wall clock (seconds since 1970) when the frame arrived; the bench
    /// keeps the samples inside its measuring window.
    public var wall: Double
    /// Main-thread time to pick crops and encode every window (ms).
    public var cpuMs: Double
    /// GPU time of the frame's command buffer (ms); nil when nothing drew.
    public var gpuMs: Double?
    /// Arrival to GPU done (ms); nil when nothing drew.
    public var latencyMs: Double?
    /// Windows that could draw (visible, not minimised or occluded).
    public var visible: Int
    /// Windows that drew (and presented) for this frame.
    public var drawn: Int

    public init(pid: Int32, serial: UInt64, wall: Double, cpuMs: Double, gpuMs: Double?, latencyMs: Double?,
                visible: Int, drawn: Int) {
        self.pid = pid
        self.serial = serial
        self.wall = wall
        self.cpuMs = cpuMs
        self.gpuMs = gpuMs
        self.latencyMs = latencyMs
        self.visible = visible
        self.drawn = drawn
    }

    /// One JSON line (the app's writer).
    public func line() -> Data {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys]
        var d = (try? e.encode(self)) ?? Data()
        d.append(0x0A)
        return d
    }

    /// Reads a `zen-<pid>.jsonl` file; lines that don't parse or make no
    /// sense (negative or non-finite times, more drawn than visible) are
    /// skipped and counted.
    public static func read(_ data: Data) -> (samples: [ZenBenchSample], skipped: Int) {
        var out: [ZenBenchSample] = []
        var skipped = 0
        let d = JSONDecoder()
        for line in data.split(separator: 0x0A) where !line.isEmpty {
            guard let s = try? d.decode(ZenBenchSample.self, from: Data(line)), s.sane else { skipped += 1; continue }
            out.append(s)
        }
        return (out, skipped)
    }

    var sane: Bool {
        func ok(_ v: Double?) -> Bool { v.map { $0.isFinite && $0 >= 0 && $0 < 60_000 } ?? true }
        return ok(cpuMs) && ok(gpuMs) && ok(latencyMs) && wall.isFinite && visible >= 0 && drawn >= 0 && drawn <= visible
    }
}

/// One bench scenario: `windows` guest windows, `live` of them animating.
public struct ZenBenchScenario: Codable, Sendable, Equatable {
    public var windows: Int
    public var live: Int

    public init(windows: Int, live: Int) {
        self.windows = windows
        self.live = live
    }

    /// `w4` (all live) or `w4l1` (4 windows, 1 live).
    public var name: String { live == windows ? "w\(windows)" : "w\(windows)l\(live)" }

    public static let maxWindows = 16

    /// `4` or `4:1` (windows[:live]).
    public static func parse(_ text: String) throws -> ZenBenchScenario {
        let parts = text.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        guard (1...2).contains(parts.count), let n = Int(parts[0]), (1...maxWindows).contains(n) else {
            throw ZenBench.Failure.badScenario(text)
        }
        let live = parts.count == 2 ? Int(parts[1]) : n
        guard let live, (0...n).contains(live) else { throw ZenBench.Failure.badScenario(text) }
        return ZenBenchScenario(windows: n, live: live)
    }

    /// The guest program's file name: the program reads its windows, live
    /// windows and lifetime from it (`vm open` passes no arguments).
    public func guestProgram(lifetimeSeconds: Int) -> String {
        "zenbench-\(windows)-\(live)-\(lifetimeSeconds).exe"
    }
}

/// What a Zen report records besides its metrics.
public struct ZenBenchInfo: Codable, Sendable, Equatable {
    public struct Run: Codable, Sendable, Equatable {
        public var scenario: ZenBenchScenario
        public var name: String
        /// Seconds measured (after the warm-up).
        public var seconds: Double
        /// Display frames that arrived in that time (summed over processes).
        public var frames: Int
        /// Zen processes that wrote samples (1 without per-app hosts).
        public var processes: Int
        /// Sample lines that were skipped as malformed.
        public var skipped: Int

        public init(scenario: ZenBenchScenario, seconds: Double, frames: Int, processes: Int, skipped: Int) {
            self.scenario = scenario
            self.name = scenario.name
            self.seconds = seconds
            self.frames = frames
            self.processes = processes
            self.skipped = skipped
        }
    }

    public var runs: [Run]
    public var appHosts: Bool
    public var atlas: Bool
    /// The guest display during the run, "WxH".
    public var guestDisplay: String?
    public var warmupSeconds: Double
    /// The guest agent's build (hello), e.g. "0.0.13": compare only runs
    /// with the same agent.
    public var agentVersion: String?

    public init(runs: [Run], appHosts: Bool, atlas: Bool, guestDisplay: String?, warmupSeconds: Double,
                agentVersion: String? = nil) {
        self.agentVersion = agentVersion
        self.runs = runs
        self.appHosts = appHosts
        self.atlas = atlas
        self.guestDisplay = guestDisplay
        self.warmupSeconds = warmupSeconds
    }

    public var orderedMetricIDs: [String] {
        runs.flatMap { r in ZenBench.metricNames.map { "\($0).\(r.name)" } }
    }
}

public enum ZenBench {
    public enum Failure: Error, Equatable, CustomStringConvertible {
        case badScenario(String)
        case noSamples(String)

        public var description: String {
            switch self {
            case .badScenario(let s): "scenario '\(s)': want N or N:L (1 ≤ N ≤ \(ZenBenchScenario.maxWindows), 0 ≤ L ≤ N)"
            case .noSamples(let s): "scenario \(s): Zen wrote no frames (is the guest program animating, and Zen showing its windows?)"
            }
        }
    }

    /// Metric names per scenario, in report order.
    public static let metricNames = [
        "frame_cpu", "frame_gpu", "window_gpu", "latency", "presents_rate", "frames_rate",
        "seemless_cpu", "cpu_per_window", "windowserver_cpu",
    ]

    /// Process CPU over the measuring window.
    public struct CPU: Sendable, Equatable {
        /// Seemless processes (the app and its per-app hosts), CPU seconds.
        public var seemless: Double
        /// WindowServer, CPU seconds (nil if it couldn't be read).
        public var windowServer: Double?

        public init(seemless: Double, windowServer: Double?) {
            self.seemless = seemless
            self.windowServer = windowServer
        }
    }

    /// Metrics of one scenario from its samples (already cut to the
    /// measuring window) and the CPU used in it.
    public static func metrics(_ scenario: ZenBenchScenario, samples: [ZenBenchSample], seconds: Double,
                               cpu: CPU) -> [String: BenchMetric] {
        let n = scenario.name
        var m: [String: BenchMetric] = [:]
        func add(_ name: String, _ unit: String, _ better: BenchMetric.Better, _ values: [Double]) {
            if let s = BenchSummary.of(values) { m["\(name).\(n)"] = BenchMetric(unit: unit, better: better, summary: s) }
        }
        let drew = samples.filter { $0.drawn > 0 }
        add("frame_cpu", "ms", .lower, samples.filter { $0.visible > 0 }.map(\.cpuMs))
        add("frame_gpu", "ms", .lower, drew.compactMap(\.gpuMs))
        add("window_gpu", "ms", .lower, drew.compactMap { s in s.gpuMs.map { $0 / Double(s.drawn) } })
        add("latency", "ms", .lower, drew.compactMap(\.latencyMs))
        guard seconds > 0 else { return m }
        add("presents_rate", "presents/s", .lower, [Double(samples.reduce(0) { $0 + $1.drawn }) / seconds])
        // Per-app hosts each see every display frame: count frames once.
        add("frames_rate", "frames/s", .higher, [Double(Set(samples.filter { $0.visible > 0 }.map(\.serial)).count) / seconds])
        let pct = cpu.seemless / seconds * 100
        add("seemless_cpu", "%", .lower, [pct])
        add("cpu_per_window", "%", .lower, [pct / Double(max(1, scenario.windows))])
        if let ws = cpu.windowServer { add("windowserver_cpu", "%", .lower, [ws / seconds * 100]) }
        return m
    }

    /// Zen windows visible now, over all processes: each process's latest
    /// sample, if it is no older than `within` seconds before `at`.
    public static func visible(_ samples: [ZenBenchSample], at: Double, within: Double = 1) -> Int {
        var latest: [Int32: ZenBenchSample] = [:]
        for s in samples where s.wall <= at && s.wall >= at - within {
            if let l = latest[s.pid], l.wall >= s.wall { continue }
            latest[s.pid] = s
        }
        return latest.values.reduce(0) { $0 + $1.visible }
    }

    /// The report for a whole run.
    public static func report(label: String, environment: BenchReport.Environment, info: ZenBenchInfo,
                              metrics: [String: BenchMetric], errors: [BenchReport.TestError],
                              createdAt: Date = Date()) -> BenchReport {
        BenchReport(schema: BenchReport.schemaID, kind: "zen", label: label,
                    createdAt: ISO8601DateFormatter().string(from: createdAt), target: "guest", quick: false,
                    environment: environment, adapter: "zen", device: nil,
                    config: ["warmup_ms": UInt64(info.warmupSeconds * 1000),
                             "app_hosts": info.appHosts ? 1 : 0, "atlas": info.atlas ? 1 : 0],
                    metrics: metrics, hashes: [:], errors: errors, host: nil, raw: nil, zen: info)
    }
}

extension BenchReport {
    func zenText(_ zen: ZenBenchInfo) -> String {
        var lines: [String] = []
        let vm = environment.vm.map { " · VM \($0.name) (\($0.cpus) vCPU, \($0.memoryMiB) MiB)" } ?? ""
        lines.append("bench zen · \(label)\(vm)")
        lines.append("app \(environment.backendLibrary)" + (zen.guestDisplay.map { " · guest display \($0)" } ?? "")
                     + (zen.agentVersion.map { " · agent \($0)" } ?? "")
                     + " · per-app hosts \(zen.appHosts ? "on" : "off") · atlas \(zen.atlas ? "on" : "off")")
        lines.append("host \(environment.hostModel), macOS \(environment.macOS)"
                     + (environment.powerSource.map { ", \($0)" } ?? "")
                     + (environment.seemlessRevision.map { ", checkout \($0)" } ?? ""))
        for r in zen.runs {
            lines.append(String(format: "%@: %d window(s), %d live · %.1f s · %d frames · %d process(es)",
                                r.name, r.scenario.windows, r.scenario.live, r.seconds, r.frames, r.processes)
                         + (r.skipped > 0 ? " · \(r.skipped) bad sample line(s)" : ""))
        }
        lines.append(contentsOf: metricRows())
        for e in errors { lines.append("error: \(e.test): \(e.step)") }
        return lines.joined(separator: "\n")
    }
}

/// Process CPU from `ps -axo pid=,ppid=,cputime=,command=` (WindowServer's
/// can't be read with `proc_pid_rusage` without root; `ps` can).
public struct ZenBenchProcess: Sendable, Equatable {
    public var pid: Int32
    public var ppid: Int32
    public var cpuSeconds: Double
    public var command: String

    public init(pid: Int32, ppid: Int32, cpuSeconds: Double, command: String) {
        self.pid = pid
        self.ppid = ppid
        self.cpuSeconds = cpuSeconds
        self.command = command
    }

    /// `ps` CPU time: `0:00.12`, `38:38.59`, `1:02:03.45` or `2-01:02:03`.
    public static func seconds(_ text: String) -> Double? {
        var t = Substring(text.trimmingCharacters(in: .whitespaces))
        var days = 0.0
        if let dash = t.firstIndex(of: "-") {
            guard let d = Double(t[..<dash]) else { return nil }
            days = d
            t = t[t.index(after: dash)...]
        }
        let parts = t.split(separator: ":", omittingEmptySubsequences: false)
        guard (1...3).contains(parts.count) else { return nil }
        var total = 0.0
        for p in parts {
            guard let v = Double(p), v >= 0 else { return nil }
            total = total * 60 + v
        }
        return days * 86_400 + total
    }

    public static func parse(_ text: String) -> [ZenBenchProcess] {
        text.split(separator: "\n").compactMap { line in
            let f = line.split(separator: " ", maxSplits: 3, omittingEmptySubsequences: true)
            guard f.count == 4, let pid = Int32(f[0]), let ppid = Int32(f[1]), let cpu = seconds(String(f[2])) else { return nil }
            return ZenBenchProcess(pid: pid, ppid: ppid, cpuSeconds: cpu, command: String(f[3]))
        }
    }

    /// The bench's app and the per-app hosts it started (their launch
    /// arguments name it as `parentPID`).
    public static func zen(_ all: [ZenBenchProcess], appPID: Int32) -> [ZenBenchProcess] {
        all.filter { p in
            p.pid == appPID
                || (p.command.contains(AppHostLaunch.flag)
                    && (p.command.contains("\"parentPID\":\(appPID),") || p.command.contains("\"parentPID\":\(appPID)}")))
        }
    }

    /// CPU seconds used between two snapshots by the processes `pick`
    /// selects (a process that started in between counts from zero).
    public static func used(from a: [ZenBenchProcess], to b: [ZenBenchProcess]) -> Double {
        let before = Dictionary(a.map { ($0.pid, $0.cpuSeconds) }, uniquingKeysWith: { x, _ in x })
        return b.reduce(0) { $0 + max(0, $1.cpuSeconds - (before[$1.pid] ?? 0)) }
    }
}
