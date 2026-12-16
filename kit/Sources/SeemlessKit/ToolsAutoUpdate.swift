import Darwin
import Foundation

// Automatic guest tools updates (owner, 2026-12-15: "Guest tools should
// always auto update, we should not need to manually be doing this ever").
// docs/06 "Automatic tools updates".

/// A tools version: "0.0.20 (fcc6280004e3+dirty)" or "0.0.20".
public struct ToolsVersion: Sendable, Equatable, Comparable, CustomStringConvertible {
    public var numbers: [Int]
    /// The git revision in parentheses, if any ("fcc6280004e3+dirty").
    public var revision: String?

    public init?(_ text: String) {
        let t = text.trimmingCharacters(in: .whitespaces)
        let head = t.split(separator: " ", maxSplits: 1).first.map(String.init) ?? ""
        let parts = head.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...4).contains(parts.count) else { return nil }
        var n: [Int] = []
        for p in parts {
            guard !p.isEmpty, p.count <= 6, p.allSatisfy(\.isASCII), let v = Int(p), v >= 0 else { return nil }
            n.append(v)
        }
        while n.count < 3 { n.append(0) }
        numbers = n
        if let open = t.firstIndex(of: "("), let close = t.lastIndex(of: ")"), open < close {
            revision = String(t[t.index(after: open)..<close])
        }
    }

    /// An uncommitted developer build.
    public var isDevelopment: Bool { revision?.hasSuffix("+dirty") == true }

    /// Compares the numbers only: two builds of one version are equal.
    public static func < (a: ToolsVersion, b: ToolsVersion) -> Bool {
        for i in 0..<max(a.numbers.count, b.numbers.count) {
            let x = i < a.numbers.count ? a.numbers[i] : 0, y = i < b.numbers.count ? b.numbers[i] : 0
            if x != y { return x < y }
        }
        return false
    }

    public static func == (a: ToolsVersion, b: ToolsVersion) -> Bool { !(a < b) && !(b < a) }

    public var description: String { numbers.map(String.init).joined(separator: ".") + (revision.map { " (\($0))" } ?? "") }
}

/// When to update (sans-IO).
public enum ToolsUpdatePolicy {
    public enum Decision: Sendable, Equatable {
        /// The bundled tools are newer: update.
        case update
        /// Same version number (even another build of it, or a +dirty one):
        /// nothing to do; `seemlessctl tools update --force` reinstalls.
        case upToDate
        /// The VM's agent is newer than these tools: never downgrade.
        case newerInstalled
        /// A version that does not parse: leave it alone.
        case unknown
    }

    public static func decide(installed: String, bundled: String) -> Decision {
        guard let i = ToolsVersion(installed), let b = ToolsVersion(bundled) else { return .unknown }
        if i < b { return .update }
        if b < i { return .newerInstalled }
        return .upToDate
    }

    /// Wait after `failures` automatic updates failed in a row: 2, 4, 8 …
    /// minutes, at most 2 hours. Never a loop.
    public static func backoff(failures: Int) -> Duration {
        guard failures > 0 else { return .zero }
        let minutes = min(120, 2 << min(failures - 1, 10))
        return .seconds(minutes * 60)
    }

    /// While FineWine launches run, the update waits this long between checks.
    public static let busyRetry: Duration = .seconds(60)

    /// Whether an automatic update to `target` may start now.
    public static func mayAttempt(_ record: ToolsInstallRecord?, target: String, now: Date = Date()) -> Bool {
        guard let r = record, r.updateTarget == target, let next = r.nextUpdateAttempt else { return true }
        return now >= next
    }

    /// The record after an automatic update to `target` failed with `error`.
    public static func failed(_ record: ToolsInstallRecord?, target: String, error: String, now: Date = Date()) -> ToolsInstallRecord {
        var r = record ?? ToolsInstallRecord()
        let n = (r.updateTarget == target ? r.updateFailures ?? 0 : 0) + 1
        r.updateTarget = target
        r.updateFailures = n
        r.nextUpdateAttempt = now.addingTimeInterval(Double(backoff(failures: n).components.seconds))
        r.lastResult = "update to \(target) failed"
        r.lastError = error
        r.updated = now
        return r
    }
}

/// One tools install or update per VM at a time, across processes: an
/// exclusive `flock` on `vms/<name>/tools-update.lock`.
public final class ToolsUpdateLock: @unchecked Sendable {
    private var fd: Int32

    public init?(_ files: VMFiles) {
        let path = files.directory.appending(path: "tools-update.lock").path(percentEncoded: false)
        fd = open(path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return nil }
        if flock(fd, LOCK_EX | LOCK_NB) != 0 { close(fd); return nil }
    }

    public func release() {
        guard fd >= 0 else { return }
        flock(fd, LOCK_UN)
        close(fd)
        fd = -1
    }

    deinit { release() }
}

extension VMManager {
    /// At VM start (`start`, or `seemlessctl vm run` through
    /// `startToolsAutomation`): watches the VM's agent until the VM stops.
    /// - No agent within the grace period, this tools version never
    ///   installed automatically: `installTools` (the tools CD).
    /// - An agent older than the tools (`ToolsUpdatePolicy`): `updateTools`,
    ///   at once, which is normally right at boot, before Zen or programs. Later
    ///   Hellos (any client of this process, `AgentPresence`) are checked
    ///   again. FineWine launches running: wait (`isBusy`). Failures back off.
    func startToolsAutoInstall(_ name: String, config: VMConfig) {
        startToolsAutomation(name, config: config)
    }

    /// Starts (or restarts) the automatic install and update for `name`.
    public func startToolsAutomation(_ name: String, config: VMConfig, source: ToolsSource? = nil) {
        autoInstalls[name]?.cancel()
        autoInstalls[name] = nil
        guard config.allows(.agent), let source = source ?? toolsSource, let target = source.tools.version else { return }
        autoInstalls[name] = Task { [weak self] in
            await self?.toolsAutomation(name, config: config, source: source, target: target)
        }
    }

    public func stopToolsAutomation(_ name: String) {
        autoInstalls[name]?.cancel()
        autoInstalls[name] = nil
    }

    private func isUp(_ name: String) async -> Bool {
        let state = await status(of: name).state
        return state == .running || state == .paused || state == .starting
    }

    /// The version of the agent answering now: a held connection's, else a
    /// short new one's. Nil: none answered.
    private func agentVersionNow(_ name: String) async -> String? {
        try? await installedToolsVersion(name, timeout: .seconds(3))
    }

    private func toolsAutomation(_ name: String, config: VMConfig, source: ToolsSource, target: String) async {
        let log: @Sendable (String) -> Void = { source.log(name, $0) }
        // Phase 1: the first answer, or none within the grace period.
        let deadline = ContinuousClock.now + source.agentGrace
        var seen: String?
        while seen == nil, ContinuousClock.now < deadline {
            if Task.isCancelled { return }
            guard await isUp(name) else { return }
            seen = await agentVersionNow(name)
            if seen == nil { try? await Task.sleep(for: .seconds(5)) }
        }
        if let v = seen {
            noteAgent(name, version: v)
            await considerUpdate(name, installed: v, source: source, target: target, log: log)
        } else if source.installWithoutAgent, config.allows(.files), source.tools.canInstallWithoutAgent {
            await autoInstall(name, source: source, target: target, log: log)
        }
        guard source.autoUpdate else { return }

        // Phase 2: every later Hello this process sees, and a slow timer
        // for retries after a backoff or a busy VM.
        guard let socket = VMRemote.attach(store.files(for: name))?.record.run.agentSocket else { return }
        let hellos = await AgentPresence.shared.hellos(socket: socket)
        let (ticks, tick) = AsyncStream.makeStream(of: String?.self, bufferingPolicy: .bufferingNewest(8))
        let forward = Task { for await b in hellos { tick.yield(b) } }
        let timer = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: ToolsUpdatePolicy.busyRetry)
                tick.yield(nil)
            }
        }
        defer { forward.cancel(); timer.cancel(); tick.finish() }
        for await build in ticks {
            if Task.isCancelled { return }
            guard await isUp(name) else { return }
            let installed: String
            if let build {
                installed = GuestTools.version(fromBuild: build)
                guard ToolsUpdatePolicy.decide(installed: installed, bundled: target) == .update else {
                    noteAgent(name, version: installed)
                    continue
                }
                // A short connection (an AgentLink sync) still holds the
                // channel for a moment: let it finish.
                try? await Task.sleep(for: .seconds(3))
            } else {
                // Timer: only when an update is still owed; a held
                // connection answers without touching the channel.
                let r = ToolsInstallRecord.load(store.files(for: name))
                guard let known = r?.agentVersion, ToolsUpdatePolicy.decide(installed: known, bundled: target) == .update,
                      ToolsUpdatePolicy.mayAttempt(r, target: target) else { continue }
                guard let v = await agentVersionNow(name) else { continue }
                installed = v
            }
            noteAgent(name, version: installed)
            await considerUpdate(name, installed: installed, source: source, target: target, log: log)
        }
    }

    private func considerUpdate(_ name: String, installed: String, source: ToolsSource, target: String,
                                log: @escaping @Sendable (String) -> Void) async {
        guard source.autoUpdate, source.tools.hasISO else { return }
        switch ToolsUpdatePolicy.decide(installed: installed, bundled: target) {
        case .update: break
        case .newerInstalled:
            log("the agent (\(installed)) is newer than these tools (\(target)): no update (never downgrade)")
            return
        case .upToDate, .unknown: return
        }
        let files = store.files(for: name)
        guard ToolsUpdatePolicy.mayAttempt(ToolsInstallRecord.load(files), target: target) else { return }
        if await source.isBusy(name) {
            source.event(name, .waiting("Seemless Tools \(target) will install when the programs started from FineWine have ended"))
            return
        }
        source.event(name, .updating(from: installed, to: target))
        log("updating Seemless tools \(installed) → \(target)")
        do {
            let r = try await updateTools(name, tools: source.tools, log: log)
            source.event(name, .done(r.after))
            log("Seemless tools updated: \(r.before) → \(r.after)")
        } catch ToolsError.busy {
            return // another process or call is updating it right now
        } catch is CancellationError {
        } catch {
            let r = ToolsUpdatePolicy.failed(ToolsInstallRecord.load(files), target: target, error: "\(error)")
            try? r.save(files)
            let wait = ToolsUpdatePolicy.backoff(failures: r.updateFailures ?? 1).components.seconds / 60
            source.event(name, .failed("Updating Seemless Tools to \(target) failed: \(error). The old tools keep working; Seemless tries again in \(wait) min."))
            log("updating the tools failed (\(r.updateFailures ?? 1) in a row; next try in \(wait) min): \(error)")
        }
    }

    private func autoInstall(_ name: String, source: ToolsSource, target: String, log: @escaping @Sendable (String) -> Void) async {
        let files = store.files(for: name)
        guard ToolsInstallRecord.shouldAutoInstall(ToolsInstallRecord.load(files), tools: target) else {
            log("no agent answered; tools \(target) were already installed automatically once (use Install Seemless Tools to retry)")
            return
        }
        log("no agent answered within \(source.agentGrace.components.seconds) s: installing Seemless tools \(target)")
        source.event(name, .installing(target))
        let drivers = await source.drivers()
        if drivers == nil { log("no guest drivers found: the tools CD carries the agent only") }
        guard let lock = ToolsUpdateLock(files) else { return }
        defer { lock.release() }
        do {
            let r = try await installTools(name, tools: source.tools, drivers: drivers, automatic: true, log: log)
            source.event(name, .done(r.version))
            log("Seemless tools installed: \(r.version)")
        } catch is CancellationError {
        } catch {
            source.event(name, .failed("Installing Seemless Tools failed: \(error)"))
            log("installing the tools failed: \(error)")
        }
    }

    /// For callers that need a newer agent now (FineWine's channel and
    /// run-file, programs): if the agent is older than the tools, update it
    /// first (ignoring the backoff once) and return the version that
    /// answers afterwards.
    @discardableResult
    public func ensureToolsCurrent(_ name: String, log: @escaping @Sendable (String) -> Void = { _ in }) async throws -> String {
        guard let source = toolsSource, let target = source.tools.version, source.tools.hasISO else {
            return try await installedToolsVersion(name)
        }
        let installed = try await installedToolsVersion(name)
        guard ToolsUpdatePolicy.decide(installed: installed, bundled: target) == .update else { return installed }
        if await source.isBusy(name) {
            throw ToolsError.waitingForPrograms(target)
        }
        source.event(name, .updating(from: installed, to: target))
        log(RunnerVMProgress.updatingTools(from: installed, to: target).text)     // §2A.12
        do {
            let r = try await updateTools(name, tools: source.tools, log: log)
            source.event(name, .done(r.after))
            return r.after
        } catch ToolsError.busy {
            // The automatic update is running: wait for it.
            let deadline = ContinuousClock.now + .seconds(240)
            while ContinuousClock.now < deadline {
                try await Task.sleep(for: .seconds(2))
                if let v = try? await installedToolsVersion(name, timeout: .seconds(3)),
                   ToolsUpdatePolicy.decide(installed: v, bundled: target) != .update { return v }
            }
            throw ToolsError.didNotReturn(target, installed)
        } catch {
            let files = store.files(for: name)
            try? ToolsUpdatePolicy.failed(ToolsInstallRecord.load(files), target: target, error: "\(error)").save(files)
            source.event(name, .failed("Updating Seemless Tools to \(target) failed: \(error)"))
            throw error
        }
    }
}
