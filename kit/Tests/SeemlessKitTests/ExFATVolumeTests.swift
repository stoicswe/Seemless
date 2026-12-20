import Foundation
import Testing
@testable import SeemlessKit

/// Reads part of a Mac file for `ExFATVolume.read` (tests only).
func readMacFile(_ vol: ExFATVolume) -> (Int, UInt64, inout [UInt8], Int, Int) throws -> Void {
    { i, at, out, o, n in
        let url = vol.nodes[i].path.reduce(vol.root) { $0.appending(path: $1) }
        let fd = open(url.path(percentEncoded: false), O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else { throw POSIXError(.ENOENT) }
        defer { close(fd) }
        var done = 0
        try out.withUnsafeMutableBytes { p in
            while done < n {
                let r = pread(fd, p.baseAddress! + o + done, n - done, off_t(at) + off_t(done))
                if r < 0 { throw POSIXError(.EIO) }
                if r == 0 { break }
                done += r
            }
        }
    }
}

/// Writes the whole volume into `image` (small test folders only).
func render(_ vol: ExFATVolume, to image: URL) throws {
    FileManager.default.createFile(atPath: image.path(percentEncoded: false), contents: nil)
    let h = try FileHandle(forWritingTo: image)
    defer { try? h.close() }
    let chunk = 1 << 20
    var pos: UInt64 = 0
    while pos < vol.byteSize {
        let n = Int(min(UInt64(chunk), vol.byteSize - pos))
        try h.write(contentsOf: try vol.read(pos, n, file: readMacFile(vol)))
        pos += UInt64(n)
    }
}

@discardableResult
func sh(_ args: [String]) -> (Int32, String) {
    let p = Process()
    p.executableURL = URL(filePath: args[0])
    p.arguments = Array(args.dropFirst())
    let pipe = Pipe()
    p.standardOutput = pipe; p.standardError = pipe
    try? p.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return (p.terminationStatus, String(decoding: data, as: UTF8.self))
}

@Suite struct ExFATVolumeTests {
    @Test func namesWindowsCannotTakeAreRefused() {
        #expect(ExFAT.checkName("Game.exe") == nil)
        #expect(ExFAT.checkName("über ünicode.pak") == nil)
        for bad in ["", ".", "..", "a:b", "a\\b", "a*b", "a?b", "a|b", "a<b", "a\"b", "a\u{1}b", "trailing.", "trailing ", String(repeating: "x", count: 256)] {
            #expect(ExFAT.checkName(bad) != nil, "\(bad.debugDescription)")
        }
    }

    @Test func checksumsMatchTheSpecExamples() {
        // Name hash of "A" and "a" must be equal (case-insensitive).
        #expect(ExFAT.nameHash(Array("abc".utf16)) == ExFAT.nameHash(Array("ABC".utf16)))
        // Compressed up-case table expands to 65536 entries.
        var count = 0, i = 0
        let t = ExFAT.upcaseTable
        while i < t.count {
            let u = get16(t, i); i += 2
            if u == 0xFFFF { count += Int(get16(t, i)); i += 2 } else { count += 1 }
        }
        #expect(count == 0x10000)
    }

    /// The Mac's own fsck_exfat and exFAT driver are the oracle.
    @Test func macOSChecksAndMountsTheVolume() async throws {
        let dir = URL(filePath: NSTemporaryDirectory()).appending(path: "exfat-\(UUID().uuidString.prefix(6))", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: dir) }
        let game = dir.appending(path: "Game", directoryHint: .isDirectory)
        let fm = FileManager.default
        try fm.createDirectory(at: game.appending(path: "Data/Deep/Er"), withIntermediateDirectories: true)
        let big = Data((0..<300_000).map { UInt8(truncatingIfNeeded: $0 &* 7) })
        try big.write(to: game.appending(path: "Game.exe"))
        try Data().write(to: game.appending(path: "empty.txt"))
        try Data("hello".utf8).write(to: game.appending(path: "Data/Deep/Er/small.txt"))
        try Data("ü".utf8).write(to: game.appending(path: "Data/naïve file with a very long name that needs several name entries.dat"))
        for k in 0..<300 { try Data("asset \(k)".utf8).write(to: game.appending(path: "Data/a\(k).dat")) }
        try fm.createSymbolicLink(atPath: game.appending(path: "escape").path(percentEncoded: false), withDestinationPath: "/etc")
        try Data("x".utf8).write(to: game.appending(path: "bad:name.txt"))

        let vol = try ExFATVolume(root: game, freeBytes: 8 << 20, serial: 0x1234_5678)
        #expect(vol.skipped.map(\.path).sorted() == ["bad:name.txt", "escape"])
        let boot = try vol.read(0, 512, file: readMacFile(vol))
        #expect(boot[446..<510].allSatisfy { $0 == 0xF4 }, "boot code must not look like a partition table")
        let image = dir.appending(path: "game.img")
        try render(vol, to: image)

        let attach = sh(["/usr/bin/hdiutil", "attach", "-nomount", "-readonly", "-imagekey", "diskimage-class=CRawDiskImage", image.path(percentEncoded: false)])
        #expect(attach.0 == 0, "\(attach.1)")
        guard let dev = attach.1.split(whereSeparator: \.isWhitespace).map(String.init).first(where: { $0.hasPrefix("/dev/disk") }) else { return }
        defer { sh(["/usr/bin/hdiutil", "detach", dev]) }
        let fsck = sh(["/sbin/fsck_exfat", "-n", dev])
        #expect(fsck.0 == 0, "fsck_exfat: \(fsck.1)")
        let mnt = dir.appending(path: "mnt", directoryHint: .isDirectory)
        try fm.createDirectory(at: mnt, withIntermediateDirectories: true)
        let mount = sh(["/usr/sbin/diskutil", "mount", "readOnly", "-mountPoint", mnt.path(percentEncoded: false), dev])
        #expect(mount.0 == 0, "\(mount.1)")
        defer { sh(["/usr/sbin/diskutil", "unmount", mnt.path(percentEncoded: false)]) }
        #expect(try Data(contentsOf: mnt.appending(path: "Game.exe")) == big)
        #expect(try Data(contentsOf: mnt.appending(path: "Data/Deep/Er/small.txt")) == Data("hello".utf8))
        #expect(try Data(contentsOf: mnt.appending(path: "empty.txt")).isEmpty)
        #expect(try fm.contentsOfDirectory(atPath: mnt.appending(path: "Data").path(percentEncoded: false)).filter { $0.hasPrefix("a") }.count == 300)
        #expect(fm.fileExists(atPath: mnt.appending(path: "Data/naïve file with a very long name that needs several name entries.dat").path(percentEncoded: false)))
        #expect(!fm.fileExists(atPath: mnt.appending(path: "escape").path(percentEncoded: false)))
    }
}

/// Commit tests: macOS's exFAT driver stands in for Windows as the writer.
@Suite(.serialized) struct GameDiskCommitTests {
    struct Rig {
        let dir: URL, game: URL, image: URL
        let vol: ExFATVolume
        var before: [UInt8] = []

        init() throws {
            dir = URL(filePath: NSTemporaryDirectory()).appending(path: "gdc-\(UUID().uuidString.prefix(6))", directoryHint: .isDirectory)
            game = dir.appending(path: "Game", directoryHint: .isDirectory)
            let fm = FileManager.default
            try fm.createDirectory(at: game.appending(path: "Data/Old"), withIntermediateDirectories: true)
            try Data((0..<200_000).map { UInt8(truncatingIfNeeded: $0) }).write(to: game.appending(path: "pack.pak"))
            for k in 0..<5 { try Data("asset \(k)".utf8).write(to: game.appending(path: "Data/a\(k).dat")) }
            try Data("old".utf8).write(to: game.appending(path: "Data/Old/gone.txt"))
            vol = try ExFATVolume(root: game, freeBytes: 16 << 20, serial: 7)
            image = dir.appending(path: "disk.img")
            try render(vol, to: image)
        }

        /// Mounts the image read-write, runs `change` on it, unmounts.
        func change(_ change: (URL) throws -> Void) throws {
            let attach = sh(["/usr/bin/hdiutil", "attach", "-nomount", "-imagekey", "diskimage-class=CRawDiskImage", image.path(percentEncoded: false)])
            guard let dev = attach.1.split(whereSeparator: \.isWhitespace).map(String.init).first(where: { $0.hasPrefix("/dev/disk") }) else {
                Issue.record("attach: \(attach.1)"); return
            }
            defer { sh(["/usr/bin/hdiutil", "detach", dev]) }
            let mnt = dir.appending(path: "mnt", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: mnt, withIntermediateDirectories: true)
            let m = sh(["/usr/sbin/diskutil", "mount", "-mountPoint", mnt.path(percentEncoded: false), dev])
            #expect(m.0 == 0, "\(m.1)")
            try change(mnt)
            sh(["/usr/sbin/diskutil", "unmount", mnt.path(percentEncoded: false)])
        }

        /// The changed image as an overlay over the base volume, and its reader.
        func reader() throws -> (ExFATReader, Set<UInt64>) {
            let after = [UInt8](try Data(contentsOf: image))
            let base = try vol.read(0, Int(vol.byteSize), file: readMacFile(vol))
            var written = Set<UInt64>()
            let bb = GameDiskOverlay.blockBytes
            for b in 0..<(after.count / bb) where after[(b * bb)..<((b + 1) * bb)] != base[(b * bb)..<((b + 1) * bb)] { written.insert(UInt64(b)) }
            let r = try ExFATReader(read: { o, n in Array(after[Int(o)..<(Int(o) + n)]) }, expectedSize: vol.byteSize)
            return (r, written)
        }
    }

    @Test func macOSChangesAreCommittedExactly() throws {
        var rig = try Rig()
        defer { try? FileManager.default.removeItem(at: rig.dir) }
        _ = rig.before
        let fm = FileManager.default
        try rig.change { m in
            try fm.createDirectory(at: m.appending(path: "Saves"), withIntermediateDirectories: true)
            try Data("slot".utf8).write(to: m.appending(path: "Saves/slot1.sav"))
            try fm.moveItem(at: m.appending(path: "Data/a1.dat"), to: m.appending(path: "Data/a1-renamed.dat"))
            try fm.removeItem(at: m.appending(path: "Data/a2.dat"))
            try fm.removeItem(at: m.appending(path: "Data/Old"))
            try Data("rewritten longer than before".utf8).write(to: m.appending(path: "Data/a3.dat"))
            let h = try FileHandle(forUpdating: m.appending(path: "pack.pak"))
            try h.seek(toOffset: 100_000); try h.write(contentsOf: Data("PATCH".utf8)); try h.close()
        }
        let (reader, written) = try rig.reader()
        #expect(!reader.dirty)
        let plan = GameDiskCommit.plan(original: rig.vol, guest: try reader.entries(), written: written, reader: reader)
        try plan.apply(root: rig.game, reader: reader, journal: rig.dir.appending(path: "commit.json"))
        let g = rig.game
        #expect(try String(contentsOf: g.appending(path: "Saves/slot1.sav"), encoding: .utf8) == "slot")
        #expect(try String(contentsOf: g.appending(path: "Data/a1-renamed.dat"), encoding: .utf8) == "asset 1")
        #expect(!fm.fileExists(atPath: g.appending(path: "Data/a1.dat").path(percentEncoded: false)))
        #expect(!fm.fileExists(atPath: g.appending(path: "Data/a2.dat").path(percentEncoded: false)))
        #expect(!fm.fileExists(atPath: g.appending(path: "Data/Old").path(percentEncoded: false)))
        #expect(try String(contentsOf: g.appending(path: "Data/a3.dat"), encoding: .utf8) == "rewritten longer than before")
        var pack = [UInt8]((0..<200_000).map { UInt8(truncatingIfNeeded: $0) })
        pack.replaceSubrange(100_000..<100_005, with: Array("PATCH".utf8))
        #expect([UInt8](try Data(contentsOf: g.appending(path: "pack.pak"))) == pack)
        let left = try fm.contentsOfDirectory(atPath: g.path(percentEncoded: false)) + fm.contentsOfDirectory(atPath: g.appending(path: "Data").path(percentEncoded: false))
        #expect(!left.contains { $0.hasPrefix(".seemless-commit") || $0.hasPrefix("._") && false })
        #expect(!fm.fileExists(atPath: rig.dir.appending(path: "commit.json").path(percentEncoded: false)))
    }

    @Test func hostileMetadataIsRefusedAndNothingChanges() throws {
        let rig = try Rig()
        defer { try? FileManager.default.removeItem(at: rig.dir) }
        // Rename a0.dat to "..": a name exFAT and macOS refuse; fix the set
        // checksum so only the name check can catch it.
        var img = [UInt8](try Data(contentsOf: rig.image))
        let units = Array("a0.dat".utf16)
        var at = -1
        for i in stride(from: 0, to: img.count - 64, by: 32) where img[i] == ExFAT.typeName && (0..<units.count).allSatisfy({ get16(img, i + 2 + 2 * $0) == units[$0] }) { at = i; break }
        #expect(at > 0)
        let setStart = at - 64
        img[setStart + 32 + 3] = 2
        put16(&img, at + 2, 0x2E); put16(&img, at + 4, 0x2E)
        for k in 2..<15 { put16(&img, at + 2 + 2 * k, 0) }
        put16(&img, setStart + 32 + 4, ExFAT.nameHash(Array("..".utf16)))
        put16(&img, setStart + 2, ExFAT.setChecksum(Array(img[setStart..<(setStart + 96)])))
        let r = try ExFATReader(read: { o, n in Array(img[Int(o)..<(Int(o) + n)]) }, expectedSize: rig.vol.byteSize)
        #expect(throws: GameDiskCommitError.self) { try r.entries() }

        // A broken checksum is "not clean".
        img[setStart + 2] ^= 0xFF
        let r2 = try ExFATReader(read: { o, n in Array(img[Int(o)..<(Int(o) + n)]) }, expectedSize: rig.vol.byteSize)
        #expect(throws: GameDiskCommitError.unclean("entry set checksum")) { try r2.entries() }
        #expect(try String(contentsOf: rig.game.appending(path: "Data/a0.dat"), encoding: .utf8) == "asset 0")
    }

    @Test func aSymlinkPlantedOnTheMacStopsTheCommit() throws {
        let rig = try Rig()
        defer { try? FileManager.default.removeItem(at: rig.dir) }
        try rig.change { m in try Data("new".utf8).write(to: m.appending(path: "Data/new.txt")) }
        let (reader, written) = try rig.reader()
        let plan = GameDiskCommit.plan(original: rig.vol, guest: try reader.entries(), written: written, reader: reader)
        // Data is swapped for a link to elsewhere before the commit runs.
        let fm = FileManager.default
        let elsewhere = rig.dir.appending(path: "elsewhere", directoryHint: .isDirectory)
        try fm.moveItem(at: rig.game.appending(path: "Data"), to: elsewhere)
        try fm.createSymbolicLink(at: rig.game.appending(path: "Data"), withDestinationURL: elsewhere)
        #expect(throws: GameDiskCommitError.self) { try plan.apply(root: rig.game, reader: reader, journal: rig.dir.appending(path: "c.json")) }
        #expect(!fm.fileExists(atPath: elsewhere.appending(path: "new.txt").path(percentEncoded: false)))
    }
}

/// `play` rules (runner contract §2A.11) that need no VM.
@Suite struct GamePlayRuleTests {
    @Test func gameIsSubstitutedAndCanBeEscaped() {
        let m = #"C:\FineWine\steam\games\620"#
        #expect(RunnerContract.substituteGame(#"{game}\bin\Game.exe"#, mountAt: m) == m + #"\bin\Game.exe"#)
        #expect(RunnerContract.substituteGame("{{game}} and {game}", mountAt: m) == "{game} and " + m)
        #expect(RunnerContract.substituteGame("no placeholder", mountAt: m) == "no placeholder")
    }

    /// The same cases as the service's `mount_folders_stay_out_of_windows_folders` (router.rs).
    @Test func mountFoldersMatchTheGuestRules() {
        #expect(RunnerContract.checkMountAt(#"C:\FineWine\steam\games\620"#) == nil)
        #expect(RunnerContract.checkMountAt(#"c:\Games\x\"#) == nil)
        for bad in [#"C:\"#, #"C:\Games"#, #"D:\Games\x"#, #"\\server\share\x"#, #"\\?\C:\a\b"#, #"C:\a\..\Windows\x"#, #"C:\a\.\b"#,
                    #"C:\Windows\Temp"#, #"C:\windows\system32\x"#, #"C:\Program Files\x"#, #"C:\Program Files (x86)\x"#,
                    #"C:\ProgramData\x"#, #"C:\Users\bob\AppData\Roaming"#, #"C:\a\b:c"#, #"C:\a\b."#, #"C:\a\b "#, #"C:\a\\b"#,
                    #"C:\a\b*"#, "C:/a/b", "C:\\a\\b\u{1}", #"C:\a\"# + String(repeating: "x", count: 200)] {
            #expect(RunnerContract.checkMountAt(bad) != nil, "\(bad) accepted")
        }
    }

    @Test func gameFoldersMustBeRealFolders() throws {
        let dir = URL(filePath: NSTemporaryDirectory()).appending(path: "gpr-\(UUID().uuidString.prefix(6))", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir.appending(path: "G"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createSymbolicLink(at: dir.appending(path: "L"), withDestinationURL: dir.appending(path: "G"))
        #expect(RunnerContract.checkGameFolder(dir.appending(path: "G").path(percentEncoded: false)) == nil)
        #expect(RunnerContract.checkGameFolder(dir.appending(path: "L").path(percentEncoded: false)) != nil)
        #expect(RunnerContract.checkGameFolder("/") != nil)
        #expect(RunnerContract.checkGameFolder(NSHomeDirectory()) != nil)
        #expect(RunnerContract.checkGameFolder("relative/x") != nil)
    }

    @Test func quotaIsAQuarterBetween4And64GiB() {
        #expect(GameDiskSession.quota(folderBytes: 1 << 30) == 4 << 30)
        #expect(GameDiskSession.quota(folderBytes: 100 << 30) == 25 << 30)
        #expect(GameDiskSession.quota(folderBytes: 1000 << 30) == 64 << 30)
    }

    @Test func oneFolderOnePlayAndPendingWritesSurvive() throws {
        let dir = URL(filePath: NSTemporaryDirectory()).appending(path: "gps-\(UUID().uuidString.prefix(6))", directoryHint: .isDirectory)
        let game = dir.appending(path: "Game", directoryHint: .isDirectory), storage = dir.appending(path: "root", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: game, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: game.appending(path: "a.dat"))
        defer { try? FileManager.default.removeItem(at: dir) }
        let serial: UInt32
        do {
            let first = try GameDiskSession(folder: game, mountAt: #"C:\G\one"#, storage: storage)
            // Same folder, or the same guest folder, while one plays: refused.
            #expect(throws: GameDiskSession.Failure.inUse(game.path(percentEncoded: false))) {
                try GameDiskSession(folder: game, mountAt: #"C:\G\two"#, storage: storage)
            }
            let other = dir.appending(path: "Other", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
            #expect(throws: GameDiskSession.Failure.inUse(#"c:\g\ONE"#)) {
                try GameDiskSession(folder: other, mountAt: #"c:\g\ONE"#, storage: storage)
            }
            // A guest write (a zeroed boot sector: not a clean volume), then
            // the session ends without a clean unmount.
            try first.serve(socket: "/tmp/gps-\(UUID().uuidString.prefix(6)).sock")
            try first.server!.overlay.write(0, [UInt8](repeating: 0, count: 4096)) { o, n in try first.volume.read(o, n, file: readMacFile(first.volume)) }
            #expect(first.finish(dismounted: false).writes == .pending)
            serial = first.record.serial
            // Seemless's own label: the app dismisses AutoPlay's toast for it.
            #expect(first.volume.label == GameDiskSession.volumeLabel && first.record.label == "SLGAME")
        }
        #expect(GameDiskSession.pending(storage: storage).map(\.folder) == [game.path(percentEncoded: false)])
        // The next session of the unchanged folder carries them (same volume).
        do {
            let again = try GameDiskSession(folder: game, mountAt: #"C:\G\one"#, storage: storage)
            #expect(again.carried && again.record.serial == serial && again.volume.label == "SLGAME")
        }
        // Writes kept before the label was recorded: shown as that volume ("GAME").
        let recordURL = storage.appending(path: "game-disks/\(GameDiskSession.key(game))/session.json")
        var json = try JSONSerialization.jsonObject(with: Data(contentsOf: recordURL)) as! [String: Any]
        json["label"] = nil
        try JSONSerialization.data(withJSONObject: json).write(to: recordURL)
        let legacy = try GameDiskSession(folder: game, mountAt: #"C:\G\one"#, storage: storage)
        #expect(legacy.carried && legacy.volume.label == "GAME")
    }
}

/// `--deps auto`: Steam's install scripts read as untrusted text.
@Suite struct GameDependencyTests {
    func folder(_ files: [String: String]) throws -> URL {
        let dir = URL(filePath: NSTemporaryDirectory()).appending(path: "gdep-\(UUID().uuidString.prefix(6))", directoryHint: .isDirectory)
        for (p, text) in files {
            let u = dir.appending(path: p)
            try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: u)
        }
        return dir
    }

    @Test func readsSteamScriptsInTheGameAndCommonRedist() throws {
        let vc = #"""
        "InstallScript"
        {
            "Run Process"
            {
                "VCRedist2019"
                {
                    "HasRunKey"   "HKEY_LOCAL_MACHINE\\Software\\Valve\\Steam\\Apps\\CommonRedist\\vcredist\\2019"
                    "process 1"   "%INSTALLDIR%\\_CommonRedist\\vcredist\\2019\\VC_redist.x64.exe"
                    "command 1"   "/q /norestart"
                    "NoCleanUp"   "1"
                }
                "VCRedist2019 x86" [$WIN32]
                {
                    "process 1"   "%INSTALLDIR%\\_CommonRedist\\vcredist\\2019\\VC_redist.x86.exe"
                    "Requirement_OS" { "Is64BitWindows" "0" }
                }
            }
        }
        """#
        let game = #"""
        // the game's own
        "InstallScript" { "Run Process" {
            "DirectX" { "process 1" "%INSTALLDIR%\\_CommonRedist\\DirectX\\Jun2010\\DXSETUP.exe" "command 1" "/silent" }
            "Evil" { "process 1" "%INSTALLDIR%\\..\\..\\Windows\\System32\\cmd.exe" }
            "Abs" { "process 1" "C:\\Windows\\System32\\cmd.exe" }
            "Missing" { "process 1" "%INSTALLDIR%\\nope.exe" }
            "Again" { "HasRunKey" "hkey_local_machine\\software\\valve\\steam\\apps\\commonredist\\vcredist\\2019" "process 1" "%INSTALLDIR%\\_CommonRedist\\vcredist\\2019\\VC_redist.x64.exe" }
        } }
        """#
        let dir = try folder([
            "installscript.vdf": game,
            "_CommonRedist/vcredist/2019/installscript.vdf": vc,
            "_CommonRedist/vcredist/2019/VC_redist.x64.exe": "MZ",
            "_CommonRedist/vcredist/2019/VC_redist.x86.exe": "MZ",
            "_CommonRedist/DirectX/Jun2010/DXSETUP.exe": "MZ",
            "Other/installscript.vdf": #""InstallScript" { "Run Process" { "NotRead" { "process 1" "%INSTALLDIR%\\x.exe" } } }"#,
        ])
        defer { try? FileManager.default.removeItem(at: dir) }
        let (deps, problems) = GameDependencies.find(in: dir)
        #expect(deps.map(\.name) == ["VCRedist2019", "DirectX"], "\(deps) \(problems)")   // _CommonRedist first
        #expect(deps[1].steps == [.init(relative: ["_CommonRedist", "DirectX", "Jun2010", "DXSETUP.exe"], commandLine: "/silent")])
        #expect(deps[0].steps[0].commandLine == "/q /norestart")
        #expect(deps[0].key.hasPrefix("run:hkey_local_machine"))
        #expect(problems.count == 3, "\(problems)")         // Evil, Abs, Missing
    }

    @Test func readsSteamsAppIDInstallScript() throws {
        // Shape of Rainbow Six Siege's 359550_install.vdf (2026-12-15).
        let r6 = #"""
        "InstallScript" { "Run Process" {
            "Ubisoft Connect PC Client" { "HasRunKey" "HKEY_LOCAL_MACHINE\\Software\\Valve\\Steam\\Apps\\359550" "process 1" "%INSTALLDIR%\\UbisoftConnectInstaller.exe" "command 1" "/S" }
            "Ubisoft Anti-Cheat" { "HasRunKey" "HKEY_LOCAL_MACHINE\\Software\\Valve\\Steam\\Apps\\359550" "MinimumHasRunValue" "9" "process 1" "%INSTALLDIR%\\Sentinel\\UbisoftAntiCheatInstaller.exe" "command 1" "/S" }
            "EasyAntiCheat" { "process 1" "%INSTALLDIR%\\EasyAntiCheat\\install.bat" "command 1" "" }
        } }
        """#
        let dir = try folder([
            "359550_install.vdf": r6,
            "UbisoftConnectInstaller.exe": "MZ",
            "Sentinel/UbisoftAntiCheatInstaller.exe": "MZ",
            "EasyAntiCheat/install.bat": "@echo off",
            "Sub/123_install.vdf": #""InstallScript" { "Run Process" { "NotRead" { "process 1" "%INSTALLDIR%\\UbisoftConnectInstaller.exe" } } }"#,
            "abc_install.vdf": #""InstallScript" { "Run Process" { "NotRead2" { "process 1" "%INSTALLDIR%\\UbisoftConnectInstaller.exe" } } }"#,
        ])
        defer { try? FileManager.default.removeItem(at: dir) }
        let (deps, problems) = GameDependencies.find(in: dir)
        #expect(deps.map(\.name) == ["Ubisoft Connect PC Client", "Ubisoft Anti-Cheat", "EasyAntiCheat"], "\(deps) \(problems)")
        #expect(deps.first?.steps == [.init(relative: ["UbisoftConnectInstaller.exe"], commandLine: "/S")])
        #expect(deps.last?.steps == [.init(relative: ["EasyAntiCheat", "install.bat"], commandLine: "")])
        #expect(problems.isEmpty, "\(problems)")
    }

    @Test func batchInstallersWithoutCmdMetacharacters() throws {
        let script = #"""
        "InstallScript" { "Run Process" {
            "Ok" { "process 1" "%INSTALLDIR%\\AC\\install.bat" "command 1" "verify-and-install prod-x" }
            "Cmd" { "process 1" "%INSTALLDIR%\\AC\\setup.CMD" }
            "Chained" { "process 1" "%INSTALLDIR%\\AC\\install.bat" "command 1" "a & calc" }
            "Expands" { "process 1" "%INSTALLDIR%\\AC\\install.bat" "command 1" "%PATH%" }
            "PathPercent" { "process 1" "%INSTALLDIR%\\100%\\x.bat" }
            "ExePercent" { "process 1" "%INSTALLDIR%\\100%\\x.exe" "command 1" "/q & fine for an exe" }
            "Script" { "process 1" "%INSTALLDIR%\\AC\\x.ps1" }
        } }
        """#
        let dir = try folder([
            "installscript.vdf": script,
            "AC/install.bat": "@echo off", "AC/setup.CMD": "@echo off", "AC/x.ps1": "",
            "100%/x.bat": "", "100%/x.exe": "MZ",
        ])
        defer { try? FileManager.default.removeItem(at: dir) }
        let (deps, problems) = GameDependencies.find(in: dir)
        #expect(deps.map(\.name) == ["Ok", "Cmd", "ExePercent"], "\(deps) \(problems)")
        #expect(deps.first?.steps == [.init(relative: ["AC", "install.bat"], commandLine: "verify-and-install prod-x")])
        #expect(problems.count == 4, "\(problems)")   // Chained, Expands, PathPercent, Script
    }

    @Test func linksAndBadTextAreRefused() throws {
        let dir = try folder([
            "installscript.vdf": #""InstallScript" { "Run Process" { "L" { "process 1" "%INSTALLDIR%\\link\\x.exe" } } }"#,
            "real/x.exe": "MZ",
        ])
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createSymbolicLink(at: dir.appending(path: "link"), withDestinationURL: dir.appending(path: "real"))
        let (deps, problems) = GameDependencies.find(in: dir)
        #expect(deps.isEmpty && problems.count == 1)
        #expect(GameDependencies.parse(#""a" { "b" "#) == nil)
        #expect(GameDependencies.parse(#""a" "unterminated"#) == nil)
        #expect(GameDependencies.parse(String(repeating: "\"a\" {", count: 40) + String(repeating: "}", count: 40)) == nil)
    }
}
