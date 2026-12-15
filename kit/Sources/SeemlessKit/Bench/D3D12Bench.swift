import Foundation

// WP7.10c: `seemlessctl bench d3d12`. The workload (guest/tools/d3d12bench,
// shared by the guest exe and the host binary) prints raw samples; this file
// validates them and turns them into a `BenchReport` (bench.json) that later
// runs are compared against (CLAUDE.md: no performance change without
// before/after numbers). Spec: docs/spikes/WP7.6-d3d12-metal4.md §4.

/// The workload's own output ("seemless.d3d12bench.raw/1"): raw samples in
/// nanoseconds. A guest wrote it, so `parse` validates every field
/// (docs/06: the guest is untrusted).
public struct D3D12BenchRaw: Codable, Sendable, Equatable {
    public static let schemaID = "seemless.d3d12bench.raw/1"
    public static let maxBytes = 4 << 20
    public static let maxTests = 64
    public static let maxSamples = 4096
    /// Ten minutes: anything longer is not a sample, it is a hang.
    public static let maxSampleNS: UInt64 = 600_000_000_000

    public struct Adapter: Codable, Sendable, Equatable {
        public var name: String
        public var vendor: UInt32
        public var device: UInt32
    }

    public struct Device: Codable, Sendable, Equatable {
        public var hr: String
        public var featureLevel: String?
        public var shaderModel: String?
        public var bindingTier: Int?
        public var tiledTier: Int?

        enum CodingKeys: String, CodingKey {
            case hr
            case featureLevel = "feature_level"
            case shaderModel = "shader_model"
            case bindingTier = "binding_tier"
            case tiledTier = "tiled_tier"
        }
    }

    public struct Test: Codable, Sendable, Equatable {
        public var name: String
        public var variant: String
        public var unit: String
        /// Work items one sample covers: draws for frames and batches, bytes
        /// for uploads, 1 otherwise.
        public var perSample: UInt64
        public var fnv1a: String?
        public var error: String?
        public var hr: String?
        public var samples: [UInt64]

        /// `name` or `name.variant`: the metric key.
        public var id: String { variant.isEmpty ? name : "\(name).\(variant)" }

        enum CodingKeys: String, CodingKey {
            case name, variant, unit, fnv1a, error, hr, samples
            case perSample = "per_sample"
        }
    }

    public var schema: String
    public var target: String
    public var quick: Bool
    public var adapter: Adapter
    public var device: Device
    public var config: [String: UInt64]?
    public var tests: [Test]
    public var failures: Int
    public var status: String

    public enum Failure: Error, Equatable, CustomStringConvertible {
        case empty
        case tooLarge(Int)
        case truncated
        case invalid(String)

        public var description: String {
            switch self {
            case .empty: return "the bench wrote no output"
            case .tooLarge(let n): return "bench output is \(n) bytes (limit \(D3D12BenchRaw.maxBytes))"
            case .truncated: return "bench output is cut off (the program crashed or the guest stopped early)"
            case .invalid(let why): return "invalid bench output: \(why)"
            }
        }
    }

    /// Decodes and validates the workload's JSON.
    public static func parse(_ data: Data) throws -> D3D12BenchRaw {
        guard data.count <= maxBytes else { throw Failure.tooLarge(data.count) }
        let trimmed = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines.union(.controlCharacters))
        guard !trimmed.isEmpty else { throw Failure.empty }
        let raw: D3D12BenchRaw
        do {
            raw = try JSONDecoder().decode(D3D12BenchRaw.self, from: Data(trimmed.utf8))
        } catch {
            // A run that died mid-way leaves an unterminated document.
            if !trimmed.hasSuffix("}") || !trimmed.contains("\"status\"") { throw Failure.truncated }
            throw Failure.invalid("\(error)")
        }
        try raw.validate()
        return raw
    }

    func validate() throws {
        func fail(_ why: String) -> Failure { .invalid(why) }
        guard schema == Self.schemaID else { throw fail("schema \(schema.prefix(40))") }
        guard status == "done" else { throw fail("status \(status.prefix(20))") }
        guard ["guest", "host"].contains(target) else { throw fail("target \(target.prefix(20))") }
        guard adapter.name.count <= 128, adapter.name.allSatisfy({ $0.isASCII && !$0.isNewline }) else { throw fail("adapter name") }
        guard Self.isHex32(device.hr) else { throw fail("device hr") }
        for s in [device.featureLevel, device.shaderModel].compactMap({ $0 }) {
            guard s.count <= 8, s.allSatisfy({ $0.isASCII && ($0.isNumber || $0 == "_" || $0 == "." || $0 == "?") }) else {
                throw fail("device caps")
            }
        }
        guard (0...100).contains(device.bindingTier ?? 0), (0...100).contains(device.tiledTier ?? 0) else { throw fail("tiers") }
        if let config {
            guard config.count <= 32, config.keys.allSatisfy(Self.isIdentifier) else { throw fail("config keys") }
        }
        guard tests.count <= Self.maxTests else { throw fail("\(tests.count) tests") }
        guard (0...Self.maxTests * 2).contains(failures) else { throw fail("failures \(failures)") }
        var seen = Set<String>()
        for t in tests {
            guard Self.isIdentifier(t.name) else { throw fail("test name") }
            guard ["", "dxbc", "dxil"].contains(t.variant) else { throw fail("variant \(t.variant.prefix(10))") }
            guard seen.insert(t.id).inserted else { throw fail("duplicate test \(t.id)") }
            guard t.unit == "ns" else { throw fail("unit \(t.unit.prefix(10)) in \(t.id)") }
            guard (1...(UInt64(1) << 32)).contains(t.perSample) else { throw fail("per_sample in \(t.id)") }
            guard t.samples.count <= Self.maxSamples else { throw fail("\(t.samples.count) samples in \(t.id)") }
            guard t.samples.allSatisfy({ $0 <= Self.maxSampleNS }) else { throw fail("sample out of range in \(t.id)") }
            if let h = t.fnv1a { guard Self.isHex32(h) else { throw fail("fnv1a in \(t.id)") } }
            if let h = t.hr { guard Self.isHex32(h) else { throw fail("hr in \(t.id)") } }
            if let e = t.error {
                guard e.count <= 128, e.allSatisfy({ $0.isASCII && !$0.isNewline }) else { throw fail("error in \(t.id)") }
            }
        }
    }

    static func isIdentifier(_ s: String) -> Bool {
        (1...40).contains(s.count) && s.allSatisfy { $0.isASCII && ($0.isLowercase || $0.isNumber || $0 == "_") }
    }

    static func isHex32(_ s: String) -> Bool {
        s.count == 10 && s.hasPrefix("0x") && s.dropFirst(2).allSatisfy { $0.isHexDigit && !$0.isUppercase }
    }
}

/// Order statistics of one metric. Percentiles are nearest-rank over the
/// sample values (for rates: of the rate values).
public struct BenchSummary: Codable, Sendable, Equatable {
    public var count: Int
    public var min: Double
    public var p50: Double
    public var p95: Double
    public var p99: Double
    public var max: Double
    public var mean: Double

    public static func of(_ values: [Double]) -> BenchSummary? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        func rank(_ p: Double) -> Double {
            let r = Int((p / 100 * Double(sorted.count)).rounded(.up))
            return sorted[Swift.max(1, Swift.min(sorted.count, r)) - 1]
        }
        return BenchSummary(count: sorted.count, min: sorted[0], p50: rank(50), p95: rank(95), p99: rank(99),
                            max: sorted[sorted.count - 1], mean: sorted.reduce(0, +) / Double(sorted.count))
    }

    public func value(_ statistic: BenchStatistic) -> Double {
        switch statistic {
        case .p50: return p50
        case .p95: return p95
        case .p99: return p99
        case .mean: return mean
        case .min: return min
        case .max: return max
        }
    }
}

public enum BenchStatistic: String, Codable, Sendable, CaseIterable {
    case p50, p95, p99, mean, min, max
}

/// One metric in a report.
public struct BenchMetric: Codable, Sendable, Equatable {
    public enum Better: String, Codable, Sendable { case lower, higher }

    public var unit: String
    public var better: Better
    public var summary: BenchSummary
}

/// bench.json: what one `seemlessctl bench` run measured, and under what.
public struct BenchReport: Codable, Sendable, Equatable {
    public static let schemaID = "seemless.bench/1"

    public struct Environment: Codable, Sendable, Equatable {
        /// The `seemlessctl` command line that produced the report.
        public var command: String
        public var hostModel: String
        public var macOS: String
        /// "AC Power" or "Battery Power" (`pmset -g ps`); docs/08 asks
        /// every 3D run to record it.
        public var powerSource: String?
        /// `git describe --always --dirty` of the checkout, when known.
        public var seemlessRevision: String?
        /// The D3D12 library under test (`NPT_D3D12_LIBRARY_PATH`).
        public var backendLibrary: String
        public var backendSHA256: String?
        /// Variables set for the run (QEMU's or the host binary's).
        public var environment: [String: String]
        public var vm: VMInfo?

        public init(command: String, hostModel: String, macOS: String, powerSource: String? = nil,
                    seemlessRevision: String?, backendLibrary: String, backendSHA256: String?,
                    environment: [String: String], vm: VMInfo?) {
            self.command = command
            self.hostModel = hostModel
            self.macOS = macOS
            self.powerSource = powerSource
            self.seemlessRevision = seemlessRevision
            self.backendLibrary = backendLibrary
            self.backendSHA256 = backendSHA256
            self.environment = environment
            self.vm = vm
        }
    }

    public struct VMInfo: Codable, Sendable, Equatable {
        public var name: String
        public var cpus: Int
        public var memoryMiB: Int
        public var graphicsBackend: String

        public init(name: String, cpus: Int, memoryMiB: Int, graphicsBackend: String) {
            self.name = name
            self.cpus = cpus
            self.memoryMiB = memoryMiB
            self.graphicsBackend = graphicsBackend
        }
    }

    /// Host-side data from a guest run (docs: WP7.6 note §4).
    public struct HostData: Codable, Sendable, Equatable {
        /// Wall time from pressing Enter on the bench command to the last
        /// sample before QEMU exited: the bench (a few seconds), then the
        /// script's 3 s wait and Windows' shutdown.
        public var windowSeconds: Double
        /// CPU time QEMU used in that window (all threads: vCPUs, I/O).
        public var qemuCPUSeconds: Double?
        /// CPU time of the render server(s) (virglrenderer's
        /// `virgl_render_server`, which runs the D3D12 backend).
        public var renderServerCPUSeconds: Double?
        /// Lines of this run's QEMU log that say which libraries Neptune
        /// loaded (`npt: loaded …`).
        public var logMarkers: [String]
        /// Count of `err:` lines (vkd3d-proton, Neptune) in this run's log.
        public var logErrorLines: Int

        public init(windowSeconds: Double, qemuCPUSeconds: Double?, renderServerCPUSeconds: Double?,
                    logMarkers: [String], logErrorLines: Int) {
            self.windowSeconds = windowSeconds
            self.qemuCPUSeconds = qemuCPUSeconds
            self.renderServerCPUSeconds = renderServerCPUSeconds
            self.logMarkers = logMarkers
            self.logErrorLines = logErrorLines
        }
    }

    public struct TestError: Codable, Sendable, Equatable {
        public var test: String
        public var step: String
        public var hr: String?

        public init(test: String, step: String, hr: String? = nil) {
            self.test = test
            self.step = step
            self.hr = hr
        }
    }

    public var schema: String
    public var kind: String
    public var label: String
    public var createdAt: String
    public var target: String
    public var quick: Bool
    public var environment: Environment
    public var adapter: String
    /// D3D12 runs only.
    public var device: D3D12BenchRaw.Device?
    public var config: [String: UInt64]
    /// Keyed by test id (`frame_time.dxbc`); rates add `_rate`
    /// (`batch_time_rate.dxbc`, `upload_gpu_copy_rate`).
    public var metrics: [String: BenchMetric]
    /// fnv1a of the last frame per shader kind (`frame.dxbc`): the same scene
    /// must give the same image on every backend.
    public var hashes: [String: String]
    public var errors: [TestError]
    public var host: HostData?
    /// The workload's own output, kept for re-analysis (D3D12 runs).
    public var raw: D3D12BenchRaw?
    /// Zen runs: the scenarios and what each measured (`ZenBench`).
    public var zen: ZenBenchInfo?

    /// Builds a report from validated raw output.
    public static func make(raw: D3D12BenchRaw, label: String, environment: Environment,
                            host: HostData?, createdAt: Date = Date()) -> BenchReport {
        var metrics: [String: BenchMetric] = [:]
        var hashes: [String: String] = [:]
        var errors: [TestError] = []
        for t in raw.tests {
            if let step = t.error { errors.append(TestError(test: t.id, step: step, hr: t.hr)) }
            if let h = t.fnv1a { hashes["frame" + (t.variant.isEmpty ? "" : ".\(t.variant)")] = h }
            let ms = t.samples.map { Double($0) / 1e6 }
            guard let summary = BenchSummary.of(ms) else { continue }
            metrics[t.id] = BenchMetric(unit: "ms", better: .lower, summary: summary)
            if let unit = rateUnit(t.name) {
                let scale = unit == "MB/s" ? 1e6 : 1
                let rates = t.samples.filter { $0 > 0 }.map { Double(t.perSample) / (Double($0) / 1e9) / scale }
                if let r = BenchSummary.of(rates) {
                    let id = t.variant.isEmpty ? "\(t.name)_rate" : "\(t.name)_rate.\(t.variant)"
                    metrics[id] = BenchMetric(unit: unit, better: .higher, summary: r)
                }
            }
        }
        if raw.device.hr != "0x00000000" || raw.tests.isEmpty {
            errors.insert(TestError(test: "device", step: "D3D12CreateDevice", hr: raw.device.hr), at: 0)
        }
        return BenchReport(schema: schemaID, kind: "d3d12", label: label,
                           createdAt: ISO8601DateFormatter().string(from: createdAt), target: raw.target,
                           quick: raw.quick, environment: environment, adapter: raw.adapter.name,
                           device: raw.device, config: raw.config ?? [:], metrics: metrics, hashes: hashes,
                           errors: errors, host: host, raw: raw, zen: nil)
    }

    static func rateUnit(_ name: String) -> String? {
        if name.hasPrefix("batch_") { return "draws/s" }
        if name.hasPrefix("upload_") { return "MB/s" }
        return nil
    }

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }

    public static func load(_ data: Data) throws -> BenchReport {
        let report = try JSONDecoder().decode(BenchReport.self, from: data)
        guard report.schema == schemaID else { throw D3D12BenchRaw.Failure.invalid("not a \(schemaID) report") }
        return report
    }

    /// Metric ids in a stable, readable order: the workload's test order,
    /// each followed by its rate.
    public var orderedMetricIDs: [String] {
        var ids: [String] = zen?.orderedMetricIDs.filter { metrics[$0] != nil } ?? []
        for t in raw?.tests ?? [] {
            if metrics[t.id] != nil { ids.append(t.id) }
            let rate = t.variant.isEmpty ? "\(t.name)_rate" : "\(t.name)_rate.\(t.variant)"
            if metrics[rate] != nil { ids.append(rate) }
        }
        ids += metrics.keys.filter { !ids.contains($0) }.sorted()
        return ids
    }

    /// A text table for the terminal and for STATUS.
    public func text() -> String {
        if let zen { return zenText(zen) }
        var lines: [String] = []
        let vm = environment.vm.map { " · VM \($0.name) (\($0.cpus) vCPU, \($0.memoryMiB) MiB)" } ?? ""
        lines.append("bench d3d12 · \(target)\(quick ? " (quick)" : "") · \(label)\(vm)")
        lines.append("backend \(environment.backendLibrary)")
        lines.append("host \(environment.hostModel), macOS \(environment.macOS)"
                     + (environment.powerSource.map { ", \($0)" } ?? "")
                     + (environment.seemlessRevision.map { ", checkout \($0)" } ?? ""))
        if let device {
            var caps = "device hr \(device.hr)"
            if let fl = device.featureLevel { caps += ", FL \(fl)" }
            if let sm = device.shaderModel { caps += ", SM \(sm)" }
            if let b = device.bindingTier { caps += ", binding tier \(b)" }
            if let t = device.tiledTier { caps += ", tiled tier \(t)" }
            lines.append("adapter \(adapter); \(caps)")
        }
        lines.append(contentsOf: metricRows())
        if !hashes.isEmpty {
            lines.append("frame hashes: " + hashes.keys.sorted().map { "\($0) \(hashes[$0]!)" }.joined(separator: ", "))
        }
        for e in errors { lines.append("error: \(e.test) failed at \(e.step)\(e.hr.map { " (hr \($0))" } ?? "")") }
        if let h = host {
            var s = String(format: "host: window %.1f s", h.windowSeconds)
            if let q = h.qemuCPUSeconds { s += String(format: ", QEMU CPU %.1f s", q) }
            if let r = h.renderServerCPUSeconds { s += String(format: ", render server CPU %.1f s", r) }
            s += ", \(h.logErrorLines) err: lines in the QEMU log"
            lines.append(s)
            for m in h.logMarkers { lines.append("log: \(m)") }
        }
        return lines.joined(separator: "\n")
    }

    /// The metric table (header and one row per metric).
    func metricRows() -> [String] {
        var lines = [Self.row(["metric", "unit", "n", "p50", "p95", "p99", "min", "max"])]
        for id in orderedMetricIDs {
            guard let m = metrics[id] else { continue }
            let s = m.summary
            lines.append(Self.row([id, m.unit, "\(s.count)", Self.fmt(s.p50), Self.fmt(s.p95), Self.fmt(s.p99),
                                   Self.fmt(s.min), Self.fmt(s.max)]))
        }
        return lines
    }

    static func row(_ cells: [String]) -> String {
        let widths = [26, 8, 5, 11, 11, 11, 11, 11]
        return zip(cells, widths).enumerated().map { i, pair in
            i < 2 ? pair.0.padding(toLength: max(pair.1, pair.0.count), withPad: " ", startingAt: 0)
                : String(repeating: " ", count: max(0, pair.1 - pair.0.count)) + pair.0
        }.joined(separator: " ")
    }

    static func fmt(_ v: Double) -> String {
        if v == 0 { return "0" }
        let a = abs(v)
        if a >= 100_000 { return String(format: "%.0f", v) }
        if a >= 100 { return String(format: "%.1f", v) }
        if a >= 1 { return String(format: "%.3f", v) }
        return String(format: "%.4f", v)
    }
}

/// `seemlessctl bench compare base.json new.json`.
public struct BenchComparison: Sendable, Equatable {
    public enum Verdict: String, Sendable { case better, worse, same, missing }

    public struct Row: Sendable, Equatable {
        public var id: String
        public var unit: String
        public var base: Double?
        public var new: Double?
        /// (new - base) / base, in percent.
        public var deltaPercent: Double?
        public var verdict: Verdict
    }

    public var statistic: BenchStatistic
    public var thresholdPercent: Double
    public var rows: [Row]
    /// Reasons the two runs may not be comparable.
    public var warnings: [String]

    public static func compare(_ base: BenchReport, _ new: BenchReport, statistic: BenchStatistic = .p50,
                               thresholdPercent: Double = 5) -> BenchComparison {
        var warnings: [String] = []
        if base.kind != new.kind { warnings.append("different benches: \(base.kind) vs \(new.kind)") }
        if base.target != new.target { warnings.append("different targets: \(base.target) vs \(new.target)") }
        if base.quick != new.quick { warnings.append("one run is --quick: sample counts differ") }
        if base.config != new.config { warnings.append("workload configuration differs") }
        if base.device != new.device {
            warnings.append("device caps differ: \(caps(base.device)) vs \(caps(new.device))")
        }
        for key in Set(base.hashes.keys).intersection(new.hashes.keys).sorted() where base.hashes[key] != new.hashes[key] {
            warnings.append("\(key) image differs: \(base.hashes[key]!) vs \(new.hashes[key]!) (not the same rendering)")
        }
        if base.environment.vm != new.environment.vm, base.environment.vm != nil, new.environment.vm != nil {
            warnings.append("VM differs (name, vCPUs, memory or backend)")
        }
        if base.environment.powerSource != new.environment.powerSource {
            warnings.append("power source differs: \(base.environment.powerSource ?? "?") vs \(new.environment.powerSource ?? "?")")
        }
        if base.environment.hostModel != new.environment.hostModel {
            warnings.append("different Macs: \(base.environment.hostModel) vs \(new.environment.hostModel)")
        }

        var ids = base.orderedMetricIDs
        ids += new.orderedMetricIDs.filter { !ids.contains($0) }
        let rows = ids.map { id -> Row in
            let b = base.metrics[id], n = new.metrics[id]
            let unit = (b ?? n)!.unit
            guard let b, let n else {
                return Row(id: id, unit: unit, base: b?.summary.value(statistic), new: n?.summary.value(statistic),
                           deltaPercent: nil, verdict: .missing)
            }
            let bv = b.summary.value(statistic), nv = n.summary.value(statistic)
            let delta = bv == 0 ? (nv == 0 ? 0 : Double.infinity) : (nv - bv) / bv * 100
            let verdict: Verdict
            if abs(delta) < thresholdPercent { verdict = .same }
            else if (delta < 0) == (b.better == .lower) { verdict = .better }
            else { verdict = .worse }
            return Row(id: id, unit: unit, base: bv, new: nv, deltaPercent: delta, verdict: verdict)
        }
        return BenchComparison(statistic: statistic, thresholdPercent: thresholdPercent, rows: rows, warnings: warnings)
    }

    static func caps(_ d: D3D12BenchRaw.Device?) -> String {
        guard let d else { return "none" }
        return "FL \(d.featureLevel ?? "?") SM \(d.shaderModel ?? "?") binding \(d.bindingTier.map(String.init) ?? "?") tiled \(d.tiledTier.map(String.init) ?? "?")"
    }

    public var worse: [Row] { rows.filter { $0.verdict == .worse } }

    public func text(baseLabel: String, newLabel: String) -> String {
        var lines = ["\(statistic.rawValue), base = \(baseLabel), new = \(newLabel), threshold ±\(BenchReport.fmt(thresholdPercent))%"]
        let widths = [26, 8, 11, 11, 9, 8]
        func row(_ c: [String]) -> String {
            zip(c, widths).enumerated().map { i, p in
                i < 2 || i == 5 ? p.0.padding(toLength: max(p.1, p.0.count), withPad: " ", startingAt: 0)
                    : String(repeating: " ", count: max(0, p.1 - p.0.count)) + p.0
            }.joined(separator: " ")
        }
        lines.append(row(["metric", "unit", "base", "new", "delta", "verdict"]))
        for r in rows {
            let delta = r.deltaPercent.map { $0.isFinite ? String(format: "%+.1f%%", $0) : "inf" } ?? "-"
            lines.append(row([r.id, r.unit, r.base.map(BenchReport.fmt) ?? "-", r.new.map(BenchReport.fmt) ?? "-",
                              delta, r.verdict.rawValue]))
        }
        for w in warnings { lines.append("warning: \(w)") }
        return lines.joined(separator: "\n")
    }
}
