import ArgumentParser
import CryptoKit
import Foundation
import SeemlessKit

// MARK: - bench (WP7.10c)

struct BenchCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "bench",
        abstract: "Performance benches with machine-readable results (bench.json).",
        discussion: """
        CLAUDE.md: no performance change without before/after numbers. Run a bench before \
        and after a change, then `bench compare before.json after.json`.
        """,
        subcommands: [D3D12.self, Zen.self, Compare.self, Show.self])

    struct D3D12: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "d3d12",
            abstract: "D3D12 backend bench: frame times, draw rate, PSO creation, submit latency, uploads.",
            discussion: """
            --target guest (default) runs d3d12bench.exe in a stopped VM: it boots the VM with a \
            bench disk, waits for the desktop, types the command into cmd over QMP (no agent \
            needed; US keyboard layout), and reads the results after Windows powers off. The \
            VM must sign in by itself. --target host runs the same scenes on the Mac against \
            the library, with no VM. Build the programs first: guest/tools/d3d12bench/build.sh.

            Each run gets an empty shader cache unless --keep-shader-cache, so PSO numbers \
            are cold. Example (WP7.5 VM, DXIL on):
              seemlessctl bench d3d12 --root build/wp75/root --name wp75 \\
                --capset-caps 0xf7 --vkd3d-shader-model 6_6 --out base.json

            There are no environment switches (owner, 2026-12-14): every setting is an option \
            here or the VM's own configuration, and renderer variables from your shell are \
            ignored. A DXMT build under test (WP7.10):
              seemlessctl bench d3d12 --root build/wp75/root --name wp75 \\
                --library $PWD/build/wp76/prefix/lib/libdxmt-native.dylib \\
                --d3d11-library $PWD/build/wp76/prefix/lib/libdxmt-native.dylib \\
                --renderer-prefix $PWD/build/wp76/virgl-prefix --out after.json
            """)

        enum Target: String, ExpressibleByArgument, CaseIterable { case guest, host }

        @OptionGroup var vm: VMSelection
        @Option(help: "Where the workload runs: guest (a VM) or host (this Mac, no VM).") var target: Target = .guest
        @Option(help: ArgumentHelp("D3D12 library under test (NPT_D3D12_LIBRARY_PATH). Default: the VM's D3D12 setting (guest) or DXMT (host).",
                                   valueName: "dylib"))
        var library: String?
        @Option(help: ArgumentHelp("D3D11 and DXGI library for the renderer (the DXMT umbrella under test). Default: the stack's.",
                                   valueName: "dylib"))
        var d3d11Library: String?
        @Option(help: ArgumentHelp("A private virglrenderer build (its lib/ and libexec/virgl_render_server), e.g. build/wp76/virgl-prefix.",
                                   valueName: "dir"))
        var rendererPrefix: String?
        @Option(help: ArgumentHelp("Direct3D 12 submission for DXMT: metal4 or metal3. Default: the VM's setting (guest), metal4 (host).",
                                   valueName: "api"))
        var d3d12Submission: String?
        @Option(help: ArgumentHelp("Override Neptune's capset caps word (testing only), e.g. 0xf7.", valueName: "hex"))
        var capsetCaps: String?
        @Option(help: ArgumentHelp("vkd3d-proton's reported shader model (testing only), e.g. 6_6.", valueName: "6_x"))
        var vkd3dShaderModel: String?
        @Flag(help: "Fewer samples (smoke test; not comparable with full runs).") var quick = false
        @Option(help: "Free-text label stored in the report.") var label: String?
        @Option(help: ArgumentHelp("Report file. Default: bench-d3d12-<target>-<time>.json here.", valueName: "file"))
        var out: String?
        @Option(help: ArgumentHelp("Guest program (default: build/bench/guest/d3d12bench.exe).", valueName: "exe"))
        var exe: String?
        @Option(help: ArgumentHelp("Host program (default: build/bench/bin/d3d12benchhost).", valueName: "path"))
        var hostBinary: String?
        @Flag(help: "Keep the VM's own vkd3d-proton shader cache (warm PSOs) instead of an empty one.")
        var keepShaderCache = false
        @Flag(help: "Show QEMU's window instead of exporting the display without a window.") var window = false
        @Option(help: "Seconds to wait for the guest desktop.") var bootTimeout = 420
        @Option(help: "Seconds the bench may run in the guest, until Windows has powered off.") var timeout = 900

        func run() async throws {
            setvbuf(stdout, nil, _IOLBF, 0)
            let stack = try vm.stack()
            // Default: the VM's D3D12 setting (guest), DXMT (host).
            var defaultImplementation = VMConfig.D3D12Implementation.dxmt
            if target == .guest, let c = try? VMStore(layout: vm.layout, stack: stack).load(vm.name) {
                defaultImplementation = c.d3d12Implementation
            }
            let lib = library.map { URL(filePath: $0).standardizedFileURL } ?? stack.d3d12Library(for: defaultImplementation)
            guard FileManager.default.fileExists(atPath: lib.path(percentEncoded: false)) else {
                throw ValidationError("library not found: \(lib.path(percentEncoded: false))")
            }
            // Typed options only: the bench passes these to the renderer
            // itself; nothing comes from the shell's environment.
            var extra: [String: String] = [:]
            let path = { (s: String) in URL(filePath: s).standardizedFileURL.path(percentEncoded: false) }
            if let d3d11Library {
                guard FileManager.default.fileExists(atPath: path(d3d11Library)) else {
                    throw ValidationError("--d3d11-library not found: \(d3d11Library)")
                }
                extra["NPT_D3D11_LIBRARY_PATH"] = path(d3d11Library)
                extra["NPT_DXGI_LIBRARY_PATH"] = path(d3d11Library)
            }
            if let rendererPrefix {
                let server = path(rendererPrefix) + "/libexec/virgl_render_server"
                guard FileManager.default.isExecutableFile(atPath: server) else {
                    throw ValidationError("--renderer-prefix has no libexec/virgl_render_server: \(rendererPrefix)")
                }
                extra["DYLD_LIBRARY_PATH"] = path(rendererPrefix) + "/lib"
                extra["RENDER_SERVER_EXEC_PATH"] = server
            }
            let submission = try d3d12Submission.map { value -> VMConfig.D3D12Submission in
                guard let s = VMConfig.D3D12Submission(rawValue: value) else {
                    throw ValidationError("--d3d12-submission must be metal4 or metal3")
                }
                return s
            }
            if let capsetCaps {
                guard capsetCaps.range(of: "^0x[0-9a-fA-F]{1,8}$", options: .regularExpression) != nil else {
                    throw ValidationError("--capset-caps wants a hex word like 0xf7")
                }
                extra["NPT_CAPSET_CAPS"] = capsetCaps
            }
            if let vkd3dShaderModel {
                guard vkd3dShaderModel.range(of: "^6_[0-9]$", options: .regularExpression) != nil else {
                    throw ValidationError("--vkd3d-shader-model wants 6_0 … 6_9")
                }
                extra["VKD3D_SHADER_MODEL"] = vkd3dShaderModel
            }
            let benchDir = stack.prefix.deletingLastPathComponent().appending(path: "bench")
            let stamp = Self.stamp()
            let outURL = URL(filePath: out ?? "bench-d3d12-\(target.rawValue)-\(stamp).json").standardizedFileURL
            let work = outURL.deletingPathExtension().appendingPathExtension("run")
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)

            var environment = ["NPT_D3D12_LIBRARY_PATH": lib.path(percentEncoded: false)]
            if !keepShaderCache {
                let cache = work.appending(path: "shader-cache")
                try? FileManager.default.removeItem(at: cache)
                try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
                environment["VKD3D_SHADER_CACHE_PATH"] = cache.path(percentEncoded: false)
            }
            environment.merge(extra) { $1 }
            let say: @Sendable (String) -> Void = { print("[\(Date().formatted(date: .omitted, time: .standard))] \($0)") }

            let raw: D3D12BenchRaw
            var host: BenchReport.HostData?
            var vmInfo: BenchReport.VMInfo?
            switch target {
            case .host:
                let binary = hostBinary.map { URL(filePath: $0).standardizedFileURL }
                    ?? benchDir.appending(path: "bin/d3d12benchhost")
                guard FileManager.default.isExecutableFile(atPath: binary.path(percentEncoded: false)) else {
                    throw ValidationError("host program not found: \(binary.path(percentEncoded: false)) (guest/tools/d3d12bench/build.sh)")
                }
                environment.removeValue(forKey: "NPT_D3D12_LIBRARY_PATH") // passed as the argument
                environment["DXMT_D3D12_METAL4"] = (submission ?? .metal4) == .metal4 ? "1" : "0"
                say("running \(binary.lastPathComponent) on \(lib.lastPathComponent)")
                raw = try await D3D12BenchRun.host(binary: binary, library: lib, quick: quick, environment: environment)
                environment["NPT_D3D12_LIBRARY_PATH"] = lib.path(percentEncoded: false)
            case .guest:
                let exeURL = exe.map { URL(filePath: $0).standardizedFileURL } ?? benchDir.appending(path: "guest/d3d12bench.exe")
                guard let exeData = try? Data(contentsOf: exeURL) else {
                    throw ValidationError("guest program not found: \(exeURL.path(percentEncoded: false)) (guest/tools/d3d12bench/build.sh)")
                }
                try vm.requireStopped()
                var config = try VMStore(layout: vm.layout, stack: stack).load(vm.name)
                if let submission { config.d3d12Submission = submission }
                // Recorded in the report; QEMUCommand sets the same from the config.
                environment["DXMT_D3D12_METAL4"] = config.d3d12Submission == .metal4 ? "1" : "0"
                guard config.graphicsBackend == .dxmt else {
                    throw ValidationError("VM '\(vm.name)' uses \(config.graphicsBackend.rawValue); the D3D12 bench needs the dxmt backend")
                }
                vmInfo = BenchReport.VMInfo(name: vm.name, cpus: config.cpuCount, memoryMiB: config.memoryMiB,
                                            graphicsBackend: config.graphicsBackend.rawValue)
                let driver = QEMUBenchGuestDriver(
                    config: config, stack: stack, files: vm.files, runDirectory: vm.layout.runDirectory(pid: getpid()),
                    diskImage: work.appending(path: "bench-disk.img"), scratch: work,
                    display: window ? .cocoaWindow : .exported, bootTimeout: .seconds(bootTimeout), log: say)
                let result = try await D3D12BenchRun.guest(driver, exe: exeData, quick: quick, environment: environment,
                                                           timeout: .seconds(timeout), log: say)
                raw = result.0
                host = result.1
            }

            // Paths inside the checkout are stored relative to it, so reports
            // kept in docs/bench/ are the same on every machine.
            let repo = stack.prefix.deletingLastPathComponent().deletingLastPathComponent()
            let repoPrefix = repo.path(percentEncoded: false).hasSuffix("/") ? repo.path(percentEncoded: false)
                : repo.path(percentEncoded: false) + "/"
            let rel = { (s: String) in s.replacingOccurrences(of: repoPrefix, with: "") }
            if var h = host { h.logMarkers = h.logMarkers.map(rel); host = h }
            let environmentInfo = BenchReport.Environment(
                command: rel(CommandLine.arguments.map(Self.quoted).joined(separator: " ")),
                hostModel: Self.sysctl("hw.model") ?? "unknown",
                macOS: ProcessInfo.processInfo.operatingSystemVersionString,
                powerSource: await Self.powerSource(),
                seemlessRevision: await Self.revision(repo),
                backendLibrary: rel(lib.path(percentEncoded: false)), backendSHA256: Self.sha256(lib),
                environment: environment.mapValues(rel), vm: vmInfo)
            let report = BenchReport.make(raw: raw, label: label ?? "\(target.rawValue) \(lib.lastPathComponent)",
                                          environment: environmentInfo, host: host)
            try report.encoded().write(to: outURL)
            print(report.text())
            print("wrote \(outURL.path(percentEncoded: false))")
            if !report.errors.isEmpty { throw ExitCode(1) }
        }

        static func stamp() -> String {
            let f = DateFormatter()
            f.dateFormat = "yyyyMMdd-HHmmss"
            f.locale = Locale(identifier: "en_US_POSIX")
            return f.string(from: Date())
        }

        static func quoted(_ s: String) -> String {
            s.contains(where: { $0 == " " || $0 == "'" || $0 == "\"" }) ? "'\(s.replacingOccurrences(of: "'", with: "'\\''"))'" : s
        }

        static func sysctl(_ name: String) -> String? {
            var size = 0
            guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
            var buf = [CChar](repeating: 0, count: size)
            guard sysctlbyname(name, &buf, &size, nil, 0) == 0 else { return nil }
            return String(decoding: buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        }

        static func sha256(_ url: URL) -> String? {
            guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
            return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        }

        static func powerSource() async -> String? {
            guard let out = try? await ProcessRunner.run(URL(filePath: "/usr/bin/pmset"), ["-g", "ps"]),
                  let line = out.stdoutString.split(separator: "\n").first,
                  let a = line.firstIndex(of: "'"), let b = line.lastIndex(of: "'"), a < b else { return nil }
            return String(line[line.index(after: a)..<b])
        }

        static func revision(_ repo: URL) async -> String? {
            guard FileManager.default.fileExists(atPath: repo.appending(path: ".git").path(percentEncoded: false)),
                  let out = try? await ProcessRunner.run(URL(filePath: "/usr/bin/git"),
                                                         ["-C", repo.path(percentEncoded: false), "describe", "--always", "--dirty"])
            else { return nil }
            let s = out.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)
            return s.isEmpty ? nil : s
        }
    }

    struct Compare: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Compare two bench.json reports (base first).",
            discussion: "Exits 1 when a metric got worse by more than the threshold, so scripts can gate on it.")
        @Argument(help: "Base report (before).") var base: String
        @Argument(help: "New report (after).") var new: String
        @Option(help: "Statistic to compare.") var statistic: String = "p50"
        @Option(help: "Changes smaller than this (percent) count as the same.") var threshold: Double = 5

        func run() throws {
            guard let stat = BenchStatistic(rawValue: statistic) else {
                throw ValidationError("statistic: one of \(BenchStatistic.allCases.map(\.rawValue).joined(separator: ", "))")
            }
            let a = try BenchReport.load(Data(contentsOf: URL(filePath: base)))
            let b = try BenchReport.load(Data(contentsOf: URL(filePath: new)))
            let c = BenchComparison.compare(a, b, statistic: stat, thresholdPercent: threshold)
            print(c.text(baseLabel: a.label, newLabel: b.label))
            if !c.worse.isEmpty { throw ExitCode(1) }
        }
    }

    struct Show: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Print a bench.json report as a table.")
        @Argument(help: "Report file.") var report: String
        func run() throws {
            print(try BenchReport.load(Data(contentsOf: URL(filePath: report))).text())
        }
    }
}
