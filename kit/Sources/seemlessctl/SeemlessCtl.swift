import ArgumentParser
import Foundation
import IOSurface
import SeemlessKit

@main
struct SeemlessCtl: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "seemlessctl",
        abstract: "Headless control of the Seemless Windows runtime.",
        version: Seemless.version,
        subcommands: [VMCommand.self, ImageCommand.self, DiskCommand.self, StackCommand.self, AgentCommand.self, ToolsCommand.self,
                      MockAgentCommand.self, ScreenshotCommand.self, DisplayCommand.self, BenchCommand.self, DriversCommand.self, ZenCommand.self, DeveloperCommand.self, FineWineCommand.self, GameDiskCommand.self, Paths.self]
    )
}

/// Options shared by commands that act on one VM.
struct VMSelection: ParsableArguments {
    @Option(name: .long, help: "VM name.")
    var name = "default"

    @Option(name: .long, help: ArgumentHelp("Storage root (default: ~/Library/Application Support/Seemless).", valueName: "dir"))
    var root: String?

    @OptionGroup var stackLocation: StackLocation

    var layout: StorageLayout {
        root.map { StorageLayout(root: URL(filePath: $0, directoryHint: .isDirectory)) } ?? .default
    }

    func stack() throws -> HostStack {
        let stack = try stackLocation.locate()
        let missing = stack.missingFiles()
        guard missing.isEmpty else { throw ValidationError("host stack incomplete, missing: \(missing.joined(separator: ", "))") }
        return stack
    }

    func store() throws -> VMStore { VMStore(layout: layout, stack: try stack()) }
    var files: VMFiles { VMFiles(directory: layout.vm(named: name)) }

    func remote() throws -> VMRemote {
        guard let remote = VMRemote.attach(files) else { throw ValidationError("VM '\(name)' is not running") }
        return remote
    }

    func requireStopped() throws {
        if VMRemote.attach(files) != nil { throw ValidationError("VM '\(name)' is running; stop it first") }
    }
}

/// `--prefix`: where the host stack (QEMU, swtpm, firmware) lives. Replaces
/// the old `SEEMLESS_PREFIX` variable: nothing is read from the environment
/// (docs/01 D17).
struct StackLocation: ParsableArguments {
    @Option(help: ArgumentHelp("Host stack prefix (QEMU, swtpm, firmware). Default: the app bundle's, else build/prefix in the repository.",
                               valueName: "dir"))
    var prefix: String?

    func locate() throws -> HostStack {
        guard let stack = HostStack.locate(explicit: prefix.map { URL(filePath: $0, directoryHint: .isDirectory) }) else {
            throw ValidationError("host stack not found: pass --prefix <dir> or run scripts/build-deps.sh all")
        }
        return stack
    }
}

/// `--image-assets`: the image/ folder (unattend, recipes, WinPE scripts).
/// Replaces `SEEMLESS_IMAGE_ASSETS` (D17).
struct ImageAssetsLocation: ParsableArguments {
    @Option(help: ArgumentHelp("Image assets folder (unattend, recipes, WinPE scripts). Default: the app bundle's, else image/ in the repository.",
                               valueName: "dir"))
    var imageAssets: String?

    /// nil when nothing is found (callers that can do without it).
    var found: ImageAssets? { ImageAssets.locate(explicit: imageAssets.map { URL(filePath: $0, directoryHint: .isDirectory) }) }

    func resolve() throws -> ImageAssets {
        guard let a = found else {
            throw ValidationError("image assets not found: pass --image-assets <dir> or run from the repository")
        }
        return a
    }
}

// MARK: - agent

/// Where to reach an agent: a socket path, or a running VM's agent chardev.
struct AgentTarget: ParsableArguments {
    @Option(help: ArgumentHelp("Agent socket (e.g. one served by `seemlessctl mock-agent`). Default: the VM's.", valueName: "path"))
    var socket: String?

    @OptionGroup var vm: VMSelection

    @Option(help: "Seconds to wait for the agent's Hello.")
    var timeout: Double = 10

    func connect() async throws -> AgentClient {
        let url: URL
        if let socket {
            url = URL(filePath: socket)
        } else {
            guard let remote = VMRemote.attach(vm.files) else { throw ValidationError("VM '\(vm.name)' is not running") }
            url = remote.record.run.agentSocket
        }
        var options = AgentClient.Options(capabilities: [AgentHandshake.Capability.core, AgentHandshake.Capability.system,
                                                         AgentHandshake.Capability.windows, AgentHandshake.Capability.apps,
                                                         AgentHandshake.Capability.clipboard, AgentHandshake.Capability.atlas,
                                                         AgentHandshake.Capability.notifications, AgentHandshake.Capability.process])
        options.helloTimeout = .milliseconds(Int(timeout * 1000))
        return try await AgentClient.connect(socket: url, options: options, connectTimeout: .seconds(2))
    }
}

struct AgentCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "agent",
        abstract: "Talk to the guest agent (docs/06).",
        subcommands: [Hello.self, Info.self, Windows.self, Atlas.self, HitTest.self, Icon.self, Programs.self, AgentLaunchCommand.self, Notifications.self, Activate.self, Deactivate.self, Close.self, Sync.self, Shutdown.self])

    struct Hello: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Exchange Hello and print what was negotiated.")
        @OptionGroup var target: AgentTarget
        func run() async throws {
            let client = try await target.connect()
            defer { Task { await client.close() } }
            guard let n = await client.negotiated else { return }
            print("agent:        \(n.peerBuild)")
            print("protocol:     \(n.peerMajor).\(n.peerMinor) (host \(AgentHandshake.protocolMajor).\(AgentHandshake.protocolMinor))")
            print("capabilities: \(n.capabilities.joined(separator: ", "))")
        }
    }

    struct Info: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Print GuestInfo (Windows build, drivers, agent version, GPU, Microsoft runtimes).")
        @OptionGroup var target: AgentTarget
        func run() async throws {
            let client = try await target.connect()
            defer { Task { await client.close() } }
            let info = try await client.guestInfo()
            print("windows:  \(info.osBuild)")
            print("agent:    \(info.agentVersion)")
            print("gpu:      \(info.gpuAdapter)")
            for d in info.driverVersions { print("driver:   \(d.name) \(d.version)") }
            for r in info.runtimes {
                let state: String
                switch r.state {
                case .installed: state = "installed"
                case .pending: state = "pending"
                case .installing: state = "installing"
                case .failed: state = "FAILED"
                default: state = "?"
                }
                let detail = r.detail.isEmpty ? "" : " (\(r.detail))"
                print("runtime:  \(r.name) \(state)\(r.version.isEmpty ? "" : " " + r.version)\(detail)")
            }
        }
    }

    struct HitTest: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "hittest",
            abstract: "Ask the guest what part of a window is at a guest screen point (WM_NCHITTEST code; 1 client, 2 caption).")
        @OptionGroup var target: AgentTarget
        @Option(help: "Window id, as `agent windows` prints it.") var id: UInt64
        @Argument(help: "Guest screen x, then y (pixels).") var point: [Int32]

        func validate() throws {
            guard point.count == 2 else { throw ValidationError("give x and y") }
        }

        func run() async throws {
            let client = try await target.connect()
            defer { Task { await client.close() } }
            let reply = try await client.request(.hitTest(.with {
                $0.id = id
                $0.point = .with { $0.x = point[0]; $0.y = point[1] }
            }))
            guard case .hitTestResult(let r)? = reply.body else { throw ValidationError("unexpected reply") }
            print("\(r.code) \(ZenHitArea(hitTestCode: r.code))")
        }
    }

    struct Icon: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Fetch a window's program icon (GetIcon, WP6.8b), check it as app hosts do, and save it as a PNG.",
            discussion: "Prints the app key, the Mac name its host gets, and the PNG's size. While this runs it holds the VM's agent channel.")
        @OptionGroup var target: AgentTarget
        @Option(help: "Window id, as `agent windows` prints it.") var id: UInt64
        @Option(help: "32, 64 or 256 pixels.") var size: UInt32 = AppHostIcon.requestSize
        @Option(help: "Where to save the PNG (optional).") var out: String?

        func run() async throws {
            let client = try await target.connect()
            defer { Task { await client.close() } }
            // The snapshot that follows Hello; the stream keeps running (ending it closes the client).
            let (snapshots, found) = AsyncStream.makeStream(of: ZenWindowModel.self)
            let reader = Task {
                var model = ZenWindowModel(bounds: GuestRect(x: -65_536, y: -65_536, width: 131_072, height: 131_072))
                for await env in client.events {
                    guard let body = env.body else { continue }
                    _ = model.apply(body)
                    if case .windowSnapshot = body { found.yield(model) }
                }
                found.finish()
            }
            defer { reader.cancel() }
            let timer = Task { try? await Task.sleep(for: .seconds(5)); found.finish() }
            var first: ZenWindowModel?
            for await m in snapshots { first = m; break }
            timer.cancel()
            guard let model = first else { throw ValidationError("no WindowSnapshot within 5 s") }
            guard let w = model.windows[id] else { throw ValidationError("no window \(id) in the snapshot") }
            guard w.iconID != 0 else { throw ValidationError("window \(id) has no icon id") }
            let reply = try await client.request(.getIcon(.with { $0.iconID = w.iconID; $0.size = size }), timeout: .seconds(5))
            guard case .iconImage(let icon)? = reply.body, icon.iconID == w.iconID else { throw ValidationError("unexpected reply \(reply.bodyName)") }
            let image = try AppHostIcon.decode(png: icon.png)
            print("\(w.appKey) -> \"\(AppHostIdentity.displayName(forAppKey: w.appKey))\": \(image.width)x\(image.height) PNG, \(icon.png.count) bytes")
            if let out {
                try icon.png.write(to: URL(fileURLWithPath: out))
                print("saved \(out)")
            }
        }
    }

    struct Programs: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "List the Windows programs installed in the guest (ListApps, agent 0.0.13), or start one.",
            discussion: """
                Prints one line per program: S (Store app) or - , the icon id, the name and the agent's key. \
                --launch takes a key or a name (case ignored) from the list. --icons fetches every icon, \
                checks it as the app does, and saves it as <dir>/<icon id>.png. While this runs it holds the \
                VM's agent channel.
                """)
        @OptionGroup var target: AgentTarget
        @Option(help: "Start this program: its key or its name.") var launch: String?
        @Option(help: "Save every program's icon into this folder.") var icons: String?
        @Option(help: "Only programs whose name contains these words.") var search: String = ""

        func run() async throws {
            let client = try await target.connect()
            defer { Task { await client.close() } }
            guard let n = await client.negotiated, n.capabilities.contains(AgentHandshake.Capability.apps) else {
                throw ValidationError("the agent does not offer apps.v1 (no session agent signed in, or tools older than 0.0.13)")
            }
            let start = ContinuousClock.now
            let (all, rejected) = try await GuestPrograms.list(client)
            let took = ContinuousClock.now - start
            let programs = GuestPrograms.filter(all, query: search)
            if let launch {
                let wanted = programs.first { $0.key == launch }
                    ?? programs.first { $0.key.caseInsensitiveCompare(launch) == .orderedSame || $0.name.caseInsensitiveCompare(launch) == .orderedSame }
                guard let p = wanted else { throw ValidationError("no program \"\(launch)\" in the list") }
                let t0 = ContinuousClock.now
                try await GuestPrograms.launch(client, key: p.key)
                print("launched \(p.name) (\(p.key)) in \((ContinuousClock.now - t0).formatted(.units(allowed: [.milliseconds])))")
                return
            }
            for p in programs {
                print("\(p.isStoreApp ? "S" : "-") \(String(format: "%016llx", p.iconID))  \(p.name)  [\(p.key)]")
            }
            print("\(programs.count) of \(all.count) programs in \(took.formatted(.units(allowed: [.milliseconds])))\(rejected > 0 ? "; rejected by host validation: \(rejected)" : "")")
            guard let icons else { return }
            let cache = GuestProgramIconCache(directory: URL(fileURLWithPath: icons))
            var ok = 0
            var failed: [String] = []
            let t0 = ContinuousClock.now
            for p in programs where p.iconID != 0 {
                do {
                    try cache.store(try await GuestPrograms.iconPNG(client, iconID: p.iconID), for: p.iconID)
                    ok += 1
                } catch {
                    failed.append("\(p.name): \(error)")
                }
            }
            print("icons: \(ok) saved, \(failed.count) failed in \((ContinuousClock.now - t0).formatted(.units(allowed: [.milliseconds]))) -> \(cache.directory.path(percentEncoded: false))")
            for f in failed.prefix(20) { print("  \(f)") }
        }
    }

    struct Notifications: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "List the guest's Windows notifications (notifications.v1), then follow them as the app would post them.",
            discussion: """
                Prints Windows' notification access and every toast in the notification centre: its id, age, \
                sender (name, AUMID, program key) and text, after the host's checks. With --follow it then prints \
                what the app would do: `post` (a new Mac notification), `withdraw` (the toast left Windows), and \
                refusals (validation, duplicates, rate limit). --activate opens a toast's sender in the guest and \
                removes the toast, as a click on the Mac notification does; --dismiss only removes it. While this \
                runs it holds the VM's agent channel.
                """)
        @OptionGroup var target: AgentTarget
        @Option(help: "Seconds to keep following after the list (0: list only).") var follow: Double = 0
        @Option(help: "Open this toast's sender in the guest and remove the toast (its id).") var activate: UInt64?
        @Option(help: "Remove this toast from Windows' notification centre (its id).") var dismiss: UInt64?
        @Option(help: "Save each toast's sender icon (GetIcon, 64 px) into this folder as <id>.png.") var icons: String?

        func run() async throws {
            setvbuf(stdout, nil, _IOLBF, 0) // --follow output reaches a log file as it happens
            let client = try await target.connect()
            defer { Task { await client.close() } }
            guard let n = await client.negotiated, n.capabilities.contains(AgentHandshake.Capability.notifications) else {
                throw ValidationError("the agent does not offer notifications.v1 (no session agent signed in, or tools older than the notifications build)")
            }
            let t0 = ContinuousClock.now
            let watch = try await GuestNotifications.watch(client)
            let took = ContinuousClock.now - t0
            let detail = watch.detail.isEmpty ? "" : " (\(watch.detail))"
            print("access: \(GuestNotifications.describe(watch.access))\(detail); \(watch.notifications.count) notifications in \(took.formatted(.units(allowed: [.milliseconds])))")
            var listed: [GuestNotification] = []
            for raw in watch.notifications {
                do {
                    let v = try GuestNotifications.validate(raw)
                    listed.append(v)
                    print(Self.line(v))
                } catch {
                    print("! \(raw.id): refused: \(error)")
                }
            }
            if let icons {
                try FileManager.default.createDirectory(atPath: icons, withIntermediateDirectories: true)
                var fetched: [UInt64: String] = [:] // one GetIcon per sender, not per toast
                for v in listed where v.iconID != 0 {
                    if let seen = fetched[v.iconID] { print("icon \(v.id): same as \(seen)"); continue }
                    fetched[v.iconID] = "\(v.id)"
                    do {
                        let reply = try await client.request(.getIcon(.with { $0.iconID = v.iconID; $0.size = 64 }), timeout: .seconds(5))
                        guard case .iconImage(let icon)? = reply.body, icon.iconID == v.iconID else { throw ValidationError("unexpected reply \(reply.bodyName)") }
                        _ = try AppHostIcon.decode(png: icon.png)
                        let url = URL(fileURLWithPath: icons).appending(path: "\(v.id).png")
                        try icon.png.write(to: url)
                        print("icon \(v.id): \(icon.png.count) bytes -> \(url.path(percentEncoded: false))")
                    } catch {
                        print("icon \(v.id): \(error)")
                    }
                }
            }
            if let id = activate {
                let t = ContinuousClock.now
                try await GuestNotifications.activate(client, id: id)
                print("activated \(id) in \((ContinuousClock.now - t).formatted(.units(allowed: [.milliseconds])))")
            }
            if let id = dismiss {
                try await GuestNotifications.dismiss(client, id: id)
                print("dismissed \(id)")
            }
            guard follow > 0 else { return }
            // From here on the app's rules: what is listed now is the baseline.
            var center = GuestNotificationCenter()
            _ = center.list(watch, now: Date().addingTimeInterval(3600))
            let timer = Task { try? await Task.sleep(for: .milliseconds(Int(follow * 1000))); await client.close() }
            defer { timer.cancel() }
            print("following for \(Int(follow)) s…")
            for await env in client.events {
                let (rejected, limited, dupes) = (center.rejected, center.rateLimited, center.duplicates)
                let changes: [GuestNotificationCenter.Change]
                switch env.body {
                case .notification(let raw): changes = center.added(raw)
                case .notificationRemoved(let r): changes = center.removed(r.id)
                default: continue
                }
                for c in changes {
                    switch c {
                    case .post(let v): print("post \(Self.line(v))")
                    case .withdraw(let id): print("withdraw \(id)")
                    case .dismissInGuest(let id): print("dismiss \(id) (AutoPlay for a Seemless drive; the app dismisses these)")
                    }
                }
                if center.rejected > rejected { print("refused by host validation (\(center.rejected) so far)") }
                if center.rateLimited > limited { print("not posted: rate limit (\(center.rateLimited) so far)") }
                if center.duplicates > dupes { print("not posted: duplicate (\(center.duplicates) so far)") }
            }
        }

        static func line(_ v: GuestNotification) -> String {
            let age = max(0, Int(Date().timeIntervalSince(v.created)))
            let body = v.body.replacingOccurrences(of: "\n", with: " / ")
            let program = v.programKey.isEmpty ? "" : " program=\(v.programKey)"
            return "\(v.id)  \(age)s ago  \(v.programName) [\(v.appKey)]\(program) icon=\(String(format: "%016llx", v.iconID))\(v.imagePNG.map { " logo=\($0.count)B" } ?? "")\n    \(v.title)\(body.isEmpty ? "" : " — " + body)"
        }
    }

    struct Activate: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Make a window the guest's foreground window (Activate, WP5.3), as Zen does before a click.",
            discussion: "Prints the time the agent took. The agent's log (%LOCALAPPDATA%\\Seemless\\logs\\agent.log) names the method that worked.")
        @OptionGroup var target: AgentTarget
        @Option(help: "Window id, as `agent windows` prints it.") var id: UInt64

        func run() async throws {
            let client = try await target.connect()
            defer { Task { await client.close() } }
            let start = ContinuousClock.now
            let reply = try await client.request(.activate(.with { $0.id = id }), timeout: .seconds(2))
            let took = ContinuousClock.now - start
            guard case .activated(let a)? = reply.body else { throw ValidationError("unexpected reply \(reply.bodyName)") }
            print("activated \(a.id) in \(took.formatted(.units(allowed: [.milliseconds])))")
        }
    }

    struct Close: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Close guest windows (WindowCommand close, WM_CLOSE), as Zen's close button does.")
        @OptionGroup var target: AgentTarget
        @Option(help: "Window id, as `agent windows` prints it (repeatable).") var id: [UInt64]

        func run() async throws {
            guard !id.isEmpty else { throw ValidationError("give at least one --id") }
            let client = try await target.connect()
            defer { Task { await client.close() } }
            for i in id {
                let reply = try await client.request(.windowCommand(.with { $0.id = i; $0.cmd = .close }), timeout: .seconds(2))
                print("close \(i): \(reply.bodyName)")
            }
        }
    }

    struct Deactivate: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Move the guest's foreground to the agent's hidden window (Deactivate, WP5.3), as Zen does when a Mac app takes focus.")
        @OptionGroup var target: AgentTarget

        func run() async throws {
            let client = try await target.connect()
            defer { Task { await client.close() } }
            _ = try await client.request(.deactivate(Seemless_V1_Deactivate()), timeout: .seconds(2))
            print("deactivated")
        }
    }

    struct Windows: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Print the guest's window list (windows.v1, WP5.2), then follow changes.",
            discussion: "Lines start with * for windows Zen shows as their own Mac window. While this runs it holds the VM's agent channel (Zen cannot connect).")
        @OptionGroup var target: AgentTarget
        @Option(help: "Seconds to keep printing changes after the snapshot (0: snapshot only).")
        var follow: Double = 0

        func run() async throws {
            let client = try await target.connect()
            defer { Task { await client.close() } }
            guard let n = await client.negotiated, n.capabilities.contains(AgentHandshake.Capability.windows) else {
                throw ValidationError("the agent does not offer windows.v1 (no session agent signed in, or tools older than 0.0.5)")
            }
            // Wide bounds: print rectangles as reported, not clipped.
            var model = ZenWindowModel(bounds: GuestRect(x: -65_536, y: -65_536, width: 131_072, height: 131_072))
            var gotSnapshot = false
            // Closing the client ends `events`: 5 s for the snapshot, then `follow`.
            let total = Duration.milliseconds(Int((5 + max(0, follow)) * 1000))
            let timer = Task { try? await Task.sleep(for: total); await client.close() }
            defer { timer.cancel() }
            var snapshotAt: ContinuousClock.Instant?
            for await env in client.events {
                guard let body = env.body else { continue }
                if let at = snapshotAt, ContinuousClock.now - at > .milliseconds(Int(follow * 1000)) { break }
                let changes = model.apply(body)
                if case .windowSnapshot = body {
                    gotSnapshot = true
                    snapshotAt = .now
                    print("snapshot: \(model.order.count) windows (back to front)")
                    for id in model.order { if let w = model.windows[id] { print(w.summary) } }
                    if follow <= 0 { break }
                    continue
                }
                for c in changes {
                    switch c {
                    case .added(let w): print("+ \(w.summary)")
                    case .updated(let w): print("~ \(w.summary)")
                    case .removed(let id): print("- \(id)")
                    }
                }
                if case .fullscreenState(let f) = body { print("fullscreen: \(f.id)") }
                if case .foregroundChanged(let f) = body { print("foreground: \(f.id == 0 ? "none of ours" : String(f.id))") }
                if case .cursorShape(let c) = body { print("cursor: \(c.kind)") }
            }
            if !gotSnapshot { throw ValidationError("no WindowSnapshot within 5 s") }
            if model.rejected > 0 { print("rejected by host validation: \(model.rejected)") }
        }
    }

    struct Atlas: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Turn the guest's atlas overlay on for a while and print its layout (atlas.v1, WP5.4).",
            discussion: "Holds the atlas lease like Zen does (SetAtlas every 2 s), prints each AtlasFrame as the host validates it (ZenAtlas), then turns the overlay off. Take a `seemlessctl screenshot` meanwhile to see the atlas. Holds the VM's agent channel while it runs.")
        @OptionGroup var target: AgentTarget
        @Option(help: "Seconds to keep the overlay up.")
        var seconds: Double = 10
        @Option(help: ArgumentHelp("Resize a guest window meanwhile: `ID:WxH@SECONDS` (SetWindowRect, keeps its position). Repeatable.", valueName: "spec"))
        var resize: [String] = []
        @Flag(help: "Read the VM's exported display and check, in every frame, what each listed slot holds (five points across its middle; ZenAtlasProbe). Needs `vm run --export-display`.")
        var checkPixels = false

        struct ResizeStep { var id: UInt64; var width: Int32; var height: Int32; var at: Double }

        func steps() throws -> [ResizeStep] {
            try resize.map { spec in
                let parts = spec.split(whereSeparator: { ":x@".contains($0) }).map(String.init)
                guard parts.count == 4, let id = UInt64(parts[0]), let w = Int32(parts[1]), let h = Int32(parts[2]), let t = Double(parts[3]), w > 0, h > 0, t >= 0 else {
                    throw ValidationError("--resize wants ID:WxH@SECONDS, got \(spec)")
                }
                return ResizeStep(id: id, width: w, height: h, at: t)
            }
        }

        /// State shared by the event printer and the pixel checker.
        final class Shared: @unchecked Sendable {
            private let lock = NSLock()
            private var model = ZenWindowModel(bounds: GuestRect(x: -65_536, y: -65_536, width: 131_072, height: 131_072))
            private var atlas = ZenAtlas()
            /// Per window: reading → display frames.
            private var readings: [UInt64: [String: Int]] = [:]
            private var odd: [String] = []
            private var frames = 0

            /// Applies one agent event; returns the lines to print.
            func apply(_ body: Seemless_V1_Envelope.OneOf_Body, at t: Double) -> [String] {
                lock.lock(); defer { lock.unlock() }
                _ = model.apply(body)
                guard case .atlasFrame(let f) = body else { return [] }
                do {
                    try atlas.apply(f)
                } catch {
                    return ["AtlasFrame \(f.serial) refused: \(error)"]
                }
                var lines = [String(format: "%6.2f s  ", t) + "AtlasFrame \(f.serial): \(atlas.shown ? "shown" : "hidden") \(atlas.width)x\(atlas.height), \(atlas.slots.count) slot(s)"
                    + (atlas.dropped.isEmpty ? "" : ", dropped \(atlas.dropped.sorted())")]
                for (id, sl) in atlas.slots.sorted(by: { $0.key < $1.key }) {
                    lines.append("    \(id) \"\(model.windows[id]?.title ?? "?")\": slot \(sl.rect), content \(sl.contentWidth)x\(sl.contentHeight)")
                }
                return lines
            }

            func window(_ id: UInt64) -> ZenWindowInfo? {
                lock.lock(); defer { lock.unlock() }
                return model.windows[id]
            }

            /// Reads every listed slot in one display frame.
            func check(_ frame: DisplayFrame, at t: Double) {
                let s = frame.surface
                IOSurfaceLock(s, .readOnly, nil)
                defer { IOSurfaceUnlock(s, .readOnly, nil) }
                let base = IOSurfaceGetBaseAddress(s).assumingMemoryBound(to: UInt8.self)
                let bpr = IOSurfaceGetBytesPerRow(s), w = IOSurfaceGetWidth(s), h = IOSurfaceGetHeight(s)
                lock.lock(); defer { lock.unlock() }
                guard atlas.shown else { return }
                frames += 1
                for (id, slot) in atlas.slots {
                    let names = ZenAtlasProbe.points(slot).map { p -> String in
                        guard p.x >= 0, p.y >= 0, p.x < w, p.y < h else { return "outside" }
                        let px = base + p.y * bpr + p.x * 4  // BGRA
                        return ZenAtlasProbe.name(r: px[2], g: px[1], b: px[0])
                    }
                    let r = ZenAtlasProbe.reading(names)
                    readings[id, default: [:]][r, default: 0] += 1
                    if odd.count < 20, let common = readings[id]?.max(by: { $0.value < $1.value })?.key, r != common {
                        odd.append(String(format: "%6.2f s  ", t) + "frame \(frame.serial): window \(id) read \(r) \(names) at slot \(slot.rect)")
                    }
                }
            }

            func summary() -> [String] {
                lock.lock(); defer { lock.unlock() }
                var lines = ["pixel check: \(frames) display frames with the atlas shown"]
                for (id, r) in readings.sorted(by: { $0.key < $1.key }) {
                    lines.append("    \(id) \"\(model.windows[id]?.title ?? "?")\": " + r.sorted(by: { $0.value > $1.value }).map { "\($0.key) \($0.value)" }.joined(separator: ", "))
                }
                return lines + odd.map { "    odd: " + $0 }
            }
        }

        func run() async throws {
            let resizeSteps = try steps()
            let display: DisplayClient? = checkPixels ? try DisplayClient(run: target.vm.remote().record.run) : nil
            let client = try await target.connect()
            guard let n = await client.negotiated, n.has(AgentHandshake.Capability.atlas) else {
                await client.close()
                throw ValidationError("the agent does not offer atlas.v1 (tools older than 0.0.9)")
            }
            let shared = Shared()
            let lease = Task {
                while !Task.isCancelled {
                    do { _ = try await client.request(.setAtlas(.with { $0.enabled = true }), timeout: .seconds(2)) } catch {
                        print("SetAtlas: \(error)")
                    }
                    try? await Task.sleep(for: ZenAtlasLease.renew)
                }
            }
            let start = ContinuousClock.now
            @Sendable func elapsed() -> Double {
                let d = (ContinuousClock.now - start).components
                return Double(d.seconds) + Double(d.attoseconds) / 1e18
            }
            let printer = Task {
                for await env in client.events {
                    guard let body = env.body else { continue }
                    for line in shared.apply(body, at: elapsed()) { print(line) }
                }
            }
            let resizer = Task {
                for step in resizeSteps.sorted(by: { $0.at < $1.at }) {
                    let wait = step.at - elapsed()
                    if wait > 0 { try? await Task.sleep(for: .milliseconds(Int(wait * 1000))) }
                    if Task.isCancelled { return }
                    guard let info = shared.window(step.id) else { print("resize: no window \(step.id)"); continue }
                    print(String(format: "%6.2f s  ", elapsed()) + "SetWindowRect \(step.id) → \(step.width)x\(step.height)")
                    do {
                        let reply = try await client.request(.setWindowRect(.with {
                            $0.id = step.id
                            $0.rect = .with { $0.x = Int32(info.fullRect.x); $0.y = Int32(info.fullRect.y); $0.width = UInt32(step.width); $0.height = UInt32(step.height) }
                        }), timeout: .seconds(2))
                        if case .ack? = reply.body {} else { print("    SetWindowRect reply: \(reply.bodyName)") }
                    } catch {
                        print("    SetWindowRect failed: \(error)")
                    }
                }
            }
            let checker = Task {
                guard let display else { return }
                var after: UInt64 = 0
                while !Task.isCancelled {
                    guard let frame = try? await display.nextFrame(head: 0, after: after, timeout: .seconds(2)) else { continue }
                    after = frame.serial
                    shared.check(frame, at: elapsed())
                }
            }
            try? await Task.sleep(for: .milliseconds(Int(seconds * 1000)))
            resizer.cancel()
            checker.cancel()
            lease.cancel()
            _ = try? await client.request(.setAtlas(.with { $0.enabled = false }), timeout: .seconds(2))
            try? await Task.sleep(for: .milliseconds(500))
            printer.cancel()
            await client.close()
            display?.close()
            if checkPixels { for line in shared.summary() { print(line) } }
        }
    }
}

// MARK: - tools

struct ToolsCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "tools",
        abstract: "Guest tools: the agent every new VM gets, installs into VMs without one, and in-place updates (docs/06).",
        subcommands: [Info.self, Install.self, Update.self])

    struct ToolsLocation: ParsableArguments {
        @Option(help: ArgumentHelp("Guest tools folder (agent/, seemless-tools.iso). Default: the app bundle's, or build/guest-tools.", valueName: "dir"))
        var tools: String?

        func resolve() throws -> GuestTools {
            if let tools { return GuestTools(root: URL(filePath: tools, directoryHint: .isDirectory)) }
            guard let found = GuestTools.locate() else {
                throw ValidationError("no guest tools found; build them with guest/tools/build.sh or pass --tools <dir>")
            }
            return found
        }
    }

    struct Info: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Print the guest tools' version and, if the VM is running, the version installed in it.")
        @OptionGroup var location: ToolsLocation
        @OptionGroup var vm: VMSelection

        func run() async throws {
            let tools = try location.resolve()
            print("tools:     \(tools.version ?? "unknown") (\(tools.root.path(percentEncoded: false)))")
            print("iso:       \(tools.hasISO ? tools.iso.path(percentEncoded: false) : "missing (guest/tools/build.sh)")")
            print("setup:     \(tools.canInstallWithoutAgent ? "can install into a VM without an agent (`tools install`)" : "\(GuestTools.setupName) or install.cmd missing: rebuild with guest/tools/build.sh")")
            if let r = ToolsInstallRecord.load(vm.files) {
                print("record:    agent \(r.agentVersion ?? "never seen"); automatic install \(r.autoAttempt ?? "never"); last \(r.lastResult ?? "none") (\(r.updated.formatted()))")
                if let e = r.lastError { print("error:     \(e)") }
                if let n = r.updateFailures, let t = r.updateTarget, let next = r.nextUpdateAttempt {
                    print("retry:     automatic update to \(t) failed \(n)× in a row; next try after \(next.formatted(date: .omitted, time: .standard))")
                }
            }
            guard VMRemote.attach(vm.files) != nil else { print("installed: (VM '\(vm.name)' is not running)"); return }
            let installed = try await VMManager(layout: vm.layout, stack: try vm.stack()).installedToolsVersion(vm.name)
            let state: String
            switch ToolsUpdatePolicy.decide(installed: installed, bundled: tools.version ?? "") {
            case .update: state = " (older: Seemless updates it by itself, or `seemlessctl tools update`)"
            case .upToDate: state = " (up to date)"
            case .newerInstalled: state = " (newer than these tools: never downgraded)"
            case .unknown: state = ""
            }
            print("installed: \(installed)\(state)")
        }
    }

    struct Install: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Install the tools (agent and drivers) into a running VM, with or without an agent.",
            discussion: """
            With an agent answering this is `tools update`. Without one (a VM installed without tools), it builds \
            a tools CD from the guest tools and the downloaded drivers (downloading them first if needed), \
            hot-plugs it with a launch drive holding seemless-tools-setup.exe, and waits for the new agent. \
            Windows starts the setup through its Seemless launcher task, so someone must be signed in. The app \
            does the same by itself once per tools version when a VM's agent does not answer after start \
            (docs/06 "Installing tools without an agent").
            """)
        @OptionGroup var location: ToolsLocation
        @OptionGroup var vm: VMSelection
        @Option(help: ArgumentHelp("Drivers folder for the CD (default: the downloaded drivers, fetched if missing).", valueName: "dir"))
        var guestDrivers: String?
        @Flag(help: "Put no drivers on the CD.") var noDrivers = false
        @Flag(help: "Reinstall even if an agent of this version answers.") var force = false
        @Option(help: "Minutes to wait for the agent.") var timeout = 15

        func run() async throws {
            let tools = try location.resolve()
            let log: @Sendable (String) -> Void = { print("[\(Date().formatted(date: .omitted, time: .standard))] \($0)") }
            var drivers: GuestDrivers?
            if !noDrivers {
                drivers = try await GuestDriverSetup.ensure(store: GuestDriverStore(layout: vm.layout),
                                                            explicit: guestDrivers.map { URL(filePath: $0, directoryHint: .isDirectory) },
                                                            log: log)
                log("drivers: \(drivers!.root.path(percentEncoded: false)) (\(drivers!.driverNames.joined(separator: ", ")))")
            }
            let manager = VMManager(layout: vm.layout, stack: try vm.stack())
            let result = try await manager.installTools(vm.name, tools: tools, drivers: drivers, force: force,
                                                        wait: .seconds(timeout * 60), log: log)
            switch result.outcome {
            case .alreadyInstalled: print("already installed: \(result.version)")
            case .installed: print("installed: \(result.version)")
            case .updated: print("updated: \(result.version)")
            }
        }
    }

    struct Update: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Update the agent in a running VM in place from the tools ISO.",
            discussion: "Hot-plugs seemless-tools.iso as a CD, asks the agent service to run its install.cmd (which swaps the binaries and restarts the service), waits for the new agent's Hello, then unplugs the CD.")
        @OptionGroup var location: ToolsLocation
        @OptionGroup var vm: VMSelection
        @Flag(help: "Reinstall even if the versions match.") var force = false
        @Option(help: "Seconds to wait for the updated agent.") var timeout = 180

        func run() async throws {
            let tools = try location.resolve()
            let manager = VMManager(layout: vm.layout, stack: try vm.stack())
            let result = try await manager.updateTools(vm.name, tools: tools, force: force,
                                                       returnTimeout: .seconds(timeout)) { line in
                print("[\(Date().formatted(date: .omitted, time: .standard))] \(line)")
            }
            switch result.outcome {
            case .upToDate: print("up to date: \(result.before)")
            case .updated: print("updated: \(result.before) -> \(result.after)")
            }
        }
    }
}

extension AgentCommand {
    struct Sync: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "One agent-link sync: print the session state, set the clock, send the appearance (WP4.4).",
            discussion: "What a running VM's owner (`vm run`, the app) does every few minutes and when the Mac's appearance changes.")
        @OptionGroup var target: AgentTarget
        @Option(help: "Appearance to send: light, dark or mac (the Mac's current one).") var appearance = "mac"

        func validate() throws {
            guard ["light", "dark", "mac"].contains(appearance) else { throw ValidationError("--appearance must be light, dark or mac") }
        }

        func run() async throws {
            let socket: URL
            if let s = target.socket { socket = URL(filePath: s) } else {
                guard let remote = VMRemote.attach(target.vm.files) else { throw ValidationError("VM '\(target.vm.name)' is not running") }
                socket = remote.record.run.agentSocket
            }
            var c = AgentLink.Configuration(socket: socket, finishSetupWhenSignedIn: false)
            c.helloTimeout = .milliseconds(Int(target.timeout * 1000))
            let link = AgentLink(c) {}
            let mode: HostAppearance = appearance == "dark" ? .dark : appearance == "light" ? .light : HostAppearance.current
            guard let r = await link.sync(appearance: mode) else { throw ValidationError("no agent answered") }
            print("agent:      \(r.agentBuild)")
            if let s = r.session {
                print("session:    logged_on=\(s.loggedOn) locked=\(s.locked) user=\(AgentLink.printable(s.user)) signed-in desktop=\(AgentLink.isSignedInDesktop(s))")
            } else {
                print("session:    (not reported)")
            }
            print("time:       \(r.timeSynced ? "set to the Mac's clock" : "not set")")
            print("appearance: \(r.appearanceSent.map { "\($0)" } ?? "not sent")")
        }
    }

    struct Shutdown: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Ask Windows to shut down, restart or sign out through the agent (WP4.4).")
        @OptionGroup var target: AgentTarget
        @Option(help: "shutdown, restart or logoff.") var mode = "shutdown"

        func run() async throws {
            let modes: [String: Seemless_V1_Shutdown.Mode] = ["shutdown": .shutdown, "restart": .restart, "logoff": .logoff]
            guard let m = modes[mode] else { throw ValidationError("--mode must be shutdown, restart or logoff") }
            let client = try await target.connect()
            defer { Task { await client.close() } }
            var request = Seemless_V1_Shutdown()
            request.mode = m
            _ = try await client.request(.shutdown(request))
            print("Windows acknowledged: \(mode)")
        }
    }
}

struct MockAgentCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "mock-agent",
        abstract: "Serve a fake guest agent on a unix socket, so the host side can be tested with no VM (docs/06).",
        discussion: "The script format is documented on MockAgentScript (kit/Sources/SeemlessKit/Agent/MockAgent.swift); examples in proto/mock/.")

    @Option(help: ArgumentHelp("Socket to listen on.", valueName: "path"))
    var socket: String

    @Option(help: ArgumentHelp("JSON script.", valueName: "file"))
    var script: String?

    @Flag(help: "Exit after the first host disconnects (default: keep serving).")
    var once = false

    func run() async throws {
        let s = try script.map { try MockAgentScript.load(URL(filePath: $0)) } ?? MockAgentScript()
        let agent = MockAgent(script: s) { line in print(line) }
        setvbuf(stdout, nil, _IOLBF, 0)
        try await agent.serve(socket: URL(filePath: socket), connections: once ? 1 : nil)
    }
}

// MARK: - vm

struct VMCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "vm",
        abstract: "Create, run and control the VM.",
        subcommands: [Create.self, Show.self, Set.self, Run.self, Status.self, Pause.self, Resume.self, Restart.self,
                      Stop.self, Delete.self, Media.self, Firmware.self, Screendump.self, Open.self, Network.self, QuarantineCommand.self,
                      ProbeIdentity.self]
    )

    struct Create: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Create a VM (config, firmware vars, TPM state, disk).")
        @OptionGroup var vm: VMSelection
        @Option(help: "vCPUs (default: performance cores, max 8).") var cpus: Int?
        @Option(help: "Memory in MiB (default: min(8192, half of RAM)).") var memory: Int?
        @Option(help: "Disk size in GiB for a blank disk.") var disk = 64
        @Option(help: ArgumentHelp("Golden image to back the system disk (overlay).", valueName: "base.qcow2")) var base: String?
        @Option(help: "Network: user, vmnet-shared or none.") var network = "user"
        @Flag(help: "Quarantine: no connection to the Mac except keyboard, mouse and display (`vm quarantine` switches single connections on).")
        var quarantine = false

        func run() async throws {
            guard let net = VMConfig.NetworkMode(rawValue: network) else {
                throw ValidationError("--network must be user, vmnet-shared or none")
            }
            var config = VMConfig(name: vm.name, diskSizeGiB: disk, network: net, quarantine: quarantine ? .isolated : nil)
            if let cpus { config.cpuCount = cpus }
            if let memory { config.memoryMiB = memory }
            let files = try await vm.store().create(config, baseImage: base.map { URL(filePath: $0) })
            print("created VM '\(config.name)' at \(files.directory.path(percentEncoded: false))")
            printConfig(config)
        }
    }

    struct Show: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Print the VM's config and whether it is running.")
        @OptionGroup var vm: VMSelection
        func run() async throws {
            let config = try vm.store().load(vm.name)
            printConfig(config)
            printResolution(VMManager(layout: vm.layout, stack: try vm.stack()), vm.name)
            if let remote = VMRemote.attach(vm.files) {
                print("running  QEMU pid \(remote.record.qemuPID), since \(remote.record.startedAt)")
            } else {
                print("running  no")
            }
        }
    }

    struct Run: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Run the VM in the foreground until it stops.",
            discussion: """
            Ctrl-C asks Windows to shut down (ACPI power button); press it again to force it off.
            Attach installer media with --cdrom (Windows ISO) and --usb (writable images).
            Control it from another terminal with `vm status|pause|resume|stop`.
            """
        )
        @OptionGroup var vm: VMSelection
        @Flag(help: "No display (non-GL GPU device). Default is a QEMU window with GL.") var headless = false
        @Flag(help: "No window: export the scanouts as IOSurfaces (-display seemless) for `seemlessctl screenshot` and `display`.")
        var exportDisplay = false
        @Option(help: ArgumentHelp("Attach an ISO read-only as a USB CD-ROM (repeatable, boot order).", valueName: "iso")) var cdrom: [String] = []
        @Option(help: ArgumentHelp("Attach a raw image read-write as a USB disk (repeatable).", valueName: "img")) var usb: [String] = []
        @Flag(help: "Start with vCPUs paused; resume with `vm resume`.") var paused = false
        @Option(help: ArgumentHelp("Write the guest's serial port to this file.", valueName: "file")) var serialLog: String?
        @Flag(help: "Press Escape during boot to open the UEFI firmware menu.") var firmwareSetup = false
        @Flag(help: "Press Space during boot to answer \"Press any key to boot from CD\".") var cdPrompt = false
        @Option(help: ArgumentHelp("Debugging: leave out parts of the agent link (repeatable).",
                                   valueName: "part"))
        var agentLinkSkip: [AgentLinkPart] = []

        @Option(help: ArgumentHelp("Guest tools folder for the automatic update (default: the app bundle's, or build/guest-tools).", valueName: "dir"))
        var tools: String?

        enum AgentLinkPart: String, ExpressibleByArgument, CaseIterable {
            /// `tools`: no automatic tools update (docs/06 "Automatic tools updates").
            case all, time, hostinfo, tools
        }

        func validate() throws {
            if firmwareSetup && cdPrompt { throw ValidationError("--firmware-setup and --cd-prompt are exclusive") }
            #if !SEEMLESS_INPUT_AUTOMATION
            if firmwareSetup || cdPrompt { throw ValidationError(InputAutomation.unavailable(firmwareSetup ? "--firmware-setup" : "--cd-prompt")) }
            #endif
            if headless && exportDisplay { throw ValidationError("--headless and --export-display are exclusive") }
        }

        func run() async throws {
            setvbuf(stdout, nil, _IOLBF, 0) // progress lines reach a log file as they happen
            let stack = try vm.stack()
            let store = VMStore(layout: vm.layout, stack: stack)
            let config = try store.load(vm.name)
            var drives: [RemovableDrive] = []
            for (i, path) in cdrom.enumerated() { drives.append(try drive("cd\(i)", path, cdrom: true)) }
            for (i, path) in usb.enumerated() { drives.append(try drive("usb\(i)", path, cdrom: false)) }
            let keys: BootKeys? = firmwareSetup ? .firmwareSetup : cdPrompt ? .cdPrompt : nil
            let display: LaunchOptions.Display = headless ? .headless : exportDisplay ? .exported : .cocoaWindow
            // The VM's resolution setting (auto: the Mac's built-in display).
            let prefs = DisplayPreferences.load(store.files(for: vm.name))
            let initial = headless ? nil : GuestDisplayTarget.resolve(prefs.resolution, scaling: prefs.scaling,
                                                                      displays: HostDisplay.current())
            let options = LaunchOptions(display: display, removableDrives: drives,
                                        startPaused: true, serialLog: serialLog.map { URL(filePath: $0) },
                                        bootKeys: keys, initialDisplay: initial)
            if let initial { print("display: \(initial.width)x\(initial.height) (resolution \(prefs.resolution))") }
            let runDir = vm.layout.runDirectory(pid: getpid())
            let process = VMProcess(config: config, stack: stack, files: store.files(for: vm.name),
                                    options: options, runDirectory: runDir)

            let run = RunPaths(directory: runDir)
            let stopper = SignalStopper(process, agentSocket: config.allows(.agent) ? run.agentSocket : nil)
            let watcher = Task {
                for await state in process.states { print("state: \(state)") }
            }
            try await process.start(resume: !paused)
            print("QEMU pid \(await process.qemuPID ?? 0); QMP \(run.controlSocket.path(percentEncoded: false))")
            // Clock, appearance and the end of an offline first setup (WP4.4).
            var linkTask: Task<Void, Never>?
            if config.allows(.agent), !agentLinkSkip.contains(.all) {
                let manager = VMManager(layout: vm.layout, stack: stack)
                let name = vm.name
                var c = AgentLink.Configuration(socket: run.agentSocket, finishSetupWhenSignedIn: config.offlineUntilSetupDone)
                // Debugging: --agent-link-skip time / hostinfo.
                c.sendTime = !agentLinkSkip.contains(.time)
                c.sendHostInfo = !agentLinkSkip.contains(.hostinfo)
                // "Windows system sounds", read each tick (`vm set` from another shell).
                c.systemSounds = { [store = manager.store] in (try? store.load(name))?.systemSounds ?? false }
                c.muteToastSounds = { [store = manager.store] in DisplayPreferences.load(store.files(for: name)).notifications }
                c.keepRunning = { [weak process] in
                    guard let process else { return false }
                    switch await process.state { case .stopped, .crashed: return false; default: return true }
                }
                let link = AgentLink(c, log: { print("[\(Date().formatted(date: .omitted, time: .standard))] \($0)") }) {
                    do {
                        try await manager.finishOfflineSetup(name)
                        print("offline first setup finished: network connected")
                    } catch { print("ending the offline setup failed: \(error)") }
                }
                linkTask = Task { await link.run() }
            }
            // Windows restores its saved mode at boot: ask for the VM's
            // resolution once its display driver draws (docs/05 "Monitor resolution").
            var sizeTask: Task<Void, Never>?
            if exportDisplay, let initial {
                sizeTask = Task {
                    _ = await DisplayStartSize.apply(initial, run: run) {
                        print("[\(Date().formatted(date: .omitted, time: .standard))] \($0)")
                    }
                }
            }
            // An agent older than the guest tools is updated in place, at
            // once (docs/06 "Automatic tools updates"). `vm run` never
            // installs into a VM without an agent: it may be installing Windows.
            var toolsManager: VMManager?
            if config.allows(.agent), !agentLinkSkip.contains(.all), !agentLinkSkip.contains(.tools),
               let guestTools = tools.map({ GuestTools(root: URL(filePath: $0, directoryHint: .isDirectory)) }) ?? GuestTools.locate(),
               guestTools.hasISO {
                let manager = VMManager(layout: vm.layout, stack: stack)
                var source = VMManager.ToolsSource(tools: guestTools, drivers: { nil }) { _, line in
                    print("[\(Date().formatted(date: .omitted, time: .standard))] tools: \(line)")
                }
                source.installWithoutAgent = false
                await manager.startToolsAutomation(vm.name, config: config, source: source)
                toolsManager = manager
            }
            await process.waitForExitIndefinitely()
            await toolsManager?.stopToolsAutomation(vm.name)
            linkTask?.cancel()
            sizeTask?.cancel()
            stopper.cancel()
            watcher.cancel()
            if case .crashed(let why) = await process.state {
                throw ValidationError("VM crashed: \(why) (logs: \(store.files(for: vm.name).logs.path(percentEncoded: false)))")
            }
        }

        func drive(_ id: String, _ path: String, cdrom: Bool) throws -> RemovableDrive {
            let url = URL(filePath: path).standardizedFileURL
            guard FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) else {
                throw ValidationError("not found: \(path)")
            }
            return RemovableDrive(id: id, file: url, isCDROM: cdrom)
        }
    }

    struct Set: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Change a stopped VM's settings (--system-sounds and --resolution also while it runs).",
            discussion: "A bigger --disk grows the disk image; Windows still has to extend its partition. Disks cannot shrink.")
        @OptionGroup var vm: VMSelection
        @Option(help: "vCPUs.") var cpus: Int?
        @Option(help: "Memory in MiB.") var memory: Int?
        @Option(help: "Disk size in GiB (grow only).") var disk: Int?
        @Option(help: "Network: user, vmnet-shared or none.") var network: String?
        @Option(help: "Graphics backend: dxmt or d3dmetal.") var graphics: String?
        @Option(help: ArgumentHelp("Direct3D 12 submission with dxmt: metal4 (default) or metal3.", valueName: "api"))
        var d3d12Submission: String?
        @Option(name: .customLong("d3d12"),
                help: ArgumentHelp("Direct3D 12 library with dxmt: dxmt (default) or vkd3d-proton (fallback).", valueName: "lib"))
        var d3d12Implementation: String?
        @Option(help: "Boot order: disk-first or removable-first.") var bootOrder: String?
        @Option(help: "TPM 2.0: on or off (Windows 11 needs it).") var tpm: String?
        @Option(help: "Seconds the firmware waits for a key (0-30).") var firmwareTimeout: Int?
        @Option(help: ArgumentHelp("Port forward proto:host:guest, e.g. tcp:3389:3389 (repeatable; replaces the list).", valueName: "fwd"))
        var forward: [String] = []
        @Flag(help: "Remove all port forwards.") var clearForwards = false
        @Option(name: .customLong("physical-pc"),
                help: ArgumentHelp("Present as a physical PC: on or off (default off). \(HardwareIdentity.summary)", valueName: "on|off"))
        var physicalPC: String?
        @Option(help: ArgumentHelp("Physical PC profile: laptop (default) or desktop.", valueName: "profile"))
        var identityProfile: String?
        @Option(help: ArgumentHelp("Physical PC manufacturer instead of the fictional \"Contoso\" (\"\" for the default).", valueName: "name"))
        var identityManufacturer: String?
        @Option(help: ArgumentHelp("Physical PC model name (\"\" for the profile's).", valueName: "name"))
        var identityModel: String?
        @Option(help: ArgumentHelp("NIC MAC OUI with the physical PC identity, six hex digits you may use (\"\" keeps the VM's 02:… MAC).", valueName: "hex"))
        var identityMacOui: String?
        @Flag(help: "New random serial numbers and UUID for the physical PC identity.") var identityNewSerials = false
        @Option(help: ArgumentHelp("Windows system sounds: on (Windows' default scheme) or off (default; only programs make sound). Works while the VM runs.", valueName: "on|off"))
        var systemSounds: String?
        @Option(help: ArgumentHelp("Windows' monitor resolution: auto (default; the Mac's built-in display, its points with standard scaling, its pixels with retina) or WIDTHxHEIGHT. Used from the next VM start and Zen start.", valueName: "auto|WxH"))
        var resolution: String?

        func validate() throws {
            if let resolution {
                do { _ = try DisplayResolution(parsing: resolution) } catch { throw ValidationError("--resolution: \(error)") }
            }
        }

        func run() async throws {
            let manager = VMManager(layout: vm.layout, stack: try vm.stack())
            if let resolution {
                let files = manager.store.files(for: vm.name)
                _ = try manager.store.load(vm.name)
                var p = DisplayPreferences.load(files)
                p.resolution = try DisplayResolution(parsing: resolution)
                try p.save(files)
            }
            if let systemSounds {
                guard systemSounds == "on" || systemSounds == "off" else { throw ValidationError("--system-sounds must be on or off") }
                try await manager.setSystemSounds(vm.name, systemSounds == "on")
            }
            let loaded = try manager.store.load(vm.name)
            var c = loaded
            if let cpus { c.cpuCount = cpus }
            if let memory { c.memoryMiB = memory }
            if let disk { c.diskSizeGiB = disk }
            if let network {
                guard let n = VMConfig.NetworkMode(rawValue: network) else { throw ValidationError("--network must be user, vmnet-shared or none") }
                c.network = n
            }
            if let graphics {
                guard let g = VMConfig.GraphicsBackend(rawValue: graphics) else { throw ValidationError("--graphics must be dxmt or d3dmetal") }
                c.graphicsBackend = g
            }
            if let d3d12Submission {
                guard let s = VMConfig.D3D12Submission(rawValue: d3d12Submission) else {
                    throw ValidationError("--d3d12-submission must be metal4 or metal3")
                }
                c.d3d12Submission = s
            }
            if let d3d12Implementation {
                guard let i = VMConfig.D3D12Implementation(rawValue: d3d12Implementation) else {
                    throw ValidationError("--d3d12 must be dxmt or vkd3d-proton")
                }
                c.d3d12Implementation = i
            }
            if let bootOrder {
                guard let o = VMConfig.BootSettings.Order(rawValue: bootOrder) else { throw ValidationError("--boot-order must be disk-first or removable-first") }
                c.boot.order = o
            }
            if let tpm {
                guard tpm == "on" || tpm == "off" else { throw ValidationError("--tpm must be on or off") }
                c.boot.tpm = tpm == "on"
            }
            if let firmwareTimeout { c.boot.firmwareTimeoutSeconds = firmwareTimeout }
            if clearForwards { c.portForwards = [] }
            if !forward.isEmpty { c.portForwards = try forward.map(parseForward) }
            if let physicalPC {
                guard physicalPC == "on" || physicalPC == "off" else { throw ValidationError("--physical-pc must be on or off") }
                c.hardwareIdentity.enabled = physicalPC == "on"
            }
            if let identityProfile {
                guard let p = HardwareIdentity.Profile(rawValue: identityProfile) else {
                    throw ValidationError("--identity-profile must be laptop or desktop")
                }
                c.hardwareIdentity.profile = p
            }
            if let identityManufacturer { c.hardwareIdentity.manufacturer = identityManufacturer.isEmpty ? nil : identityManufacturer }
            if let identityModel { c.hardwareIdentity.model = identityModel.isEmpty ? nil : identityModel }
            if let identityMacOui { c.hardwareIdentity.macOUI = identityMacOui.isEmpty ? nil : identityMacOui.lowercased() }
            if identityNewSerials { c.hardwareIdentity.seed = HardwareIdentity.randomSeed() }
            let identityChanged = c.hardwareIdentity.enabled
                && c.hardwareIdentity != (try? manager.store.load(vm.name))?.hardwareIdentity
            // Only --system-sounds or --resolution given: no stopped-VM update needed.
            if c != loaded || (systemSounds == nil && resolution == nil) { c = try await manager.update(c) }
            if identityChanged {
                print("note: Windows sees different hardware from the next start; an activated Windows may ask to reactivate. Snapshot the disk first (seemlessctl disk snapshot).")
            }
            printConfig(c)
            printResolution(manager, vm.name)
        }

        func parseForward(_ s: String) throws -> VMConfig.PortForward {
            let parts = s.split(separator: ":").map(String.init)
            guard parts.count == 3, let proto = VMConfig.PortForward.Proto(rawValue: parts[0]),
                  let host = UInt16(parts[1]), let guest = UInt16(parts[2]) else {
                throw ValidationError("--forward must look like tcp:3389:3389")
            }
            return .init(proto: proto, hostPort: host, guestPort: guest)
        }
    }

    struct ProbeIdentity: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "probe-identity",
            abstract: "Boot a stopped VM, record what Windows reports about its hardware, power it off.",
            discussion: """
                Checks "Present as a physical PC" (docs/spikes/vm-identity.md): WMI (computer system, BIOS, \
                board, enclosure, CPU, memory, disk, NIC, video, monitors), the TPM, the registry, raw ACPI \
                and SMBIOS headers, PnP devices and services with VM names, and systeminfo. Needs a VM that \
                signs in by itself; types into cmd over QMP like `bench d3d12`. Read-only in the guest.
                """)
        @OptionGroup var vm: VMSelection
        @Option(help: ArgumentHelp("Write the guest's report here.", valueName: "file")) var out: String
        @Option(help: "Seconds to wait for the desktop.") var bootTimeout = 420
        @Option(help: "Seconds to wait for the probe and power-off.") var timeout = 240

        func run() async throws {
            try vm.requireStopped()
            let stack = try vm.stack()
            let config = try vm.store().load(vm.name)
            let outURL = URL(filePath: out).standardizedFileURL
            let work = outURL.deletingPathExtension().appendingPathExtension("run")
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
            let say: @Sendable (String) -> Void = { print("[\(Date().formatted(date: .omitted, time: .standard))] \($0)") }
            say("identity: \(config.hardwareIdentity.enabled ? "physical PC (\(config.hardwareIdentity.profile.rawValue))" : "QEMU (physical PC off)")")
            let driver = QEMUBenchGuestDriver(
                config: config, stack: stack, files: vm.files, runDirectory: vm.layout.runDirectory(pid: getpid()),
                diskImage: work.appending(path: "probe-disk.img"), scratch: work,
                bootTimeout: .seconds(bootTimeout), log: say)
            let text = try await IdentityProbe.run(driver, timeout: .seconds(timeout), log: say)
            try text.write(to: outURL, atomically: true, encoding: .utf8)
            say("report: \(outURL.path(percentEncoded: false))")
            let findings = IdentityProbe.findings(text)
            print("lines naming a VM (\(findings.count)):")
            for line in findings { print("  " + line.trimmingCharacters(in: .whitespaces)) }
        }
    }

    struct Restart: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Hard-reset the running VM (reset button; Windows is not asked).")
        @OptionGroup var vm: VMSelection
        func run() async throws {
            try await vm.remote().reset()
            print("reset")
        }
    }

    struct Media: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Media attached to the VM on every start (USB CD-ROM or disk).",
            subcommands: [List.self, Attach.self, Detach.self], defaultSubcommand: List.self)

        struct List: AsyncParsableCommand {
            static let configuration = CommandConfiguration(abstract: "List attached media.")
            @OptionGroup var vm: VMSelection
            func run() async throws {
                let c = try vm.store().load(vm.name)
                if c.media.isEmpty { print("no media attached") }
                for m in c.media { print("\(m.kind.rawValue.padding(toLength: 6, withPad: " ", startingAt: 0)) \(m.path)\(m.exists ? "" : "  (missing)")") }
            }
        }

        struct Attach: AsyncParsableCommand {
            static let configuration = CommandConfiguration(abstract: "Attach a file (.iso = CD-ROM, else writable disk).")
            @OptionGroup var vm: VMSelection
            @Argument(help: "ISO or raw image.") var file: String
            @Flag(help: "Attach as a writable disk even if it is an .iso.") var asDisk = false
            func run() async throws {
                let manager = VMManager(layout: vm.layout, stack: try vm.stack())
                let c = try await manager.attachMedia(vm.name, file: URL(filePath: file), kind: asDisk ? .disk : nil)
                print("attached; media now: \(c.media.map(\.path).joined(separator: ", "))")
            }
        }

        struct Detach: AsyncParsableCommand {
            static let configuration = CommandConfiguration(abstract: "Detach a file.")
            @OptionGroup var vm: VMSelection
            @Argument(help: "Path as shown by `vm media list`.") var file: String
            func run() async throws {
                let manager = VMManager(layout: vm.layout, stack: try vm.stack())
                let path = URL(filePath: file).standardizedFileURL.path(percentEncoded: false)
                _ = try await manager.detachMedia(vm.name, path: path)
                print("detached")
            }
        }
    }

    struct Firmware: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Reset UEFI variables or TPM state of a stopped VM.",
            subcommands: [ResetVars.self, ResetTPM.self])

        struct ResetVars: AsyncParsableCommand {
            static let configuration = CommandConfiguration(commandName: "reset-vars", abstract: "Blank UEFI variable store (boot entries, firmware settings).")
            @OptionGroup var vm: VMSelection
            @Flag(help: "Required confirmation.") var yes = false
            func run() async throws {
                guard yes else { throw ValidationError("this clears boot entries and firmware settings; pass --yes") }
                try await VMManager(layout: vm.layout, stack: try vm.stack()).resetFirmwareVariables(vm.name)
                print("UEFI variables reset")
            }
        }

        struct ResetTPM: AsyncParsableCommand {
            static let configuration = CommandConfiguration(commandName: "reset-tpm", abstract: "Clear the TPM (BitLocker keys and Windows Hello PINs are lost).")
            @OptionGroup var vm: VMSelection
            @Flag(help: "Required confirmation.") var yes = false
            func run() async throws {
                guard yes else { throw ValidationError("this clears the TPM; pass --yes") }
                try await VMManager(layout: vm.layout, stack: try vm.stack()).resetTPM(vm.name)
                print("TPM cleared")
            }
        }
    }

    struct Open: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Run a Windows installer (.exe/.msi) from the Mac inside the running VM.",
            discussion: """
            Hot-plugs a read-only USB drive labelled SLRUN with the installer. VMs installed by \
            `image build` start it by themselves once a user is logged on; older VMs show the drive \
            in File Explorer (run "Enable automatic installs.cmd" on it once).
            """)
        @OptionGroup var vm: VMSelection
        @OptionGroup var assets: ImageAssetsLocation
        @Argument(help: "Installer on the Mac.") var installer: String
        func run() async throws {
            let manager = VMManager(layout: vm.layout, stack: try vm.stack())
            let request = try await manager.launch(vm.name, installer: URL(filePath: installer).standardizedFileURL,
                                                   assets: assets.found)
            print("sent \(request.fileName) (request \(request.id.prefix(8)))")
        }
    }

    struct Screendump: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Save the VM's current screen as PNG (QMP screendump; QEMU's view, before the app's display path exists).")
        @OptionGroup var vm: VMSelection
        @Option(help: "Output PNG.") var out: String
        func run() async throws {
            let qmp = try await vm.remote().connect()
            defer { Task { await qmp.close() } }
            let path = URL(filePath: out).standardizedFileURL.path(percentEncoded: false)
            try await qmp.execute("screendump", arguments: ["filename": .string(path), "format": "png"])
            print(path)
        }
    }

    struct Status: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Print the running VM's state.")
        @OptionGroup var vm: VMSelection
        func run() async throws {
            guard let remote = VMRemote.attach(vm.files) else { print("stopped"); return }
            let qmp = try await remote.connect()
            defer { Task { await qmp.close() } }
            let status = try await qmp.queryStatus()
            print("\(status.state) (QEMU pid \(remote.record.qemuPID))")
        }
    }

    struct Pause: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Pause the VM's vCPUs.")
        @OptionGroup var vm: VMSelection
        func run() async throws {
            let qmp = try await vm.remote().connect()
            try await qmp.stop()
            await qmp.close()
            print("paused")
        }
    }

    struct Network: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Plug the running VM's virtual network cable in or out (Windows sees the cable change).",
            subcommands: [Status.self, Connect.self, Disconnect.self, FinishSetup.self])

        struct Status: AsyncParsableCommand {
            static let configuration = CommandConfiguration(abstract: "Print connected, disconnected, or why there is no link.")
            @OptionGroup var vm: VMSelection
            func run() async throws {
                let config = try vm.store().load(vm.name)
                let remote = try vm.remote()
                if config.effectiveNetwork == .none {
                    print(config.network == .none ? "no network (network mode none)" : "no network (quarantined: network off)")
                    return
                }
                print(NetworkLink.isConnected(run: remote.record.run) ? "connected" : "disconnected")
                if config.offlineUntilSetupDone { print("offline first setup: waiting for the Windows desktop") }
            }
        }

        struct Connect: AsyncParsableCommand {
            static let configuration = CommandConfiguration(abstract: "Plug the network cable in.")
            @OptionGroup var vm: VMSelection
            func run() async throws {
                try await VMManager(layout: vm.layout, stack: vm.stack()).setNetworkConnected(vm.name, true)
                print("connected")
            }
        }

        struct Disconnect: AsyncParsableCommand {
            static let configuration = CommandConfiguration(abstract: "Unplug the network cable.")
            @OptionGroup var vm: VMSelection
            func run() async throws {
                try await VMManager(layout: vm.layout, stack: vm.stack()).setNetworkConnected(vm.name, false)
                print("disconnected")
            }
        }

        struct FinishSetup: AsyncParsableCommand {
            static let configuration = CommandConfiguration(
                commandName: "finish-setup",
                abstract: "End an offline first setup: plug the cable in and start online from now on.")
            @OptionGroup var vm: VMSelection
            func run() async throws {
                try await VMManager(layout: vm.layout, stack: vm.stack()).finishOfflineSetup(vm.name)
                print("offline first setup finished; connected")
            }
        }
    }

    struct QuarantineCommand: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "quarantine",
            abstract: "A quarantined VM's connections to the Mac (off = no device; applies at the next start).",
            subcommands: [Show.self, SetConnection.self, Lift.self])

        struct Show: AsyncParsableCommand {
            static let configuration = CommandConfiguration(abstract: "Print each connection's state.")
            @OptionGroup var vm: VMSelection
            func run() async throws {
                let config = try vm.store().load(vm.name)
                guard config.isQuarantined else { print("not quarantined"); return }
                for c in VMConfig.Connection.allCases { print("\(c.rawValue.padding(toLength: 17, withPad: " ", startingAt: 0)) \(config.allows(c) ? "on" : "off")") }
            }
        }

        struct SetConnection: AsyncParsableCommand {
            static let configuration = CommandConfiguration(
                commandName: "set",
                abstract: "Switch one connection on or off (VM stopped).")
            @OptionGroup var vm: VMSelection
            @Argument(help: "network, agent, clipboardToGuest, clipboardToHost, files or audio.") var connection: String
            @Argument(help: "on or off.") var state: String
            func run() async throws {
                guard let c = VMConfig.Connection(rawValue: connection) else {
                    throw ValidationError("unknown connection; use one of: " + VMConfig.Connection.allCases.map(\.rawValue).joined(separator: ", "))
                }
                guard state == "on" || state == "off" else { throw ValidationError("state must be on or off") }
                let manager = VMManager(layout: vm.layout, stack: try vm.stack())
                var config = try manager.store.load(vm.name)
                guard config.quarantine != nil else { throw ValidationError("'\(vm.name)' is not quarantined") }
                let on = state == "on"
                switch c {
                case .network: config.quarantine?.network = on
                case .agent: config.quarantine?.agent = on
                case .clipboardToGuest: config.quarantine?.clipboardToGuest = on
                case .clipboardToHost: config.quarantine?.clipboardToHost = on
                case .files: config.quarantine?.files = on
                case .audio: config.quarantine?.audio = on
                }
                try await manager.update(config)
                print("\(c.rawValue) \(state) (applies at the next start)")
                if (c == .clipboardToGuest || c == .clipboardToHost), on, config.quarantine?.agent != true {
                    print("note: the clipboard also needs the agent connection on")
                }
            }
        }

        struct Lift: AsyncParsableCommand {
            static let configuration = CommandConfiguration(
                abstract: "End quarantine: the VM gets every connection a normal VM has at its next start (VM stopped).")
            @OptionGroup var vm: VMSelection
            @Flag(help: "Required: confirms that Windows may reach the Mac through every connection.") var yes = false
            func run() async throws {
                guard yes else { throw ValidationError("pass --yes to lift quarantine") }
                let manager = VMManager(layout: vm.layout, stack: try vm.stack())
                var config = try manager.store.load(vm.name)
                guard config.quarantine != nil else { print("not quarantined"); return }
                config.quarantine = nil
                try await manager.update(config)
                print("quarantine lifted for '\(vm.name)' (applies at the next start)")
            }
        }
    }

    struct Resume: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Resume a paused VM.")
        @OptionGroup var vm: VMSelection
        func run() async throws {
            let qmp = try await vm.remote().connect()
            try await qmp.cont()
            await qmp.close()
            print("running")
        }
    }

    struct Stop: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Shut the VM down (guest shutdown, then forced).")
        @OptionGroup var vm: VMSelection
        @Option(help: "Seconds to wait for Windows to shut down before forcing it off.") var timeout = 60
        @Flag(help: "Power off immediately without asking Windows.") var force = false
        func run() async throws {
            let remote = try vm.remote()
            if !force {
                let manager = VMManager(layout: vm.layout, stack: try vm.stack())
                if await manager.askAgentToShutDown(vm.name) { print("Windows is shutting down (asked through the agent)") }
            }
            let how = try await remote.stop(graceful: force ? .zero : .seconds(timeout))
            print("stopped (\(how.rawValue))")
        }
    }

    struct Delete: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Delete a stopped VM and its disk, firmware and TPM state.")
        @OptionGroup var vm: VMSelection
        @Flag(help: "Required: confirms that the disk and everything on it is deleted.") var yes = false
        func run() async throws {
            guard yes else { throw ValidationError("this deletes the VM's disk permanently; pass --yes to confirm") }
            try vm.store().delete(vm.name)
            print("deleted VM '\(vm.name)'")
        }
    }
}

// MARK: - image

struct ImageCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "image",
        abstract: "Inspect Windows media and run the unattended install (docs/03).",
        subcommands: [Inspect.self, Build.self, Payload.self, Result.self]
    )

    struct Inspect: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "List the editions on a Windows ISO and whether each is supported.")
        @Argument(help: "Windows 11 ARM64 ISO.") var iso: String
        func run() async throws {
            let inspection = try await ISOMedia.inspect(URL(filePath: iso))
            print("install image  \(inspection.installImagePath) (\(inspection.wim.imageCount) images)")
            for image in inspection.wim.images {
                let ok = image.isSupported ? "ok " : "NO "
                print("\(ok) \(String(image.index).padding(toLength: 3, withPad: " ", startingAt: 0)) \(image.name)  [\(image.architecture), \(image.major).\(image.minor).\(image.build).\(image.spBuild), \(image.languages.joined(separator: ","))]")
                for reason in image.unsupportedReasons { print("      - \(reason)") }
            }
            if let p = inspection.wim.preferredImage { print("default edition: index \(p.index) (\(p.name))") }
        }
    }

    struct Build: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Create a VM and install Windows into it unattended from an ISO.",
            discussion: """
            Boots the ISO's Windows Setup with a generated payload disk; apply.cmd installs Windows with DISM, \
            Windows finishes setup, then the VM powers off. Logs, DISM inventories and status are copied to \
            the VM's logs/image-build-<time>/ folder.

            Microsoft's licence page is shown during setup for you to accept in the VM window, unless you pass \
            --accept-windows-license, which states that you have read and accept Microsoft's licence terms.

            --wacos (EXPERIMENTAL) also sets Windows up with WacOS, a macOS-style shell that replaces the \
            taskbar and Start menu (github.com/renzyxx/WacOS). Seemless ships none of it: at the first \
            sign-in with the network on, Windows downloads the pinned official release, checks its SHA-256 \
            and runs WacOS's own installer. WacOS is source-available for personal, non-commercial use only; \
            --accept-wacos-license states that you have read and accept its licence. Zen mode is off for \
            WacOS VMs for now.

            Untested until spike S4 (docs/09): expect to debug the first runs with the window open.
            """
        )
        @OptionGroup var vm: VMSelection
        @OptionGroup var assets: ImageAssetsLocation
        @Option(help: "Windows 11 ARM64 ISO.") var iso: String
        @Option(help: "Edition index from `image inspect` (default: Pro).") var edition: Int?
        @Option(help: "Windows account name.") var user = "Seemless"
        @Option(help: "Recipe under image/recipes: seemless-default (Lean), seemless-gaming (Lean, with Xbox) or stock (Fat, nothing removed).") var recipe = "seemless-default"
        @Option(help: "vCPUs.") var cpus: Int?
        @Option(help: "Memory in MiB.") var memory: Int?
        @Option(help: "Disk size in GiB.") var disk = 64
        @Option(help: "Minutes to wait before forcing the VM off.") var timeout = 120
        @Option(help: ArgumentHelp("Folder of ARM64 drivers (.inf) to inject (default: the downloaded drivers, fetched first if missing).", valueName: "dir")) var drivers: String?
        @Flag(help: "Inject no drivers (Windows gets basic graphics, no network and no agent channel).") var noDrivers = false
        @Option(help: ArgumentHelp("Folder of guest agent files to copy in (default: the guest tools' agent folder, see `tools info`).", valueName: "dir")) var agent: String?
        @Flag(help: "Install no guest agent.") var noAgent = false
        @Flag(help: "Turn on Windows test signing (for test-signed drivers; docs/01 D12).") var testSigning = false
        @Flag(help: "No window (you cannot see or answer Windows' licence page).") var headless = false
        @Flag(help: "Quarantine the new VM: no connection to the Mac except keyboard, mouse and display.") var quarantine = false
        @Flag(name: .customLong("accept-windows-license"),
              help: "I have read and accept Microsoft's Windows licence terms; skip the licence page.") var acceptLicense = false
        @Flag(help: "EXPERIMENTAL: install the WacOS shell (downloaded by Windows from its official release; see below).") var wacos = false
        @Flag(name: .customLong("accept-wacos-license"),
              help: "I have read and accept the WacOS licence (\(WacOSRelease.licenseURL.absoluteString)).") var acceptWacOSLicense = false

        func validate() throws {
            if headless && !acceptLicense {
                throw ValidationError("--headless needs --accept-windows-license: without a window nobody can accept the licence page")
            }
            if noDrivers && drivers != nil { throw ValidationError("--drivers and --no-drivers are exclusive") }
            if wacos && !acceptWacOSLicense {
                throw ValidationError("--wacos needs --accept-wacos-license: WacOS is source-available for personal, non-commercial use only; read \(WacOSRelease.licenseURL.absoluteString) first")
            }
        }

        func run() async throws {
            var config = VMConfig(name: vm.name, diskSizeGiB: disk, quarantine: quarantine ? .isolated : nil)
            if let cpus { config.cpuCount = cpus }
            if let memory { config.memoryMiB = memory }
            var request = ImageBuilder.Request(iso: URL(filePath: iso).standardizedFileURL, vm: config)
            request.imageIndex = edition
            request.username = user
            request.recipe = recipe
            request.acceptWindowsLicense = acceptLicense
            request.display = headless ? .headless : .cocoaWindow
            request.timeout = .seconds(timeout * 60)
            if !noDrivers {
                // Every new VM gets its drivers: never build silently without them.
                let found = try await GuestDriverSetup.ensure(store: GuestDriverStore(layout: vm.layout),
                                                              explicit: drivers.map { URL(filePath: $0, directoryHint: .isDirectory) },
                                                              log: { line in
                    print("[\(Date().formatted(date: .omitted, time: .standard))] drivers: \(line)")
                })
                request.drivers = found.root
            }
            request.agent = agent.map { URL(filePath: $0, directoryHint: .isDirectory) }
            request.installAgent = !noAgent
            request.testSigning = testSigning
            if wacos {
                request.wacos = .pinned
                request.acceptWacOSLicense = acceptWacOSLicense
            }
            try ImageBuilder.checkWacOS(request)

            let builder = ImageBuilder(layout: vm.layout, stack: try vm.stack(), assets: try assets.resolve())
            let report = try await builder.build(request) { line in
                print("[\(Date().formatted(date: .omitted, time: .standard))] \(line)")
            }
            print("")
            print("status   \(report.result.status ?? "none (apply.cmd never ran: did WinPE boot and find autounattend.xml?)")")
            print("results  \(report.resultDirectory.path(percentEncoded: false)) (\(report.result.files.joined(separator: ", ")))")
            print("elapsed  \(report.elapsed.formatted(.units(allowed: [.minutes, .seconds])))\(report.timedOut ? " (timed out)" : "")")
            if report.result.succeeded {
                print("Windows is installed. Start it with: seemlessctl vm run --name \(vm.name)")
            } else {
                throw ExitCode(1)
            }
        }
    }

    struct Payload: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Write a payload disk without running anything (for inspection).")
        @Option(help: "Output raw disk image.") var out: String
        @Option(help: "Edition index.") var edition = 6
        @Option(help: "Recipe under image/recipes.") var recipe = "seemless-default"
        @Flag(name: .customLong("accept-windows-license"), help: "Same meaning as for `image build`.") var acceptLicense = false
        @OptionGroup var assets: ImageAssetsLocation
        func run() async throws {
            let settings = SetupPayload.Settings(imageIndex: edition, password: WindowsCredentials.generatePassword(),
                                                 timeZone: WindowsTimeZone.current, hideLicensePage: acceptLicense,
                                                 recipeName: recipe)
            try await SetupPayload(assets: try assets.resolve(), settings: settings)
                .writeDiskImage(to: URL(filePath: out))
            print("wrote \(out) (throwaway password; not stored)")
        }
    }

    struct Result: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Re-read the results a guest left on a VM's payload disk.")
        @OptionGroup var vm: VMSelection
        func run() async throws {
            try vm.requireStopped()
            let image = vm.files.directory.appending(path: "setup-payload.img")
            let dest = vm.files.logs.appending(path: "image-build-reread", directoryHint: .isDirectory)
            let r = try await SetupPayload.collectResult(from: image, into: dest)
            print("status   \(r.status ?? "none")")
            print("results  \(dest.path(percentEncoded: false)) (\(r.files.joined(separator: ", ")))")
        }
    }
}

// MARK: - disk

struct DiskCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "disk",
        abstract: "Inspect and manage the VM's system disk (VM must be stopped to modify).",
        subcommands: [Info.self, Snapshot.self, Reset.self, Resize.self]
    )

    struct Info: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Show size, backing image and snapshots.")
        @OptionGroup var vm: VMSelection
        func run() async throws {
            let info = try await DiskTool(stack: vm.stack()).info(vm.files.systemDisk)
            print("disk      \(vm.files.systemDisk.path(percentEncoded: false))")
            print("format    \(info.format)")
            print("virtual   \(gib(info.virtualSize))")
            print("on disk   \(gib(info.actualSize))")
            print("backing   \(info.backingFile ?? "none")")
            print("snapshots \(info.snapshots.isEmpty ? "none" : info.snapshots.map(\.name).joined(separator: ", "))")
        }
    }

    struct Snapshot: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Offline snapshots of the system disk.")
        @OptionGroup var vm: VMSelection
        @Argument(help: "list, create, apply or delete.") var action: String
        @Argument(help: "Snapshot name.") var snapshot: String?

        func run() async throws {
            let disks = try DiskTool(stack: vm.stack())
            let disk = vm.files.systemDisk
            if action == "list" {
                for s in try await disks.info(disk).snapshots { print("\(s.name)\t\(s.date)") }
                return
            }
            try vm.requireStopped()
            guard let snapshot else { throw ValidationError("\(action) needs a snapshot name") }
            switch action {
            case "create": try await disks.createSnapshot(disk, name: snapshot)
            case "apply": try await disks.applySnapshot(disk, name: snapshot)
            case "delete": try await disks.deleteSnapshot(disk, name: snapshot)
            default: throw ValidationError("action must be list, create, apply or delete")
            }
            print("\(action) \(snapshot): done")
        }
    }

    struct Reset: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Discard all changes since the golden image (overlay disks only).")
        @OptionGroup var vm: VMSelection
        @Flag(help: "Required: confirms that everything written to Windows since the image is lost.") var yes = false
        func run() async throws {
            guard yes else { throw ValidationError("this discards all changes inside Windows; pass --yes to confirm") }
            try vm.requireStopped()
            try await DiskTool(stack: vm.stack()).resetOverlay(vm.files.systemDisk)
            print("disk reset to its base image")
        }
    }

    struct Resize: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Grow the system disk (extend the partition inside Windows afterwards).")
        @OptionGroup var vm: VMSelection
        @Argument(help: "New size in GiB.") var gib: Int
        func run() async throws {
            try vm.requireStopped()
            try await DiskTool(stack: vm.stack()).resize(vm.files.systemDisk, toGiB: gib)
            var config = try vm.store().load(vm.name)
            config.diskSizeGiB = gib
            try vm.store().save(config)
            print("disk is now \(gib) GiB")
        }
    }
}

// MARK: - stack, paths

struct StackCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "stack", abstract: "Check the host stack (QEMU, swtpm, firmware).")
    @OptionGroup var location: StackLocation
    func run() async throws {
        let stack = try location.locate()
        print("prefix   \(stack.prefix.path(percentEncoded: false))")
        print("layout   \(stack.layout == .appBundle ? "app bundle" : "build prefix")")
        let missing = stack.missingFiles()
        print("complete \(missing.isEmpty ? "yes" : "NO, missing: " + missing.joined(separator: ", "))")
        if missing.isEmpty {
            let v = try await ProcessRunner.run(stack.qemu, ["--version"])
            print("qemu     \(v.stdoutString.split(separator: "\n").first ?? "")")
        }
    }
}

/// `seemlessctl paths`: print the host storage layout (docs/02).
struct Paths: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Print where Seemless stores images, VMs, caches and sockets."
    )

    func run() throws {
        let layout = StorageLayout.default
        let rows: [(String, URL)] = [
            ("root", layout.root),
            ("images", layout.images),
            ("vm", layout.vm()),
            ("cache", layout.cache),
            ("run", layout.run),
        ]
        for (name, url) in rows {
            print("\(name.padding(toLength: 7, withPad: " ", startingAt: 0)) \(url.path(percentEncoded: false))")
        }
    }
}

// MARK: - helpers

/// `resolution auto (1512x982 now, built-in display)`.
func printResolution(_ manager: VMManager, _ name: String) {
    let prefs = DisplayPreferences.load(manager.store.files(for: name))
    let displays = HostDisplay.current()
    var line = "display  resolution \(prefs.resolution), \(prefs.scaling.rawValue) scaling"
    if prefs.resolution.isAuto {
        if let t = GuestDisplayTarget.resolve(.auto, scaling: prefs.scaling, displays: displays),
           let d = HostDisplay.autoTarget(displays) {
            line += " (now \(t.width)x\(t.height), the \(d.isBuiltin ? "built-in" : "main") display)"
        } else {
            line += " (no Mac display found: QEMU's default 1280x800)"
        }
    }
    print(line)
}

func printConfig(_ c: VMConfig) {
    print("name     \(c.name)")
    print("cpus     \(c.cpuCount)")
    print("memory   \(c.memoryMiB) MiB")
    print("disk     \(c.diskSizeGiB) GiB")
    print("network  \(c.network.rawValue)\(c.portForwards.isEmpty ? "" : ", forwards " + c.portForwards.map { "\($0.proto.rawValue) \($0.hostPort)->\($0.guestPort)" }.joined(separator: ", "))")
    print("graphics \(c.graphicsBackend.rawValue)\(c.graphicsBackend == .dxmt ? ", d3d12 \(c.d3d12Implementation.rawValue)\(c.d3d12Implementation == .dxmt ? " on \(c.d3d12Submission.rawValue)" : "")" : "")")
    print("mac      \(c.macAddress)")
    print("boot     \(c.boot.order.rawValue), tpm \(c.boot.tpm ? "on" : "off"), firmware wait \(c.boot.firmwareTimeoutSeconds) s")
    for m in c.media { print("media    \(m.kind.rawValue) \(m.path)\(m.exists ? "" : " (missing)")") }
    if let q = c.quarantine {
        let on = VMConfig.Connection.allCases.filter { c.allows($0) }.map(\.rawValue)
        print("quarantine on; connections on: \(on.isEmpty ? "none" : on.joined(separator: ", "))\(q.agent ? "" : " (no guest agent)")")
    }
    if c.offlineUntilSetupDone { print("network  offline until Windows' first setup reaches the desktop") }
    if let w = c.wacos { print("shell    WacOS \(w.tag) (experimental; Zen mode off)") }
    print("sounds   Windows system sounds \(c.systemSounds ? "on (Windows default)" : "off (programs only)")")
    let id = c.hardwareIdentity
    if id.enabled {
        let v = id.values(cpuBrand: HardwareIdentity.hostCPUBrand)
        print("identity physical PC (\(id.profile.rawValue)): \(v.manufacturer) \(v.product), serial \(v.systemSerial), uuid \(v.uuid)")
        if c.effectiveMACAddress != c.macAddress { print("         NIC MAC \(c.effectiveMACAddress)") }
    } else {
        print("identity QEMU (physical PC off)")
    }
}

func gib(_ bytes: UInt64) -> String { String(format: "%.2f GiB", Double(bytes) / 1_073_741_824) }

/// First Ctrl-C (or SIGTERM): graceful stop. Second: force.
final class SignalStopper: @unchecked Sendable {
    private var sources: [DispatchSourceSignal] = []
    private var count = 0

    init(_ process: VMProcess, agentSocket: URL? = nil) {
        for sig in [SIGINT, SIGTERM] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler { [self] in
                count += 1
                let force = count > 1
                FileHandle.standardError.write(Data((force ? "\nforcing off...\n" : "\nshutting down (Ctrl-C again to force)...\n").utf8))
                Task {
                    // Windows shuts down cleanly through the agent (WP4.4);
                    // the ACPI power button inside stop() is the fallback.
                    if !force, let agentSocket, await AgentLink.requestShutdown(socket: agentSocket) {
                        FileHandle.standardError.write(Data("Windows is shutting down (asked through the agent)\n".utf8))
                    }
                    await process.stop(graceful: force ? .zero : .seconds(60))
                }
            }
            source.resume()
            sources.append(source)
        }
    }

    func cancel() { sources.forEach { $0.cancel() } }
}
