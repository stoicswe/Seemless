import Darwin
import Foundation

// Relays from the main app to per-app host processes (WP6.8, docs/05
// "Per-app host processes"). The VM's agent channel and Zen's QMP input
// monitor each serve one client, which the main app holds. Each host gets
// its own Unix socket that speaks the same protocol, so it can run the
// ordinary `AgentClient`, `QMPClient` and the unchanged Zen window code.

// MARK: - Policy

/// What a host process may ask of the guest agent through its relay. A host
/// is one of our own processes, but it acts for one Windows program only:
/// every window id must belong to its `app_key` in the main app's model.
public enum ZenHostPolicy {
    public enum Verdict: Sendable, Equatable {
        case forward
        case refuse(Seemless_V1_Error.Code, String)
    }

    /// Icon sizes a host may ask for inline (`IconImage`, docs/06).
    public static let iconSizes: Set<UInt32> = [32, 64, 256]

    public static func check(_ body: Seemless_V1_Envelope.OneOf_Body?, appKey: String,
                             windows: [UInt64: ZenWindowInfo]) -> Verdict {
        func owned(_ id: UInt64) -> Verdict {
            guard let w = windows[id] else { return .refuse(.invalid, "unknown window \(id)") }
            guard w.appKey == appKey else { return .refuse(.denied, "window \(id) belongs to another app") }
            return .forward
        }
        switch body {
        case .pointerFocus(let m): return owned(m.id)
        case .activate(let m): return owned(m.id)
        case .setWindowRect(let m): return owned(m.id)
        case .windowCommand(let m): return owned(m.id)
        case .hitTest(let m): return owned(m.id)
        case .deactivate: return .forward
        case .getIcon(let m):
            guard iconSizes.contains(m.size) else { return .refuse(.invalid, "icon size \(m.size)") }
            guard m.iconID != 0, windows.values.contains(where: { $0.appKey == appKey && $0.iconID == m.iconID }) else {
                return .refuse(.denied, "icon \(m.iconID) is not this app's")
            }
            return .forward
        case nil: return .refuse(.unsupported, "unknown message")
        default: return .refuse(.unsupported, "not available to an app host")
        }
    }

    /// A host's `ActivateNotification` / `DismissNotification`: only for a
    /// toast the main app gave that host (`owners`: notification id →
    /// app key it was delivered to).
    public static func checkNotification(_ id: UInt64, appKey: String, owners: [UInt64: String]) -> Verdict {
        guard let owner = owners[id] else { return .refuse(.invalid, "unknown notification \(id)") }
        guard owner == appKey else { return .refuse(.denied, "notification \(id) belongs to another app") }
        return .forward
    }

    /// Guest events a host receives: the window feed and its companions.
    /// Notifications are not broadcast: the main app delivers each to its
    /// program's host (`ZenAgentRelay.deliver`).
    public static func isForwardedEvent(_ body: Seemless_V1_Envelope.OneOf_Body?) -> Bool {
        switch body {
        case .windowSnapshot, .windowAdded, .windowUpdated, .windowRemoved, .foregroundChanged,
             .cursorShape, .cursorState, .fullscreenState, .atlasFrame,
             // The secure desktop (UAC): hosts hold their pictures and input.
             .sessionState:
            return true
        default:
            return false
        }
    }

    // MARK: QMP

    public static let maxInputEvents = 64
    static let inputTypes: Set<String> = ["key", "btn", "abs", "rel"]

    /// Checks one QMP command from a host: only `input-send-event` with
    /// plain input events. Returns the arguments to forward, or why not.
    public static func checkQMP(_ message: JSONValue) -> Result<[String: JSONValue], QMPRefusal> {
        guard let command = message["execute"]?.stringValue else { return .failure(.init(class: "GenericError", desc: "no command")) }
        guard command == "input-send-event" else {
            return .failure(.init(class: "CommandNotFound", desc: "The command \(command) has not been found"))
        }
        guard let args = message["arguments"]?.objectValue, let events = args["events"]?.arrayValue,
              !events.isEmpty, events.count <= maxInputEvents else {
            return .failure(.init(class: "GenericError", desc: "events: 1 to \(maxInputEvents) input events"))
        }
        for e in events {
            guard let type = e["type"]?.stringValue, inputTypes.contains(type), e["data"]?.objectValue != nil else {
                return .failure(.init(class: "GenericError", desc: "unsupported input event"))
            }
        }
        // Only the events: a device or head chosen by the host is not passed on.
        return .success(["events": .array(events)])
    }

    public struct QMPRefusal: Error, Sendable, Equatable {
        public var `class`: String
        public var desc: String
    }
}

extension ZenWindowInfo {
    /// The window as the protocol carries it, for the snapshot a host gets
    /// when it connects (already validated by the main app's model).
    public var protoWindow: Seemless_V1_Window {
        var w = Seemless_V1_Window()
        w.id = id
        w.ownerID = ownerID
        w.kind = kind
        w.rect = fullRect.protoRect
        w.title = title
        w.appKey = appKey
        w.pid = pid
        w.state = state
        w.flags.resizable = resizable
        w.flags.topmost = topmost
        w.flags.hasAlpha_p = hasAlpha
        w.iconID = iconID
        return w
    }
}

// MARK: - Listening sockets

/// A listening Unix socket that hands each new connection to `onAccept`.
/// Uses a dispatch source, so closing it never leaves a thread blocked in
/// `accept(2)`. The socket file is 0600.
final class RelayListener: @unchecked Sendable {
    let path: String
    private let source: DispatchSourceRead

    init(path: String, queue: DispatchQueue, onAccept: @escaping @Sendable (Int32) -> Void) throws {
        self.path = path
        let fd = try UnixSocket.listen(path: path)
        chmod(path, 0o600)
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler {
            while true {
                let c = Darwin.accept(fd, nil, nil)
                guard c >= 0 else { return }
                _ = fcntl(c, F_SETFL, fcntl(c, F_GETFL) & ~O_NONBLOCK)
                var on: Int32 = 1
                setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
                onAccept(c)
            }
        }
        source.setCancelHandler { Darwin.close(fd) }
        source.resume()
    }

    func close() {
        source.cancel()
        unlink(path)
    }

    /// The process at the other end of a Unix socket (`LOCAL_PEERPID`), or -1.
    static func peerPID(_ fd: Int32) -> pid_t {
        var pid: pid_t = -1
        var len = socklen_t(MemoryLayout<pid_t>.size)
        return getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &len) == 0 ? pid : -1
    }
}

/// One accepted connection: writes go straight to the socket, reads come
/// from a `ByteReader` thread. `shut()` wakes the reader (EOF).
final class RelayConnection: @unchecked Sendable {
    let fd: Int32
    private let lock = NSLock()
    private var isShut = false

    init(fd: Int32) { self.fd = fd }

    /// False once the peer is gone.
    @discardableResult
    func write(_ data: Data) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !isShut else { return false }
        var offset = 0
        let ok = data.withUnsafeBytes { buf -> Bool in
            while offset < buf.count {
                let n = Darwin.write(fd, buf.baseAddress! + offset, buf.count - offset)
                if n < 0 { if errno == EINTR { continue }; return false }
                offset += n
            }
            return true
        }
        return ok
    }

    func shut() {
        lock.lock(); defer { lock.unlock() }
        guard !isShut else { return }
        isShut = true
        Darwin.shutdown(fd, SHUT_RDWR)
    }

    deinit { Darwin.close(fd) }
}

// MARK: - Agent relay

/// Fans the VM's agent channel out to per-app host processes.
///
/// - The relay is the only consumer of the upstream client's `events` and
///   `states`; it republishes both for the main app (`events`, `states`).
/// - Each port (one per host) speaks the agent protocol as a guest service:
///   Hello, Pong, the window feed, and replies to allowed requests.
/// - A host that connects gets a snapshot built from the relay's model, then
///   live events. A restart of the guest agent gives every host a new Hello
///   (it sees `peerRestarted`), then the agent's own new snapshot.
public actor ZenAgentRelay {
    public typealias PortID = Int

    private struct Port {
        var appKey: String
        var listener: RelayListener
        var connections: [Int: Downstream] = [:]
    }

    private final class Downstream {
        let conn: RelayConnection
        var decoder = AgentFrame.Decoder(channel: .control)
        var seq: UInt64 = 0
        var reader: Task<Void, Never>?
        init(conn: RelayConnection) { self.conn = conn }
        func nextSeq() -> UInt64 { seq += 1; return seq }
    }

    private let upstream: AgentClient
    private var model = ZenWindowModel(bounds: GuestRect(x: 0, y: 0, width: ZenWindowModel.maxCoordinate, height: ZenWindowModel.maxCoordinate))
    /// Tier 1 (WP5.4): the newest atlas layout, replayed to a host that
    /// connects late.
    private var atlas = AtlasLayout()
    /// The foreground, full-screen window and pointer shape, replayed to a
    /// host that connects late (a game's host always does: WP7.1).
    private var guestState = RelayGuestState()
    private var ports: [PortID: Port] = [:]
    private var nextPort = 0
    private var nextConnection = 0
    private var capabilities: [String] = []
    private var build = "seemless-relay \(Seemless.version)"
    private var ended = false
    /// Notification id → the app key of the host it was delivered to.
    private var notificationOwners: [UInt64: String] = [:]
    static let maxNotificationOwners = 256
    private let queue = DispatchQueue(label: "seemless.ZenAgentRelay.accept")
    private var pumps: [Task<Void, Never>] = []
    public let requestTimeout: Duration

    /// Every upstream event (unfiltered), for the main app.
    public nonisolated let events: AsyncStream<Seemless_V1_Envelope>
    private let eventSink: AsyncStream<Seemless_V1_Envelope>.Continuation
    /// The upstream client's states. Finishes when the upstream connection ends.
    public nonisolated let states: AsyncStream<AgentClient.State>
    private let stateSink: AsyncStream<AgentClient.State>.Continuation
    /// A host forwarded `ActivateNotification` (true) or `DismissNotification`
    /// (false) for a toast it was given: the main app forgets it.
    public nonisolated let notificationActions: AsyncStream<(id: UInt64, activated: Bool)>
    private let notificationActionSink: AsyncStream<(id: UInt64, activated: Bool)>.Continuation

    public init(upstream: AgentClient, requestTimeout: Duration = .seconds(2)) {
        self.upstream = upstream
        self.requestTimeout = requestTimeout
        (events, eventSink) = AsyncStream.makeStream(of: Seemless_V1_Envelope.self, bufferingPolicy: .bufferingNewest(4096))
        (states, stateSink) = AsyncStream.makeStream(of: AgentClient.State.self, bufferingPolicy: .bufferingNewest(64))
        (notificationActions, notificationActionSink) = AsyncStream.makeStream(of: (id: UInt64, activated: Bool).self,
                                                                              bufferingPolicy: .bufferingNewest(64))
    }

    /// Gives a (validated) toast to the host of `appKey` to post as its own.
    /// False when no host of that app is connected.
    public func deliver(_ notification: Seemless_V1_Notification, toAppKey appKey: String) -> Bool {
        var delivered = false
        for (pid, port) in ports where port.appKey.caseInsensitiveCompare(appKey) == .orderedSame {
            for (cid, d) in port.connections {
                send(Seemless_V1_Envelope(seq: d.nextSeq(), body: .notification(notification)), to: d, port: pid, connection: cid)
                delivered = true
            }
            if delivered {
                if notificationOwners.count >= Self.maxNotificationOwners { notificationOwners.removeAll() }
                notificationOwners[notification.id] = port.appKey
                break
            }
        }
        return delivered
    }

    /// The toast left Windows: its host takes its Mac notification away.
    public func withdraw(_ id: UInt64) {
        guard let appKey = notificationOwners.removeValue(forKey: id) else { return }
        var removed = Seemless_V1_NotificationRemoved()
        removed.id = id
        for (pid, port) in ports where port.appKey == appKey {
            for (cid, d) in port.connections {
                send(Seemless_V1_Envelope(seq: d.nextSeq(), body: .notificationRemoved(removed)), to: d, port: pid, connection: cid)
            }
        }
    }

    /// Starts reading the upstream client. Call once.
    public func start() async {
        if let n = await upstream.negotiated {
            capabilities = n.capabilities
            build = n.peerBuild
        }
        let up = upstream
        pumps.append(Task { [weak self] in
            for await e in up.events { await self?.upstreamEvent(e) }
            await self?.upstreamEnded()
        })
        pumps.append(Task { [weak self] in
            for await s in up.states { await self?.upstreamState(s) }
        })
    }

    /// The relay's view of the guest's windows (validated).
    public var windows: [UInt64: ZenWindowInfo] { model.windows }

    /// Opens a socket for one host acting for `appKey`.
    public func openPort(socket: URL, appKey: String) throws -> PortID {
        let id = nextPort
        nextPort += 1
        let listener = try RelayListener(path: socket.path(percentEncoded: false), queue: queue) { [weak self] fd in
            Task { await self?.accepted(fd, port: id) }
        }
        ports[id] = Port(appKey: appKey, listener: listener)
        if ended { closePort(id) }
        return id
    }

    /// Closes a host's socket and its connections (the host's session ends).
    public func closePort(_ id: PortID) {
        guard let port = ports.removeValue(forKey: id) else { return }
        port.listener.close()
        for d in port.connections.values { d.conn.shut(); d.reader?.cancel() }
    }

    /// Number of live host connections on a port (tests, diagnostics).
    public func connectionCount(_ id: PortID) -> Int { ports[id]?.connections.count ?? 0 }

    /// Closes every port. The upstream client is the caller's to close.
    public func stop() {
        for id in Array(ports.keys) { closePort(id) }
        for t in pumps { t.cancel() }
        pumps.removeAll()
        finish()
    }

    private func finish() {
        guard !ended else { return }
        ended = true
        eventSink.finish()
        stateSink.finish()
        notificationActionSink.finish()
    }

    // MARK: Upstream

    private func upstreamEvent(_ e: Seemless_V1_Envelope) {
        eventSink.yield(e)
        guard let body = e.body, ZenHostPolicy.isForwardedEvent(body) else { return }
        _ = model.apply(body)
        atlas.apply(body, windows: model.windows)
        guestState.apply(body, windows: model.windows)
        for (pid, port) in ports {
            for (cid, d) in port.connections {
                send(Seemless_V1_Envelope(seq: d.nextSeq(), body: body), to: d, port: pid, connection: cid)
            }
        }
    }

    private func upstreamState(_ s: AgentClient.State) {
        stateSink.yield(s)
        if case .peerRestarted(let n) = s {
            capabilities = n.capabilities
            build = n.peerBuild
            // A new agent: hosts drop their stale state, like single-process Zen.
            for (pid, port) in ports {
                for (cid, d) in port.connections { sendHello(d, replyTo: 0, port: pid, connection: cid) }
            }
        }
    }

    private func upstreamEnded() {
        for id in Array(ports.keys) { closePort(id) }
        finish()
    }

    // MARK: Downstream

    private func accepted(_ fd: Int32, port pid: PortID) {
        let conn = RelayConnection(fd: fd)
        guard !ended, ports[pid] != nil else { conn.shut(); return }
        let cid = nextConnection
        nextConnection += 1
        let d = Downstream(conn: conn)
        ports[pid]?.connections[cid] = d
        let chunks = ByteReader.chunks(fd: fd)
        d.reader = Task { [weak self] in
            for await chunk in chunks { await self?.received(chunk, port: pid, connection: cid) }
            await self?.dropConnection(port: pid, connection: cid)
        }
        sendHello(d, replyTo: 0, port: pid, connection: cid)
        // The state so far; live events follow in order (this actor serialises them).
        var snap = Seemless_V1_WindowSnapshot()
        snap.windows = model.order.compactMap { model.windows[$0]?.protoWindow }
        send(Seemless_V1_Envelope(seq: d.nextSeq(), body: .windowSnapshot(snap)), to: d, port: pid, connection: cid)
        if let frame = atlas.replay {
            send(Seemless_V1_Envelope(seq: d.nextSeq(), body: .atlasFrame(frame)), to: d, port: pid, connection: cid)
        }
        for body in guestState.replay {
            send(Seemless_V1_Envelope(seq: d.nextSeq(), body: body), to: d, port: pid, connection: cid)
        }
    }

    private func dropConnection(port pid: PortID, connection cid: Int) {
        guard let d = ports[pid]?.connections.removeValue(forKey: cid) else { return }
        d.conn.shut()
    }

    private func sendHello(_ d: Downstream, replyTo: UInt64, port pid: PortID, connection cid: Int) {
        let hello = AgentHandshake.hello(role: .guestService, build: build, capabilities: capabilities)
        send(Seemless_V1_Envelope(seq: d.nextSeq(), replyTo: replyTo, body: .hello(hello)), to: d, port: pid, connection: cid)
    }

    private func send(_ e: Seemless_V1_Envelope, to d: Downstream, port pid: PortID, connection cid: Int) {
        guard let frame = try? AgentFrame.encode(e), d.conn.write(frame) else {
            dropConnection(port: pid, connection: cid)
            return
        }
    }

    private func received(_ chunk: Data, port pid: PortID, connection cid: Int) {
        guard let d = ports[pid]?.connections[cid] else { return }
        let out = d.decoder.decode(chunk)
        for frame in out.frames {
            guard let e = try? Seemless_V1_Envelope(serializedBytes: frame.payload) else {
                dropConnection(port: pid, connection: cid)
                return
            }
            handle(e, from: d, port: pid, connection: cid)
        }
        if out.error != nil { dropConnection(port: pid, connection: cid) }
    }

    private func handle(_ e: Seemless_V1_Envelope, from d: Downstream, port pid: PortID, connection cid: Int) {
        switch e.body {
        case .hello:
            if e.replyTo == 0 { sendHello(d, replyTo: e.seq, port: pid, connection: cid) }
            return
        case .ping(let p):
            var pong = Seemless_V1_Pong()
            pong.nonce = p.nonce
            send(Seemless_V1_Envelope(seq: d.nextSeq(), replyTo: e.seq, body: .pong(pong)), to: d, port: pid, connection: cid)
            return
        case .pong:
            return
        default:
            break
        }
        guard e.replyTo == 0, let appKey = ports[pid]?.appKey else { return }   // hosts answer nothing
        let verdict: ZenHostPolicy.Verdict
        switch e.body {
        case .activateNotification(let m):
            verdict = ZenHostPolicy.checkNotification(m.id, appKey: appKey, owners: notificationOwners)
            if verdict == .forward { notificationOwners[m.id] = nil; notificationActionSink.yield((m.id, true)) }
        case .dismissNotification(let m):
            verdict = ZenHostPolicy.checkNotification(m.id, appKey: appKey, owners: notificationOwners)
            if verdict == .forward { notificationOwners[m.id] = nil; notificationActionSink.yield((m.id, false)) }
        default:
            verdict = ZenHostPolicy.check(e.body, appKey: appKey, windows: model.windows)
        }
        switch verdict {
        case .refuse(let code, let why):
            reply(e.seq, .error(.with { $0.code = code; $0.message = why }), port: pid, connection: cid)
        case .forward:
            guard let body = e.body else { return }
            let up = upstream, timeout = requestTimeout, seq = e.seq
            Task { [weak self] in
                let answer: Seemless_V1_Envelope.OneOf_Body
                do {
                    answer = try await up.request(body, timeout: timeout).body ?? .ack(Seemless_V1_Ack())
                } catch AgentError.remote(let code, let message) {
                    answer = .error(.with { $0.code = code; $0.message = message })
                } catch {
                    answer = .error(.with { $0.code = .internal; $0.message = "\(error)" })
                }
                await self?.reply(seq, answer, port: pid, connection: cid)
            }
        }
    }

    private func reply(_ seq: UInt64, _ body: Seemless_V1_Envelope.OneOf_Body, port pid: PortID, connection cid: Int) {
        guard let d = ports[pid]?.connections[cid] else { return }
        send(Seemless_V1_Envelope(seq: d.nextSeq(), replyTo: seq, body: body), to: d, port: pid, connection: cid)
    }
}

// MARK: - QMP relay

/// The one funnel for guest input (docs/spikes/real-input-only.md §4): a QMP
/// subset that accepts only `input-send-event` with plain input events
/// (`ZenHostPolicy.checkQMP`) and sends it on one upstream connection.
/// Per connection, commands run in order.
///
/// - `VMProcess` holds one over QEMU's inherited input socket and hands out
///   in-process leases (`openPair`): Zen, the desktop window and the broker
///   each get a `QMPClient` they may close freely.
/// - The Zen broker holds one for its per-app hosts: each host's socket
///   (`openPort`) serves only the process the broker launched for it
///   (`authorize`); any other process that connects is dropped.
public actor ZenQMPRelay {
    public typealias PortID = Int
    private struct Port {
        var listener: RelayListener?
        /// The process allowed to connect (nil: not known yet; connections wait).
        var peer: pid_t?
        /// In-process pairs need no peer check.
        var inProcess = false
        var waiting: [(fd: Int32, peer: pid_t)] = []
        var connections: [Int: (conn: RelayConnection, task: Task<Void, Never>)] = [:]
    }

    private let upstream: QMPClient
    private var ports: [PortID: Port] = [:]
    private var nextPort = 0
    private var nextConnection = 0
    private var ended = false
    private let queue = DispatchQueue(label: "seemless.ZenQMPRelay.accept")
    /// Commands forwarded (tests, diagnostics).
    public private(set) var forwarded = 0
    /// Connections dropped because another process made them.
    public private(set) var refusedPeers = 0

    static let greeting = #"{"QMP": {"version": {"qemu": {"major": 0, "minor": 0, "micro": 0}, "package": "seemless-relay"}, "capabilities": []}}"#

    public init(upstream: QMPClient) { self.upstream = upstream }

    /// A socket for one host process. Nothing is served until `authorize`
    /// names the process allowed to use it.
    public func openPort(socket: URL) throws -> PortID {
        let id = nextPort
        nextPort += 1
        let listener = try RelayListener(path: socket.path(percentEncoded: false), queue: queue) { [weak self] fd in
            let peer = RelayListener.peerPID(fd)
            Task { await self?.accepted(fd, peer: peer, port: id) }
        }
        ports[id] = Port(listener: listener)
        if ended { closePort(id) }
        return id
    }

    /// Lets process `pid` (the host the broker launched) use `port`; a
    /// connection from any other process is closed.
    public func authorize(_ id: PortID, pid: pid_t) {
        guard var port = ports[id] else { return }
        port.peer = pid
        let waiting = port.waiting
        port.waiting = []
        ports[id] = port
        for w in waiting { accepted(w.fd, peer: w.peer, port: id) }
    }

    /// An in-process connection: returns the client's end of a socket pair,
    /// for `QMPClient.adopt(fd:)`.
    public func openPair() throws -> Int32 {
        guard !ended else { throw QMPError.disconnected }
        var fds: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        for fd in fds {
            _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
            var on: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        }
        let id = nextPort
        nextPort += 1
        ports[id] = Port(listener: nil, peer: nil, inProcess: true)
        accepted(fds[0], peer: getpid(), port: id)
        return fds[1]
    }

    public func closePort(_ id: PortID) {
        guard let port = ports.removeValue(forKey: id) else { return }
        port.listener?.close()
        for w in port.waiting { Darwin.close(w.fd) }
        for c in port.connections.values { c.conn.shut(); c.task.cancel() }
    }

    public func stop() {
        ended = true
        for id in Array(ports.keys) { closePort(id) }
    }

    private func accepted(_ fd: Int32, peer: pid_t, port pid: PortID) {
        guard !ended, var port = ports[pid] else { Darwin.close(fd); return }
        if !port.inProcess {
            guard let allowed = port.peer else {
                port.waiting.append((fd, peer))
                ports[pid] = port
                return
            }
            guard peer == allowed else {
                refusedPeers += 1
                Darwin.close(fd)
                return
            }
        }
        let conn = RelayConnection(fd: fd)
        let cid = nextConnection
        nextConnection += 1
        conn.write(Data((Self.greeting + "\n").utf8))
        let lines = LineReader.lines(fd: fd, maxLineBytes: 256 * 1024)
        let up = upstream
        let task = Task { [weak self] in
            for await line in lines {
                guard let self else { return }
                guard let reply = await Self.answer(line, upstream: up, relay: self) else { continue }
                if !conn.write(Data((reply + "\n").utf8)) { break }
            }
            await self?.drop(port: pid, connection: cid)
        }
        ports[pid]?.connections[cid] = (conn, task)
    }

    private func drop(port pid: PortID, connection cid: Int) {
        ports[pid]?.connections.removeValue(forKey: cid)?.conn.shut()
        if ports[pid]?.inProcess == true { ports[pid] = nil }
    }

    private func count() { forwarded += 1 }

    private static func answer(_ line: String, upstream: QMPClient, relay: ZenQMPRelay) async -> String? {
        guard let message = try? JSONDecoder().decode(JSONValue.self, from: Data(line.utf8)), message.objectValue != nil else {
            return encode(["error": ["class": "GenericError", "desc": "JSON parse error"]], id: nil)
        }
        let id = message["id"]
        if message["execute"]?.stringValue == "qmp_capabilities" { return encode(["return": [:]], id: id) }
        switch ZenHostPolicy.checkQMP(message) {
        case .failure(let r):
            return encode(["error": ["class": .string(r.class), "desc": .string(r.desc)]], id: id)
        case .success(let args):
            await relay.count()
            do {
                _ = try await upstream.execute("input-send-event", arguments: args)
                return encode(["return": [:]], id: id)
            } catch QMPError.command(_, let cls, let desc) {
                return encode(["error": ["class": .string(cls), "desc": .string(desc)]], id: id)
            } catch {
                return encode(["error": ["class": "GenericError", "desc": .string("\(error)")]], id: id)
            }
        }
    }

    private static func encode(_ object: [String: JSONValue], id: JSONValue?) -> String {
        var o = object
        if let id { o["id"] = id }
        return String(decoding: (try? JSONEncoder().encode(JSONValue.object(o))) ?? Data("{}".utf8), as: UTF8.self)
    }
}

// MARK: - Atlas layout (tier 1)

/// The newest atlas layout, for hosts that connect late (docs/05 "Per-app
/// host processes", tier 1). Pure; the relay feeds it. Each `AtlasFrame`
/// is a full layout (WP5.4), so the newest one, less closed windows, is
/// all a late host needs.
public struct AtlasLayout: Sendable, Equatable {
    public private(set) var last: Seemless_V1_AtlasFrame?
    /// Caps the guest's input like the window model does.
    public static let maxEntries = ZenWindowModel.maxWindows

    public init() {}

    public mutating func apply(_ body: Seemless_V1_Envelope.OneOf_Body, windows: [UInt64: ZenWindowInfo]) {
        switch body {
        case .atlasFrame(var f):
            // Serials only move forward; an older present is stale.
            if let last, f.serial < last.serial { return }
            f.entries = Array(f.entries.filter { windows[$0.id] != nil }.prefix(Self.maxEntries))
            f.dropped = Array(f.dropped.prefix(Self.maxEntries))
            last = f
        case .windowRemoved(let r):
            last?.entries.removeAll { $0.id == r.id }
        case .windowSnapshot:
            last?.entries.removeAll { windows[$0.id] == nil }
        default:
            break
        }
    }

    /// The newest frame (nil before the first).
    public var replay: Seemless_V1_AtlasFrame? { last }
}

// MARK: - Guest state for late hosts

/// The latest `ForegroundChanged`, `FullscreenState` and `CursorShape`, for
/// hosts that connect late (WP7.1). The agent sends each only when it
/// changes, so a host started for a program that is already full screen
/// (every game: its host starts after its first window) would otherwise
/// never hear of it, and game mode never began with per-app hosts on.
/// Pure; the relay feeds it.
public struct RelayGuestState: Sendable, Equatable {
    public private(set) var foreground: Seemless_V1_ForegroundChanged?
    public private(set) var fullscreen: Seemless_V1_FullscreenState?
    public private(set) var cursor: Seemless_V1_CursorShape?

    public init() {}

    public mutating func apply(_ body: Seemless_V1_Envelope.OneOf_Body, windows: [UInt64: ZenWindowInfo]) {
        switch body {
        case .foregroundChanged(let f): foreground = f
        case .fullscreenState(let f): fullscreen = f.id == 0 ? nil : f
        case .cursorShape(let c): cursor = c
        case .windowRemoved(let r):
            if fullscreen?.id == r.id { fullscreen = nil }
            if foreground?.id == r.id { foreground = nil }
        case .windowSnapshot:
            // A new agent's snapshot: it sends its state again after it.
            foreground = nil
            fullscreen = nil
        default:
            break
        }
        // Only windows the relay knows (the guest is untrusted).
        if let id = fullscreen?.id, windows[id] == nil { fullscreen = nil }
        if let id = foreground?.id, id != 0, windows[id] == nil { foreground = nil }
    }

    /// What a late host gets after its snapshot, in order.
    public var replay: [Seemless_V1_Envelope.OneOf_Body] {
        var out: [Seemless_V1_Envelope.OneOf_Body] = []
        if let fullscreen { out.append(.fullscreenState(fullscreen)) }
        if let foreground { out.append(.foregroundChanged(foreground)) }
        if let cursor { out.append(.cursorShape(cursor)) }
        return out
    }
}
