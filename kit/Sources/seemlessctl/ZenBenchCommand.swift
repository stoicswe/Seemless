import ArgumentParser
import Foundation
import SeemlessKit

// MARK: - bench zen

extension BenchCommand {
    /// `seemlessctl bench zen` (docs/testing/zen-bench.md): runs the app in
    /// Zen against guest windows from `zenbench.exe` and reports what Zen
    /// costs on the Mac per frame and per window.
    struct Zen: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Measure Zen on the Mac: frame time, GPU and CPU per window, with 1, 2 and 4+ guest windows.",
            discussion: """
            Needs the VM running with an exported display, its agent answering, and a signed-in \
            desktop. For each scenario the bench opens zenbench.exe in the guest (N overlapping \
            windows, L of them repainting at 60 Hz), starts the app in Zen with --zen-bench-out, \
            measures after a warm-up, quits the app and closes the windows. Uses the VM's own Zen \
            settings (per-app hosts, atlas: `seemlessctl zen`). Quit Seemless first: the bench \
            needs the agent channel and its own app instance.
            """)
        @OptionGroup var vm: VMSelection
        @OptionGroup var assets: ImageAssetsLocation
        @Option(help: ArgumentHelp("Scenarios, comma-separated: N or N:L (N windows, L repainting).", valueName: "list"))
        var scenarios = "1,2,4,4:1"
        @Option(help: "Seconds measured per scenario.") var seconds: Double = 20
        @Option(help: "Seconds between Zen's first frame and the measurement.") var warmup: Double = 5
        @Option(help: "Seconds to wait for the guest windows, then for Zen's first frame.") var startTimeout: Double = 120
        @Option(help: ArgumentHelp("The app under test (default: build/app/Seemless.app).", valueName: "app"))
        var app: String?
        @Option(help: ArgumentHelp("Guest program (default: build/bench/guest/zenbench.exe; guest/tools/zenbench/build.sh).", valueName: "exe"))
        var exe: String?
        @Option(help: "Free-text label stored in the report.") var label: String?
        @Option(help: ArgumentHelp("Report file. Default: bench-zen-<time>.json here.", valueName: "file"))
        var out: String?

        func run() async throws {
            setvbuf(stdout, nil, _IOLBF, 0)
            let say: @Sendable (String) -> Void = { print("[\(Date().formatted(date: .omitted, time: .standard))] \($0)") }
            let list = try scenarios.split(separator: ",").map { try ZenBenchScenario.parse(String($0)) }
            guard !list.isEmpty else { throw ValidationError("no scenarios") }
            guard seconds >= 1, seconds <= 600, warmup >= 0, warmup <= 120 else {
                throw ValidationError("--seconds 1…600, --warmup 0…120")
            }
            let stack = try vm.stack()
            let repo = stack.prefix.deletingLastPathComponent().deletingLastPathComponent()
            let appURL = app.map { URL(filePath: $0, directoryHint: .isDirectory).standardizedFileURL }
                ?? repo.appending(path: "build/app/Seemless.app", directoryHint: .isDirectory)
            let binary = appURL.appending(path: "Contents/MacOS/Seemless")
            guard FileManager.default.isExecutableFile(atPath: binary.path(percentEncoded: false)) else {
                throw ValidationError("app not found: \(appURL.path(percentEncoded: false)) (scripts/build-app.sh)")
            }
            let exeURL = exe.map { URL(filePath: $0).standardizedFileURL }
                ?? stack.prefix.deletingLastPathComponent().appending(path: "bench/guest/zenbench.exe")
            guard FileManager.default.fileExists(atPath: exeURL.path(percentEncoded: false)) else {
                throw ValidationError("guest program not found: \(exeURL.path(percentEncoded: false)) (guest/tools/zenbench/build.sh)")
            }
            let remote = try vm.remote()
            let prefs = DisplayPreferences.load(vm.files)
            let config = try vm.store().load(vm.name)
            let outURL = URL(filePath: out ?? "bench-zen-\(D3D12.stamp()).json").standardizedFileURL
            let work = outURL.deletingPathExtension().appendingPathExtension("run")
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
            let manager = VMManager(layout: vm.layout, stack: stack)

            // Hello only: windows.v1 clients that come and go have left
            // agent 0.0.13 answering no Hello (zen-bench.md), so the app's Zen
            // session is the bench's only windows.v1 client.
            var agentVersion: String?
            if let c = try? await connect(remote) {
                agentVersion = await c.negotiated?.peerBuild
                await c.close()
                try await Task.sleep(for: .seconds(2))
            }
            say("agent \(agentVersion ?? "unknown")")

            let samples = work.appending(path: "samples", directoryHint: .isDirectory)
            try? FileManager.default.removeItem(at: samples)
            try FileManager.default.createDirectory(at: samples, withIntermediateDirectories: true)
            let process = Process()
            process.executableURL = binary
            process.arguments = ["--root", vm.layout.root.path(percentEncoded: false), "--open", "zen:\(vm.name)",
                                 "--zen-bench-out", samples.path(percentEncoded: false)]
            let log = work.appending(path: "app.log")
            FileManager.default.createFile(atPath: log.path(percentEncoded: false), contents: nil)
            let handle = try FileHandle(forWritingTo: log)
            defer { try? handle.close() }
            process.standardOutput = handle
            process.standardError = handle
            try process.run()
            defer { stop(process) }
            say("app started (pid \(process.processIdentifier))")
            // An idle desktop sends no display frames, so there may be no
            // sample yet: give Zen a moment, then check it is still up.
            try await Task.sleep(for: .seconds(8))
            guard process.isRunning else { throw ValidationError("the app quit (log: \(log.path(percentEncoded: false)))") }
            guard try await waitVisible(samples, process: process, timeout: 30, { $0 == 0 }) else {
                throw ValidationError("windows are open in the guest: close them first (Zen shows \(Self.visibleNow(samples)))")
            }

            var metrics: [String: BenchMetric] = [:]
            var runs: [ZenBenchInfo.Run] = []
            var errors: [BenchReport.TestError] = []
            for sc in list {
                say("\(sc.name): \(sc.windows) window(s), \(sc.live) live")
                do {
                    let (run, m) = try await one(sc, remote: remote, manager: manager, exeURL: exeURL, work: work,
                                                 samples: samples, process: process, say: say)
                    runs.append(run)
                    metrics.merge(m) { $1 }
                    if run.frames == 0 { errors.append(.init(test: sc.name, step: ZenBench.Failure.noSamples(sc.name).description)) }
                } catch {
                    say("\(sc.name) failed: \(error)")
                    errors.append(.init(test: sc.name, step: "\(error)"))
                    if !process.isRunning { break }
                }
            }
            stop(process)

            var guestDisplay: String?
            if let client = try? DisplayClient(run: remote.record.run) {
                _ = try? await client.nextFrame(head: 0, timeout: .seconds(2))
                guestDisplay = client.scanout(head: 0).map { "\($0.width)x\($0.height)" }
                client.close()
            }
            let repoPrefix = repo.path(percentEncoded: false).hasSuffix("/") ? repo.path(percentEncoded: false)
                : repo.path(percentEncoded: false) + "/"
            let rel = { (s: String) in s.replacingOccurrences(of: repoPrefix, with: "") }
            let environment = BenchReport.Environment(
                command: rel(CommandLine.arguments.map(D3D12.quoted).joined(separator: " ")),
                hostModel: D3D12.sysctl("hw.model") ?? "unknown",
                macOS: ProcessInfo.processInfo.operatingSystemVersionString,
                powerSource: await D3D12.powerSource(),
                seemlessRevision: await D3D12.revision(repo),
                backendLibrary: rel(appURL.path(percentEncoded: false)), backendSHA256: D3D12.sha256(binary),
                environment: [:],
                vm: BenchReport.VMInfo(name: vm.name, cpus: config.cpuCount, memoryMiB: config.memoryMiB,
                                       graphicsBackend: config.graphicsBackend.rawValue))
            let info = ZenBenchInfo(runs: runs, appHosts: prefs.zenAppHosts, atlas: prefs.zenAtlas,
                                    guestDisplay: guestDisplay, warmupSeconds: warmup, agentVersion: agentVersion)
            let report = ZenBench.report(label: label ?? "zen \(scenarios)", environment: environment, info: info,
                                         metrics: metrics, errors: errors)
            try report.encoded().write(to: outURL)
            print(report.text())
            print("wrote \(outURL.path(percentEncoded: false))")
            if !errors.isEmpty { throw ExitCode(1) }
        }

        /// One scenario inside the running Zen session: open the guest
        /// program, wait until Zen shows its windows, warm up, measure, wait
        /// until the program has quit (it ends by itself).
        private func one(_ sc: ZenBenchScenario, remote: VMRemote, manager: VMManager, exeURL: URL, work: URL,
                         samples: URL, process: Process, say: @escaping @Sendable (String) -> Void)
            async throws -> (ZenBenchInfo.Run, [String: BenchMetric]) {
            // Up to startTimeout to appear, then warm-up and measurement, then a margin.
            let lifetime = Int(startTimeout + warmup + seconds + 10)
            let program = work.appending(path: sc.guestProgram(lifetimeSeconds: lifetime))
            try? FileManager.default.removeItem(at: program)
            try FileManager.default.copyItem(at: exeURL, to: program)
            let launched = Date()
            _ = try await manager.launch(vm.name, installer: program, assets: assets.found)
            guard try await waitVisible(samples, process: process, timeout: startTimeout, { $0 >= sc.windows }) else {
                throw ValidationError("Zen did not show \(sc.windows) window(s) within \(Int(startTimeout)) s")
            }
            say("Zen shows \(sc.windows) window(s); warm-up \(Int(warmup)) s, then \(Int(seconds)) s measured")
            try await Task.sleep(for: .milliseconds(Int(warmup * 1000)))
            let a = try await Self.ps(), start = Date().timeIntervalSince1970
            try await Task.sleep(for: .milliseconds(Int(seconds * 1000)))
            let b = try await Self.ps(), end = Date().timeIntervalSince1970
            guard process.isRunning else { throw ValidationError("the app quit during the measurement") }
            guard Date().timeIntervalSince(launched) < Double(lifetime) else {
                throw ValidationError("the guest program's lifetime ended before the measurement did")
            }

            let (all, skipped) = Self.read(samples)
            let inWindow = all.filter { $0.wall >= start && $0.wall <= end && $0.visible > 0 }
            let appPID = process.processIdentifier
            let ws = { (l: [ZenBenchProcess]) in l.filter { $0.command.hasSuffix("WindowServer -daemon") || $0.command.hasSuffix("/WindowServer") } }
            let cpu = ZenBench.CPU(
                seemless: ZenBenchProcess.used(from: ZenBenchProcess.zen(a, appPID: appPID), to: ZenBenchProcess.zen(b, appPID: appPID)),
                windowServer: ws(b).isEmpty ? nil : ZenBenchProcess.used(from: ws(a), to: ws(b)))
            let measured = end - start
            let run = ZenBenchInfo.Run(scenario: sc, seconds: measured, frames: Set(inWindow.map(\.serial)).count,
                                       processes: Set(inWindow.map(\.pid)).count, skipped: skipped)
            say(String(format: "%@: %d frames, Seemless CPU %.2f s, WindowServer CPU %.2f s", sc.name, run.frames,
                       cpu.seemless, cpu.windowServer ?? -1))
            // A window can drop out of Zen for a moment (occlusion), so wait
            // out the program's lifetime, then for no windows at all.
            let left = Double(lifetime) - Date().timeIntervalSince(launched) + 2
            say("waiting \(Int(max(0, left))) s for the guest program to quit")
            if left > 0 { try await Task.sleep(for: .milliseconds(Int(left * 1000))) }
            guard try await waitVisible(samples, process: process, timeout: 60, hold: 5, { $0 == 0 }) else {
                throw ValidationError("the guest program's windows did not go away")
            }
            return (run, ZenBench.metrics(sc, samples: inWindow, seconds: measured, cpu: cpu))
        }

        /// Waits until the windows Zen shows (from its samples) satisfy `ok`.
        private func waitVisible(_ samples: URL, process: Process, timeout: Double, hold: Double = 2,
                                 _ ok: (Int) -> Bool) async throws -> Bool {
            let deadline = Date().addingTimeInterval(timeout)
            var since: Date?
            while Date() < deadline {
                guard process.isRunning else { throw ValidationError("the app quit") }
                if ok(Self.visibleNow(samples)) {
                    // Hold: windows appear one by one.
                    if let s = since { if Date().timeIntervalSince(s) >= hold { return true } } else { since = Date() }
                } else {
                    since = nil
                }
                try await Task.sleep(for: .milliseconds(500))
            }
            return false
        }

        static func visibleNow(_ samples: URL) -> Int {
            ZenBench.visible(read(samples).samples, at: Date().timeIntervalSince1970, within: 2)
        }

        private func stop(_ p: Process) {
            guard p.isRunning else { return }
            p.terminate()
            let until = Date().addingTimeInterval(5)
            while p.isRunning, Date() < until { usleep(100_000) }
            if p.isRunning { kill(p.processIdentifier, SIGKILL) }
            // Per-app hosts quit when their parent goes away.
            usleep(2_000_000)
        }

        static func read(_ folder: URL) -> (samples: [ZenBenchSample], skipped: Int) {
            let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
            var out: [ZenBenchSample] = []
            var skipped = 0
            for f in files where f.pathExtension == "jsonl" {
                guard let data = try? Data(contentsOf: f) else { continue }
                let r = ZenBenchSample.read(data)
                out += r.samples
                skipped += r.skipped
            }
            return (out, skipped)
        }

        static func ps() async throws -> [ZenBenchProcess] {
            let r = try await ProcessRunner.run(URL(filePath: "/bin/ps"), ["-axww", "-o", "pid=,ppid=,cputime=,command="])
            return ZenBenchProcess.parse(r.stdoutString)
        }

        private func connect(_ remote: VMRemote) async throws -> AgentClient {
            var options = AgentClient.Options(capabilities: [AgentHandshake.Capability.core])
            options.helloTimeout = .seconds(10)
            // The agent serves one client: right after another one leaves,
            // Hello can be slow. Try three times.
            var last: Error?
            for attempt in 0..<3 {
                if attempt > 0 { try await Task.sleep(for: .seconds(3)) }
                do {
                    return try await AgentClient.connect(socket: remote.record.run.agentSocket, options: options,
                                                         connectTimeout: .seconds(2))
                } catch { last = error }
            }
            throw last!
        }
    }
}
