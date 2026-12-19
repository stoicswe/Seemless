import CryptoKit
import Darwin
import Foundation

/// Named byte channels between the Mac and a running guest (runner contract
/// v1 §2A.9, `channel.v1`; docs/spikes/finewine-runner.md). Each one is a
/// virtio-serial port hot-added over QMP, whose QEMU socket chardev listens
/// on a Unix socket in `/tmp/seemless-<uid>/chan/`. Seemless only plumbs
/// it: QEMU carries the bytes, nothing in Seemless reads them.
///
/// - A channel lives as long as the QEMU process (a `system_reset` keeps
///   it); there is no way to remove one (v1), so a VM has at most
///   `maxPerVM`.
/// - The chardev ids start `seemless-chan-`, never `seemless-input`: a
///   channel is no monitor and can't send guest input (QEMU patch 0006).
/// - Asking again for an existing name returns the same socket.
public enum GuestChannels {
    public static let maxPerVM = 4
    public static let maxNameBytes = 32
    public static let portPrefix = "app.seemless.chan."
    static let chardevPrefix = "seemless-chan-"
    static let devicePrefix = "seemless-chandev-"

    public struct Channel: Sendable, Equatable {
        public var socket: String
        public var port: String
        public init(socket: String, port: String) {
            self.socket = socket
            self.port = port
        }
    }

    public enum Failure: Error, Equatable, CustomStringConvertible {
        /// The name breaks `[a-z0-9-]{1,32}`.
        case badName(String)
        /// The VM already has `maxPerVM` channels.
        case limit(Int)
        /// Quarantine forbids a channel.
        case quarantined(String)
        /// The socket folder (or a file in the way) isn't safe.
        case unsafe(String)

        public var description: String {
            switch self {
            case .badName(let why): return "--name: \(why)"
            case .limit(let n): return "the VM already has \(n) channels (the most a VM can have until it stops)"
            case .quarantined(let why): return why
            case .unsafe(let why): return why
            }
        }
    }

    /// Nil when `name` is `[a-z0-9-]{1,32}`; else why not.
    public static func checkName(_ name: String) -> String? {
        if name.isEmpty { return "empty" }
        if name.utf8.count > maxNameBytes { return "longer than \(maxNameBytes) characters" }
        guard name.utf8.allSatisfy({ (0x61...0x7A).contains($0) || (0x30...0x39).contains($0) || $0 == 0x2D }) else {
            return "only a-z, 0-9 and - are allowed"
        }
        return nil
    }

    public static func port(_ name: String) -> String { portPrefix + name }

    /// Nil when `config` may have channels. A channel is a data path as
    /// capable as file transfer, so a quarantined VM needs both its agent
    /// (the virtio-serial bus) and Files switched on (docs/07).
    public static func quarantineReason(_ config: VMConfig) -> String? {
        guard config.isQuarantined else { return nil }
        if !config.allows(.agent) { return "the VM is quarantined with its guest agent off" }
        if !config.allows(.files) { return "the VM is quarantined with Files off" }
        return nil
    }

    // MARK: Sockets

    public static func directory(uid: uid_t = getuid()) -> String { RunnerSocket.directory(uid: uid) + "/chan" }

    /// The socket for channel `name` of the VM in `vmDirectory`: no random
    /// part, so the same VM and name always give the same path.
    public static func socketPath(vmDirectory: URL, name: String, uid: uid_t = getuid()) -> String {
        "\(directory(uid: uid))/\(tag(vmDirectory))-\(name).sock"
    }

    /// The file-name prefix of every channel socket of one VM.
    static func tag(_ vmDirectory: URL) -> String {
        let digest = SHA256.hash(data: Data(vmDirectory.standardizedFileURL.path(percentEncoded: false).utf8))
        return digest.prefix(6).map { String(format: "%02x", $0) }.joined()
    }

    /// Creates `/tmp/seemless-<uid>/chan` 0700, or checks that the one there
    /// is a real folder owned by this user and mode 0700. Never repairs
    /// `chan` itself: anything else there means someone else put it there.
    public static func prepareDirectory(uid: uid_t = getuid()) throws(Failure) {
        do { try RunnerSocket.prepareDirectory(uid: uid) } catch {
            throw .unsafe("\(RunnerSocket.directory(uid: uid)): \(error)")
        }
        let dir = directory(uid: uid)
        let old = umask(0o077)
        let made = mkdir(dir, 0o700)
        let err = errno
        umask(old)
        if made != 0 && err != EEXIST { throw .unsafe("can't make \(dir): \(String(cString: strerror(err)))") }
        try checkDirectory(dir, uid: uid)
    }

    static func checkDirectory(_ dir: String, uid: uid_t) throws(Failure) {
        var st = stat()
        guard lstat(dir, &st) == 0 else { throw .unsafe("\(dir) is missing") }
        guard (st.st_mode & S_IFMT) == S_IFDIR else { throw .unsafe("\(dir) is not a folder (a symlink or a file)") }
        guard st.st_uid == uid else { throw .unsafe("\(dir) is not owned by this user") }
        guard st.st_mode & 0o777 == 0o700 else {
            throw .unsafe("\(dir) has mode \(String(st.st_mode & 0o777, radix: 8)), not 700")
        }
    }

    /// Makes room for a new socket at `path`: a stale socket of ours goes,
    /// anything else is refused.
    static func clearStale(_ path: String, uid: uid_t) throws(Failure) {
        var st = stat()
        guard lstat(path, &st) == 0 else { return }
        guard (st.st_mode & S_IFMT) == S_IFSOCK, st.st_uid == uid else {
            throw .unsafe("\(path) is in the way and is not an old Seemless socket")
        }
        unlink(path)
    }

    /// Deletes every channel socket of one VM (the VM stopped or starts).
    public static func removeSockets(vmDirectory: URL, uid: uid_t = getuid()) {
        let dir = directory(uid: uid)
        let prefix = tag(vmDirectory) + "-"
        for f in (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? [] where f.hasPrefix(prefix) && f.hasSuffix(".sock") {
            var st = stat()
            let p = dir + "/" + f
            if lstat(p, &st) == 0, (st.st_mode & S_IFMT) == S_IFSOCK, st.st_uid == uid { unlink(p) }
        }
    }

    // MARK: Opening

    /// Adds channel `name` to the VM in `vmDirectory` through `host`, or
    /// returns the one it has. `config` is checked for quarantine.
    public static func open(name: String, vmDirectory: URL, config: VMConfig, host: ChannelHost,
                            uid: uid_t = getuid()) async throws -> Channel {
        if let why = checkName(name) { throw Failure.badName(why) }
        if let why = quarantineReason(config) { throw Failure.quarantined(why) }
        try prepareDirectory(uid: uid)
        let path = socketPath(vmDirectory: vmDirectory, name: name, uid: uid)
        guard path.utf8.count < 104 else { throw Failure.unsafe("socket path too long: \(path)") }
        let channel = Channel(socket: path, port: port(name))
        let existing = try await host.channels()
        if existing.contains(name) { return channel }
        if existing.count >= maxPerVM { throw Failure.limit(existing.count) }
        try clearStale(path, uid: uid)
        try await host.add(name: name, socket: path, port: channel.port)
        // QEMU made the socket with its own umask: tighten it (the folder is
        // 0700 anyway).
        chmod(path, 0o600)
        return channel
    }
}

extension GuestChannels {
    /// The first guest tools whose service prepares channels.
    public static let minimumAgent = "0.0.20"

    /// Asks the guest's service to let the signed-in user's programs open
    /// the port (vioserial's own ACL admits only SYSTEM and elevated
    /// administrators). Sent on every `channel`: a Windows restart in the
    /// same QEMU puts the driver's ACL back. Throws `RunnerBrokerError(.vm)`.
    public static func prepareInGuest(_ client: AgentClient, name: String, timeout: Duration = .seconds(25)) async throws {
        guard let n = await client.negotiated, n.capabilities.contains(AgentHandshake.Capability.channel) else {
            throw RunnerBrokerError(.vm, "the guest tools are too old for channels (needs \(minimumAgent) or later; Seemless updates them by itself before a channel, so the update failed: see `seemlessctl tools info`)")
        }
        var msg = Seemless_V1_PrepareChannel()
        msg.name = name
        do {
            _ = try await client.request(.prepareChannel(msg), timeout: timeout)
        } catch {
            throw RunnerBrokerError(.vm, "Windows did not make channel \(name) usable: \(error)",
                                    agentLost: RunnerAgentLoss.isLoss(error))
        }
    }
}

/// Where channels are added: QEMU over QMP, or a stand-in for tests.
public protocol ChannelHost: Sendable {
    /// Names of the channels this VM has.
    func channels() async throws -> [String]
    /// Adds one: a socket server at `socket` and a guest port `port`.
    func add(name: String, socket: String, port: String) async throws
}

/// The real one: QMP `chardev-add` + `device_add virtserialport` on the
/// VM's existing virtio-serial bus (S9 E5). Never the input monitor.
public struct QMPChannelHost: ChannelHost {
    let qmp: QMPClient
    public init(qmp: QMPClient) { self.qmp = qmp }

    public func channels() async throws -> [String] {
        let list = try await qmp.execute("query-chardev")
        return (list.arrayValue ?? []).compactMap { $0["label"]?.stringValue }
            .filter { $0.hasPrefix(GuestChannels.chardevPrefix) }
            .map { String($0.dropFirst(GuestChannels.chardevPrefix.count)) }
    }

    public func add(name: String, socket: String, port: String) async throws {
        let chardev = GuestChannels.chardevPrefix + name
        try await qmp.execute("chardev-add", arguments: [
            "id": .string(chardev),
            "backend": ["type": "socket", "data": [
                "addr": ["type": "unix", "data": ["path": .string(socket)]],
                "server": true, "wait": false,
            ]],
        ])
        do {
            try await qmp.execute("device_add", arguments: [
                "driver": "virtserialport", "id": .string(GuestChannels.devicePrefix + name),
                "chardev": .string(chardev), "name": .string(port),
            ])
        } catch {
            _ = try? await qmp.execute("chardev-remove", arguments: ["id": .string(chardev)])
            throw error
        }
    }
}

/// A stand-in guest for tests and `seemlessctl finewine broker` with a mock
/// agent: each channel is a socket that serves one client at a time, as
/// QEMU's does, and echoes what it gets back (the "guest" end).
public actor EchoChannelHost: ChannelHost {
    private var listeners: [String: (fd: Int32, path: String)] = [:]
    private var order: [String] = []

    public init() {}

    public func channels() -> [String] { order }

    public func add(name: String, socket: String, port: String) throws {
        let fd = try UnixSocket.listen(path: socket, backlog: 4)
        listeners[name] = (fd, socket)
        order.append(name)
        let thread = Thread {
            while true {
                let c = Darwin.accept(fd, nil, nil)
                if c < 0 { if errno == EINTR { continue }; return }
                var buf = [UInt8](repeating: 0, count: 4096)
                while true {
                    let n = read(c, &buf, buf.count)
                    if n < 0 && errno == EINTR { continue }
                    if n <= 0 { break }
                    var off = 0
                    while off < n {
                        let w = buf.withUnsafeBytes { write(c, $0.baseAddress! + off, n - off) }
                        if w <= 0 { break }
                        off += w
                    }
                }
                Darwin.close(c)
            }
        }
        thread.name = "seemless.EchoChannelHost.\(name)"
        thread.start()
    }

    public func close() {
        for l in listeners.values {
            shutdown(l.fd, SHUT_RDWR)
            Darwin.close(l.fd)
            unlink(l.path)
        }
        listeners = [:]
        order = []
    }
}
