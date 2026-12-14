import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import SeemlessKit

// The Programs view (ListApps / Launch, agent 0.0.13; docs/06 "Apps and shell").

private func app(_ key: String, _ name: String, icon: UInt64 = 7, store: Bool = false) -> Seemless_V1_App {
    .with { $0.appKey = key; $0.name = name; $0.iconID = icon; $0.source = store ? .uwp : .startMenu }
}

private func redPNG(_ side: Int = 8) -> Data {
    let image = AppHostIcon.render(size: side) { ctx, rect in
        ctx.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        ctx.fill(rect)
    }!
    let data = NSMutableData()
    let dest = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, image, nil)
    CGImageDestinationFinalize(dest)
    return data as Data
}

private func jsonBody(_ envelope: Seemless_V1_Envelope) throws -> JSONValue {
    try JSONDecoder().decode(JSONValue.self, from: Data(try envelope.jsonString().utf8))
}

@Suite struct GuestProgramsTests {
    static let notepad = "Microsoft.WindowsNotepad_8wekyb3d8bbwe!App"

    @Test func validatesSortsAndDeduplicates() {
        let list = Seemless_V1_AppList.with {
            $0.apps = [
                app(Self.notepad, "Notepad", store: true),
                app("Microsoft.Windows.Explorer", "File Explorer"),
                app("microsoft.windows.explorer", "Explorer again"),     // same key, any case
                app("{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\\cmd.exe", "Command Prompt"),
                app("", "No key"),
                app("k1", "   "),
                app("k2", "Bell\u{07}"),
                app("k3\n", "Newline key"),
                app("k4", String(repeating: "n", count: GuestPrograms.maxNameBytes + 1)),
                app(String(repeating: "k", count: GuestPrograms.maxKeyBytes + 1), "Long key"),
                app("k5", "\u{202E}exe.txt\u{202C} Evil"),
            ]
        }
        let (programs, rejected) = GuestPrograms.validate(list)
        #expect(programs.map(\.name) == ["Command Prompt", "exe.txt Evil", "File Explorer", "Notepad"])
        #expect(rejected == 7)
        #expect(programs.last?.isStoreApp == true)
        #expect(programs.first?.isStoreApp == false)
        #expect(programs.last?.key == Self.notepad)
    }

    @Test func countIsCapped() {
        let list = Seemless_V1_AppList.with { l in
            l.apps = (0..<(GuestPrograms.maxCount + 5)).map { app("k\($0)", "App \($0)") }
        }
        let (programs, rejected) = GuestPrograms.validate(list)
        #expect(programs.count == GuestPrograms.maxCount)
        #expect(rejected == 5)
    }

    @Test func searchMatchesEveryWord() {
        let programs = [GuestProgram(key: "a", name: "File Explorer"), GuestProgram(key: "b", name: "Notepad"),
                        GuestProgram(key: "c", name: "Café Menu")]
        #expect(GuestPrograms.filter(programs, query: "").count == 3)
        #expect(GuestPrograms.filter(programs, query: "  file  expl ").map(\.key) == ["a"])
        #expect(GuestPrograms.filter(programs, query: "NOTE").map(\.key) == ["b"])
        #expect(GuestPrograms.filter(programs, query: "cafe").map(\.key) == ["c"])
        #expect(GuestPrograms.filter(programs, query: "file pad").isEmpty)
    }

    @Test func iconCacheKeepsOnlyCheckedPNGs() throws {
        let dir = URL(filePath: "/tmp/sgp-\(UUID().uuidString.prefix(6))", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = GuestProgramIconCache(directory: dir)
        #expect(cache.load(1) == nil)
        #expect(throws: AppHostError.self) { try cache.store(Data("not a png".utf8), for: 1) }
        #expect(cache.load(1) == nil)
        let png = redPNG()
        try cache.store(png, for: 1)
        try cache.store(png, for: 2)
        #expect(cache.load(1) == png)
        // A file changed on disk is checked again.
        try Data("junk".utf8).write(to: cache.url(2))
        #expect(cache.load(2) == nil)
        cache.prune(keeping: [2])
        #expect(!FileManager.default.fileExists(atPath: cache.url(1).path(percentEncoded: false)))
        #expect(cache.url(0x1234).lastPathComponent == "0000000000001234.png")
    }

    @Test func listIconAndLaunchThroughTheAgent() async throws {
        let png = redPNG()
        var script = MockAgentScript()
        script.capabilities = ["core.v1", "apps.v1"]
        let list = Seemless_V1_AppList.with { $0.apps = [app(Self.notepad, "Notepad", icon: 42, store: true), app("", "bad")] }
        script.replies["listApps"] = try jsonBody(Seemless_V1_Envelope.with { $0.appList = list })
        script.replies["getIcon"] = try jsonBody(Seemless_V1_Envelope.with {
            $0.iconImage = .with { $0.iconID = 42; $0.size = 256; $0.png = png }
        })
        let dir = URL(filePath: "/tmp/sgp-\(UUID().uuidString.prefix(6))", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let socket = dir.appending(path: "agent.sock")
        let mock = MockAgent(script: script)
        let server = Task { try await mock.serve(socket: socket) }
        var opts = AgentClient.Options(capabilities: ["core.v1", "apps.v1"])
        opts.helloTimeout = .seconds(5)
        let client = try await AgentClient.connect(socket: socket, options: opts, connectTimeout: .seconds(5))
        let (programs, rejected) = try await GuestPrograms.list(client)
        #expect(programs.map(\.name) == ["Notepad"])
        #expect(rejected == 1)
        #expect(try await GuestPrograms.iconPNG(client, iconID: 42) == png)
        await #expect(throws: AgentError.self) { try await GuestPrograms.iconPNG(client, iconID: 43) }
        try await GuestPrograms.launch(client, key: Self.notepad)
        await #expect(throws: AgentError.self) { try await GuestPrograms.launch(client, key: "") }
        await client.close()
        _ = try? await server.value
    }
}
