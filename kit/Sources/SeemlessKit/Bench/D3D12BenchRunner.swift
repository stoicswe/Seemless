import Darwin
import Foundation

/// How `seemlessctl bench d3d12` runs the workload (WP7.10c).
///
/// Guest runs, while the VM has no agent (the QMP-typing fallback in the
/// WP7.6 note §4):
/// 1. write `d3d12bench.exe` and `SLBENCH.CMD` to a fresh FAT32 image;
/// 2. start the VM with that image as a USB disk and the run's environment
///    (`NPT_D3D12_LIBRARY_PATH`, a fresh `VKD3D_SHADER_CACHE_PATH`, overrides);
/// 3. wait until the guest screen is still (signed in, idle desktop);
/// 4. open cmd (Win+R) and type a line that finds the disk by its script and
///    runs it; the script writes `OUTPUT.TXT` and powers Windows off;
/// 5. sample QEMU's and the render servers' CPU time until QEMU exits;
/// 6. read `OUTPUT.TXT` back from the image.
public enum D3D12BenchRun {
    public static let diskLabel = "SLBENCH"
    public static let diskSize = 64 << 20
    public static let exeName = "D3DBENCH.EXE"
    public static let scriptName = "SLBENCH.CMD"
    public static let outputName = "OUTPUT.TXT"
    public static let exitName = "EXIT.TXT"

    /// The batch file on the bench disk. It runs from its own drive, so the
    /// drive letter Windows picks does not matter.
    public static func script(quick: Bool) -> String {
        [
            "@echo off",
            "cd /d %~dp0",
            "\(exeName)\(quick ? " quick" : "") > \(outputName) 2> STDERR.TXT",
            "echo %ERRORLEVEL% > \(exitName)",
            "shutdown /s /t 3 /f",
            "",
        ].joined(separator: "\r\n")
    }

    /// Typed into the cmd window: runs the script from whichever drive has it.
    public static var launchLine: String {
        "for %d in (D E F G H I J K L M N) do @if exist %d:\\\(scriptName) %d:\\\(scriptName)"
    }

    public static func diskFiles(exe: Data, quick: Bool) -> [FAT32Image.File] {
        [FAT32Image.File(name: exeName, contents: exe),
         FAT32Image.File(name: scriptName, contents: Data(script(quick: quick).utf8))]
    }

    public enum Failure: Error, CustomStringConvertible {
        case noOutput(exit: String?)
        case timedOut(String)

        public var description: String {
            switch self {
            case .noOutput(let exit):
                return "the guest wrote no \(D3D12BenchRun.outputName)"
                    + (exit.map { " (exit code \($0))" } ?? " (the script did not run: was the desktop up?)")
            case .timedOut(let what): return "timed out: \(what)"
            }
        }
    }

    /// The guest run, over `driver` (real VM or a test fake).
    public static func guest(_ driver: some D3D12BenchGuestDriver, exe: Data, quick: Bool,
                             environment: [String: String], timeout: Duration,
                             log: @Sendable (String) -> Void) async throws -> (D3D12BenchRaw, BenchReport.HostData) {
        try await driver.prepareDisk(diskFiles(exe: exe, quick: quick))
        log("starting the VM")
        try await driver.start(environment: environment)
        do {
            log("waiting for the guest desktop")
            try await driver.waitForDesktop()
            log("starting the bench in the guest")
            try await driver.launch(launchLine)
            log("bench running; waiting for the guest to power off")
            let host = try await driver.waitForPowerOff(timeout: timeout)
            guard let output = try await driver.readDisk(outputName) else {
                let exit = try await driver.readDisk(exitName).map {
                    String(decoding: $0, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                }
                throw Failure.noOutput(exit: exit)
            }
            return (try D3D12BenchRaw.parse(output), host)
        } catch {
            await driver.abort()
            throw error
        }
    }

    /// The host run: the same workload in `d3d12benchhost`, no VM.
    public static func host(binary: URL, library: URL, quick: Bool,
                            environment: [String: String]) async throws -> D3D12BenchRaw {
        let args = (quick ? ["--quick"] : []) + [library.path(percentEncoded: false)]
        // Like QEMU: only the renderer variables the bench sets, none from
        // the user's environment (no environment switches, owner 2026-12-14).
        let full = QEMUCommand.processEnvironment(inherited: ProcessInfo.processInfo.environment, additions: environment)
        let out = try await ProcessRunner.run(binary, args, environment: full, inheritEnvironment: false, check: false)
        guard out.status >= 0, out.status < 128 else {
            throw ProcessRunner.Failure(command: "d3d12benchhost", output: out)
        }
        return try D3D12BenchRaw.parse(out.stdout)
    }
}

/// The steps of a guest run that touch the VM.
public protocol D3D12BenchGuestDriver: Sendable {
    func prepareDisk(_ files: [FAT32Image.File]) async throws
    func start(environment: [String: String]) async throws
    func waitForDesktop() async throws
    /// Opens cmd and types `line` + Enter.
    func launch(_ line: String) async throws
    func waitForPowerOff(timeout: Duration) async throws -> BenchReport.HostData
    func readDisk(_ name: String) async throws -> Data?
    /// Stops the VM if it still runs (after a failure).
    func abort() async
}

/// US-layout key presses for typing into the guest (developer builds only:
/// docs/spikes/real-input-only.md §5).
public enum GuestTyping {
    public struct Unsupported: Error, CustomStringConvertible {
        public var character: Character
        public var description: String { "cannot type \(character.debugDescription) over QMP" }
    }

    static let plain: [Character: String] = [
        " ": "spc", "\n": "ret", "\t": "tab", "\\": "backslash", ";": "semicolon", ".": "dot", ",": "comma",
        "-": "minus", "/": "slash", "'": "apostrophe", "=": "equal", "[": "bracket_left", "]": "bracket_right",
        "`": "grave_accent",
    ]
    static let shifted: [Character: String] = [
        ":": "semicolon", "_": "minus", "%": "5", "@": "2", "(": "9", ")": "0", "\"": "apostrophe", "+": "equal",
        ">": "dot", "<": "comma", "&": "7", "*": "8", "!": "1", "#": "3", "$": "4", "^": "6", "?": "slash",
        "|": "backslash", "{": "bracket_left", "}": "bracket_right", "~": "grave_accent",
    ]

    /// One chord (qcodes pressed together) per character.
    public static func chords(_ text: String) throws -> [[String]] {
        try text.map { c -> [String] in
            if let q = plain[c] { return [q] }
            if let q = shifted[c] { return ["shift", q] }
            guard c.isASCII, let ascii = c.asciiValue else { throw Unsupported(character: c) }
            if c.isLowercase || c.isNumber { return [String(c)] }
            if c.isUppercase { return ["shift", String(UnicodeScalar(ascii + 32))] }
            throw Unsupported(character: c)
        }
    }

    /// `input-send-event` events for a chord: presses in order, or releases in reverse.
    static func chordEvents(_ chord: [String], down: Bool) -> [GuestInputEvent] {
        (down ? chord : chord.reversed()).map { GuestInputEvent.key(qcode: $0, down: down) }
    }
}

/// CPU time of a process tree, sampled from libproc (host data for guest
/// runs: QEMU and the virglrenderer render servers it forks).
public enum ProcessCPU {
    /// CPU seconds (user + system) of one process, or nil if it is gone.
    public static func seconds(_ pid: Int32) -> Double? {
        var info = rusage_info_v2()
        let rc = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, RUSAGE_INFO_V2, $0)
            }
        }
        guard rc == 0 else { return nil }
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        let ticks = Double(info.ri_user_time + info.ri_system_time)
        return ticks * Double(timebase.numer) / Double(timebase.denom) / 1e9
    }

    public static func name(_ pid: Int32) -> String {
        var buf = [CChar](repeating: 0, count: 256)
        let n = proc_name(pid, &buf, UInt32(buf.count))
        return n > 0 ? String(decoding: buf.prefix(Int(n)).map { UInt8(bitPattern: $0) }, as: UTF8.self) : ""
    }

    /// All descendants of `pid` (children, their children, ...).
    public static func descendants(_ pid: Int32) -> [Int32] {
        var out: [Int32] = []
        var queue = [pid]
        while let p = queue.popLast(), out.count < 1024 {
            var buf = [Int32](repeating: 0, count: 512)
            let rc = buf.withUnsafeMutableBytes { proc_listchildpids(p, $0.baseAddress, Int32($0.count)) }
            guard rc > 0 else { continue }
            for child in buf where child > 0 && !out.contains(child) {
                out.append(child)
                queue.append(child)
            }
        }
        return out
    }
}

/// Accumulates CPU time per process across samples, so processes that start
/// or exit inside the window still count (render servers are one per
/// guest D3D context).
public struct CPUWindow: Sendable, Equatable {
    var baseline: [Int32: Double] = [:]
    var last: [Int32: Double] = [:]

    public init() {}

    /// The first sample sets each process's baseline; processes first seen
    /// later count from zero.
    public mutating func record(_ sample: [Int32: Double], isBaseline: Bool = false) {
        for (pid, cpu) in sample {
            if baseline[pid] == nil { baseline[pid] = isBaseline ? cpu : 0 }
            last[pid] = max(last[pid] ?? 0, cpu)
        }
    }

    public func total(where include: (Int32) -> Bool = { _ in true }) -> Double {
        last.keys.filter(include).reduce(0) { $0 + max(0, last[$1]! - baseline[$1]!) }
    }
}

/// Lines of a QEMU log that matter to a bench run.
public enum BenchLogScan {
    /// Distinct `npt: loaded …` lines (prefix stripped), and the `err:` count.
    public static func scan(_ log: String) -> (markers: [String], errors: Int) {
        var markers: [String] = []
        var errors = 0
        for line in log.split(separator: "\n", omittingEmptySubsequences: true) {
            if line.contains("err:") { errors += 1 }
            if let r = line.range(of: "npt: loaded ") {
                let marker = String(line[r.lowerBound...]).trimmingCharacters(in: .whitespaces)
                if !markers.contains(marker), markers.count < 20 { markers.append(String(marker.prefix(300))) }
            }
        }
        return (markers, errors)
    }
}

/// Decides when the guest screen has settled: `stableCount` identical
/// captures in a row of a screen that is not mostly black (QMP screendump is
/// black once the 3D driver owns the display, so a black screen proves
/// nothing), no sooner than `minimum` after start.
public struct ScreenSettle: Sendable {
    public var minimum: Duration
    public var stableCount: Int
    public var minimumNonBlack: Double
    var previous: Data?
    var run = 0

    public init(minimum: Duration = .seconds(30), stableCount: Int = 3, minimumNonBlack: Double = 0.05) {
        self.minimum = minimum
        self.stableCount = stableCount
        self.minimumNonBlack = minimumNonBlack
    }

    /// Feeds one capture taken `elapsed` after start; true once settled.
    public mutating func feed(_ image: Data, nonBlack: Double, elapsed: Duration) -> Bool {
        if nonBlack >= minimumNonBlack, image == previous { run += 1 } else { run = nonBlack >= minimumNonBlack ? 1 : 0 }
        previous = image
        return elapsed >= minimum && run >= stableCount
    }
}

/// The real driver: one VM from a `VMStore`, run by this process.
public actor QEMUBenchGuestDriver: D3D12BenchGuestDriver {
    let config: VMConfig
    let stack: HostStack
    let files: VMFiles
    let runDirectory: URL
    let diskImage: URL
    let display: LaunchOptions.Display
    let bootTimeout: Duration
    let settle: ScreenSettle
    let scratch: URL
    let log: @Sendable (String) -> Void
    var process: VMProcess?
    var startedAt = Date()

    public init(config: VMConfig, stack: HostStack, files: VMFiles, runDirectory: URL, diskImage: URL,
                scratch: URL, display: LaunchOptions.Display = .exported, bootTimeout: Duration = .seconds(420),
                settle: ScreenSettle = ScreenSettle(), log: @escaping @Sendable (String) -> Void) {
        self.config = config
        self.stack = stack
        self.files = files
        self.runDirectory = runDirectory
        self.diskImage = diskImage
        self.scratch = scratch
        self.display = display
        self.bootTimeout = bootTimeout
        self.settle = settle
        self.log = log
    }

    public func prepareDisk(_ files: [FAT32Image.File]) async throws {
        let image = try FAT32Image.make(size: D3D12BenchRun.diskSize, label: D3D12BenchRun.diskLabel, files: files)
        try image.write(to: diskImage)
    }

    public func start(environment: [String: String]) async throws {
        let options = LaunchOptions(display: display,
                                    removableDrives: [RemovableDrive(id: "bench", file: diskImage, isCDROM: false)],
                                    startPaused: true, environmentOverrides: environment)
        let p = VMProcess(config: config, stack: stack, files: files, options: options, runDirectory: runDirectory)
        process = p
        startedAt = Date()
        try await p.start(resume: true)
    }


    public func waitForDesktop() async throws {
        let clock = ContinuousClock()
        let start = clock.now
        guard display == .exported else {
            // QEMU's window: no capture that sees the 3D driver's output, so
            // wait a fixed time instead.
            try await Task.sleep(for: .seconds(90))
            try await requireRunning()
            return
        }
        var settle = self.settle
        let shot = scratch.appending(path: "desktop.png")
        while clock.now - start < bootTimeout {
            try await Task.sleep(for: .seconds(5))
            try await requireRunning()
            // The exported scanout (what `seemlessctl screenshot` reads).
            guard let client = try? DisplayClient(run: RunPaths(directory: runDirectory)) else { continue }
            defer { client.close() }
            guard let frame = try? await client.nextFrame(head: 0, timeout: .seconds(3)) else { continue }
            client.acknowledge(frame)
            guard let png = try? DisplayImage.png(frame.surface) else { continue }
            let nonBlack = DisplayImage.nonBlackFraction(frame.surface)
            if settle.feed(png, nonBlack: nonBlack, elapsed: clock.now - start) {
                try? png.write(to: shot)
                log("guest screen settled after \(Int((clock.now - start).components.seconds)) s (\(shot.lastPathComponent))")
                return
            }
        }
        throw D3D12BenchRun.Failure.timedOut("the guest screen did not settle within \(bootTimeout)")
    }

    func requireRunning() async throws {
        guard let process else { throw D3D12BenchRun.Failure.timedOut("VM not started") }
        switch await process.state {
        case .stopped, .crashed: throw VMProcess.ProcessError.childFailed("QEMU", "the VM stopped before the bench ran")
        default: return
        }
    }

    /// Types `line` into cmd through Run. Guest input exists only in
    /// developer builds and only on the VM owner's input channel
    /// (docs/spikes/real-input-only.md §4–5): the bench owns its VMProcess.
    public func launch(_ line: String) async throws {
        #if SEEMLESS_INPUT_AUTOMATION
        guard let process else { throw D3D12BenchRun.Failure.timedOut("VM not started") }
        let client = try await process.openGuestInput()
        defer { Task { await client.close() } }
        func chord(_ keys: [String]) async throws {
            for down in [true, false] {
                let events = GuestTyping.chordEvents(keys, down: down).flatMap(\.qmp)
                _ = try await client.execute("input-send-event", arguments: ["events": .array(events)])
                try await Task.sleep(for: .milliseconds(down ? 40 : 60))
            }
        }
        try await chord(["meta_l", "r"])
        try await Task.sleep(for: .seconds(2))
        for c in try GuestTyping.chords("cmd\n") { try await chord(c) }
        try await Task.sleep(for: .seconds(3))
        for c in try GuestTyping.chords(line) { try await chord(c) }
        // The CPU window starts at Enter: the whole bench takes seconds.
        await sampleCPU(baseline: true)
        try await chord(["ret"])
        #else
        throw D3D12BenchRun.Failure.timedOut(InputAutomation.unavailable("bench d3d12 (guest runs)"))
        #endif
    }

    var cpuWindow = CPUWindow()
    var processNames: [Int32: String] = [:]
    var windowStart: ContinuousClock.Instant?
    var lastSample: ContinuousClock.Instant?

    func sampleCPU(baseline: Bool) async {
        guard let qemu = await process?.qemuPID else { return }
        var s: [Int32: Double] = [:]
        for pid in [qemu] + ProcessCPU.descendants(qemu) {
            guard let cpu = ProcessCPU.seconds(pid) else { continue }
            s[pid] = cpu
            if processNames[pid] == nil { processNames[pid] = ProcessCPU.name(pid) }
        }
        guard !s.isEmpty else { return }
        cpuWindow.record(s, isBaseline: baseline)
        if baseline { windowStart = ContinuousClock.now }
        lastSample = ContinuousClock.now
    }

    public func waitForPowerOff(timeout: Duration) async throws -> BenchReport.HostData {
        guard let process, let qemu = await process.qemuPID else { throw D3D12BenchRun.Failure.timedOut("VM not started") }
        let clock = ContinuousClock()
        let start = clock.now
        if windowStart == nil { await sampleCPU(baseline: true) }
        while true {
            if await process.waitForExit(timeout: .milliseconds(250)) { break }
            await sampleCPU(baseline: false)
            if clock.now - start > timeout {
                let shot = scratch.appending(path: "timeout.png")
                if let client = try? DisplayClient(run: RunPaths(directory: runDirectory)) {
                    if let frame = try? await client.nextFrame(head: 0, timeout: .seconds(3)) {
                        client.acknowledge(frame)
                        try? DisplayImage.png(frame.surface).write(to: shot)
                    }
                    client.close()
                }
                throw D3D12BenchRun.Failure.timedOut("the guest did not power off within \(timeout) (screen: \(shot.path(percentEncoded: false)))")
            }
        }
        let renderServers = Set(processNames.filter { $0.value.contains("render_server") }.map(\.key))
        let logText = newestLog().flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""
        let scan = BenchLogScan.scan(logText)
        let span = (lastSample ?? start) - (windowStart ?? start)
        return BenchReport.HostData(
            windowSeconds: Double(span.components.seconds) + Double(span.components.attoseconds) / 1e18,
            qemuCPUSeconds: cpuWindow.total { $0 == qemu },
            renderServerCPUSeconds: renderServers.isEmpty ? nil : cpuWindow.total { renderServers.contains($0) },
            logMarkers: scan.markers, logErrorLines: scan.errors)
    }

    /// This run's QEMU log, archived under the VM's `logs/` on exit.
    func newestLog() -> URL? {
        let urls = (try? FileManager.default.contentsOfDirectory(at: files.logs, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        return urls.filter { $0.lastPathComponent.hasPrefix("qemu-") }
            .compactMap { url -> (URL, Date)? in
                guard let d = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                      d >= startedAt.addingTimeInterval(-5) else { return nil }
                return (url, d)
            }
            .max { $0.1 < $1.1 }?.0
    }

    public func readDisk(_ name: String) async throws -> Data? {
        try FAT32Image.read(try Data(contentsOf: diskImage), name: name)
    }

    public func abort() async {
        guard let process else { return }
        switch await process.state {
        case .stopped, .crashed: return
        default:
            log("stopping the VM")
            _ = await process.stop(graceful: .seconds(30))
        }
    }
}
