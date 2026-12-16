import Foundation

// Committing a game disk's guest writes to the Mac folder (S7 §4b).
//
// The volume Windows left is parsed as untrusted input: every length, chain
// and name is checked, and anything malformed means "not clean": nothing is
// applied. The result is compared with the tree the volume was built from
// and turned into file operations, which run with a journal so a crash of
// the Mac side mid-commit can be finished later.

/// One file or folder as the guest left it.
public struct GuestEntry: Sendable, Equatable {
    public var path: [String]
    public var isDirectory: Bool
    public var size: UInt64            // DataLength
    public var validSize: UInt64       // ValidDataLength (bytes after it read as zeros)
    public var firstCluster: UInt32
    public var clusters: [UInt32]
}

public enum GameDiskCommitError: Error, Equatable, CustomStringConvertible {
    case unclean(String)
    case unsafe(String)
    case noRoom(String)
    case io(String)
    public var description: String {
        switch self {
        case .unclean(let w): return "Windows didn't leave the game disk clean: \(w)"
        case .unsafe(let w): return "refused: \(w)"
        case .noRoom(let w): return "not enough room on the Mac: \(w)"
        case .io(let w): return w
        }
    }
}

/// Parses an exFAT volume made by `ExFATVolume` after the guest changed it.
public struct ExFATReader {
    public typealias Read = (UInt64, Int) throws -> [UInt8]
    let read: Read
    public let clusterCount: UInt32
    let fatOffset: UInt64, heapOffset: UInt64, rootCluster: UInt32
    public let dirty: Bool
    let cb = UInt64(ExFAT.clusterBytes)
    static let maxEntries = 1 << 22

    /// `expectedSize`: the volume's size; geometry must be ours.
    public init(read: @escaping Read, expectedSize: UInt64) throws {
        self.read = read
        let b = try read(0, 512)
        guard Array(b[3..<11]) == Array("EXFAT   ".utf8), b[510] == 0x55, b[511] == 0xAA else { throw GameDiskCommitError.unclean("boot sector is not exFAT") }
        guard b[108] == ExFAT.sectorShift, b[109] == ExFAT.clusterShift, b[110] == 1 else { throw GameDiskCommitError.unclean("unexpected geometry") }
        let length = get64(b, 72)
        guard length << UInt64(ExFAT.sectorShift) == expectedSize else { throw GameDiskCommitError.unclean("volume length changed") }
        fatOffset = UInt64(get32(b, 80)) << UInt64(ExFAT.sectorShift)
        heapOffset = UInt64(get32(b, 88)) << UInt64(ExFAT.sectorShift)
        clusterCount = get32(b, 92)
        rootCluster = get32(b, 96)
        dirty = get16(b, 106) & 0x2 != 0
        guard heapOffset + UInt64(clusterCount) * cb <= expectedSize, fatOffset + UInt64(clusterCount + 2) * 4 <= heapOffset else {
            throw GameDiskCommitError.unclean("regions out of bounds")
        }
    }

    func valid(_ c: UInt32) -> Bool { c >= 2 && c < clusterCount + 2 }

    func fat(_ c: UInt32) throws -> UInt32 { get32(try read(fatOffset + UInt64(c) * 4, 4), 0) }

    /// Clusters of a stream: contiguous (NoFatChain) or by the FAT, checked
    /// for bounds and cycles.
    func chain(first: UInt32, length: UInt64, noFatChain: Bool) throws -> [UInt32] {
        let n = (length + cb - 1) / cb
        if n == 0 { return [] }
        guard valid(first), n <= UInt64(clusterCount) else { throw GameDiskCommitError.unclean("cluster chain out of bounds") }
        if noFatChain {
            guard UInt64(first) + n <= UInt64(clusterCount) + 2 else { throw GameDiskCommitError.unclean("contiguous run out of bounds") }
            return (0..<UInt32(n)).map { first + $0 }
        }
        var out: [UInt32] = [], seen = Set<UInt32>(), c = first
        while true {
            guard valid(c), seen.insert(c).inserted else { throw GameDiskCommitError.unclean("bad or looping FAT chain") }
            out.append(c)
            if out.count == n { break }
            c = try fat(c)
        }
        return out
    }

    func readClusters(_ cs: [UInt32]) throws -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(cs.count * Int(cb))
        for c in cs { out += try read(heapOffset + UInt64(c - 2) * cb, Int(cb)) }
        return out
    }

    /// Every file and folder below the root.
    public func entries() throws -> [GuestEntry] {
        var out: [GuestEntry] = []
        var used = Set<UInt32>()
        var count = 0
        func claim(_ cs: [UInt32]) throws {
            for c in cs { guard used.insert(c).inserted else { throw GameDiskCommitError.unclean("a cluster belongs to two files") } }
        }
        func walk(_ dirClusters: [UInt32], _ path: [String], root: Bool) throws {
            guard path.count <= ExFAT.maxDepth else { throw GameDiskCommitError.unclean("folders nested too deep") }
            let d = try readClusters(dirClusters)
            var names = Set<String>()
            var i = 0
            while i + 32 <= d.count {
                let type = d[i]
                if type == 0x00 { break }                               // end of directory
                if type & 0x80 == 0 { i += 32; continue }               // unused / deleted
                switch type {
                case ExFAT.typeBitmap, ExFAT.typeUpcase, ExFAT.typeLabel, 0xA0:  // root-only metadata, volume GUID
                    guard root else { throw GameDiskCommitError.unclean("volume entry outside the root") }
                    i += 32
                case ExFAT.typeFile:
                    let secondary = Int(d[i + 1])
                    guard secondary >= 2, secondary <= 18, i + 32 * (secondary + 1) <= d.count else { throw GameDiskCommitError.unclean("bad entry set") }
                    let set = Array(d[i..<(i + 32 * (secondary + 1))])
                    guard ExFAT.setChecksum(set) == get16(set, 2) else { throw GameDiskCommitError.unclean("entry set checksum") }
                    guard set[32] == ExFAT.typeStream else { throw GameDiskCommitError.unclean("missing stream entry") }
                    let attrs = get16(set, 4)
                    let flags = set[33], nameLength = Int(set[35])
                    let validLength = get64(set, 40), first = get32(set, 52), length = get64(set, 56)
                    let nameEntries = (nameLength + 14) / 15
                    guard nameLength >= 1, nameEntries <= secondary - 1 else { throw GameDiskCommitError.unclean("bad name length") }
                    var units: [UInt16] = []
                    for k in 0..<nameEntries {
                        let o = 64 + 32 * k
                        guard set[o] == ExFAT.typeName else { throw GameDiskCommitError.unclean("missing name entry") }
                        for j in 0..<15 where units.count < nameLength { units.append(get16(set, o + 2 + 2 * j)) }
                    }
                    guard let name = String(utf16CodeUnits: units, count: units.count) as String?,
                          Array(name.utf16) == units else { throw GameDiskCommitError.unsafe("a name that isn't valid UTF-16") }
                    if let why = ExFAT.checkName(name) { throw GameDiskCommitError.unsafe("name \(name.debugDescription): \(why)") }
                    let key = String(decoding: units.map(ExFAT.upcase), as: UTF16.self).precomposedStringWithCanonicalMapping.lowercased()
                    guard names.insert(key).inserted else { throw GameDiskCommitError.unsafe("two names differ only in case: \(name)") }
                    count += 1
                    guard count <= Self.maxEntries else { throw GameDiskCommitError.unclean("too many entries") }
                    guard validLength <= length else { throw GameDiskCommitError.unclean("valid length past data length") }
                    let isDir = attrs & ExFAT.attrDirectory != 0
                    let cs = flags & 0x01 == 0 ? [] : try chain(first: first, length: length, noFatChain: flags & 0x02 != 0)
                    if flags & 0x01 == 0 { guard length == 0 else { throw GameDiskCommitError.unclean("data without allocation") } }
                    try claim(cs)
                    let p = path + [name]
                    out.append(GuestEntry(path: p, isDirectory: isDir, size: length, validSize: validLength, firstCluster: cs.first ?? 0, clusters: cs))
                    if isDir {
                        guard !cs.isEmpty else { throw GameDiskCommitError.unclean("folder without clusters") }
                        try walk(cs, p, root: false)
                    }
                    i += 32 * (secondary + 1)
                default:
                    if type & 0x40 != 0 { i += 32; continue }           // benign secondary outside a set
                    throw GameDiskCommitError.unclean(String(format: "unknown directory entry 0x%02X", type))
                }
            }
        }
        guard valid(rootCluster) else { throw GameDiskCommitError.unclean("root folder out of bounds") }
        var rootChain: [UInt32] = [], c = rootCluster, seen = Set<UInt32>()
        while true {
            guard valid(c), seen.insert(c).inserted, rootChain.count < 4096 else { throw GameDiskCommitError.unclean("bad root chain") }
            rootChain.append(c)
            let next = try fat(c)
            if next >= 0xFFFF_FFF8 { break }
            c = next
        }
        try claim(rootChain)
        try walk(rootChain, [], root: true)
        return out
    }

    /// File content as the guest sees it (zeros after ValidDataLength).
    public func content(_ e: GuestEntry, into fd: Int32) throws {
        var left = e.size, pos: UInt64 = 0
        for c in e.clusters where left > 0 {
            let n = Int(min(cb, left))
            var chunk = try read(heapOffset + UInt64(c - 2) * cb, n)
            if pos + UInt64(n) > e.validSize {
                let from = Int(max(0, Int64(e.validSize) - Int64(pos)))
                for k in from..<n { chunk[k] = 0 }
            }
            let w = chunk.withUnsafeBytes { pwrite(fd, $0.baseAddress!, n, off_t(pos)) }
            guard w == n else { throw GameDiskCommitError.io("writing a file on the Mac failed") }
            pos += UInt64(n); left -= UInt64(n)
        }
    }

    public func byteOffset(ofCluster c: UInt32) -> UInt64 { heapOffset + UInt64(c - 2) * cb }
}

/// The changes to make in the Mac folder, and doing them.
public struct GameDiskCommit: Sendable {
    public enum Op: Codable, Sendable, Equatable {
        case mkdir([String])
        /// Write the guest's file to a temporary name in its target folder.
        case writeTemp(path: [String], temp: String, entryIndex: Int)
        /// Move an unchanged original to a temporary name in its new folder.
        case moveToTemp(from: [String], toDir: [String], temp: String)
        case delete([String])
        case finish(temp: [String], path: [String])
        /// In-place changes of a file that kept its clusters and size.
        case patch(path: [String], ranges: [[UInt64]], entryIndex: Int)
        case rmdir([String])
    }

    public var ops: [Op]
    public var entries: [GuestEntry]
    public var summary: (created: Int, changed: Int, renamed: Int, deleted: Int) = (0, 0, 0, 0)

    /// Compares the guest's tree with the one the volume was built from.
    /// `written`: overlay block numbers (4 KiB) the guest wrote.
    /// Folders Windows makes at a volume's root for itself; never committed.
    public static let windowsOwned: Set<String> = ["SYSTEM VOLUME INFORMATION", "$RECYCLE.BIN"]

    public static func plan(original: ExFATVolume, guest allGuest: [GuestEntry], written: Set<UInt64>, reader: ExFATReader) -> GameDiskCommit {
        // Windows' own root folders stay in the guest; entry indexes keep
        // pointing into the full list.
        let guestIndexed = allGuest.enumerated().filter { !windowsOwned.contains($0.element.path[0].uppercased()) }
        let guest = guestIndexed.map(\.element)
        let tag = String(UInt32.random(in: 0...UInt32.max), radix: 16)
        var ops: [Op] = []
        var created = 0, changed = 0, renamed = 0, deleted = 0
        let origFiles = original.nodes.filter { !$0.isDirectory && !$0.path.isEmpty }
        let origDirs = Set(original.nodes.filter { $0.isDirectory && !$0.path.isEmpty }.map(\.path))
        let byCluster = Dictionary(origFiles.filter { $0.clusters > 0 }.map { ($0.firstCluster, $0) }, uniquingKeysWith: { a, _ in a })
        let origByPath = Dictionary(origFiles.map { ($0.path, $0) }, uniquingKeysWith: { a, _ in a })
        let guestDirs = Set(guest.filter(\.isDirectory).map(\.path))
        var kept = Set<[String]>()                 // original files that live on (same or new path)
        var writes: [Op] = [], moves: [Op] = [], finishes: [Op] = [], patches: [Op] = []

        // Folders first: parents before children.
        for d in guestDirs.sorted(by: { $0.count < $1.count }) where !origDirs.contains(d) { ops.append(.mkdir(d)) }

        func clusterBlocks(_ cs: [UInt32]) -> [[UInt64]] {
            // Byte ranges (within the file) whose overlay blocks were written.
            var ranges: [[UInt64]] = []
            let bb = UInt64(GameDiskOverlay.blockBytes), cb = UInt64(ExFAT.clusterBytes)
            for (k, c) in cs.enumerated() {
                let start = reader.byteOffset(ofCluster: c)
                for b in (start / bb)..<((start + cb) / bb) where written.contains(b) {
                    let fileOff = UInt64(k) * cb + (b * bb - start)
                    if let last = ranges.last, last[0] + last[1] == fileOff { ranges[ranges.count - 1][1] += bb } else { ranges.append([fileOff, bb]) }
                }
            }
            return ranges
        }
        var n = 0
        for (index, e) in guestIndexed where !e.isDirectory {
            n += 1
            let temp = ".seemless-commit-\(tag)-\(n)"
            if let o = e.firstCluster != 0 ? byCluster[e.firstCluster] : origByPath[e.path], !kept.contains(o.path),
               (e.firstCluster != 0 || o.clusters == 0) {
                kept.insert(o.path)
                let sameData = e.size == o.size && e.validSize == e.size && e.clusters.count == Int(o.clusters)
                    && e.clusters.first == (o.clusters > 0 ? o.firstCluster : nil)
                    && zip(e.clusters, e.clusters.dropFirst()).allSatisfy { $1 == $0 + 1 }
                let ranges = sameData ? clusterBlocks(e.clusters).map { [$0[0], min($0[1], e.size - $0[0])] }.filter { $0[1] > 0 } : []
                if e.path != o.path {
                    renamed += 1
                    if sameData {
                        moves.append(.moveToTemp(from: o.path, toDir: Array(e.path.dropLast()), temp: temp))
                        finishes.append(.finish(temp: Array(e.path.dropLast()) + [temp], path: e.path))
                        if !ranges.isEmpty { patches.append(.patch(path: e.path, ranges: ranges, entryIndex: index)); changed += 1 }
                    } else {
                        writes.append(.writeTemp(path: e.path, temp: temp, entryIndex: index))
                        finishes.append(.finish(temp: Array(e.path.dropLast()) + [temp], path: e.path))
                        ops.append(.delete(o.path)); changed += 1
                    }
                } else if sameData {
                    if !ranges.isEmpty { patches.append(.patch(path: e.path, ranges: ranges, entryIndex: index)); changed += 1 }
                } else {
                    writes.append(.writeTemp(path: e.path, temp: temp, entryIndex: index))
                    finishes.append(.finish(temp: Array(e.path.dropLast()) + [temp], path: e.path)); changed += 1
                }
            } else {
                writes.append(.writeTemp(path: e.path, temp: temp, entryIndex: index))
                finishes.append(.finish(temp: Array(e.path.dropLast()) + [temp], path: e.path))
                if origByPath[e.path] != nil { changed += 1 } else { created += 1 }
            }
        }
        var deletes: [Op] = []
        let guestFilePaths = Set(guest.filter { !$0.isDirectory }.map(\.path))
        for o in origFiles where !kept.contains(o.path) {
            deletes.append(.delete(o.path))
            if !guestFilePaths.contains(o.path) { deleted += 1 }
        }
        let renamedDeletes = ops.filter { if case .delete = $0 { return true }; return false }
        ops.removeAll { if case .delete = $0 { return true }; return false }
        let rmdirs = origDirs.subtracting(guestDirs).sorted { $0.count > $1.count }.map { Op.rmdir($0) }
        // Order (S7 §4b): folders, every temp write (they read the volume,
        // whose unchanged parts are the original Mac files), then moves,
        // deletes, finishing renames, in-place patches, folder removal.
        ops += writes + moves + renamedDeletes + deletes + finishes + patches + rmdirs
        var c = GameDiskCommit(ops: ops, entries: allGuest)
        c.summary = (created, changed, renamed, deleted)
        return c
    }

    // MARK: Applying

    struct Journal: Codable { var ops: [Op]; var done: Int; var barrier: Int }

    /// Applies the plan under `root` with a journal at `journal`.
    public func apply(root: URL, reader: ExFATReader, journal: URL) throws {
        let barrier = ops.firstIndex { if case .moveToTemp = $0 { return true }; if case .delete = $0 { return true }; if case .finish = $0 { return true }; if case .patch = $0 { return true }; if case .rmdir = $0 { return true }; return false } ?? ops.count
        try room(root)
        var j = Journal(ops: ops, done: 0, barrier: barrier)
        try save(j, journal)
        for (k, op) in ops.enumerated() {
            try Self.run(op, root: root, reader: reader, entries: entries)
            j.done = k + 1
            if k + 1 == barrier || k + 1 == ops.count || k % 64 == 63 { try save(j, journal) }
        }
        try? FileManager.default.removeItem(at: journal)
    }

    private func room(_ root: URL) throws {
        var need: UInt64 = 0
        for op in ops { if case .writeTemp(_, _, let i) = op { need += entries[i].size } }
        var st = statfs()
        guard statfs(root.path(percentEncoded: false), &st) == 0 else { throw GameDiskCommitError.io("can't check free space") }
        let free = UInt64(st.f_bavail) * UInt64(st.f_bsize)
        guard need + (256 << 20) <= free else { throw GameDiskCommitError.noRoom("\(need >> 20) MiB needed, \(free >> 20) MiB free") }
    }

    private func save(_ j: Journal, _ url: URL) throws {
        let tmp = url.appendingPathExtension("tmp")
        try JSONEncoder().encode(j).write(to: tmp)
        let fd = open(tmp.path(percentEncoded: false), O_RDONLY); if fd >= 0 { fsync(fd); close(fd) }
        guard rename(tmp.path(percentEncoded: false), url.path(percentEncoded: false)) == 0 else { throw GameDiskCommitError.io("journal") }
    }

    /// Opens a folder below root, refusing symlinks on the way.
    static func dir(_ root: URL, _ path: [String]) throws -> Int32 {
        do { return try FileCache.openBelow(root, path, flags: O_RDONLY | O_DIRECTORY) } catch {
            throw GameDiskCommitError.unsafe("can't open folder \(path.joined(separator: "/")) without following a link: \(error)")
        }
    }

    static func run(_ op: Op, root: URL, reader: ExFATReader, entries: [GuestEntry]) throws {
        func errnoText() -> String { String(cString: strerror(errno)) }
        switch op {
        case .mkdir(let p):
            let d = try dir(root, Array(p.dropLast())); defer { close(d) }
            if mkdirat(d, p.last!, 0o755) != 0 && errno != EEXIST { throw GameDiskCommitError.io("mkdir \(p.joined(separator: "/")): \(errnoText())") }
            var st = stat()
            guard fstatat(d, p.last!, &st, AT_SYMLINK_NOFOLLOW) == 0, st.st_mode & S_IFMT == S_IFDIR else {
                throw GameDiskCommitError.unsafe("\(p.joined(separator: "/")) exists and is not a folder")
            }
        case .writeTemp(let p, let temp, let i):
            let d = try dir(root, Array(p.dropLast())); defer { close(d) }
            let fd = openat(d, temp, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW | O_CLOEXEC, 0o644)
            guard fd >= 0 else { throw GameDiskCommitError.io("create \(temp): \(errnoText())") }
            defer { close(fd) }
            try reader.content(entries[i], into: fd)
            guard ftruncate(fd, off_t(entries[i].size)) == 0, fsync(fd) == 0 else { throw GameDiskCommitError.io("sync \(temp)") }
        case .moveToTemp(let from, let toDir, let temp):
            let s = try dir(root, Array(from.dropLast())); defer { close(s) }
            let t = try dir(root, toDir); defer { close(t) }
            if renameat(s, from.last!, t, temp) != 0 {
                var st = stat()
                guard errno == ENOENT, fstatat(t, temp, &st, AT_SYMLINK_NOFOLLOW) == 0 else { throw GameDiskCommitError.io("move \(from.joined(separator: "/")): \(errnoText())") }
            }
        case .delete(let p):
            let d = try dir(root, Array(p.dropLast())); defer { close(d) }
            var st = stat()
            if fstatat(d, p.last!, &st, AT_SYMLINK_NOFOLLOW) == 0 {
                guard st.st_mode & S_IFMT == S_IFREG else { throw GameDiskCommitError.unsafe("\(p.joined(separator: "/")) is not a regular file") }
                guard unlinkat(d, p.last!, 0) == 0 else { throw GameDiskCommitError.io("delete \(p.joined(separator: "/")): \(errnoText())") }
            }
        case .finish(let temp, let p):
            let d = try dir(root, Array(p.dropLast())); defer { close(d) }
            var st = stat()
            if fstatat(d, p.last!, &st, AT_SYMLINK_NOFOLLOW) == 0, st.st_mode & S_IFMT != S_IFREG {
                throw GameDiskCommitError.unsafe("\(p.joined(separator: "/")) exists and is not a regular file")
            }
            if renameat(d, temp.last!, d, p.last!) != 0 {
                guard errno == ENOENT, fstatat(d, p.last!, &st, AT_SYMLINK_NOFOLLOW) == 0 else { throw GameDiskCommitError.io("rename to \(p.joined(separator: "/")): \(errnoText())") }
            }
            fsync(d)
        case .patch(let p, let ranges, let i):
            let fd: Int32
            do { fd = try FileCache.openBelow(root, p, flags: O_WRONLY) } catch { throw GameDiskCommitError.unsafe("can't open \(p.joined(separator: "/")): \(error)") }
            defer { close(fd) }
            let e = entries[i]
            let cb = UInt64(ExFAT.clusterBytes)
            for r in ranges {
                let off = r[0], len = r[1]
                var pos = off
                while pos < off + len {
                    let c = e.clusters[Int(pos / cb)]
                    let within = pos % cb
                    let n = Int(min(off + len - pos, cb - within))
                    let bytes = try reader.read(reader.byteOffset(ofCluster: c) + within, n)
                    guard bytes.withUnsafeBytes({ pwrite(fd, $0.baseAddress!, n, off_t(pos)) }) == n else { throw GameDiskCommitError.io("patch \(p.joined(separator: "/"))") }
                    pos += UInt64(n)
                }
            }
            guard fsync(fd) == 0 else { throw GameDiskCommitError.io("sync \(p.joined(separator: "/"))") }
        case .rmdir(let p):
            let d = try dir(root, Array(p.dropLast())); defer { close(d) }
            // A folder that still holds Mac files the disk never showed
            // (links, names Windows can't take) stays.
            _ = unlinkat(d, p.last!, AT_REMOVEDIR)
        }
    }
}
