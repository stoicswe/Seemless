import Darwin
import Foundation
import Testing
@testable import SeemlessKit

// Named byte channels (runner contract §2A.9, `channel.v1`).

/// A host that records what it was asked, without QEMU.
private actor FakeChannelHost: ChannelHost {
    var names: [String] = []
    var added: [(String, String, String)] = []
    func channels() -> [String] { names }
    func add(name: String, socket: String, port: String) throws {
        // Like QEMU: a listening socket at the path.
        let fd = try UnixSocket.listen(path: socket)
        close(fd)
        names.append(name)
        added.append((name, socket, port))
    }
}

private func tempVMDirectory() -> URL {
    URL(filePath: NSTemporaryDirectory()).appending(path: "chan-\(UUID().uuidString)/vms/X", directoryHint: .isDirectory)
}

struct GuestChannelsTests {
    @Test func names() {
        for ok in ["steam", "files", "a", "a-b-9", String(repeating: "x", count: 32)] { #expect(GuestChannels.checkName(ok) == nil, "\(ok)") }
        for bad in ["", "Steam", "a_b", "a.b", "a b", "ä", "a/b", String(repeating: "x", count: 33), "seemless.input"] {
            #expect(GuestChannels.checkName(bad) != nil, "\(bad)")
        }
        #expect(GuestChannels.port("steam") == "app.seemless.chan.steam")
    }

    @Test func socketPathIsStableShortAndPerVM() {
        let a = URL(filePath: "/Users/x/Seemless/vms/Windows 11", directoryHint: .isDirectory)
        let b = URL(filePath: "/Users/x/Seemless/vms/Other", directoryHint: .isDirectory)
        let long = String(repeating: "x", count: 32)
        let p = GuestChannels.socketPath(vmDirectory: a, name: long, uid: 501)
        #expect(p == GuestChannels.socketPath(vmDirectory: a, name: long, uid: 501))
        #expect(p.hasPrefix("/tmp/seemless-501/chan/") && p.hasSuffix("-\(long).sock"))
        #expect(p.utf8.count <= 100)
        #expect(p != GuestChannels.socketPath(vmDirectory: b, name: long, uid: 501))
    }

    @Test func quarantineNeedsAgentAndFiles() {
        var c = VMConfig(name: "q", cpuCount: 2, memoryMiB: 4096, macAddress: "02:00:00:00:00:01")
        #expect(GuestChannels.quarantineReason(c) == nil)
        c.quarantine = Quarantine(agent: true, files: true)
        #expect(GuestChannels.quarantineReason(c) == nil)
        c.quarantine = Quarantine(agent: true, files: false)
        #expect(GuestChannels.quarantineReason(c)?.contains("Files off") == true)
        c.quarantine = Quarantine(agent: false, files: true)
        #expect(GuestChannels.quarantineReason(c)?.contains("agent off") == true)
    }

    @Test func directoryChecks() throws {
        let base = URL(filePath: NSTemporaryDirectory()).appending(path: "chandir-\(UUID().uuidString.prefix(6))")
        defer { try? FileManager.default.removeItem(at: base) }
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let good = base.appending(path: "good").path(percentEncoded: false)
        mkdir(good, 0o700)
        chmod(good, 0o700)
        #expect(throws: Never.self) { try GuestChannels.checkDirectory(good, uid: getuid()) }
        let open = base.appending(path: "open").path(percentEncoded: false)
        mkdir(open, 0o755)
        chmod(open, 0o755)
        #expect(throws: GuestChannels.Failure.self) { try GuestChannels.checkDirectory(open, uid: getuid()) }
        let link = base.appending(path: "link").path(percentEncoded: false)
        symlink(good, link)
        #expect(throws: GuestChannels.Failure.self) { try GuestChannels.checkDirectory(link, uid: getuid()) }
        #expect(throws: GuestChannels.Failure.self) { try GuestChannels.checkDirectory(good, uid: getuid() &+ 1) }
        let file = base.appending(path: "file").path(percentEncoded: false)
        FileManager.default.createFile(atPath: file, contents: Data())
        #expect(throws: GuestChannels.Failure.self) { try GuestChannels.checkDirectory(file, uid: getuid()) }
    }

    @Test func openIsIdempotentLimitedAndCleansUp() async throws {
        let vm = tempVMDirectory()
        let config = VMConfig(name: "X", cpuCount: 2, memoryMiB: 4096, macAddress: "02:00:00:00:00:01")
        let host = FakeChannelHost()
        defer { GuestChannels.removeSockets(vmDirectory: vm) }

        // A stale socket from a crash is replaced; a plain file in the way is refused.
        let stale = GuestChannels.socketPath(vmDirectory: vm, name: "steam")
        try GuestChannels.prepareDirectory()
        close(try UnixSocket.listen(path: stale))
        let a = try await GuestChannels.open(name: "steam", vmDirectory: vm, config: config, host: host)
        #expect(a == .init(socket: stale, port: "app.seemless.chan.steam"))
        var st = stat()
        #expect(lstat(a.socket, &st) == 0 && st.st_mode & 0o777 == 0o600)
        #expect(lstat(GuestChannels.directory(), &st) == 0 && st.st_mode & 0o777 == 0o700)

        let again = try await GuestChannels.open(name: "steam", vmDirectory: vm, config: config, host: host)
        #expect(again == a)
        #expect(await host.added.count == 1)

        let inTheWay = GuestChannels.socketPath(vmDirectory: vm, name: "files")
        FileManager.default.createFile(atPath: inTheWay, contents: Data("x".utf8))
        await #expect(throws: GuestChannels.Failure.self) {
            try await GuestChannels.open(name: "files", vmDirectory: vm, config: config, host: host)
        }
        unlink(inTheWay)
        for n in ["files", "c", "d"] { _ = try await GuestChannels.open(name: n, vmDirectory: vm, config: config, host: host) }
        await #expect(throws: GuestChannels.Failure.limit(4)) {
            try await GuestChannels.open(name: "e", vmDirectory: vm, config: config, host: host)
        }
        // An existing one is still returned at the limit.
        #expect(try await GuestChannels.open(name: "d", vmDirectory: vm, config: config, host: host).port == "app.seemless.chan.d")
        await #expect(throws: GuestChannels.Failure.badName("only a-z, 0-9 and - are allowed")) {
            try await GuestChannels.open(name: "Bad", vmDirectory: vm, config: config, host: host)
        }

        GuestChannels.removeSockets(vmDirectory: vm)
        for n in ["steam", "files", "c", "d"] {
            #expect(!FileManager.default.fileExists(atPath: GuestChannels.socketPath(vmDirectory: vm, name: n)))
        }
    }

    /// The broker asks the agent's service to open the port up (agent
    /// 0.0.20); an older agent is refused clearly, with 125's failure kind.
    @Test func prepareInGuestNeedsChannelV1() async throws {
        for (caps, ok) in [(["core.v1"], false), (["core.v1", "channel.v1"], true)] {
            let id = UUID().uuidString.prefix(6)
            let script = URL(filePath: NSTemporaryDirectory()).appending(path: "chan-agent-\(id).json")
            try JSONEncoder().encode(JSONValue.object(["build": "mock", "capabilities": .array(caps.map { .string($0) })])).write(to: script)
            defer { try? FileManager.default.removeItem(at: script) }
            let socket = URL(filePath: "/tmp/chan-agent-\(id).sock")
            let log = LogBox()
            let mock = MockAgent(script: try MockAgentScript.load(script)) { log.add($0) }
            let server = Task { try await mock.serve(socket: socket, connections: 1) }
            defer { server.cancel(); unlink(socket.path(percentEncoded: false)) }
            for _ in 0..<50 where !FileManager.default.fileExists(atPath: socket.path(percentEncoded: false)) {
                try await Task.sleep(for: .milliseconds(20))
            }
            let client = try await AgentClient.connect(socket: socket, options: AgentClient.Options(capabilities: DirectRunnerBackend.capabilities),
                                                       connectTimeout: .seconds(5))
            defer { Task { await client.close() } }
            if ok {
                try await GuestChannels.prepareInGuest(client, name: "steam", timeout: .seconds(5))
                #expect(log.all.contains { $0.contains("prepareChannel") }, "\(log.all)")
            } else {
                await #expect(throws: RunnerBrokerError.self) { try await GuestChannels.prepareInGuest(client, name: "steam") }
                do { try await GuestChannels.prepareInGuest(client, name: "steam") } catch let e as RunnerBrokerError {
                    #expect(e.failure == .vm && e.reason.contains("too old"), "\(e)")
                }
            }
        }
    }

    @Test func runnerParsesChannel() throws {
        let dir = URL(filePath: NSTemporaryDirectory()).appending(path: "chanp-\(UUID().uuidString.prefix(6))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        FileManager.default.createFile(atPath: dir.appending(path: "finewine.json").path(percentEncoded: false), contents: Data("{}".utf8))
        let p = dir.path(percentEncoded: false)
        let inv = try RunnerContract.parse(["channel", "--prefix", p, "--target", "Windows 11", "--name", "steam"])
        #expect(inv.command == .channel(prefix: p, target: "Windows 11", name: "steam"))
        #expect(throws: RunnerContract.UsageError.self) { try RunnerContract.parse(["channel", "--prefix", p, "--target", "W"]) }
        #expect(throws: RunnerContract.UsageError.self) {
            try RunnerContract.parse(["channel", "--prefix", p, "--target", "W", "--name", "Steam"])
        }
        #expect(throws: RunnerContract.UsageError.self) {
            try RunnerContract.parse(["launch", "--prefix", p, "--target", "W", "--path", #"C:\a.exe"#, "--name", "x"])
        }
        // The wire round-trips it, and the broker checks the name again.
        let req = try #require(RunnerWire.request(inv.command))
        #expect(try RunnerWire.command(from: req).get() == inv.command)
        var bad = req.objectValue!
        bad["name"] = "../x"
        #expect(throws: RunnerBrokerError.self) { try RunnerWire.command(from: .object(bad)).get() }
        #expect(RunnerContract.helloJSON(version: "1")["features"] == .array(["channel.v1", "play.v1"]))
    }
}

/// Hot-adding into real QEMU (firmware only; no Windows needed).
@Suite(.serialized, .enabled(if: stackAvailable, "host stack not built (scripts/build-deps.sh all)"))
struct GuestChannelsIntegrationTests {
    @Test func hotAddsPortsThatOutliveAResetButNotTheProcess() async throws {
        let root = URL(filePath: "/tmp/slc-\(UUID().uuidString.prefix(6))", directoryHint: .isDirectory)
        let m = VMManager(layout: StorageLayout(root: root), stack: builtStack!)
        let files = m.store.files(for: "vm")
        defer {
            if let r = RunningVM.read(files), r.isAlive {
                kill(r.qemuPID, SIGKILL)
                if r.swtpmPID > 0 { kill(r.swtpmPID, SIGKILL) }
            }
            GuestChannels.removeSockets(vmDirectory: files.directory)
            try? FileManager.default.removeItem(at: root)
        }
        try await m.create(VMConfig(name: "vm", cpuCount: 2, memoryMiB: 4096, diskSizeGiB: 32, network: .none,
                                    macAddress: "02:00:00:00:00:06"))
        await #expect(throws: GuestLaunch.LaunchError.notRunning("vm")) { try await m.openChannel("vm", channel: "steam") }

        try await m.start("vm", options: LaunchOptions(display: .headless))
        let steam = try await m.openChannel("vm", channel: "steam")
        #expect(steam.port == "app.seemless.chan.steam")
        var st = stat()
        #expect(lstat(steam.socket, &st) == 0 && (st.st_mode & S_IFMT) == S_IFSOCK && st.st_mode & 0o777 == 0o600)
        #expect(try await m.openChannel("vm", channel: "steam") == steam)

        let qmp = try await VMRemote.attach(files)!.connect()
        defer { Task { await qmp.close() } }
        func peripherals() async throws -> Set<String> {
            let p = try await qmp.execute("qom-list", arguments: ["path": "/machine/peripheral"])
            return Set((p.arrayValue ?? []).compactMap { $0["name"]?.stringValue })
        }
        #expect(try await peripherals().contains("seemless-chandev-steam"))
        let port = try await qmp.execute("qom-get", arguments: ["path": "/machine/peripheral/seemless-chandev-steam", "property": "name"])
        #expect(port.stringValue == "app.seemless.chan.steam")

        // QEMU listens with a queue of one: one client is served; once QEMU
        // has taken it, a second one waits in the queue, and a third is
        // refused (QEMU's chardev listens with backlog 1).
        let c1 = try UnixSocket.connect(path: steam.socket)
        defer { close(c1) }
        try await Task.sleep(for: .milliseconds(300))
        let c2 = try UnixSocket.connect(path: steam.socket)
        defer { close(c2) }
        #expect(throws: (any Error).self) { close(try UnixSocket.connect(path: steam.socket)) }
        let info = try await qmp.execute("query-chardev")
        let mine = (info.arrayValue ?? []).first { $0["label"]?.stringValue == "seemless-chan-steam" }
        #expect(mine?["filename"]?.stringValue?.contains(steam.socket) == true, "\(String(describing: mine))")

        for n in ["files", "c", "d"] { _ = try await m.openChannel("vm", channel: n) }
        await #expect(throws: GuestChannels.Failure.limit(4)) { try await m.openChannel("vm", channel: "e") }

        // A reset is the same QEMU: the channels stay.
        try await m.reset("vm")
        #expect(try await QMPChannelHost(qmp: qmp).channels().sorted() == ["c", "d", "files", "steam"])

        try await m.stop("vm", graceful: .zero)
        #expect(!FileManager.default.fileExists(atPath: steam.socket))
        try await m.start("vm", options: LaunchOptions(display: .headless), resume: false)
        let qmp2 = try await VMRemote.attach(files)!.connect()
        #expect(try await QMPChannelHost(qmp: qmp2).channels().isEmpty)
        await qmp2.close()
        try await m.stop("vm", graceful: .zero)
    }

    @Test func quarantinedWithFilesOffIsRefused() async throws {
        let root = URL(filePath: "/tmp/slq-\(UUID().uuidString.prefix(6))", directoryHint: .isDirectory)
        let m = VMManager(layout: StorageLayout(root: root), stack: builtStack!)
        let files = m.store.files(for: "vm")
        defer {
            if let r = RunningVM.read(files), r.isAlive {
                kill(r.qemuPID, SIGKILL)
                if r.swtpmPID > 0 { kill(r.swtpmPID, SIGKILL) }
            }
            try? FileManager.default.removeItem(at: root)
        }
        var c = VMConfig(name: "vm", cpuCount: 2, memoryMiB: 4096, diskSizeGiB: 32, network: .none, macAddress: "02:00:00:00:00:07")
        c.quarantine = Quarantine(agent: true, files: false)
        try await m.create(c)
        try await m.start("vm", options: LaunchOptions(display: .headless))
        await #expect(throws: GuestChannels.Failure.quarantined("the VM is quarantined with Files off")) {
            try await m.openChannel("vm", channel: "steam")
        }
        try await m.stop("vm", graceful: .zero)
    }
}

@Suite struct RunFileNameTests {
    @Test func guestNamesAreWindowsSafe() {
        func n(_ s: String) -> String { GuestLaunch.guestFileName(for: URL(filePath: "/x/\(s)")) }
        #expect(n("fwsteam.exe") == "fwsteam.exe")
        #expect(n("Setup.MSI") == "Setup.msi")
        #expect(n("con.EXE") == "_con.exe")
        #expect(n("nul.tar.exe") == "_nul.tar.exe")
        #expect(n("COM1.exe") == "_COM1.exe")
        #expect(n("lpt9.msi") == "_lpt9.msi")
        #expect(n("console.exe") == "console.exe")
        #expect(n("a:b|c?.exe") == "a_b_c_.exe")
        #expect(n("..exe") == "installer.exe")
        #expect(n(String(repeating: "x", count: 300) + ".exe").count == 124)
    }
}

/// §2A.10: a run-file drive is never one the old elevated launcher would run.
@Suite struct RunFileDriveTests {
    @Test func runFileDriveHasItsOwnLabelAndOnlyTheFileAndMarker() async throws {
        let dir = URL(filePath: NSTemporaryDirectory()).appending(path: "rf-\(UUID().uuidString.prefix(6))", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let exe = dir.appending(path: "con.EXE")
        try Data("MZ".utf8).write(to: exe)
        let r = try await GuestLaunch.makeDrive(for: exe, in: dir.appending(path: "launch"), autoRun: false)
        #expect(r.fileName == "_con.exe")
        let (names, label) = try await FATImage.withMounted(r.image, readOnly: true) { root in
            let names = try FileManager.default.contentsOfDirectory(atPath: root.path(percentEncoded: false))
                .filter { !$0.hasPrefix(".") }.sorted()
            let label = try root.resourceValues(forKeys: [.volumeNameKey]).volumeName ?? ""
            return (names, label)
        }
        #expect(label == GuestLaunch.runFileVolumeLabel)
        #expect(label != GuestLaunch.volumeLabel)
        #expect(names == ["_con.exe", GuestLaunch.markerName(r.id)].sorted())
        #expect(!names.contains(GuestLaunch.requestFile))
    }
}
