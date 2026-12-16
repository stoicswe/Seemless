import Foundation

// A read view of a Mac folder as an exFAT volume (S7 "game disk", WP6.9e).
//
// Written from Microsoft's public "exFAT file system specification" (2019);
// our own code. The patent position of an independent implementation has
// not been checked (THIRD_PARTY.md, owner decision 2026-12-15).
//
// The folder is walked once. Metadata (boot regions, FAT, allocation
// bitmap, up-case table, directories) is made in memory; file data is read
// from the Mac files when the guest asks for it. Every file and directory
// gets one contiguous cluster run, allocated in order from cluster 2, so the
// FAT and the bitmap are computed from the runs rather than stored.

public enum ExFAT {
    public static let sectorShift: UInt8 = 9                      // 512-byte sectors
    public static let sectorBytes = 1 << Int(sectorShift)
    public static let clusterShift: UInt8 = 6                     // 64 sectors = 32 KiB
    public static let clusterBytes = sectorBytes << Int(clusterShift)
    static let fatOffsetSectors: UInt32 = 2048                    // 1 MiB
    static let entryBytes = 32
    static let maxNameUnits = 255
    static let maxDepth = 64

    // Directory entry types.
    static let typeBitmap: UInt8 = 0x81, typeUpcase: UInt8 = 0x82, typeLabel: UInt8 = 0x83
    static let typeFile: UInt8 = 0x85, typeStream: UInt8 = 0xC0, typeName: UInt8 = 0xC1
    static let attrDirectory: UInt16 = 0x10, attrArchive: UInt16 = 0x20, attrReadOnly: UInt16 = 0x01

    /// Characters exFAT refuses in names (spec 7.7.3), besides U+0000–U+001F.
    static let forbidden: Set<UInt16> = Set("\"*/:<>?\\|".utf16)

    /// Why `name` (a Mac file name) can't be an exFAT name, or nil.
    public static func checkName(_ name: String) -> String? {
        let u = Array(name.utf16)
        if u.isEmpty { return "empty name" }
        if u.count > maxNameUnits { return "longer than 255 UTF-16 units" }
        if name == "." || name == ".." { return "reserved name" }
        if u.contains(where: { $0 < 0x20 || forbidden.contains($0) }) { return "contains a character Windows can't use" }
        if name.hasSuffix(".") || name.hasSuffix(" ") { return "ends with a dot or space" }
        return nil
    }

    // MARK: Checksums (spec 3.4, 6.3.3, 7.4.3, 7.6.4)

    static func bootChecksum(_ sectors: [UInt8]) -> UInt32 {
        var c: UInt32 = 0
        for (i, b) in sectors.enumerated() where !(i == 106 || i == 107 || i == 112) {
            c = (c & 1 != 0 ? 0x8000_0000 : 0) &+ (c >> 1) &+ UInt32(b)
        }
        return c
    }

    static func tableChecksum(_ bytes: [UInt8]) -> UInt32 {
        var c: UInt32 = 0
        for b in bytes { c = (c & 1 != 0 ? 0x8000_0000 : 0) &+ (c >> 1) &+ UInt32(b) }
        return c
    }

    static func setChecksum(_ entries: [UInt8]) -> UInt16 {
        var c: UInt16 = 0
        for (i, b) in entries.enumerated() where !(i == 2 || i == 3) {
            c = (c & 1 != 0 ? 0x8000 : 0) &+ (c >> 1) &+ UInt16(b)
        }
        return c
    }

    static func nameHash(_ name: [UInt16]) -> UInt16 {
        var h: UInt16 = 0
        for u in name.map(upcase) {
            for b in [UInt8(u & 0xFF), UInt8(u >> 8)] { h = (h & 1 != 0 ? 0x8000 : 0) &+ (h >> 1) &+ UInt16(b) }
        }
        return h
    }

    /// The volume's up-case mapping: ASCII a–z, Latin-1 à–þ (not ÷), the rest
    /// unchanged. Windows uses the table on the volume, so the mapping only
    /// has to be consistent with the name hashes we write.
    static func upcase(_ u: UInt16) -> UInt16 {
        switch u {
        case 0x61...0x7A: return u - 0x20
        case 0xE0...0xFE where u != 0xF7: return u - 0x20
        case 0xFF: return 0x178
        default: return u
        }
    }

    /// The up-case table in its compressed form (0xFFFF + identity-run length).
    static let upcaseTable: [UInt8] = {
        var units: [UInt16] = []
        var c = 0
        while c < 0x10000 {
            let u = UInt16(c)
            if upcase(u) != u || c < 0x80 {
                units.append(upcase(u)); c += 1; continue
            }
            var run = 0
            while c + run < 0x10000, upcase(UInt16(c + run)) == UInt16(c + run), run < 0xFFFF { run += 1 }
            if run > 2 { units += [0xFFFF, UInt16(run)] } else { for k in 0..<run { units.append(UInt16(c + k)) } }
            c += run
        }
        return units.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] }
    }()

    /// exFAT timestamp (spec 7.4.8): local fields, here in UTC.
    static func timestamp(_ d: Date) -> (UInt32, UInt8) {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        let c = cal.dateComponents([.year, .month, .day, .hour, .minute, .second, .nanosecond], from: d)
        let year = max(1980, min(2107, c.year ?? 1980))
        let sec = c.second ?? 0
        let ts = UInt32(sec / 2) | UInt32(c.minute ?? 0) << 5 | UInt32(c.hour ?? 0) << 11
            | UInt32(c.day ?? 1) << 16 | UInt32(c.month ?? 1) << 21 | UInt32(year - 1980) << 25
        let tenMs = UInt8((sec % 2) * 100 + (c.nanosecond ?? 0) / 10_000_000)
        return (ts, tenMs)
    }
}

/// A walked game folder laid out as exFAT.
public final class ExFATVolume: @unchecked Sendable {
    public struct Node: Sendable {
        public var name: String
        public var isDirectory: Bool
        /// Path below the root, Mac components.
        public var path: [String]
        public var size: UInt64
        public var modified: Date
        public var firstCluster: UInt32
        public var clusters: UInt32
        public var children: [Int] = []
    }

    public struct Skipped: Sendable, Equatable { public var path: String; public var reason: String }

    public enum BuildError: Error, Equatable, CustomStringConvertible {
        case notAFolder(String), tooLarge(String), tooDeep(String), unreadable(String)
        public var description: String {
            switch self {
            case .notAFolder(let p): return "\(p) is not a folder"
            case .tooLarge(let w): return "the folder is too large for an exFAT game disk (\(w))"
            case .tooDeep(let p): return "folders nested deeper than 64 levels: \(p)"
            case .unreadable(let p): return "can't read \(p)"
            }
        }
    }

    public let root: URL
    public private(set) var nodes: [Node] = []
    public private(set) var skipped: [Skipped] = []
    public let label: String

    // Geometry, in sectors unless named otherwise.
    public private(set) var fatLength: UInt32 = 0
    public private(set) var clusterHeapOffset: UInt32 = 0
    public private(set) var clusterCount: UInt32 = 0
    public private(set) var usedClusters: UInt32 = 0
    public private(set) var volumeLength: UInt64 = 0
    public var byteSize: UInt64 { volumeLength << UInt64(ExFAT.sectorShift) }

    // Cluster runs: metadata blobs and files, sorted by first cluster.
    enum Content { case bytes([UInt8]), file(Int) }
    struct Run { var first: UInt32; var count: UInt32; var content: Content }
    private(set) var runs: [Run] = []
    private var bootRegion: [UInt8] = []
    let serial: UInt32

    /// Walks `root` (never following symlinks: they are skipped and listed
    /// in `skipped`, as are names Windows can't take and special files).
    /// `freeBytes`: room for the guest's writes.
    public init(root: URL, label: String = "GAME", freeBytes: UInt64, serial: UInt32 = UInt32.random(in: 1...UInt32.max)) throws {
        self.root = root
        self.label = String(label.prefix(11))
        self.serial = serial
        let rootPath = root.path(percentEncoded: false)
        var st = stat()
        guard lstat(rootPath, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else { throw BuildError.notAFolder(rootPath) }
        nodes.append(Node(name: "", isDirectory: true, path: [], size: 0, modified: Self.mtime(st), firstCluster: 0, clusters: 0))
        try walk(0, depth: 0)
        try layout(freeBytes: freeBytes)
    }

    static func mtime(_ st: stat) -> Date {
        Date(timeIntervalSince1970: TimeInterval(st.st_mtimespec.tv_sec) + TimeInterval(st.st_mtimespec.tv_nsec) / 1e9)
    }

    private func walk(_ index: Int, depth: Int) throws {
        let dirPath = nodes[index].path
        let url = dirPath.reduce(root) { $0.appending(path: $1) }
        guard depth < ExFAT.maxDepth else { throw BuildError.tooDeep(dirPath.joined(separator: "/")) }
        let names: [String]
        do { names = try FileManager.default.contentsOfDirectory(atPath: url.path(percentEncoded: false)).sorted() } catch {
            throw BuildError.unreadable(url.path(percentEncoded: false))
        }
        var seen = Set<String>()
        for name in names {
            let rel = (dirPath + [name]).joined(separator: "/")
            if let why = ExFAT.checkName(name) { skipped.append(Skipped(path: rel, reason: why)); continue }
            let key = String(decoding: Array(name.utf16).map(ExFAT.upcase), as: UTF16.self)
            guard seen.insert(key).inserted else { skipped.append(Skipped(path: rel, reason: "differs only in case from another name")); continue }
            var st = stat()
            guard lstat(url.appending(path: name).path(percentEncoded: false), &st) == 0 else {
                skipped.append(Skipped(path: rel, reason: "can't be read")); continue
            }
            switch st.st_mode & S_IFMT {
            case S_IFDIR:
                nodes.append(Node(name: name, isDirectory: true, path: dirPath + [name], size: 0, modified: Self.mtime(st), firstCluster: 0, clusters: 0))
                let child = nodes.count - 1
                nodes[index].children.append(child)
                try walk(child, depth: depth + 1)
            case S_IFREG:
                nodes.append(Node(name: name, isDirectory: false, path: dirPath + [name], size: UInt64(st.st_size), modified: Self.mtime(st), firstCluster: 0, clusters: 0))
                nodes[index].children.append(nodes.count - 1)
            case S_IFLNK: skipped.append(Skipped(path: rel, reason: "symbolic link (never followed)"))
            default: skipped.append(Skipped(path: rel, reason: "not a regular file or folder"))
            }
        }
    }

    static func clustersFor(_ bytes: UInt64) -> UInt64 { (bytes + UInt64(ExFAT.clusterBytes) - 1) / UInt64(ExFAT.clusterBytes) }

    /// Entries a directory needs: one set per child (+ 3 in the root).
    private func directoryBytes(_ i: Int) -> UInt64 {
        var entries = i == 0 ? 3 : 0
        for c in nodes[i].children { entries += 2 + (nodes[c].name.utf16.count + 14) / 15 }
        // At least one cluster; one spare entry slot so the end is marked.
        return UInt64(max(ExFAT.clusterBytes, (entries + 1) * ExFAT.entryBytes))
    }

    private func layout(freeBytes: UInt64) throws {
        // Data clusters first, to size the bitmap.
        var data: UInt64 = 0
        for i in nodes.indices {
            data += Self.clustersFor(nodes[i].isDirectory ? directoryBytes(i) : nodes[i].size)
        }
        let upcaseClusters = Self.clustersFor(UInt64(ExFAT.upcaseTable.count))
        let free = Self.clustersFor(freeBytes)
        var total = data + upcaseClusters + free + 1
        let bitmapClusters = Self.clustersFor((total + 7) / 8)
        total += bitmapClusters
        guard total < 0xFFFF_FFF5 - 2 else { throw BuildError.tooLarge("more than 2^32 clusters") }
        clusterCount = UInt32(total)
        fatLength = UInt32((UInt64(clusterCount + 2) * 4 + UInt64(ExFAT.sectorBytes) - 1) / UInt64(ExFAT.sectorBytes))
        let spc = UInt32(1) << UInt32(ExFAT.clusterShift)
        clusterHeapOffset = (ExFAT.fatOffsetSectors + fatLength + spc - 1) / spc * spc
        volumeLength = UInt64(clusterHeapOffset) + UInt64(clusterCount) * UInt64(spc)

        // Allocate: bitmap, up-case table, directories (breadth-first), files.
        var next: UInt32 = 2
        func take(_ n: UInt64) -> UInt32 { let f = next; next += UInt32(n); return f }
        let bitmapFirst = take(bitmapClusters)
        let upcaseFirst = take(upcaseClusters)
        for i in nodes.indices where nodes[i].isDirectory {
            let n = Self.clustersFor(directoryBytes(i))
            nodes[i].firstCluster = take(n); nodes[i].clusters = UInt32(n)
        }
        for i in nodes.indices where !nodes[i].isDirectory && nodes[i].size > 0 {
            let n = Self.clustersFor(nodes[i].size)
            nodes[i].firstCluster = take(n); nodes[i].clusters = UInt32(n)
        }
        usedClusters = next - 2

        var bitmap = [UInt8](repeating: 0, count: Int(bitmapClusters) * ExFAT.clusterBytes)
        for c in 0..<Int(usedClusters) { bitmap[c >> 3] |= 1 << UInt8(c & 7) }
        runs.append(Run(first: bitmapFirst, count: UInt32(bitmapClusters), content: .bytes(bitmap)))
        runs.append(Run(first: upcaseFirst, count: UInt32(upcaseClusters), content: .bytes(ExFAT.upcaseTable)))
        for i in nodes.indices where nodes[i].isDirectory {
            var dir: [UInt8] = []
            if i == 0 {
                dir += labelEntry()
                dir += metaEntry(ExFAT.typeBitmap, first: bitmapFirst, length: UInt64((clusterCount + 7) / 8), checksum: nil)
                dir += metaEntry(ExFAT.typeUpcase, first: upcaseFirst, length: UInt64(ExFAT.upcaseTable.count),
                                 checksum: ExFAT.tableChecksum(ExFAT.upcaseTable))
            }
            for c in nodes[i].children { dir += entrySet(nodes[c]) }
            runs.append(Run(first: nodes[i].firstCluster, count: nodes[i].clusters, content: .bytes(dir)))
        }
        for i in nodes.indices where !nodes[i].isDirectory && nodes[i].size > 0 {
            runs.append(Run(first: nodes[i].firstCluster, count: nodes[i].clusters, content: .file(i)))
        }
        runs.sort { $0.first < $1.first }
        bootRegion = makeBootRegion()
    }

    private func labelEntry() -> [UInt8] {
        var e = [UInt8](repeating: 0, count: 32)
        let units = Array(label.utf16.prefix(11))
        e[0] = ExFAT.typeLabel; e[1] = UInt8(units.count)
        for (k, u) in units.enumerated() { put16(&e, 2 + 2 * k, u) }
        return e
    }

    private func metaEntry(_ type: UInt8, first: UInt32, length: UInt64, checksum: UInt32?) -> [UInt8] {
        var e = [UInt8](repeating: 0, count: 32)
        e[0] = type
        if let checksum { put32(&e, 4, checksum) }
        put32(&e, 20, first); put64(&e, 24, length)
        return e
    }

    func entrySet(_ n: Node) -> [UInt8] {
        let name = Array(n.name.utf16)
        let nameEntries = (name.count + 14) / 15
        var set = [UInt8](repeating: 0, count: 32 * (2 + nameEntries))
        set[0] = ExFAT.typeFile; set[1] = UInt8(1 + nameEntries)
        put16(&set, 4, n.isDirectory ? ExFAT.attrDirectory : ExFAT.attrArchive)
        let (ts, ten) = ExFAT.timestamp(n.modified)
        put32(&set, 8, ts); put32(&set, 12, ts); put32(&set, 16, ts)
        set[20] = ten; set[21] = ten
        set[22] = 0x80; set[23] = 0x80; set[24] = 0x80                 // UTC offset 0, valid
        let s = 32
        set[s] = ExFAT.typeStream
        set[s + 1] = 0x01 | (n.clusters > 0 ? 0x02 : 0)                 // AllocationPossible, NoFatChain
        set[s + 3] = UInt8(name.count)
        put16(&set, s + 4, ExFAT.nameHash(name))
        let length = n.isDirectory ? UInt64(n.clusters) * UInt64(ExFAT.clusterBytes) : n.size
        put64(&set, s + 8, length)
        put32(&set, s + 20, n.clusters > 0 ? n.firstCluster : 0)
        put64(&set, s + 24, length)
        for k in 0..<nameEntries {
            let o = 64 + 32 * k
            set[o] = ExFAT.typeName
            for j in 0..<15 where 15 * k + j < name.count { put16(&set, o + 2 + 2 * j, name[15 * k + j]) }
        }
        put16(&set, 2, ExFAT.setChecksum(set))
        return set
    }

    private func makeBootRegion() -> [UInt8] {
        let sb = ExFAT.sectorBytes
        var r = [UInt8](repeating: 0, count: 12 * sb)
        r[0] = 0xEB; r[1] = 0x76; r[2] = 0x90
        for (k, b) in "EXFAT   ".utf8.enumerated() { r[3 + k] = b }
        put64(&r, 72, volumeLength)
        put32(&r, 80, ExFAT.fatOffsetSectors)
        put32(&r, 84, fatLength)
        put32(&r, 88, clusterHeapOffset)
        put32(&r, 92, clusterCount)
        put32(&r, 96, nodes[0].firstCluster)
        put32(&r, 100, serial)
        put16(&r, 104, 0x0100)
        r[108] = ExFAT.sectorShift; r[109] = ExFAT.clusterShift; r[110] = 1; r[111] = 0x80
        r[112] = UInt8(min(100, UInt64(usedClusters) * 100 / UInt64(max(1, clusterCount))))
        // Boot code: HLT. Zeros here would read as an empty MBR partition
        // table (bytes 446–509), and Windows would not mount the volume
        // (seen on wp42, 2026-12-15).
        for k in 120..<510 { r[k] = 0xF4 }
        r[510] = 0x55; r[511] = 0xAA
        for s in 1...8 { r[s * sb + sb - 2] = 0x55; r[s * sb + sb - 1] = 0xAA }
        let sum = ExFAT.bootChecksum(Array(r[0..<(11 * sb)]))
        for k in 0..<(sb / 4) { put32(&r, 11 * sb + 4 * k, sum) }
        return r
    }

    // MARK: Reading the volume

    /// The FAT entry for `cluster` (computed from the runs).
    func fatEntry(_ cluster: UInt32) -> UInt32 {
        if cluster == 0 { return 0xFFFF_FFF8 }
        if cluster == 1 { return 0xFFFF_FFFF }
        guard let r = run(containing: cluster) else { return 0 }
        return cluster + 1 < r.first + r.count ? cluster + 1 : 0xFFFF_FFFF
    }

    func run(containing cluster: UInt32) -> Run? {
        var lo = 0, hi = runs.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if runs[mid].first + runs[mid].count <= cluster { lo = mid + 1 } else { hi = mid }
        }
        guard lo < runs.count, runs[lo].first <= cluster else { return nil }
        return runs[lo]
    }

    /// Reads `count` bytes at `offset` of the base volume (no guest writes).
    /// `file` reads part of a Mac file; past its end reads as zeros.
    public func read(_ offset: UInt64, _ count: Int, file: (Int, UInt64, inout [UInt8], Int, Int) throws -> Void) throws -> [UInt8] {
        var out = [UInt8](repeating: 0, count: count)
        var pos = offset
        let end = offset + UInt64(count)
        let sb = UInt64(ExFAT.sectorBytes)
        let fatStart = UInt64(ExFAT.fatOffsetSectors) * sb, fatEnd = fatStart + UInt64(fatLength) * sb
        let heap = UInt64(clusterHeapOffset) * sb
        let cb = UInt64(ExFAT.clusterBytes)
        while pos < end {
            let o = Int(pos - offset)
            if pos < 24 * sb {
                let k = Int(pos % (12 * sb))
                let n = min(Int(end - pos), 12 * Int(sb) - k)
                out.replaceSubrange(o..<(o + n), with: bootRegion[k..<(k + n)])
                pos += UInt64(n)
            } else if pos >= fatStart && pos < fatEnd {
                let n = Int(min(end, fatEnd) - pos)
                for i in 0..<n {
                    let byte = pos + UInt64(i) - fatStart
                    let entry = fatEntry(UInt32(byte / 4))
                    out[o + i] = UInt8((entry >> (8 * UInt32(byte % 4))) & 0xFF)
                }
                pos += UInt64(n)
            } else if pos >= heap && pos < byteSize {
                let cluster = UInt32((pos - heap) / cb) + 2
                let within = (pos - heap) % cb
                guard let r = run(containing: cluster) else {
                    // Free clusters read as zeros, up to the next run.
                    let nextRun = runs.first { $0.first > cluster }.map { heap + UInt64($0.first - 2) * cb } ?? byteSize
                    pos = min(end, nextRun); continue
                }
                let runStart = heap + UInt64(r.first - 2) * cb
                let runEnd = runStart + UInt64(r.count) * cb
                let n = Int(min(end, runEnd) - pos)
                let at = pos - runStart
                switch r.content {
                case .bytes(let b):
                    let have = max(0, min(n, b.count - Int(at)))
                    if have > 0 { out.replaceSubrange(o..<(o + have), with: b[Int(at)..<(Int(at) + have)]) }
                case .file(let i):
                    let size = nodes[i].size
                    if at < size { try file(i, at, &out, o, Int(min(UInt64(n), size - at))) }
                }
                _ = within
                pos += UInt64(n)
            } else {
                // Gaps (between boot regions and FAT, FAT and heap) and past the end.
                let next = [fatStart, fatEnd, heap, byteSize, end].filter { $0 > pos }.min() ?? end
                pos = min(end, next)
            }
        }
        return out
    }
}

@inline(__always) func put16(_ b: inout [UInt8], _ o: Int, _ v: UInt16) { b[o] = UInt8(v & 0xFF); b[o + 1] = UInt8(v >> 8) }
@inline(__always) func put32(_ b: inout [UInt8], _ o: Int, _ v: UInt32) { for k in 0..<4 { b[o + k] = UInt8((v >> (8 * UInt32(k))) & 0xFF) } }
@inline(__always) func put64(_ b: inout [UInt8], _ o: Int, _ v: UInt64) { for k in 0..<8 { b[o + k] = UInt8((v >> (8 * UInt64(k))) & 0xFF) } }
@inline(__always) func get16(_ b: [UInt8], _ o: Int) -> UInt16 { UInt16(b[o]) | UInt16(b[o + 1]) << 8 }
@inline(__always) func get32(_ b: [UInt8], _ o: Int) -> UInt32 { (0..<4).reduce(0) { $0 | UInt32(b[o + $1]) << (8 * UInt32($1)) } }
@inline(__always) func get64(_ b: [UInt8], _ o: Int) -> UInt64 { (0..<8).reduce(0) { $0 | UInt64(b[o + $1]) << (8 * UInt64($1)) } }
