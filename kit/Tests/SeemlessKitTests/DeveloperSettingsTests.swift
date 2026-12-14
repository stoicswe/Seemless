import Foundation
import Testing
@testable import SeemlessKit

/// D17: Zen diagnostics and test drivers are app settings (`developer.json`),
/// not environment variables.
@Suite struct DeveloperSettingsTests {
    private func tempLayout() throws -> StorageLayout {
        let dir = FileManager.default.temporaryDirectory.appending(path: "seemless-dev-\(UUID().uuidString)", directoryHint: .isDirectory)
        return StorageLayout(root: dir)
    }

    @Test func everythingIsOffUntilSetAndSurvivesASave() throws {
        let layout = try tempLayout()
        defer { try? FileManager.default.removeItem(at: layout.root) }
        // No file (and no root yet): defaults.
        let none = DeveloperSettings.load(layout: layout)
        #expect(none == DeveloperSettings())
        #expect(!none.zenStats && none.agentSocketOverride == nil && none.testScript == nil && none.minimizeTestDelay == nil)
        let s = DeveloperSettings(zenStats: true, zenAgentSocket: "/tmp/zen.sock", zenTestScript: "wait:100; type:hi",
                                  appHostMinimizeTest: 3)
        try s.save(layout: layout)
        #expect(DeveloperSettings.file(layout: layout).lastPathComponent == "developer.json")
        let loaded = DeveloperSettings.load(layout: layout)
        #expect(loaded == s)
        #expect(loaded.agentSocketOverride == URL(filePath: "/tmp/zen.sock"))
        #expect(loaded.testScript == "wait:100; type:hi")
        #expect(loaded.minimizeTestDelay == 3)
        #expect(loaded.problems.isEmpty)
    }

    @Test func badValuesFallBackInsteadOfFailingTheFile() throws {
        let layout = try tempLayout()
        defer { try? FileManager.default.removeItem(at: layout.root) }
        try FileManager.default.createDirectory(at: layout.root, withIntermediateDirectories: true)
        try Data(#"{"zenStats":"yes","zenAgentSocket":"/tmp/a.sock","appHostMinimizeTest":"soon"}"#.utf8)
            .write(to: DeveloperSettings.file(layout: layout))
        #expect(DeveloperSettings.load(layout: layout) == DeveloperSettings(zenAgentSocket: "/tmp/a.sock"))
        try Data("not json".utf8).write(to: DeveloperSettings.file(layout: layout))
        #expect(DeveloperSettings.load(layout: layout) == DeveloperSettings())
    }

    @Test func valuesTheAppCannotUseAreIgnoredAndReported() {
        var s = DeveloperSettings(zenAgentSocket: "relative.sock")
        #expect(s.agentSocketOverride == nil && s.problems.count == 1)
        s.zenAgentSocket = "/" + String(repeating: "s", count: StorageLayout.maxSocketPathBytes)
        #expect(s.agentSocketOverride == nil)
        s.zenAgentSocket = "  "
        #expect(s.agentSocketOverride == nil && s.problems.isEmpty)
        s.zenTestScript = String(repeating: "x", count: DeveloperSettings.maxScriptBytes + 1)
        #expect(s.testScript == nil && s.problems.count == 1)
        s.zenTestScript = "  \n"
        #expect(s.testScript == nil)
        s.appHostMinimizeTest = 0.1
        #expect(s.minimizeTestDelay == nil && s.problems.count == 1)
        s.appHostMinimizeTest = 60
        #expect(s.minimizeTestDelay == 60)
    }

    @Test func diagnosticsFlagIsSharedAcrossThreads() async {
        let before = ZenDiagnostics.stats
        defer { ZenDiagnostics.stats = before }
        ZenDiagnostics.stats = true
        let seen = await Task.detached { ZenDiagnostics.stats }.value
        #expect(seen)
    }
}
