import Foundation
import Network
import Testing
@testable import SeemlessKit

/// A one-file HTTP/1.1 server on 127.0.0.1 for the driver download tests:
/// no real network. Answers Range requests with 206, and can drop the first
/// response part-way, ignore Range, or answer with a fixed status.
final class FixtureHTTPServer: @unchecked Sendable {
    struct Behaviour {
        var dropFirstResponseAfter: Int?
        var ignoreRange = false
        var status: Int?
    }

    let body: Data
    private let behaviour: Behaviour
    private let listener: NWListener
    private let queue = DispatchQueue(label: "fixture-http")
    private let lock = NSLock()
    private var ranges: [String?] = []
    private var served = 0
    private(set) var port: UInt16 = 0

    /// The Range header of each request, in order (nil: none).
    var requestRanges: [String?] { lock.withLock { ranges } }

    var url: URL { URL(string: "http://127.0.0.1:\(port)/viogpu3d-arm64x-signed.zip")! }

    init(body: Data, behaviour: Behaviour = Behaviour()) throws {
        self.body = body
        self.behaviour = behaviour
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: params)
    }

    func start() async throws {
        listener.newConnectionHandler = { [weak self] c in self?.accept(c) }
        let port: UInt16 = try await withCheckedThrowingContinuation { cont in
            let once = OnceFlag()
            listener.stateUpdateHandler = { [listener] state in
                switch state {
                case .ready: if once.take() { cont.resume(returning: listener.port?.rawValue ?? 0) }
                case .failed(let e): if once.take() { cont.resume(throwing: e) }
                default: break
                }
            }
            listener.start(queue: queue)
        }
        self.port = port
    }

    func stop() { listener.cancel() }

    private func accept(_ c: NWConnection) {
        c.start(queue: queue)
        read(c, buffer: Data())
    }

    private func read(_ c: NWConnection, buffer: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, done, error in
            guard let self else { return }
            var buffer = buffer
            if let data { buffer.append(data) }
            if let end = buffer.range(of: Data("\r\n\r\n".utf8)) {
                self.respond(c, head: String(decoding: buffer[..<end.lowerBound], as: UTF8.self))
            } else if done || error != nil {
                c.cancel()
            } else {
                self.read(c, buffer: buffer)
            }
        }
    }

    private func respond(_ c: NWConnection, head: String) {
        var range: String?
        for line in head.split(separator: "\r\n").dropFirst() {
            let parts = line.split(separator: ":", maxSplits: 1)
            if parts.count == 2, parts[0].lowercased() == "range" {
                range = parts[1].trimmingCharacters(in: .whitespaces)
            }
        }
        let index: Int = lock.withLock {
            ranges.append(range)
            served += 1
            return served
        }
        if let status = behaviour.status {
            send(c, "HTTP/1.1 \(status) Fixture\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", Data(), drop: nil)
            return
        }
        var start = 0
        if !behaviour.ignoreRange, let range, range.hasPrefix("bytes="), range.hasSuffix("-"),
           let s = Int(range.dropFirst(6).dropLast()) {
            start = s
        }
        if start >= body.count, start > 0 {
            send(c, "HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */\(body.count)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", Data(), drop: nil)
            return
        }
        let slice = body[start...]
        let head = start > 0
            ? "HTTP/1.1 206 Partial Content\r\nContent-Range: bytes \(start)-\(body.count - 1)/\(body.count)\r\nContent-Length: \(slice.count)\r\nContent-Type: application/zip\r\nConnection: close\r\n\r\n"
            : "HTTP/1.1 200 OK\r\nContent-Length: \(slice.count)\r\nContent-Type: application/zip\r\nConnection: close\r\n\r\n"
        send(c, head, Data(slice), drop: index == 1 ? behaviour.dropFirstResponseAfter : nil)
    }

    private func send(_ c: NWConnection, _ head: String, _ payload: Data, drop: Int?) {
        var out = Data(head.utf8)
        if let drop {
            out.append(payload.prefix(drop))
            c.send(content: out, completion: .contentProcessed { [queue] _ in
                // Reset instead of a clean close, as a dropped link looks;
                // a moment later, so the client has read the bytes.
                queue.asyncAfter(deadline: .now() + 0.3) { c.forceCancel() }
            })
        } else {
            out.append(payload)
            c.send(content: out, isComplete: true, completion: .contentProcessed { _ in c.cancel() })
        }
    }
}

private final class OnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var used = false
    func take() -> Bool { lock.withLock { defer { used = true }; return !used } }
}

private final class ProgressLog: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [GuestDriverProgress] = []
    func add(_ p: GuestDriverProgress) { lock.withLock { items.append(p) } }
    var all: [GuestDriverProgress] { lock.withLock { items } }
}

@Suite struct GuestDriverDownloadTests {
    /// A zip shaped like UTM's release (`drivers/viogpu3d/…`), plus its pin.
    struct Fixture {
        var dir: URL
        var zip: Data
        var release: GuestDriverRelease
        var store: GuestDriverStore
    }

    func makeFixture(withINF: Bool = true, filler: Int = 300_000) throws -> Fixture {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appending(path: "seemless-drvdl-\(UUID().uuidString)", directoryHint: .isDirectory)
        let tree = dir.appending(path: "tree/drivers/viogpu3d", directoryHint: .isDirectory)
        try fm.createDirectory(at: tree, withIntermediateDirectories: true)
        if withINF { try Data("[Version]\r\nClass=Display\r\n".utf8).write(to: tree.appending(path: "viogpu3d.inf")) }
        // Incompressible filler so the download takes several chunks.
        var rng = SystemRandomNumberGenerator()
        try Data((0..<filler).map { _ in UInt8.random(in: 0...255, using: &rng) }).write(to: tree.appending(path: "viogpu3d.sys"))
        let zipURL = dir.appending(path: "fixture.zip")
        let ditto = Process()
        ditto.executableURL = URL(filePath: "/usr/bin/ditto")
        ditto.arguments = ["-c", "-k", "--norsrc", dir.appending(path: "tree").path(percentEncoded: false), zipURL.path(percentEncoded: false)]
        try ditto.run()
        ditto.waitUntilExit()
        let zip = try Data(contentsOf: zipURL)
        let sha = try GuestDriverInstaller.sha256(of: zipURL)
        let release = GuestDriverRelease(tag: "fixture", url: URL(string: "http://127.0.0.1:1/x.zip")!, sha256: sha,
                                         size: Int64(zip.count), archiveFolder: "drivers/viogpu3d", driverFolder: "viogpu3d")
        let store = GuestDriverStore(layout: StorageLayout(root: dir.appending(path: "root", directoryHint: .isDirectory)))
        return Fixture(dir: dir, zip: zip, release: release, store: store)
    }

    func server(_ f: Fixture, _ b: FixtureHTTPServer.Behaviour = .init()) async throws -> FixtureHTTPServer {
        let s = try FixtureHTTPServer(body: f.zip, behaviour: b)
        try await s.start()
        return s
    }

    // MARK: Pin

    @Test func pinMatchesVersionsLock() throws {
        let repo = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let lock = try String(contentsOf: repo.appending(path: "scripts/versions.lock"), encoding: .utf8)
        let line = try #require(lock.split(separator: "\n").first { $0.hasPrefix(GuestDriverRelease.lockName + " ") })
        let fields = line.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        let pin = GuestDriverRelease.pinned
        #expect(fields == [GuestDriverRelease.lockName, pin.url.absoluteString, pin.tag, pin.sha256])
        #expect(pin.sha256.wholeMatch(of: /[0-9a-f]{64}/) != nil)
        #expect(pin.url.scheme == "https")
        #expect(pin.url.absoluteString.hasPrefix(GuestDriverRelease.projectURL.absoluteString + "/releases/download/\(pin.tag)/"))
        #expect(pin.size > 0)
    }

    // MARK: Download, verify, install

    @Test func downloadsVerifiesAndInstalls() async throws {
        let f = try makeFixture()
        defer { try? FileManager.default.removeItem(at: f.dir) }
        let s = try await server(f)
        defer { s.stop() }
        let log = ProgressLog()
        let drivers = try await GuestDriverInstaller(release: f.release.fetched(from: s.url), store: f.store)
            .install { log.add($0) }

        #expect(drivers.root.standardizedFileURL == f.store.directory.standardizedFileURL)
        #expect(drivers.driverNames == ["viogpu3d"])
        #expect(f.store.installed(f.release) != nil)
        #expect(f.store.record?.sha256 == f.release.sha256)
        #expect(s.requestRanges == [nil])
        // Nothing left behind but the install.
        #expect(!FileManager.default.fileExists(atPath: f.store.partFile(f.release).path(percentEncoded: false)))
        let phases = log.all.map(\.phase)
        #expect(phases.first == .downloading)
        #expect(Array(phases.suffix(2)) == [.verifying, .installing])
        #expect(log.all.last { $0.phase == .downloading }?.received == f.release.size)

        // The lookup the app and installs use finds it.
        let found = GuestDrivers.locate(supportDirectory: f.store.directory,
                                        executable: URL(filePath: "/nonexistent/x"),
                                        currentDirectory: URL(filePath: "/nonexistent"))
        #expect(found == drivers)
        #expect(!f.store.needsDownload(found: found, release: f.release))
    }

    @Test func alreadyInstalledMakesNoRequest() async throws {
        let f = try makeFixture()
        defer { try? FileManager.default.removeItem(at: f.dir) }
        let s = try await server(f)
        defer { s.stop() }
        let installer = GuestDriverInstaller(release: f.release.fetched(from: s.url), store: f.store)
        try await installer.install()
        try await installer.install()
        #expect(s.requestRanges.count == 1)
    }

    @Test func resumesAfterADroppedConnection() async throws {
        let f = try makeFixture()
        defer { try? FileManager.default.removeItem(at: f.dir) }
        let s = try await server(f, .init(dropFirstResponseAfter: 100_000))
        defer { s.stop() }
        try await GuestDriverInstaller(release: f.release.fetched(from: s.url), store: f.store).install()
        #expect(f.store.installed(f.release) != nil)
        let ranges = s.requestRanges
        #expect(ranges.count == 2)
        #expect(ranges.first == .some(nil))
        let resumedAt = try #require(ranges.last??.dropFirst(6).dropLast()).flatMap { Int($0) }
        #expect(resumedAt != nil && resumedAt! > 0 && resumedAt! <= 100_000)
    }

    @Test func resumesFromAKeptPartialFile() async throws {
        let f = try makeFixture()
        defer { try? FileManager.default.removeItem(at: f.dir) }
        let part = f.store.partFile(f.release)
        try FileManager.default.createDirectory(at: part.deletingLastPathComponent(), withIntermediateDirectories: true)
        try f.zip.prefix(12_345).write(to: part)
        let s = try await server(f)
        defer { s.stop() }
        try await GuestDriverInstaller(release: f.release.fetched(from: s.url), store: f.store).install()
        #expect(s.requestRanges == ["bytes=12345-"])
        #expect(f.store.installed(f.release) != nil)
    }

    @Test func serverIgnoringRangeStartsOver() async throws {
        let f = try makeFixture()
        defer { try? FileManager.default.removeItem(at: f.dir) }
        let part = f.store.partFile(f.release)
        try FileManager.default.createDirectory(at: part.deletingLastPathComponent(), withIntermediateDirectories: true)
        try f.zip.prefix(5_000).write(to: part)
        let s = try await server(f, .init(ignoreRange: true))
        defer { s.stop() }
        try await GuestDriverInstaller(release: f.release.fetched(from: s.url), store: f.store).install()
        #expect(s.requestRanges == ["bytes=5000-"])
        #expect(f.store.installed(f.release) != nil)
    }

    // MARK: Failures

    @Test func wrongHashIsDiscardedAndNotInstalled() async throws {
        let f = try makeFixture()
        defer { try? FileManager.default.removeItem(at: f.dir) }
        let s = try await server(f)
        defer { s.stop() }
        var release = f.release.fetched(from: s.url)
        release.sha256 = String(repeating: "0", count: 64)
        await #expect(throws: GuestDriverDownloadError.hashMismatch(expected: release.sha256, got: f.release.sha256)) {
            try await GuestDriverInstaller(release: release, store: f.store).install()
        }
        #expect(!FileManager.default.fileExists(atPath: f.store.partFile(release).path(percentEncoded: false)))
        #expect(!FileManager.default.fileExists(atPath: f.store.directory.path(percentEncoded: false)))
        #expect(f.store.installed(release) == nil)
    }

    @Test func offlineGivesAClearError() async throws {
        let f = try makeFixture()
        defer { try? FileManager.default.removeItem(at: f.dir) }
        // Nothing listens on port 1.
        let release = f.release.fetched(from: URL(string: "http://127.0.0.1:1/viogpu3d.zip")!)
        do {
            try await GuestDriverInstaller(release: release, store: f.store).install()
            Issue.record("expected an error")
        } catch let e as GuestDriverDownloadError {
            guard case .offline(let host, _) = e else { Issue.record("got \(e)"); return }
            #expect(host == "127.0.0.1")
            #expect(e.description.contains("Check that this Mac is online"))
        }
        #expect(f.store.installed(release) == nil)
    }

    @Test func offlineReasons() {
        #expect(GuestDriverDownloadError.offlineReason(URLError(.notConnectedToInternet)) == "no internet connection")
        #expect(GuestDriverDownloadError.offlineReason(URLError(.cannotFindHost)) != nil)
        #expect(GuestDriverDownloadError.offlineReason(URLError(.badURL)) == nil)
    }

    @Test func httpErrorIsReported() async throws {
        let f = try makeFixture()
        defer { try? FileManager.default.removeItem(at: f.dir) }
        let s = try await server(f, .init(status: 404))
        defer { s.stop() }
        await #expect(throws: GuestDriverDownloadError.http(status: 404)) {
            try await GuestDriverInstaller(release: f.release.fetched(from: s.url), store: f.store).install()
        }
    }

    @Test func largerThanPinnedIsStopped() async throws {
        let f = try makeFixture()
        defer { try? FileManager.default.removeItem(at: f.dir) }
        let s = try await server(f)
        defer { s.stop() }
        var release = f.release.fetched(from: s.url)
        release.size = 1_000
        await #expect(throws: GuestDriverDownloadError.tooLarge(expected: 1_000)) {
            try await GuestDriverInstaller(release: release, store: f.store).install()
        }
        #expect(!FileManager.default.fileExists(atPath: f.store.partFile(release).path(percentEncoded: false)))
    }

    @Test func archiveWithoutTheDriverIsRejected() async throws {
        let f = try makeFixture(withINF: false)
        defer { try? FileManager.default.removeItem(at: f.dir) }
        let s = try await server(f)
        defer { s.stop() }
        do {
            try await GuestDriverInstaller(release: f.release.fetched(from: s.url), store: f.store).install()
            Issue.record("expected an error")
        } catch let e as GuestDriverDownloadError {
            guard case .badArchive = e else { Issue.record("got \(e)"); return }
        }
        #expect(f.store.installed(f.release) == nil)
    }

    // MARK: When to download

    @Test func needsDownloadOnlyWithoutOtherDrivers() throws {
        let f = try makeFixture()
        defer { try? FileManager.default.removeItem(at: f.dir) }
        #expect(f.store.needsDownload(found: nil, release: f.release))
        // A developer's or an explicit (--guest-drivers) folder wins.
        #expect(!f.store.needsDownload(found: GuestDrivers(root: URL(filePath: "/elsewhere")), release: f.release))
        // This store holding an older release (no record for this hash).
        let old = f.store.directory.appending(path: "viogpu3d")
        try FileManager.default.createDirectory(at: old, withIntermediateDirectories: true)
        try Data().write(to: old.appending(path: "viogpu3d.inf"))
        let found = GuestDrivers(root: f.store.directory)
        #expect(found.hasGraphicsDriver)
        #expect(f.store.needsDownload(found: found, release: f.release))
        // The hidden record is not counted as a driver.
        try Data("{}".utf8).write(to: f.store.recordFile)
        #expect(found.driverNames == ["viogpu3d"])
    }
}
