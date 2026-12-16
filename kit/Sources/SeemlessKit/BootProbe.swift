import Foundation

/// Whether Windows' kernel has started in a running VM, read from QEMU's
/// register dump (`info registers -a`, read-only). The firmware and Windows
/// Boot Manager run on vCPU 0 only; the kernel starts the others (PSCI
/// CPU_ON), so secondary vCPUs still at PC 0 mean Windows never began.
///
/// Owner's 'Windows 11', 2026-12-15: after Seemless cut a shutdown short,
/// the next boot stopped before Windows (firmware waiting, screen frozen on
/// "Start boot option") with the runner hiding the desktop window; a fresh
/// start booted normally (checked 3 times on a clone of its disk).
public enum BootProbe {
    /// nil: can't tell (one vCPU, or a dump without per-CPU PCs).
    public static func kernelStarted(registers dump: String) -> Bool? {
        var pcs: [UInt64] = []
        for line in dump.split(whereSeparator: \.isNewline) {
            guard let r = line.range(of: "PC=") else { continue }
            let hex = line[r.upperBound...].prefix { $0.isHexDigit }
            guard !hex.isEmpty, let v = UInt64(hex, radix: 16) else { continue }
            pcs.append(v)
        }
        guard pcs.count >= 2 else { return nil }
        return pcs.dropFirst().contains { $0 != 0 }
    }

    /// How long after a runner start Windows may stay in the firmware and
    /// boot manager before its screen is shown (normally < 30 s).
    public static let screenAfter: Duration = .seconds(60)
    /// … and before the VM is restarted once.
    public static let firmwareLimit: Duration = .seconds(180)
}

extension VMManager {
    /// `BootProbe.kernelStarted` for a running VM (nil: unknown).
    public func kernelStarted(_ name: String) async -> Bool? {
        let dump = try? await withQMP(name) { qmp in
            try await qmp.execute("human-monitor-command", arguments: ["command-line": "info registers -a"])
        }
        guard let text = dump?.stringValue else { return nil }
        return BootProbe.kernelStarted(registers: text)
    }
}
