import Foundation
import Metal
import SeemlessKit

/// Writes this process's Zen bench samples (`--zen-bench-out <dir>`,
/// `seemlessctl bench zen`): one `ZenBenchSample` line per display frame
/// to `<dir>/zen-<pid>.jsonl`. Off unless the folder is set.
final class ZenBenchRecorder: @unchecked Sendable {
    private let handle: FileHandle
    private let queue = DispatchQueue(label: "seemless.zen.bench")
    fileprivate let pid = getpid()

    init?(folder: URL) {
        let file = folder.appending(path: "zen-\(getpid()).jsonl")
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            if !FileManager.default.fileExists(atPath: file.path(percentEncoded: false)) {
                FileManager.default.createFile(atPath: file.path(percentEncoded: false), contents: nil)
            }
            handle = try FileHandle(forWritingTo: file)
            try handle.seekToEnd()
        } catch {
            NSLog("Zen bench: cannot write %@: %@", file.path(percentEncoded: false), String(describing: error))
            return nil
        }
    }

    deinit { try? handle.close() }

    /// Starts one display frame's sample. `arrived`: `DispatchTime` uptime
    /// (ns) when the frame came.
    func frame(serial: UInt64, arrived: UInt64) -> Frame {
        Frame(recorder: self, serial: serial, arrived: arrived, wall: Date().timeIntervalSince1970)
    }

    fileprivate func write(_ s: ZenBenchSample) {
        let line = s.line()
        queue.async { [handle] in try? handle.write(contentsOf: line) }
    }

    /// One display frame: its command buffers (draws, the change check, the
    /// draws it asked for) and the totals, written once all are done.
    final class Frame: @unchecked Sendable {
        private let recorder: ZenBenchRecorder
        private let serial: UInt64, arrived: UInt64, wall: Double
        private let lock = NSLock()
        private var pending = 0, buffers = 0
        private var gpuMs = 0.0
        private var done: UInt64 = 0
        private var totals: (cpuMs: Double, visible: Int, drawn: Int)?
        private var written = false

        fileprivate init(recorder: ZenBenchRecorder, serial: UInt64, arrived: UInt64, wall: Double) {
            self.recorder = recorder
            self.serial = serial
            self.arrived = arrived
            self.wall = wall
        }

        /// Counts `cb` in this frame; call before committing it.
        func add(_ cb: MTLCommandBuffer) {
            lock.withLock { pending += 1; buffers += 1 }
            cb.addCompletedHandler { [self] cb in
                let gpu = cb.gpuEndTime > cb.gpuStartTime ? (cb.gpuEndTime - cb.gpuStartTime) * 1000 : 0
                let now = DispatchTime.now().uptimeNanoseconds
                lock.withLock {
                    pending -= 1
                    gpuMs += gpu
                    done = max(done, now)
                }
                flush()
            }
        }

        /// No more command buffers: the frame's main-thread time and counts.
        func finish(cpuMs: Double, visible: Int, drawn: Int) {
            lock.withLock { totals = (cpuMs, visible, drawn) }
            flush()
        }

        private func flush() {
            let sample: ZenBenchSample? = lock.withLock {
                guard !written, pending == 0, let t = totals else { return nil }
                written = true
                let any = buffers > 0
                return ZenBenchSample(pid: recorder.pid, serial: serial, wall: wall, cpuMs: t.cpuMs,
                                      gpuMs: any ? gpuMs : nil,
                                      latencyMs: any ? Double(done &- arrived) / 1e6 : nil,
                                      visible: t.visible, drawn: t.drawn)
            }
            if let sample { recorder.write(sample) }
        }
    }
}
