import Foundation

/// The guest's writes to a game disk, kept aside (S7 §4b): 4 KiB blocks in a
/// sparse file the size of the volume, plus the list of written blocks.
/// Reads take written blocks from here, the rest from the base volume.
public final class GameDiskOverlay: @unchecked Sendable {
    public static let blockBytes = 4096
    public let data: URL
    public let map: URL
    public let size: UInt64
    private let fd: Int32
    private(set) var written = Set<UInt64>()
    private let lock = NSLock()
    public private(set) var writeCount = 0

    /// `resume`: keep the writes an earlier session left here (pending
    /// writes, S7 §4b) instead of starting empty.
    public init(directory: URL, size: UInt64, resume: Bool = false) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        data = directory.appending(path: "overlay")
        map = directory.appending(path: "overlay.map")
        self.size = size
        let keep = resume ? try Self.load(directory: directory, size: size) : []
        fd = open(data.path(percentEncoded: false), O_RDWR | O_CREAT | (resume ? 0 : O_TRUNC) | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        guard ftruncate(fd, off_t(size)) == 0 else { close(fd); throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        written = keep
        if !resume { try? FileManager.default.removeItem(at: map) }
    }

    deinit { close(fd) }

    public var isEmpty: Bool { lock.withLock { written.isEmpty } }
    public var writtenBlocks: Set<UInt64> { lock.withLock { written } }

    /// Reads the volume with the guest's writes on top.
    public func read(_ offset: UInt64, _ count: Int, base: (UInt64, Int) throws -> [UInt8]) throws -> [UInt8] {
        var out = try base(offset, count)
        let bb = UInt64(Self.blockBytes)
        let blocks = lock.withLock { written }
        guard !blocks.isEmpty else { return out }
        var b = offset / bb
        while b * bb < offset + UInt64(count) {
            if blocks.contains(b) {
                let start = max(offset, b * bb), end = min(offset + UInt64(count), (b + 1) * bb)
                let n = Int(end - start)
                let o = Int(start - offset)
                let r = out.withUnsafeMutableBytes { pread(fd, $0.baseAddress! + o, n, off_t(start)) }
                guard r == n else { throw POSIXError(.EIO) }
            }
            b += 1
        }
        return out
    }

    /// Writes `bytes` at `offset`; partly written blocks are filled from the
    /// current view first.
    public func write(_ offset: UInt64, _ bytes: [UInt8], base: (UInt64, Int) throws -> [UInt8]) throws {
        guard offset + UInt64(bytes.count) <= size else { throw POSIXError(.ENOSPC) }
        let bb = UInt64(Self.blockBytes)
        let first = offset / bb, last = (offset + UInt64(bytes.count) - 1) / bb
        let start = first * bb, end = min(size, (last + 1) * bb)
        var whole = try read(start, Int(end - start), base: base)
        whole.replaceSubrange(Int(offset - start)..<(Int(offset - start) + bytes.count), with: bytes)
        let r = whole.withUnsafeBytes { pwrite(fd, $0.baseAddress!, whole.count, off_t(start)) }
        guard r == whole.count else { throw POSIXError(.EIO) }
        lock.withLock {
            for b in first...last { written.insert(b) }
            writeCount += 1
        }
    }

    /// Makes the written blocks durable (overlay data, then the block list).
    public func flush() throws {
        guard fsync(fd) == 0 else { throw POSIXError(.EIO) }
        let blocks = lock.withLock { written.sorted() }
        var bytes = [UInt8](repeating: 0, count: blocks.count * 8)
        for (i, b) in blocks.enumerated() { put64(&bytes, 8 * i, b) }
        let tmp = map.appendingPathExtension("tmp")
        try Data(bytes).write(to: tmp)
        let h = open(tmp.path(percentEncoded: false), O_RDONLY)
        if h >= 0 { fsync(h); close(h) }
        guard rename(tmp.path(percentEncoded: false), map.path(percentEncoded: false)) == 0 else { throw POSIXError(.EIO) }
    }
}

extension GameDiskOverlay {
    /// The written blocks recorded by `flush()` in `directory`.
    public static func load(directory: URL, size: UInt64) throws -> Set<UInt64> {
        let url = directory.appending(path: "overlay.map")
        guard FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) else { return [] }
        let bytes = [UInt8](try Data(contentsOf: url))
        guard bytes.count % 8 == 0 else { throw POSIXError(.EINVAL) }
        let maxBlock = (size + UInt64(blockBytes) - 1) / UInt64(blockBytes)
        var out = Set<UInt64>()
        for i in stride(from: 0, to: bytes.count, by: 8) {
            let b = get64(bytes, i)
            guard b < maxBlock else { throw POSIXError(.EINVAL) }
            out.insert(b)
        }
        return out
    }
}

/// The volume as the guest left it, read without a server: overlay blocks
/// over the base volume.
public final class GameDiskView: @unchecked Sendable {
    let volume: ExFATVolume
    let fd: Int32
    let written: Set<UInt64>
    let files = FileCache()

    public init(volume: ExFATVolume, overlayData: URL, written: Set<UInt64>) throws {
        self.volume = volume; self.written = written
        fd = open(overlayData.path(percentEncoded: false), O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError(.ENOENT) }
    }
    deinit { close(fd); files.closeAll() }

    public func read(_ offset: UInt64, _ count: Int) throws -> [UInt8] {
        var out = try volume.read(offset, count) { [files, volume] i, at, out, o, n in
            let f = try files.fd(for: i, volume: volume)
            var done = 0
            try out.withUnsafeMutableBytes { p in
                while done < n {
                    let r = pread(f, p.baseAddress! + o + done, n - done, off_t(at) + off_t(done))
                    if r < 0 { throw POSIXError(.EIO) }
                    if r == 0 { break }
                    done += r
                }
            }
        }
        let bb = UInt64(GameDiskOverlay.blockBytes)
        var b = offset / bb
        while b * bb < offset + UInt64(count) {
            if written.contains(b) {
                let start = max(offset, b * bb), end = min(offset + UInt64(count), (b + 1) * bb)
                let n = Int(end - start), o = Int(start - offset)
                guard out.withUnsafeMutableBytes({ pread(fd, $0.baseAddress! + o, n, off_t(start)) }) == n else { throw POSIXError(.EIO) }
            }
            b += 1
        }
        return out
    }
}

/// Serves a game disk to QEMU over NBD (fixed newstyle, simple replies) on a
/// Unix socket. One client at a time; reads and writes as above.
public final class GameDiskServer: @unchecked Sendable {
    public let volume: ExFATVolume
    public let overlay: GameDiskOverlay
    public let socketPath: String
    private var listenFD: Int32 = -1
    private var thread: Thread?
    private let files = FileCache()
    private let stateLock = NSLock()
    private var stopped = false
    private var clientFD: Int32 = -1
    public private(set) var log: [String] = []

    public init(volume: ExFATVolume, overlay: GameDiskOverlay, socketPath: String) {
        self.volume = volume; self.overlay = overlay; self.socketPath = socketPath
    }

    /// Listens (socket 0600) and serves on a thread until `stop()`.
    public func start() throws {
        unlink(socketPath)
        listenFD = try UnixSocket.listen(path: socketPath, backlog: 1)
        chmod(socketPath, 0o600)
        let t = Thread { [self] in serveLoop() }
        t.name = "seemless-game-disk"
        thread = t
        t.start()
    }

    public func stop() {
        stateLock.withLock {
            stopped = true
            if clientFD >= 0 { shutdown(clientFD, SHUT_RDWR) }
            if listenFD >= 0 { shutdown(listenFD, SHUT_RDWR); close(listenFD); listenFD = -1 }
        }
        unlink(socketPath)
        files.closeAll()
    }

    func base(_ offset: UInt64, _ count: Int) throws -> [UInt8] {
        try volume.read(offset, count) { [files, volume] i, at, out, o, n in
            let fd = try files.fd(for: i, volume: volume)
            var done = 0
            try out.withUnsafeMutableBytes { p in
                while done < n {
                    let r = pread(fd, p.baseAddress! + o + done, n - done, off_t(at) + off_t(done))
                    if r < 0 { throw POSIXError(.EIO) }
                    if r == 0 { break }                         // file shrank: rest reads as zeros
                    done += r
                }
            }
        }
    }

    private func note(_ s: String) { stateLock.withLock { log.append(s) } }

    private func serveLoop() {
        while true {
            let lfd = stateLock.withLock { stopped ? -1 : listenFD }
            guard lfd >= 0 else { return }
            let c = accept(lfd, nil, nil)
            guard c >= 0 else { if stateLock.withLock({ stopped }) { return }; continue }
            stateLock.withLock { clientFD = c }
            var one: Int32 = 1
            setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            do { try session(c) } catch { note("client: \(error)") }
            try? overlay.flush()
            stateLock.withLock { clientFD = -1 }
            close(c)
        }
    }

    // MARK: NBD protocol (https://github.com/NetworkBlockDevice/nbd/blob/master/doc/proto.md)

    static let nbdMagic: UInt64 = 0x4e42444d41474943, optMagic: UInt64 = 0x49484156454F5054
    static let repMagic: UInt64 = 0x3e889045565a9, reqMagic: UInt32 = 0x25609513, simpleReply: UInt32 = 0x67446698
    static let flagHasFlags: UInt16 = 1, flagSendFlush: UInt16 = 4, flagSendFUA: UInt16 = 8
    static let maxRequest = 32 << 20

    private func session(_ c: Int32) throws {
        var hello = [UInt8](); be64(&hello, Self.nbdMagic); be64(&hello, Self.optMagic); be16(&hello, 1 | 2)  // FIXED_NEWSTYLE | NO_ZEROES
        try sendAll(c, hello)
        let clientFlags = try be32(recvAll(c, 4))
        let noZeroes = clientFlags & 2 != 0
        let tflags = Self.flagHasFlags | Self.flagSendFlush | Self.flagSendFUA
        // Options until GO or EXPORT_NAME.
        while true {
            let head = try recvAll(c, 16)
            guard be64(Array(head[0..<8])) == Self.optMagic else { throw POSIXError(.EPROTO) }
            let opt = be32(Array(head[8..<12])), len = Int(be32(Array(head[12..<16])))
            guard len <= 4096 else { throw POSIXError(.EPROTO) }
            let data = len > 0 ? try recvAll(c, len) : []
            switch opt {
            case 1:                                             // EXPORT_NAME
                var r = [UInt8](); be64(&r, volume.byteSize); be16(&r, tflags)
                if !noZeroes { r += [UInt8](repeating: 0, count: 124) }
                try sendAll(c, r)
                return try transmission(c)
            case 7, 6:                                          // GO, INFO
                var info = [UInt8](); be16(&info, 0); be64(&info, volume.byteSize); be16(&info, tflags)
                try reply(c, opt, 3, info)
                var bs = [UInt8](); be16(&bs, 3); be32(&bs, 512); be32(&bs, 4096); be32(&bs, UInt32(Self.maxRequest))
                try reply(c, opt, 3, bs)
                try reply(c, opt, 1, [])
                if opt == 7 { return try transmission(c) }
            case 2:                                             // ABORT
                try reply(c, opt, 1, []); return
            default:
                _ = data
                try reply(c, opt, 0x8000_0001, [])              // ERR_UNSUP
            }
        }
    }

    private func reply(_ c: Int32, _ opt: UInt32, _ type: UInt32, _ data: [UInt8]) throws {
        var r = [UInt8](); be64(&r, Self.repMagic); be32(&r, opt); be32(&r, type); be32(&r, UInt32(data.count))
        try sendAll(c, r + data)
    }

    private func transmission(_ c: Int32) throws {
        while true {
            let h = try recvAll(c, 28)
            guard be32(Array(h[0..<4])) == Self.reqMagic else { throw POSIXError(.EPROTO) }
            let flags = be16(Array(h[4..<6])), type = be16(Array(h[6..<8]))
            let handle = Array(h[8..<16])
            let offset = be64(Array(h[16..<24])), length = Int(be32(Array(h[24..<28])))
            func answer(_ err: UInt32, _ payload: [UInt8] = []) throws {
                var r = [UInt8](); be32(&r, Self.simpleReply); be32(&r, err); r += handle
                try sendAll(c, r + payload)
            }
            let inRange = length <= Self.maxRequest && offset <= volume.byteSize && UInt64(length) <= volume.byteSize - offset
            switch type {
            case 0:                                             // READ
                guard inRange else { try answer(22); continue }
                do { try answer(0, try overlay.read(offset, length, base: base)) } catch { note("read \(offset)+\(length): \(error)"); try answer(5) }
            case 1:                                             // WRITE
                guard length <= Self.maxRequest else { throw POSIXError(.EPROTO) }
                let bytes = try recvAll(c, length)
                guard inRange else { try answer(28); continue }  // ENOSPC
                do {
                    try overlay.write(offset, bytes, base: base)
                    if flags & 1 != 0 { try overlay.flush() }   // FUA
                    try answer(0)
                } catch { note("write \(offset)+\(length): \(error)"); try answer(5) }
            case 2: return                                      // DISC
            case 3:                                             // FLUSH
                do { try overlay.flush(); try answer(0) } catch { try answer(5) }
            default: try answer(95)                             // EOPNOTSUPP
            }
        }
    }
}

/// Open Mac files of a game disk (read-only, never following a symlink), at
/// most 64 at once.
final class FileCache: @unchecked Sendable {
    private var fds: [Int: Int32] = [:]
    private var order: [Int] = []
    private let lock = NSLock()

    func fd(for i: Int, volume: ExFATVolume) throws -> Int32 {
        try lock.withLock {
            if let fd = fds[i] { return fd }
            let fd = try Self.openBelow(volume.root, volume.nodes[i].path)
            fds[i] = fd; order.append(i)
            if order.count > 64 { let old = order.removeFirst(); if let o = fds.removeValue(forKey: old) { close(o) } }
            return fd
        }
    }

    func closeAll() { lock.withLock { for (_, fd) in fds { close(fd) }; fds = [:]; order = [] } }

    /// Opens `components` below `root` one level at a time with O_NOFOLLOW,
    /// so a symlink anywhere on the way is refused.
    static func openBelow(_ root: URL, _ components: [String], flags: Int32 = O_RDONLY) throws -> Int32 {
        var dir = open(root.path(percentEncoded: false), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard dir >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        for (k, name) in components.enumerated() {
            let last = k == components.count - 1
            let next = openat(dir, name, (last ? flags : O_RDONLY | O_DIRECTORY) | O_NOFOLLOW | O_CLOEXEC)
            let e = errno
            close(dir)
            guard next >= 0 else { throw POSIXError(.init(rawValue: e) ?? .EIO) }
            dir = next
        }
        return dir
    }
}

private func sendAll(_ fd: Int32, _ b: [UInt8]) throws {
    var sent = 0
    while sent < b.count {
        let n = b.withUnsafeBytes { send(fd, $0.baseAddress! + sent, b.count - sent, 0) }
        if n <= 0 { throw POSIXError(.EPIPE) }
        sent += n
    }
}

private func recvAll(_ fd: Int32, _ count: Int) throws -> [UInt8] {
    var b = [UInt8](repeating: 0, count: count)
    var got = 0
    while got < count {
        let n = b.withUnsafeMutableBytes { recv(fd, $0.baseAddress! + got, count - got, 0) }
        if n <= 0 { throw POSIXError(.ECONNRESET) }
        got += n
    }
    return b
}

private func be16(_ b: inout [UInt8], _ v: UInt16) { b += [UInt8(v >> 8), UInt8(v & 0xFF)] }
private func be32(_ b: inout [UInt8], _ v: UInt32) { for k in (0..<4).reversed() { b.append(UInt8((v >> (8 * UInt32(k))) & 0xFF)) } }
private func be64(_ b: inout [UInt8], _ v: UInt64) { for k in (0..<8).reversed() { b.append(UInt8((v >> (8 * UInt64(k))) & 0xFF)) } }
private func be16(_ b: [UInt8]) -> UInt16 { UInt16(b[0]) << 8 | UInt16(b[1]) }
private func be32(_ b: [UInt8]) -> UInt32 { b.prefix(4).reduce(0) { $0 << 8 | UInt32($1) } }
private func be64(_ b: [UInt8]) -> UInt64 { b.prefix(8).reduce(0) { $0 << 8 | UInt64($1) } }
