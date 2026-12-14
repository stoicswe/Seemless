import CryptoKit
import Foundation

/// UTM's signed Neptune guest graphics driver (`viogpu3d`: the WDDM KMD plus
/// the Triton UMD) as a pinned release asset. Owner decision Q13
/// (2026-12-14, docs/10): the app downloads it on the user's Mac and checks
/// the SHA-256 before use, so Seemless never redistributes it. The same
/// pin is the `neptune-drivers` line of `scripts/versions.lock` (a test
/// checks they match).
public struct GuestDriverRelease: Sendable, Equatable {
    /// Release tag of github.com/utmapp/viogpu-wddm.
    public var tag: String
    public var url: URL
    /// SHA-256 of the asset, lowercase hex (GitHub's published digest).
    public var sha256: String
    public var size: Int64
    /// Folder inside the zip that holds the driver's `.inf`.
    public var archiveFolder: String
    /// Folder name under the install directory (`GuestDrivers` subfolder).
    public var driverFolder: String

    public init(tag: String, url: URL, sha256: String, size: Int64, archiveFolder: String, driverFolder: String) {
        self.tag = tag
        self.url = url
        self.sha256 = sha256
        self.size = size
        self.archiveFolder = archiveFolder
        self.driverFolder = driverFolder
    }

    /// v0.6, the release S2 read the signatures of (docs/01 D12). Bump
    /// deliberately, with scripts/versions.lock.
    public static let pinned = GuestDriverRelease(
        tag: "v0.6",
        url: URL(string: "https://github.com/utmapp/viogpu-wddm/releases/download/v0.6/viogpu3d-arm64x-signed.zip")!,
        sha256: "723131a1d0a8b7f01037b7efe3b6ac7b90f034734460885fba0edd7d8c75425f",
        size: 2_784_710,
        archiveFolder: "drivers/viogpu3d",
        driverFolder: "viogpu3d")

    /// Name of the pin in scripts/versions.lock.
    public static let lockName = "neptune-drivers"
    public static let projectURL = URL(string: "https://github.com/utmapp/viogpu-wddm")!

    /// The same release fetched from another URL (a local fixture server in
    /// tests, the app's Developer settings). The hash still decides.
    public func fetched(from url: URL) -> GuestDriverRelease {
        var r = self
        r.url = url
        return r
    }
}

/// Where downloaded drivers live: `<root>/guest-drivers`, one subfolder per
/// driver plus a hidden `.release` record (which `GuestDrivers.infFiles`
/// skips). `GuestDrivers.locate(supportDirectory:)` looks here.
public struct GuestDriverStore: Sendable, Equatable {
    public var layout: StorageLayout

    public init(layout: StorageLayout) { self.layout = layout }

    public var directory: URL { layout.root.appending(path: "guest-drivers", directoryHint: .isDirectory) }
    var recordFile: URL { directory.appending(path: ".release") }
    /// Partial and finished downloads, before verification.
    var downloads: URL { layout.cache.appending(path: "guest-drivers", directoryHint: .isDirectory) }
    func partFile(_ r: GuestDriverRelease) -> URL { downloads.appending(path: "\(r.sha256).zip.part") }

    /// What was installed, as written after a verified install.
    public struct Record: Codable, Sendable, Equatable {
        public var tag: String
        public var sha256: String
        public var url: String
        public var installed: Date
    }

    public var record: Record? {
        guard let data = try? Data(contentsOf: recordFile) else { return nil }
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return try? d.decode(Record.self, from: data)
    }

    /// The installed drivers when they are exactly `release` (by hash) and
    /// hold the graphics INF; nil otherwise.
    public func installed(_ release: GuestDriverRelease = .pinned) -> GuestDrivers? {
        guard record?.sha256 == release.sha256 else { return nil }
        let d = GuestDrivers(root: directory)
        return d.hasGraphicsDriver ? d : nil
    }

    /// True when the first run should download: nothing was found, or what
    /// was found is this store holding another release. Drivers found
    /// elsewhere (an explicit `--guest-drivers` folder, a developer's `build/`) win.
    public func needsDownload(found: GuestDrivers?, release: GuestDriverRelease = .pinned) -> Bool {
        guard let found else { return true }
        guard found.root.standardizedFileURL.path == directory.standardizedFileURL.path else { return false }
        return installed(release) == nil
    }
}

public struct GuestDriverProgress: Sendable, Equatable {
    public enum Phase: String, Sendable { case downloading, verifying, installing }
    public var phase: Phase
    public var received: Int64
    public var total: Int64

    public var fraction: Double { total > 0 ? min(1, Double(received) / Double(total)) : 0 }
}

public enum GuestDriverDownloadError: Error, Equatable, CustomStringConvertible {
    /// No network, or the host could not be reached.
    case offline(host: String, reason: String)
    case http(status: Int)
    case tooLarge(expected: Int64)
    case sizeMismatch(expected: Int64, got: Int64)
    case hashMismatch(expected: String, got: String)
    case badArchive(String)
    case io(String)

    public var description: String {
        switch self {
        case .offline(let host, let reason):
            "Seemless could not reach \(host) to download the graphics driver (\(reason)). Check that this Mac is online, then try again."
        case .http(let status):
            "The driver download failed: the server answered HTTP \(status)."
        case .tooLarge(let expected):
            "The driver download was larger than the pinned \(expected) bytes, so it was stopped and discarded."
        case .sizeMismatch(let expected, let got):
            "The driver download ended early (\(got) of \(expected) bytes). Try again."
        case .hashMismatch(let expected, let got):
            "The downloaded driver is not the pinned release (SHA-256 \(got), expected \(expected)), so it was discarded and not used."
        case .badArchive(let why):
            "The driver archive could not be unpacked: \(why)."
        case .io(let why):
            "The driver could not be saved: \(why)."
        }
    }

    /// Short reason for an offline-type `URLError`, nil for others.
    static func offlineReason(_ e: URLError) -> String? {
        switch e.code {
        case .notConnectedToInternet: "no internet connection"
        case .networkConnectionLost: "the connection was lost"
        case .cannotFindHost, .dnsLookupFailed: "the server name could not be found"
        case .cannotConnectToHost: "the server could not be reached"
        case .timedOut: "the connection timed out"
        case .internationalRoamingOff, .dataNotAllowed, .callIsActive: "mobile data is not available"
        case .secureConnectionFailed: "a secure connection could not be made"
        default: nil
        }
    }
}

/// Downloads, verifies and installs one `GuestDriverRelease` into a
/// `GuestDriverStore`. The download resumes from a kept partial file (HTTP
/// Range) across attempts and app launches; the archive is used only after
/// its size and SHA-256 match the pin.
public struct GuestDriverInstaller: Sendable {
    public var release: GuestDriverRelease
    public var store: GuestDriverStore
    /// Automatic resumes after a dropped connection within one `install`.
    public var retries = 3
    public var timeout: TimeInterval = 30

    public init(release: GuestDriverRelease = .pinned, store: GuestDriverStore) {
        self.release = release
        self.store = store
    }

    /// Returns the installed drivers. Does nothing when this release is
    /// already installed.
    @discardableResult
    public func install(progress: @escaping @Sendable (GuestDriverProgress) -> Void = { _ in }) async throws -> GuestDrivers {
        if let done = store.installed(release) { return done }
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: store.downloads, withIntermediateDirectories: true)
        } catch { throw GuestDriverDownloadError.io(error.localizedDescription) }
        let part = store.partFile(release)
        try await download(to: part, progress: progress)

        progress(GuestDriverProgress(phase: .verifying, received: release.size, total: release.size))
        let got = try Self.sha256(of: part)
        guard got == release.sha256 else {
            try? fm.removeItem(at: part)
            throw GuestDriverDownloadError.hashMismatch(expected: release.sha256, got: got)
        }

        progress(GuestDriverProgress(phase: .installing, received: release.size, total: release.size))
        let drivers = try installVerified(archive: part)
        try? fm.removeItem(at: part)
        return drivers
    }

    // MARK: Download

    private func download(to part: URL, progress: @escaping @Sendable (GuestDriverProgress) -> Void) async throws {
        var attempt = 0
        while true {
            let have = Self.fileSize(part)
            if have == release.size { return }
            if have > release.size { try? FileManager.default.removeItem(at: part) }
            do {
                try await DriverFetch.run(url: release.url, part: part, expected: release.size,
                                          timeout: timeout, progress: progress)
            } catch let e as URLError {
                if attempt < retries, e.code == .networkConnectionLost || e.code == .timedOut {
                    attempt += 1
                    continue
                }
                if e.code == .cancelled { throw CancellationError() }
                let host = release.url.host() ?? release.url.absoluteString
                if let reason = GuestDriverDownloadError.offlineReason(e) {
                    throw GuestDriverDownloadError.offline(host: host, reason: reason)
                }
                throw GuestDriverDownloadError.io(e.localizedDescription)
            }
            let size = Self.fileSize(part)
            if size == release.size { return }
            // The server closed the response early without an error.
            if size > have, attempt < retries { attempt += 1; continue }
            throw GuestDriverDownloadError.sizeMismatch(expected: release.size, got: size)
        }
    }

    // MARK: Install

    /// Unpacks a verified archive into a scratch folder, checks it holds
    /// the driver and only regular files and folders, then swaps it in.
    func installVerified(archive: URL) throws -> GuestDrivers {
        let fm = FileManager.default
        let scratch = store.downloads.appending(path: "unpack-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? fm.removeItem(at: scratch) }
        do {
            try fm.createDirectory(at: scratch, withIntermediateDirectories: true)
        } catch { throw GuestDriverDownloadError.io(error.localizedDescription) }

        let ditto = Process()
        ditto.executableURL = URL(filePath: "/usr/bin/ditto")
        ditto.arguments = ["-x", "-k", archive.path(percentEncoded: false), scratch.path(percentEncoded: false)]
        ditto.standardOutput = FileHandle.nullDevice
        ditto.standardError = FileHandle.nullDevice
        do { try ditto.run() } catch { throw GuestDriverDownloadError.badArchive(error.localizedDescription) }
        ditto.waitUntilExit()
        guard ditto.terminationStatus == 0 else { throw GuestDriverDownloadError.badArchive("ditto exited \(ditto.terminationStatus)") }

        if let e = fm.enumerator(at: scratch, includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey]) {
            for case let url as URL in e {
                let v = try? url.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey])
                if v?.isRegularFile != true && v?.isDirectory != true {
                    throw GuestDriverDownloadError.badArchive("\(url.lastPathComponent) is not a plain file")
                }
            }
        }
        let source = scratch.appending(path: release.archiveFolder, directoryHint: .isDirectory)
        guard fm.fileExists(atPath: source.appending(path: GuestDrivers.graphicsINF).path(percentEncoded: false)) else {
            throw GuestDriverDownloadError.badArchive("\(release.archiveFolder)/\(GuestDrivers.graphicsINF) is missing")
        }

        let dir = store.directory
        let dest = dir.appending(path: release.driverFolder, directoryHint: .isDirectory)
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try? fm.removeItem(at: store.recordFile)
            if fm.fileExists(atPath: dest.path(percentEncoded: false)) { try fm.removeItem(at: dest) }
            try fm.moveItem(at: source, to: dest)
            let record = GuestDriverStore.Record(tag: release.tag, sha256: release.sha256,
                                                 url: release.url.absoluteString, installed: Date())
            let enc = JSONEncoder()
            enc.dateEncodingStrategy = .iso8601
            enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            try enc.encode(record).write(to: store.recordFile, options: .atomic)
        } catch { throw GuestDriverDownloadError.io(error.localizedDescription) }
        guard let installed = store.installed(release) else {
            throw GuestDriverDownloadError.badArchive("the installed folder has no \(GuestDrivers.graphicsINF)")
        }
        return installed
    }

    // MARK: Helpers

    static func fileSize(_ url: URL) -> Int64 {
        ((try? FileManager.default.attributesOfItem(atPath: url.path(percentEncoded: false)))?[.size] as? NSNumber)?.int64Value ?? 0
    }

    static func sha256(of url: URL) throws -> String {
        guard let h = try? FileHandle(forReadingFrom: url) else { throw GuestDriverDownloadError.io("cannot read \(url.lastPathComponent)") }
        defer { try? h.close() }
        var hasher = SHA256()
        while let chunk = try? h.read(upToCount: 1 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

/// One HTTP GET streamed onto the end of `part`, asking for the missing
/// range when `part` already holds bytes. A 200 answer to a range request
/// starts the file over; 416 discards it.
final class DriverFetch: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    // Touched only on the session's serial delegate queue after `resume()`.
    private let part: URL
    private let expected: Int64
    private let progress: @Sendable (GuestDriverProgress) -> Void
    private var offset: Int64
    private var handle: FileHandle?
    private var failure: Error?
    private var continuation: CheckedContinuation<Void, Error>?

    private init(part: URL, expected: Int64, offset: Int64, progress: @escaping @Sendable (GuestDriverProgress) -> Void) {
        self.part = part
        self.expected = expected
        self.offset = offset
        self.progress = progress
    }

    static func run(url: URL, part: URL, expected: Int64, timeout: TimeInterval,
                    progress: @escaping @Sendable (GuestDriverProgress) -> Void) async throws {
        let have = GuestDriverInstaller.fileSize(part)
        let fetch = DriverFetch(part: part, expected: expected, offset: have, progress: progress)
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeout
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        let session = URLSession(configuration: config, delegate: fetch, delegateQueue: queue)
        defer { session.finishTasksAndInvalidate() }
        var request = URLRequest(url: url)
        if have > 0 { request.setValue("bytes=\(have)-", forHTTPHeaderField: "Range") }
        let task = session.dataTask(with: request)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                queue.addOperation {
                    fetch.continuation = c
                    task.resume()
                }
            }
        } onCancel: {
            task.cancel()
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let fm = FileManager.default
        do {
            switch status {
            case 206 where offset > 0:
                break
            case 200, 206:
                offset = 0
                try? fm.removeItem(at: part)
            case 416:
                try? fm.removeItem(at: part)
                throw GuestDriverDownloadError.http(status: status)
            default:
                throw GuestDriverDownloadError.http(status: status)
            }
            if !fm.fileExists(atPath: part.path(percentEncoded: false)) {
                guard fm.createFile(atPath: part.path(percentEncoded: false), contents: nil) else {
                    throw GuestDriverDownloadError.io("cannot create \(part.lastPathComponent)")
                }
            }
            let h = try FileHandle(forWritingTo: part)
            try h.seekToEnd()
            handle = h
            progress(GuestDriverProgress(phase: .downloading, received: offset, total: expected))
            completionHandler(.allow)
        } catch {
            failure = error
            completionHandler(.cancel)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard failure == nil, let handle else { return }
        if offset + Int64(data.count) > expected {
            failure = GuestDriverDownloadError.tooLarge(expected: expected)
            try? handle.close()
            self.handle = nil
            try? FileManager.default.removeItem(at: part)
            dataTask.cancel()
            return
        }
        do {
            try handle.write(contentsOf: data)
            offset += Int64(data.count)
            progress(GuestDriverProgress(phase: .downloading, received: offset, total: expected))
        } catch {
            failure = GuestDriverDownloadError.io(error.localizedDescription)
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        try? handle?.synchronize()
        try? handle?.close()
        handle = nil
        let c = continuation
        continuation = nil
        if let failure { c?.resume(throwing: failure) } else if let error { c?.resume(throwing: error) } else { c?.resume() }
    }
}
