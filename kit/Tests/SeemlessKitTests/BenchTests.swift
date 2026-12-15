import Foundation
import Testing
@testable import SeemlessKit

// WP7.10c: `seemlessctl bench d3d12` logic. The workload itself (C, in
// guest/tools/d3d12bench) is exercised by the real runs recorded in STATUS.

enum BenchFixtures {
    /// Raw workload output in the shape bench_scenes.h prints.
    static func raw(target: String = "guest", quick: Bool = false, frameNS: [UInt64] = [2_000_000, 1_000_000, 3_000_000],
                    batchNS: [UInt64] = [5_000_000], uploadNS: [UInt64] = [1_000_000], hash: String = "0xdaec8345",
                    extraTests: String = "", status: String = "done") -> String {
        func list(_ v: [UInt64]) -> String { v.map(String.init).joined(separator: ",") }
        return """
        {"schema":"seemless.d3d12bench.raw/1","target":"\(target)","quick":\(quick),
        "adapter":{"name":"Red Hat VirtIO GPU 3D controller","vendor":6900,"device":4176},
        "device":{"hr":"0x00000000","feature_level":"12_1","shader_model":"6.6","binding_tier":3,"tiled_tier":2},
        "config":{"width":1280,"height":720,"frame_draws":256,"frames":3},
        "tests":[
        {"name":"device_create","variant":"","unit":"ns","per_sample":1,"samples":[90000000]},
        {"name":"frame_time","variant":"dxbc","unit":"ns","per_sample":256,"fnv1a":"\(hash)","samples":[\(list(frameNS))]},
        {"name":"batch_time","variant":"dxbc","unit":"ns","per_sample":10000,"samples":[\(list(batchNS))]},
        {"name":"upload_gpu_copy","variant":"","unit":"ns","per_sample":33554432,"samples":[\(list(uploadNS))]}\(extraTests)
        ],
        "failures":0,"status":"\(status)"}

        """
    }

    static func report(_ text: String = raw(), label: String = "test") throws -> BenchReport {
        let env = BenchReport.Environment(command: "seemlessctl bench d3d12", hostModel: "Mac15,3", macOS: "27.3", powerSource: "AC Power",
                                          seemlessRevision: nil, backendLibrary: "/p/lib/libvkd3d-proton-d3d12.dylib",
                                          backendSHA256: nil, environment: [:],
                                          vm: BenchReport.VMInfo(name: "wp75", cpus: 4, memoryMiB: 8192, graphicsBackend: "dxmt"))
        return BenchReport.make(raw: try D3D12BenchRaw.parse(Data(text.utf8)), label: label, environment: env, host: nil,
                                createdAt: Date(timeIntervalSince1970: 0))
    }
}

@Suite struct D3D12BenchRawTests {
    @Test func parsesWorkloadOutput() throws {
        let raw = try D3D12BenchRaw.parse(Data(BenchFixtures.raw().utf8))
        #expect(raw.target == "guest")
        #expect(raw.device.featureLevel == "12_1")
        #expect(raw.device.shaderModel == "6.6")
        #expect(raw.tests.map(\.id) == ["device_create", "frame_time.dxbc", "batch_time.dxbc", "upload_gpu_copy"])
        #expect(raw.tests[1].perSample == 256)
        #expect(raw.tests[1].fnv1a == "0xdaec8345")
        #expect(raw.config?["frame_draws"] == 256)
    }

    @Test func recognisesACutOffRun() {
        let text = BenchFixtures.raw()
        let cut = String(text.prefix(text.count / 2))
        #expect(throws: D3D12BenchRaw.Failure.truncated) { try D3D12BenchRaw.parse(Data(cut.utf8)) }
        #expect(throws: D3D12BenchRaw.Failure.empty) { try D3D12BenchRaw.parse(Data("\r\n".utf8)) }
    }

    @Test func rejectsWhatAGuestMustNotSend() {
        func rejects(_ text: String, _ comment: Comment) {
            #expect(throws: D3D12BenchRaw.Failure.self, comment) { try D3D12BenchRaw.parse(Data(text.utf8)) }
        }
        let good = BenchFixtures.raw()
        rejects(good.replacingOccurrences(of: "raw/1", with: "raw/2"), "unknown schema")
        rejects(BenchFixtures.raw(status: "running"), "unfinished")
        rejects(good.replacingOccurrences(of: "\"target\":\"guest\"", with: "\"target\":\"cloud\""), "target")
        rejects(good.replacingOccurrences(of: "\"name\":\"device_create\"", with: "\"name\":\"../x\""), "test name")
        rejects(good.replacingOccurrences(of: "\"variant\":\"dxbc\",\"unit\":\"ns\",\"per_sample\":256",
                                          with: "\"variant\":\"spirv\",\"unit\":\"ns\",\"per_sample\":256"), "variant")
        rejects(good.replacingOccurrences(of: "\"unit\":\"ns\",\"per_sample\":1,", with: "\"unit\":\"ms\",\"per_sample\":1,"), "unit")
        rejects(good.replacingOccurrences(of: "\"per_sample\":256", with: "\"per_sample\":0"), "per_sample")
        rejects(good.replacingOccurrences(of: "0xdaec8345", with: "0xDAEC8345"), "hash format")
        rejects(good.replacingOccurrences(of: "\"hr\":\"0x00000000\"", with: "\"hr\":\"S_OK\""), "device hr")
        rejects(BenchFixtures.raw(frameNS: [700_000_000_000]), "a sample longer than ten minutes")
        rejects(BenchFixtures.raw(frameNS: Array(repeating: 1, count: D3D12BenchRaw.maxSamples + 1)), "too many samples")
        rejects(BenchFixtures.raw(extraTests: #",{"name":"device_create","variant":"","unit":"ns","per_sample":1,"samples":[1]}"#),
                "duplicate test")
        rejects(good.replacingOccurrences(of: "\"failures\":0", with: "\"failures\":-1"), "failures")
        rejects(good.replacingOccurrences(of: "Red Hat VirtIO GPU 3D controller", with: String(repeating: "x", count: 200)),
                "adapter name")
        #expect(throws: D3D12BenchRaw.Failure.tooLarge(D3D12BenchRaw.maxBytes + 1)) {
            try D3D12BenchRaw.parse(Data(count: D3D12BenchRaw.maxBytes + 1))
        }
    }

    @Test func errorsAreKept() throws {
        let failing = #",{"name":"pso_create_first","variant":"dxil","unit":"ns","per_sample":1,"error":"CreateGraphicsPipelineState","hr":"0x80004005","samples":[]}"#
        let report = try BenchFixtures.report(BenchFixtures.raw(extraTests: failing))
        #expect(report.errors == [BenchReport.TestError(test: "pso_create_first.dxil", step: "CreateGraphicsPipelineState",
                                                        hr: "0x80004005")])
        #expect(report.metrics["pso_create_first.dxil"] == nil)
    }
}

@Suite struct BenchSummaryTests {
    @Test func nearestRankPercentiles() throws {
        let s = try #require(BenchSummary.of((1...100).map(Double.init).shuffled()))
        #expect(s.count == 100)
        #expect(s.min == 1 && s.max == 100)
        #expect(s.p50 == 50 && s.p95 == 95 && s.p99 == 99)
        #expect(s.mean == 50.5)
    }

    @Test func smallSamples() throws {
        let one = try #require(BenchSummary.of([7]))
        #expect(one.p50 == 7 && one.p99 == 7)
        let three = try #require(BenchSummary.of([3, 1, 2]))
        #expect(three.p50 == 2 && three.p95 == 3)
        #expect(BenchSummary.of([]) == nil)
    }
}

@Suite struct BenchReportTests {
    @Test func metricsInMillisecondsWithRates() throws {
        let r = try BenchFixtures.report()
        #expect(r.schema == "seemless.bench/1")
        #expect(r.kind == "d3d12")
        #expect(r.metrics["frame_time.dxbc"]?.unit == "ms")
        #expect(r.metrics["frame_time.dxbc"]?.summary.p50 == 2)
        #expect(r.metrics["frame_time.dxbc"]?.better == .lower)
        // 10,000 draws in 5 ms.
        #expect(r.metrics["batch_time_rate.dxbc"]?.summary.p50 == 2_000_000)
        #expect(r.metrics["batch_time_rate.dxbc"]?.better == .higher)
        #expect(r.metrics["batch_time_rate.dxbc"]?.unit == "draws/s")
        // 32 MiB in 1 ms.
        #expect(r.metrics["upload_gpu_copy_rate"]?.summary.p50 == 33_554.432)
        #expect(r.metrics["upload_gpu_copy_rate"]?.unit == "MB/s")
        #expect(r.metrics["frame_time_rate.dxbc"] == nil)
        #expect(r.hashes == ["frame.dxbc": "0xdaec8345"])
        #expect(r.errors.isEmpty)
        #expect(r.createdAt == "1970-01-01T00:00:00Z")
        #expect(r.orderedMetricIDs == ["device_create", "frame_time.dxbc", "batch_time.dxbc", "batch_time_rate.dxbc",
                                       "upload_gpu_copy", "upload_gpu_copy_rate"])
    }

    @Test func roundTripsThroughJSON() throws {
        let r = try BenchFixtures.report()
        let back = try BenchReport.load(try r.encoded())
        #expect(back == r)
        #expect(throws: D3D12BenchRaw.Failure.self) {
            try BenchReport.load(Data(String(decoding: try r.encoded(), as: UTF8.self)
                .replacingOccurrences(of: "seemless.bench/1", with: "other/1").utf8))
        }
    }

    @Test func deviceFailureIsAnError() throws {
        let text = """
        {"schema":"seemless.d3d12bench.raw/1","target":"guest","quick":false,
        "adapter":{"name":"none","vendor":0,"device":0},
        "device":{"hr":"0x887a0020"},
        "tests":[],
        "failures":1,"status":"done"}
        """
        let r = try BenchFixtures.report(text)
        #expect(r.errors.first == BenchReport.TestError(test: "device", step: "D3D12CreateDevice", hr: "0x887a0020"))
        #expect(r.metrics.isEmpty)
        #expect(r.text().contains("error: device failed at D3D12CreateDevice (hr 0x887a0020)"))
    }

    @Test func textTableListsEveryMetric() throws {
        let text = try BenchFixtures.report().text()
        #expect(text.contains("bench d3d12 · guest · test · VM wp75 (4 vCPU, 8192 MiB)"))
        #expect(text.contains("FL 12_1, SM 6.6"))
        #expect(text.contains("frame_time.dxbc"))
        #expect(text.contains("batch_time_rate.dxbc"))
        #expect(text.contains("frame hashes: frame.dxbc 0xdaec8345"))
    }
}

@Suite struct BenchComparisonTests {
    @Test func verdictsFollowEachMetricsDirection() throws {
        let base = try BenchFixtures.report(label: "before")
        // Frames 10% faster, batches 2x slower, uploads unchanged.
        let new = try BenchFixtures.report(BenchFixtures.raw(frameNS: [1_800_000, 900_000, 2_700_000],
                                                             batchNS: [10_000_000]), label: "after")
        let c = BenchComparison.compare(base, new)
        func row(_ id: String) -> BenchComparison.Row? { c.rows.first { $0.id == id } }
        #expect(row("frame_time.dxbc")?.verdict == .better)
        #expect(abs((row("frame_time.dxbc")?.deltaPercent ?? 0) + 10) < 1e-9)
        #expect(row("batch_time.dxbc")?.verdict == .worse)
        #expect(row("batch_time_rate.dxbc")?.verdict == .worse)
        #expect(row("batch_time_rate.dxbc")?.deltaPercent == -50)
        #expect(row("upload_gpu_copy")?.verdict == .same)
        #expect(c.worse.map(\.id) == ["batch_time.dxbc", "batch_time_rate.dxbc"])
        #expect(c.warnings.isEmpty)
        #expect(c.text(baseLabel: "before", newLabel: "after").contains("frame_time.dxbc"))
    }

    @Test func thresholdAndStatistic() throws {
        let base = try BenchFixtures.report()
        let new = try BenchFixtures.report(BenchFixtures.raw(frameNS: [2_080_000, 1_000_000, 9_000_000]))
        #expect(BenchComparison.compare(base, new).rows.first { $0.id == "frame_time.dxbc" }?.verdict == .same)
        let p99 = BenchComparison.compare(base, new, statistic: .p99)
        #expect(p99.rows.first { $0.id == "frame_time.dxbc" }?.verdict == .worse)
        #expect(BenchComparison.compare(base, new, thresholdPercent: 1).rows.first { $0.id == "frame_time.dxbc" }?.verdict == .worse)
    }

    @Test func warnsWhenRunsAreNotComparable() throws {
        let base = try BenchFixtures.report()
        let failing = #",{"name":"pso_create_first","variant":"dxbc","unit":"ns","per_sample":1,"samples":[5]}"#
        var new = try BenchFixtures.report(BenchFixtures.raw(target: "host", quick: true, hash: "0x12345678", extraTests: failing))
        new.config["frames"] = 30
        new.device?.shaderModel = "6.0"
        new.environment.powerSource = "Battery Power"
        let c = BenchComparison.compare(base, new)
        #expect(c.warnings.contains("different targets: guest vs host"))
        #expect(c.warnings.contains("one run is --quick: sample counts differ"))
        #expect(c.warnings.contains("workload configuration differs"))
        #expect(c.warnings.contains { $0.hasPrefix("device caps differ") })
        #expect(c.warnings.contains { $0.hasPrefix("frame.dxbc image differs") })
        #expect(c.warnings.contains("power source differs: AC Power vs Battery Power"))
        #expect(c.rows.first { $0.id == "pso_create_first.dxbc" }?.verdict == .missing)
    }
}

@Suite struct FAT32ImageTests {
    static let exe = Data((0..<70_000).map { UInt8(truncatingIfNeeded: $0 &* 7) })

    @Test func writesAndReadsRootFiles() throws {
        let image = try FAT32Image.make(size: 64 << 20, label: "SLBENCH", files: [
            .init(name: "D3DBENCH.EXE", contents: Self.exe),
            .init(name: "slbench.cmd", contents: Data("@echo off\r\n".utf8)),
            .init(name: "EMPTY.TXT", contents: Data()),
        ])
        #expect(image.count == 64 << 20)
        #expect(image[510] == 0x55 && image[511] == 0xAA)
        #expect(String(decoding: image[82..<90], as: UTF8.self) == "FAT32   ")
        #expect(try FAT32Image.list(image) == ["D3DBENCH.EXE", "SLBENCH.CMD", "EMPTY.TXT"])
        #expect(try FAT32Image.read(image, name: "d3dbench.exe") == Self.exe)
        #expect(try FAT32Image.read(image, name: "SLBENCH.CMD") == Data("@echo off\r\n".utf8))
        #expect(try FAT32Image.read(image, name: "EMPTY.TXT") == Data())
        #expect(try FAT32Image.read(image, name: "OUTPUT.TXT") == nil)
        #expect(throws: FAT32Image.Failure.tooLarge(1000)) { try FAT32Image.read(image, name: "D3DBENCH.EXE", limit: 1000) }
    }

    @Test func refusesBadInput() {
        #expect(throws: FAT32Image.Failure.badName("raw.json")) { try FAT32Image.shortName("raw.json") }
        #expect(throws: FAT32Image.Failure.badName("A B.TXT")) { try FAT32Image.shortName("A B.TXT") }
        #expect(throws: FAT32Image.Failure.tooSmall) { try FAT32Image.make(size: 8 << 20, label: "X", files: []) }
        #expect(throws: FAT32Image.Failure.notFAT32("no boot signature")) { try FAT32Image.list(Data(count: 4096)) }
    }

    /// What Windows leaves behind: long-name and deleted entries before the
    /// file, and a fragmented cluster chain.
    @Test func readsWindowsStyleEntriesAndFragmentedFiles() throws {
        var image = try FAT32Image.make(size: 40 << 20, label: "SLBENCH", files: [
            .init(name: "OUTPUT.TXT", contents: Data(repeating: 0x41, count: 1024)),
        ])
        let volume = try FAT32Image.Volume(image)
        let root = try volume.clusterRange(2).lowerBound
        // Shift the file's entry down two slots: an LFN entry and a deleted one first.
        let entry = image[(root + 32)..<(root + 64)]
        var lfn = Data(count: 32)
        lfn[0] = 0x41
        lfn[11] = 0x0F
        var deleted = Data(entry)
        deleted[0] = 0xE5
        image.replaceSubrange((root + 32)..<(root + 128), with: lfn + deleted + entry)
        // The file sits in clusters 3 and 4; move its second half to cluster 10.
        let second = try volume.clusterRange(4)
        let moved = try volume.clusterRange(10)
        image.replaceSubrange(moved, with: Data(repeating: 0x42, count: 512))
        image.replaceSubrange(second, with: Data(repeating: 0, count: 512))
        func setFAT(_ cluster: Int, _ value: UInt32) {
            for fat in 0..<2 {
                let o = volume.fatStart + fat * (volume.dataStart - volume.fatStart) / 2 + cluster * 4
                withUnsafeBytes(of: value.littleEndian) { image.replaceSubrange(o..<(o + 4), with: $0) }
            }
        }
        setFAT(3, 10)
        setFAT(10, 0x0FFF_FFFF)
        setFAT(4, 0)
        let out = try #require(try FAT32Image.read(image, name: "OUTPUT.TXT"))
        #expect(out == Data(repeating: 0x41, count: 512) + Data(repeating: 0x42, count: 512))
        #expect(try FAT32Image.list(image) == ["OUTPUT.TXT"])

        // A loop in the chain is refused, not followed forever.
        setFAT(10, 3)
        #expect(throws: FAT32Image.Failure.corrupt("cluster chain loops")) { try FAT32Image.read(image, name: "OUTPUT.TXT") }
        // So is a pointer past the volume.
        setFAT(10, 0x0FFF_FFF0)
        #expect(throws: FAT32Image.Failure.self) { try FAT32Image.read(image, name: "OUTPUT.TXT") }
    }
}

@Suite struct D3D12BenchRunTests {
    @Test func scriptRunsFromItsOwnDrive() {
        let s = D3D12BenchRun.script(quick: true)
        #expect(s.contains("cd /d %~dp0\r\n"))
        #expect(s.contains("D3DBENCH.EXE quick > OUTPUT.TXT"))
        #expect(s.contains("shutdown /s"))
        #expect(!D3D12BenchRun.script(quick: false).contains("quick"))
        #expect(D3D12BenchRun.launchLine.contains("%d:\\SLBENCH.CMD"))
        #expect(D3D12BenchRun.diskFiles(exe: Data([1]), quick: false).map(\.name) == ["D3DBENCH.EXE", "SLBENCH.CMD"])
    }

    @Test func typingChords() throws {
        #expect(try GuestTyping.chords("cmd\n") == [["c"], ["m"], ["d"], ["ret"]])
        #expect(try GuestTyping.chords("D:\\%@") == [["shift", "d"], ["shift", "semicolon"], ["backslash"],
                                                    ["shift", "5"], ["shift", "2"]])
        #expect(throws: GuestTyping.Unsupported.self) { try GuestTyping.chords("é") }
        // Everything the runner types is typeable.
        _ = try GuestTyping.chords(D3D12BenchRun.launchLine + "\n")
        #expect(GuestTyping.chordEvents(["meta_l", "r"], down: true) == [.key(qcode: "meta_l", down: true), .key(qcode: "r", down: true)])
        #expect(GuestTyping.chordEvents(["meta_l", "r"], down: false) == [.key(qcode: "r", down: false), .key(qcode: "meta_l", down: false)])
    }

    actor FakeGuest: D3D12BenchGuestDriver {
        var calls: [String] = []
        var disk: [String: Data] = [:]
        let output: Data?
        let failDesktop: Bool

        init(output: Data?, failDesktop: Bool = false) {
            self.output = output
            self.failDesktop = failDesktop
        }

        func prepareDisk(_ files: [FAT32Image.File]) async throws {
            calls.append("disk " + files.map(\.name).joined(separator: ","))
        }
        func start(environment: [String: String]) async throws {
            calls.append("start " + environment.keys.sorted().joined(separator: ","))
        }
        func waitForDesktop() async throws {
            calls.append("desktop")
            if failDesktop { throw D3D12BenchRun.Failure.timedOut("desktop") }
        }
        func launch(_ line: String) async throws { calls.append("launch") }
        func waitForPowerOff(timeout: Duration) async throws -> BenchReport.HostData {
            calls.append("poweroff")
            if let output { disk[D3D12BenchRun.outputName] = output }
            disk[D3D12BenchRun.exitName] = Data("3 \r\n".utf8)
            return BenchReport.HostData(windowSeconds: 61, qemuCPUSeconds: 100, renderServerCPUSeconds: 20,
                                        logMarkers: ["npt: loaded D3D12 library: x"], logErrorLines: 0)
        }
        func readDisk(_ name: String) async throws -> Data? { disk[name] }
        func abort() async { calls.append("abort") }
    }

    @Test func guestRunReadsTheOutput() async throws {
        let fake = FakeGuest(output: Data(BenchFixtures.raw().utf8))
        let (raw, host) = try await D3D12BenchRun.guest(fake, exe: Data([0x4d, 0x5a]), quick: false,
                                                        environment: ["NPT_D3D12_LIBRARY_PATH": "/x"],
                                                        timeout: .seconds(1), log: { _ in })
        #expect(raw.tests.count == 4)
        #expect(host.renderServerCPUSeconds == 20)
        #expect(await fake.calls == ["disk D3DBENCH.EXE,SLBENCH.CMD", "start NPT_D3D12_LIBRARY_PATH", "desktop", "launch", "poweroff"])
    }

    @Test func guestRunWithoutOutputNamesTheExitCode() async throws {
        let fake = FakeGuest(output: nil)
        await #expect {
            try await D3D12BenchRun.guest(fake, exe: Data(), quick: true, environment: [:], timeout: .seconds(1), log: { _ in })
        } throws: { error in
            "\(error)".contains("exit code 3")
        }
        #expect(await fake.calls.last == "abort")
    }

    @Test func failureStopsTheVM() async throws {
        let fake = FakeGuest(output: nil, failDesktop: true)
        await #expect(throws: D3D12BenchRun.Failure.self) {
            try await D3D12BenchRun.guest(fake, exe: Data(), quick: true, environment: [:], timeout: .seconds(1), log: { _ in })
        }
        #expect(await fake.calls == ["disk D3DBENCH.EXE,SLBENCH.CMD", "start ", "desktop", "abort"])
    }

    @Test func cpuWindowCountsProcessesThatComeAndGo() {
        var w = CPUWindow()
        w.record([1: 10, 2: 5], isBaseline: true)
        w.record([1: 14, 2: 6, 3: 2])       // 3 starts inside the window
        w.record([1: 15, 3: 4])             // 2 exits: its last value stays
        #expect(w.total() == 5 + 1 + 4)
        #expect(w.total { $0 == 1 } == 5)
        #expect(w.total { $0 != 1 } == 5)
    }

    @Test func logScanFindsLoadedLibraries() {
        let log = """
        Dec 13 20:14:54  virgl_render_server[82693] <Debug>: npt: loaded D3D12 library: /p/lib/libvkd3d-proton-d3d12.dylib
        Dec 13 20:14:55  virgl_render_server[82694] <Debug>: npt: loaded D3D12 library: /p/lib/libvkd3d-proton-d3d12.dylib
        Dec 13 20:14:55  virgl_render_server[82694] <Debug>: npt: loaded D3D11 library: libdxmt-native.dylib
        4d8d7c:err:   Not implemented
        """
        let scan = BenchLogScan.scan(log)
        #expect(scan.markers == ["npt: loaded D3D12 library: /p/lib/libvkd3d-proton-d3d12.dylib",
                                 "npt: loaded D3D11 library: libdxmt-native.dylib"])
        #expect(scan.errors == 1)
    }

    @Test func screenSettlesOnlyWhenStillAndLateEnough() {
        var s = ScreenSettle(minimum: .seconds(40), stableCount: 3)
        let a = Data(repeating: 1, count: 2048), b = Data(repeating: 2, count: 2048)
        // still but too early; then changed; then still and late enough
        let feeds: [(Data, Int)] = [(a, 5), (a, 10), (a, 15), (b, 45), (b, 50), (b, 55)]
        let results = feeds.map { s.feed($0.0, nonBlack: 0.4, elapsed: .seconds($0.1)) }
        #expect(results == [false, false, false, false, false, true])
        // A black screen (QMP screendump with the 3D driver) never settles.
        var black = ScreenSettle(minimum: .zero, stableCount: 2)
        let blackResults = [1, 2, 3].map { black.feed(a, nonBlack: 0.0, elapsed: .seconds($0)) }
        #expect(blackResults == [false, false, false])
        #expect(black.feed(a, nonBlack: 0.3, elapsed: .seconds(4)) == false)
        #expect(black.feed(a, nonBlack: 0.3, elapsed: .seconds(5)) == true)
    }

    @Test func environmentOverridesWinOverTheLauncher() {
        let cmd = QEMUCommand(
            config: VMConfig(cpuCount: 4, memoryMiB: 8192, macAddress: "02:00:00:00:00:01"),
            stack: HostStack(prefix: URL(filePath: "/p", directoryHint: .isDirectory)),
            files: VMFiles(directory: URL(filePath: "/vm", directoryHint: .isDirectory)),
            run: RunPaths(directory: URL(filePath: "/r", directoryHint: .isDirectory)),
            options: LaunchOptions(environmentOverrides: ["NPT_D3D12_LIBRARY_PATH": "/other.dylib", "VKD3D_SHADER_MODEL": "6_6"]))
        #expect(cmd.environment["NPT_D3D12_LIBRARY_PATH"] == "/other.dylib")
        #expect(cmd.environment["VKD3D_SHADER_MODEL"] == "6_6")
        #expect(cmd.environment["NPT_BACKEND"] == "dxmt")
    }
}

@Suite struct ZenBenchTests {
    static let env = BenchReport.Environment(command: "seemlessctl bench zen", hostModel: "Mac15,3", macOS: "27.3",
                                             powerSource: "AC Power", seemlessRevision: "abc", backendLibrary: "build/app/Seemless.app",
                                             backendSHA256: nil, environment: [:], vm: nil)

    static func sample(_ serial: UInt64, cpu: Double = 1, gpu: Double? = 2, visible: Int = 4, drawn: Int = 4) -> ZenBenchSample {
        ZenBenchSample(pid: 7, serial: serial, wall: 1000 + Double(serial) / 60, cpuMs: cpu, gpuMs: gpu,
                       latencyMs: gpu.map { $0 + 1 }, visible: visible, drawn: drawn)
    }

    @Test func parsesScenarios() throws {
        #expect(try ZenBenchScenario.parse("4") == ZenBenchScenario(windows: 4, live: 4))
        #expect(try ZenBenchScenario.parse("4:1").name == "w4l1")
        #expect(try ZenBenchScenario.parse("2").name == "w2")
        #expect(try ZenBenchScenario.parse("4:1").guestProgram(lifetimeSeconds: 90) == "zenbench-4-1-90.exe")
        for bad in ["0", "17", "4:5", "4:-1", "x", "4:1:1", ""] {
            #expect(throws: ZenBench.Failure.self) { try ZenBenchScenario.parse(bad) }
        }
    }

    @Test func readsSampleLinesAndSkipsBadOnes() {
        var data = Self.sample(1).line() + Self.sample(2, drawn: 0).line()
        data += Data("not json\n".utf8)
        data += Self.sample(3, cpu: -1).line()                     // negative time
        data += Self.sample(4, visible: 1, drawn: 2).line()        // more drawn than visible
        let (samples, skipped) = ZenBenchSample.read(data)
        #expect(samples.map(\.serial) == [1, 2])
        #expect(skipped == 3)
    }

    @Test func metricsPerScenario() {
        let sc = ZenBenchScenario(windows: 4, live: 1)
        let samples = [Self.sample(1, gpu: 2, drawn: 4), Self.sample(2, gpu: 4, drawn: 2), Self.sample(3, gpu: nil, drawn: 0)]
        let m = ZenBench.metrics(sc, samples: samples, seconds: 2, cpu: .init(seemless: 0.5, windowServer: 1))
        #expect(m["frame_cpu.w4l1"]?.summary.count == 3)
        #expect(m["frame_gpu.w4l1"]?.summary.count == 2, "frames that drew nothing have no GPU time")
        #expect(m["window_gpu.w4l1"]?.summary.max == 2)               // 4 ms / 2 windows, 2 ms / 4 windows
        #expect(m["presents_rate.w4l1"]?.summary.p50 == 3)             // 6 presents in 2 s
        #expect(m["frames_rate.w4l1"]?.summary.p50 == 1.5)
        // A second process (per-app host) seeing the same frames counts once.
        var two = samples
        two += samples.map { var x = $0; x.pid = 8; return x }
        #expect(ZenBench.metrics(sc, samples: two, seconds: 2, cpu: .init(seemless: 0.5, windowServer: 1))["frames_rate.w4l1"]?.summary.p50 == 1.5)
        #expect(m["seemless_cpu.w4l1"]?.summary.p50 == 25)
        #expect(m["cpu_per_window.w4l1"]?.summary.p50 == 6.25)
        #expect(m["windowserver_cpu.w4l1"]?.summary.p50 == 50)
        #expect(m["presents_rate.w4l1"]?.better == .lower)
    }

    @Test func reportRoundTripsAndCompares() throws {
        let sc = ZenBenchScenario(windows: 2, live: 2)
        let info = ZenBenchInfo(runs: [.init(scenario: sc, seconds: 2, frames: 3, processes: 1, skipped: 0)],
                                appHosts: false, atlas: true, guestDisplay: "1464x996", warmupSeconds: 5,
                                agentVersion: "0.0.13")
        let base = ZenBench.report(label: "before", environment: Self.env, info: info,
                                   metrics: ZenBench.metrics(sc, samples: [Self.sample(1, drawn: 2)], seconds: 2,
                                                             cpu: .init(seemless: 1, windowServer: 1)),
                                   errors: [])
        let loaded = try BenchReport.load(try base.encoded())
        #expect(loaded == base)
        #expect(loaded.kind == "zen" && loaded.raw == nil && loaded.device == nil)
        #expect(loaded.orderedMetricIDs.first == "frame_cpu.w2")
        #expect(loaded.text().contains("bench zen · before"))
        var after = base
        after.label = "after"
        after.metrics["seemless_cpu.w2"]?.summary.p50 = 10       // 50 % → 10 %
        let c = BenchComparison.compare(base, after)
        #expect(c.rows.first { $0.id == "seemless_cpu.w2" }?.verdict == .better)
        #expect(c.worse.isEmpty)
        #expect(c.warnings.isEmpty)
    }

    /// Reports written before Zen reports existed still load.
    @Test func d3d12BaselinesStillLoad() throws {
        let dir = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../../docs/bench").standardizedFileURL
        let files = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.contains("dxmt") || $0.lastPathComponent.contains("vkd3d") }
        #expect(!files.isEmpty)
        for f in files {
            let r = try BenchReport.load(Data(contentsOf: f))
            #expect(r.kind == "d3d12" && r.raw != nil && r.zen == nil, "\(f.lastPathComponent)")
        }
    }
}

@Suite struct ZenBenchProcessTests {
    @Test func cpuTimeFormats() {
        #expect(ZenBenchProcess.seconds("0:00.12") == 0.12)
        #expect(ZenBenchProcess.seconds("38:38.59") == 38 * 60 + 38.59)
        #expect(ZenBenchProcess.seconds("1:02:03.45") == 3723.45)
        #expect(ZenBenchProcess.seconds("2-01:02:03") == 176_523.0)
        #expect(ZenBenchProcess.seconds("x") == nil)
        #expect(ZenBenchProcess.seconds("1:2:3:4") == nil)
    }

    @Test func picksTheAppAndItsHosts() {
        let text = """
          410     1 38:38.59 /System/Library/PrivateFrameworks/SkyLight.framework/Resources/WindowServer -daemon
          900     1  0:01.50 /x/Seemless.app/Contents/MacOS/Seemless --root /r --open zen:vm
          901     1  0:00.50 /r/app-hosts/vm/h/a.exe.app/Contents/MacOS/SeemlessAppHost --seemless-app-host {"appKey":"a","parentPID":900}
          902     1  0:00.70 /r/app-hosts/vm/h/b.exe.app/Contents/MacOS/SeemlessAppHost --seemless-app-host {"appKey":"b","parentPID":9001}
        bad line
        """
        let all = ZenBenchProcess.parse(text)
        #expect(all.count == 4)
        #expect(ZenBenchProcess.zen(all, appPID: 900).map(\.pid) == [900, 901])
        var later = all
        later[1].cpuSeconds = 3.5
        later[2].cpuSeconds = 1.0
        later.append(ZenBenchProcess(pid: 903, ppid: 1, cpuSeconds: 0.25, command: "new"))
        #expect(ZenBenchProcess.used(from: ZenBenchProcess.zen(all, appPID: 900), to: ZenBenchProcess.zen(later, appPID: 900)) == 2.5)
        #expect(ZenBenchProcess.used(from: [], to: [later[4]]) == 0.25)
    }
}

@Suite struct ZenBenchLaunchTests {
    @Test func appTakesTheSampleFolder() {
        let a = AppLaunchArguments.parse(["--open", "zen:vm", "--zen-bench-out", "samples"],
                                         currentDirectory: URL(filePath: "/tmp/b", directoryHint: .isDirectory))
        #expect(a.zenBenchOut?.path(percentEncoded: false).hasPrefix("/tmp/b/samples") == true)
        #expect(a.problems.isEmpty)
        #expect(!AppLaunchArguments.parse(["--zen-bench-out"]).problems.isEmpty, "needs a value")
    }

    @Test func hostsGetItAsAnAbsolutePath() throws {
        var l = AppHostLaunch(vm: "vm", appKey: "a", runDirectory: "/r", agentSocket: "/r/a", qmpSocket: "/r/q",
                              pointsPerPixel: 1, activate: false, parentPID: 1, zenBenchOut: "/tmp/s")
        #expect(try AppHostLaunch.parse(l.arguments).zenBenchOut == "/tmp/s")
        l.zenBenchOut = "relative"
        #expect(throws: AppHostError.self) { try AppHostLaunch.parse(l.arguments) }
    }
}

@Suite struct ZenBenchVisibleTests {
    static func s(_ pid: Int32, _ wall: Double, _ visible: Int) -> ZenBenchSample {
        ZenBenchSample(pid: pid, serial: 1, wall: wall, cpuMs: 1, gpuMs: nil, latencyMs: nil, visible: visible, drawn: 0)
    }

    @Test func sumsTheLatestSampleOfEachProcess() {
        let samples = [Self.s(1, 10.0, 0), Self.s(2, 10.2, 2), Self.s(2, 10.9, 4), Self.s(3, 8.0, 5), Self.s(1, 10.5, 1)]
        #expect(ZenBench.visible(samples, at: 11) == 5)          // pid 1: 1, pid 2: 4, pid 3 too old
        #expect(ZenBench.visible(samples, at: 10.3) == 2)        // pid 1: 0, pid 2: 2
        #expect(ZenBench.visible([], at: 1) == 0)
    }
}
