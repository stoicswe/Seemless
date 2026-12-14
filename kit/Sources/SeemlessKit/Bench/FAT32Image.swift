import Foundation

/// A FAT32 "superfloppy" image (no partition table, like `newfs_msdos` on a
/// raw device), written and read without mounting anything.
///
/// The bench carries its guest program to Windows on such an image and reads
/// the guest's output back from it after the VM has powered off (WP7.10c).
/// macOS can mount FAT, but not from every sandbox (S5), and `hdiutil
/// attach` is deprecated; this needs neither (the older `FATImage` in
/// SetupPayload.swift mounts with hdiutil).
///
/// Writing makes a fresh image with files in the root directory (8.3 names).
/// Reading parses whatever Windows left: the guest is untrusted
/// (docs/06), so every offset, chain and size is bounds-checked.
public enum FAT32Image {
    public struct File: Sendable, Equatable {
        /// 8.3 name, e.g. `RUN.CMD` (stored upper case).
        public var name: String
        public var contents: Data

        public init(name: String, contents: Data) {
            self.name = name
            self.contents = contents
        }
    }

    public enum Failure: Error, Equatable, CustomStringConvertible {
        case badName(String)
        case tooSmall
        case doesNotFit
        case notFAT32(String)
        case corrupt(String)
        case tooLarge(Int)

        public var description: String {
            switch self {
            case .badName(let n): return "not a valid 8.3 file name: \(n)"
            case .tooSmall: return "FAT32 image must be at least 33 MiB"
            case .doesNotFit: return "the files do not fit in the image"
            case .notFAT32(let why): return "not a FAT32 image: \(why)"
            case .corrupt(let why): return "corrupt FAT32 image: \(why)"
            case .tooLarge(let n): return "file is larger than the \(n)-byte limit"
            }
        }
    }

    static let sectorSize = 512
    static let reservedSectors = 32
    static let fatCount = 2
    static let endOfChain: UInt32 = 0x0FFF_FFFF

    // MARK: - writing

    /// A FAT32 image of `size` bytes (whole sectors) with `files` in the root
    /// directory and volume label `label` (up to 11 characters). One sector
    /// per cluster, so even 64 MiB has more than the 65,525 clusters that
    /// make Windows treat the volume as FAT32.
    public static func make(size: Int, label: String, files: [File], volumeID: UInt32 = 0x5EE3_1E55) throws -> Data {
        let totalSectors = size / sectorSize
        guard totalSectors >= 33 * 2048 else { throw Failure.tooSmall }
        // Microsoft's FAT32 size formula (fatgen103), one sector per cluster.
        let tmp1 = totalSectors - reservedSectors
        let tmp2 = (256 * 1 + fatCount) / 2
        let fatSectors = (tmp1 + tmp2 - 1) / tmp2
        let dataStart = reservedSectors + fatCount * fatSectors
        let clusterCount = totalSectors - dataStart
        guard clusterCount >= 65_525 else { throw Failure.tooSmall }

        var image = Data(count: totalSectors * sectorSize)
        let bootSector = makeBootSector(totalSectors: totalSectors, fatSectors: fatSectors,
                                        label: label, volumeID: volumeID)
        image.replaceSubrange(0..<sectorSize, with: bootSector)
        image.replaceSubrange(6 * sectorSize..<7 * sectorSize, with: bootSector)
        // Root directory (cluster 2) holds the label and one entry per file.
        var fat = [UInt32](repeating: 0, count: fatSectors * sectorSize / 4)
        fat[0] = 0x0FFF_FFF8
        fat[1] = endOfChain
        fat[2] = endOfChain
        var root = Data(count: sectorSize)
        let entriesPerCluster = sectorSize / 32
        guard files.count + 1 <= entriesPerCluster else { throw Failure.doesNotFit }
        root.replaceSubrange(0..<32, with: dirEntry(name: paddedLabel(label), attributes: 0x08, cluster: 0, size: 0))

        var next = 3
        for (i, file) in files.enumerated() {
            let name = try shortName(file.name)
            let clusters = max(1, (file.contents.count + sectorSize - 1) / sectorSize)
            guard next + clusters <= clusterCount + 2 else { throw Failure.doesNotFit }
            let first = file.contents.isEmpty ? 0 : next
            if !file.contents.isEmpty {
                for c in next..<(next + clusters) { fat[c] = c == next + clusters - 1 ? endOfChain : UInt32(c + 1) }
                let offset = (dataStart + next - 2) * sectorSize
                image.replaceSubrange(offset..<(offset + file.contents.count), with: file.contents)
                next += clusters
            }
            root.replaceSubrange((i + 1) * 32..<(i + 2) * 32,
                                 with: dirEntry(name: name, attributes: 0x20, cluster: UInt32(first),
                                                size: UInt32(file.contents.count)))
        }
        image.replaceSubrange(dataStart * sectorSize..<(dataStart + 1) * sectorSize, with: root)
        let fsInfo = makeFSInfo(freeClusters: clusterCount - (next - 2), nextFree: next)
        image.replaceSubrange(sectorSize..<2 * sectorSize, with: fsInfo)
        image.replaceSubrange(7 * sectorSize..<8 * sectorSize, with: fsInfo)
        var fatBytes = Data(capacity: fat.count * 4)
        for v in fat { fatBytes.appendLE(v) }
        for n in 0..<fatCount {
            let offset = (reservedSectors + n * fatSectors) * sectorSize
            image.replaceSubrange(offset..<(offset + fatBytes.count), with: fatBytes)
        }
        return image
    }

    /// `NAME.EXT` → the 11-byte directory form. Accepts letters, digits and
    /// `-_~!#$%&'()@^{}`; lower case is upper-cased.
    static func shortName(_ name: String) throws -> [UInt8] {
        let upper = name.uppercased()
        let parts = upper.split(separator: ".", omittingEmptySubsequences: false)
        let allowed = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_~!#$%&'()@^{}")
        guard (1...2).contains(parts.count), let base = parts.first, (1...8).contains(base.count),
              parts.count == 1 || (1...3).contains(parts[1].count),
              parts.allSatisfy({ $0.allSatisfy { allowed.contains($0) } }) else { throw Failure.badName(name) }
        let ext = parts.count == 2 ? String(parts[1]) : ""
        return Array((String(base).padding(toLength: 8, withPad: " ", startingAt: 0)
                      + ext.padding(toLength: 3, withPad: " ", startingAt: 0)).utf8)
    }

    static func paddedLabel(_ label: String) -> [UInt8] {
        let clean = label.uppercased().filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }
        return Array(String(clean.prefix(11)).padding(toLength: 11, withPad: " ", startingAt: 0).utf8)
    }

    static func makeBootSector(totalSectors: Int, fatSectors: Int, label: String, volumeID: UInt32) -> Data {
        var b = Data(count: sectorSize)
        b.put([0xEB, 0x58, 0x90], at: 0)
        b.put(Array("SEEMLESS".utf8), at: 3)
        b.putLE(UInt16(sectorSize), at: 11)
        b[13] = 1                                   // sectors per cluster
        b.putLE(UInt16(reservedSectors), at: 14)
        b[16] = UInt8(fatCount)
        b[21] = 0xF8                                // media: fixed
        b.putLE(UInt16(32), at: 24)                 // sectors per track (CHS, unused)
        b.putLE(UInt16(16), at: 26)                 // heads
        b.putLE(UInt32(totalSectors), at: 32)
        b.putLE(UInt32(fatSectors), at: 36)
        b.putLE(UInt32(2), at: 44)                  // root cluster
        b.putLE(UInt16(1), at: 48)                  // FSInfo sector
        b.putLE(UInt16(6), at: 50)                  // backup boot sector
        b[64] = 0x80
        b[66] = 0x29
        b.putLE(volumeID, at: 67)
        b.put(paddedLabel(label), at: 71)
        b.put(Array("FAT32   ".utf8), at: 82)
        b[510] = 0x55
        b[511] = 0xAA
        return b
    }

    static func makeFSInfo(freeClusters: Int, nextFree: Int) -> Data {
        var s = Data(count: sectorSize)
        s.putLE(UInt32(0x4161_5252), at: 0)
        s.putLE(UInt32(0x6141_7272), at: 484)
        s.putLE(UInt32(freeClusters), at: 488)
        s.putLE(UInt32(nextFree), at: 492)
        s.putLE(UInt32(0xAA55_0000), at: 508)
        return s
    }

    static func dirEntry(name: [UInt8], attributes: UInt8, cluster: UInt32, size: UInt32) -> Data {
        var e = Data(count: 32)
        e.put(name, at: 0)
        e[11] = attributes
        // 2026-01-01 00:00 for creation/write/access, so Windows sees sane dates.
        let date = UInt16((2026 - 1980) << 9 | 1 << 5 | 1)
        e.putLE(date, at: 16)
        e.putLE(date, at: 18)
        e.putLE(UInt16(cluster >> 16), at: 20)
        e.putLE(date, at: 24)
        e.putLE(UInt16(cluster & 0xFFFF), at: 26)
        e.putLE(size, at: 28)
        return e
    }

    // MARK: - reading

    /// Lists the root directory's files (8.3 names, upper case, `NAME.EXT`).
    public static func list(_ image: Data) throws -> [String] {
        let volume = try Volume(image)
        return try volume.rootEntries().map(\.name)
    }

    /// Reads a file from the root directory by its 8.3 name (case-insensitive).
    /// Returns nil if there is no such file.
    public static func read(_ image: Data, name: String, limit: Int = 16 << 20) throws -> Data? {
        let volume = try Volume(image)
        let want = try shortName(name)
        guard let entry = try volume.rootEntries().first(where: { $0.raw == want }) else { return nil }
        guard Int(entry.size) <= limit else { throw Failure.tooLarge(limit) }
        if entry.size == 0 { return Data() }
        var out = Data(capacity: Int(entry.size))
        for cluster in try volume.chain(from: entry.cluster) {
            let range = try volume.clusterRange(cluster)
            out.append(image[range])
            if out.count >= Int(entry.size) { break }
        }
        guard out.count >= Int(entry.size) else { throw Failure.corrupt("file chain shorter than its size") }
        return out.prefix(Int(entry.size))
    }

    struct Entry {
        var raw: [UInt8]
        var name: String
        var cluster: UInt32
        var size: UInt32
    }

    struct Volume {
        let image: Data
        let bytesPerSector: Int
        let sectorsPerCluster: Int
        let fatStart: Int
        let dataStart: Int
        let clusterCount: Int
        let rootCluster: UInt32

        init(_ image: Data) throws {
            guard image.count >= FAT32Image.sectorSize, image[image.startIndex + 510] == 0x55,
                  image[image.startIndex + 511] == 0xAA else { throw Failure.notFAT32("no boot signature") }
            let b = image.startIndex
            func u16(_ o: Int) -> Int { Int(image[b + o]) | Int(image[b + o + 1]) << 8 }
            func u32(_ o: Int) -> Int { u16(o) | u16(o + 2) << 16 }
            bytesPerSector = u16(11)
            sectorsPerCluster = Int(image[b + 13])
            let reserved = u16(14)
            let fats = Int(image[b + 16])
            let rootEntries = u16(17)
            let fatSize16 = u16(22)
            let total = u16(19) != 0 ? u16(19) : u32(32)
            let fatSize = u32(36)
            guard [512, 1024, 2048, 4096].contains(bytesPerSector) else { throw Failure.notFAT32("sector size \(bytesPerSector)") }
            guard sectorsPerCluster > 0, sectorsPerCluster & (sectorsPerCluster - 1) == 0, sectorsPerCluster <= 128 else {
                throw Failure.notFAT32("sectors per cluster \(sectorsPerCluster)")
            }
            guard rootEntries == 0, fatSize16 == 0, fatSize > 0, reserved > 0, (1...2).contains(fats) else {
                throw Failure.notFAT32("FAT12/16 layout")
            }
            guard total * bytesPerSector <= image.count else { throw Failure.corrupt("image shorter than the volume") }
            fatStart = reserved * bytesPerSector
            dataStart = (reserved + fats * fatSize) * bytesPerSector
            guard dataStart < total * bytesPerSector else { throw Failure.corrupt("no data region") }
            clusterCount = min((total * bytesPerSector - dataStart) / (bytesPerSector * sectorsPerCluster),
                               fatSize * bytesPerSector / 4 - 2)
            guard clusterCount >= 65_525 else { throw Failure.notFAT32("\(clusterCount) clusters") }
            rootCluster = UInt32(u32(44))
            self.image = image
        }

        var clusterBytes: Int { bytesPerSector * sectorsPerCluster }

        func clusterRange(_ cluster: UInt32) throws -> Range<Int> {
            guard cluster >= 2, Int(cluster) < clusterCount + 2 else { throw Failure.corrupt("cluster \(cluster) out of range") }
            let start = image.startIndex + dataStart + (Int(cluster) - 2) * clusterBytes
            return start..<(start + clusterBytes)
        }

        func fatEntry(_ cluster: UInt32) -> UInt32 {
            let o = image.startIndex + fatStart + Int(cluster) * 4
            return (UInt32(image[o]) | UInt32(image[o + 1]) << 8 | UInt32(image[o + 2]) << 16
                    | UInt32(image[o + 3]) << 24) & 0x0FFF_FFFF
        }

        /// The cluster chain from `first`; refuses loops and wild pointers.
        func chain(from first: UInt32) throws -> [UInt32] {
            var out: [UInt32] = []
            var seen = Set<UInt32>()
            var c = first
            while true {
                guard c >= 2, Int(c) < clusterCount + 2 else { throw Failure.corrupt("cluster \(c) out of range") }
                guard seen.insert(c).inserted else { throw Failure.corrupt("cluster chain loops") }
                out.append(c)
                let next = fatEntry(c)
                if next >= 0x0FFF_FFF8 { return out }
                guard next != 0, next != 0x0FFF_FFF7 else { throw Failure.corrupt("chain ends in a free or bad cluster") }
                c = next
            }
        }

        func rootEntries() throws -> [Entry] {
            var out: [Entry] = []
            for cluster in try chain(from: rootCluster) {
                let range = try clusterRange(cluster)
                var o = range.lowerBound
                while o + 32 <= range.upperBound {
                    let first = image[o]
                    if first == 0 { return out }
                    let attributes = image[o + 11]
                    if first != 0xE5, attributes & 0x0F != 0x0F, attributes & 0x18 == 0 {
                        let raw = Array(image[o..<(o + 11)])
                        let base = String(decoding: raw[0..<8], as: UTF8.self).trimmingCharacters(in: .whitespaces)
                        let ext = String(decoding: raw[8..<11], as: UTF8.self).trimmingCharacters(in: .whitespaces)
                        let hi = UInt32(image[o + 20]) | UInt32(image[o + 21]) << 8
                        let lo = UInt32(image[o + 26]) | UInt32(image[o + 27]) << 8
                        let size = UInt32(image[o + 28]) | UInt32(image[o + 29]) << 8
                            | UInt32(image[o + 30]) << 16 | UInt32(image[o + 31]) << 24
                        out.append(Entry(raw: raw, name: ext.isEmpty ? base : "\(base).\(ext)",
                                         cluster: hi << 16 | lo, size: size))
                    }
                    o += 32
                }
            }
            return out
        }
    }
}

extension Data {
    fileprivate mutating func put(_ bytes: [UInt8], at offset: Int) {
        replaceSubrange(offset..<(offset + bytes.count), with: bytes)
    }

    fileprivate mutating func putLE<T: FixedWidthInteger>(_ value: T, at offset: Int) {
        Swift.withUnsafeBytes(of: value.littleEndian) { replaceSubrange(offset..<(offset + MemoryLayout<T>.size), with: $0) }
    }

    fileprivate mutating func appendLE<T: FixedWidthInteger>(_ value: T) {
        Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) }
    }
}
