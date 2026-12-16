import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import SeemlessKit

// Windows toasts on the Mac (notifications.v1; docs/05 "Notifications").

private let notepadAUMID = "Microsoft.WindowsNotepad_8wekyb3d8bbwe!App"
private let notepadKey = "c:\\program files\\windowsapps\\microsoft.windowsnotepad_11.2508.38.0_arm64__8wekyb3d8bbwe\\notepad\\notepad.exe"

private func toast(_ id: UInt64, _ title: String = "Saved", body: String = "notes.txt", ageSeconds: Double = 1,
                   now: Date = Date(timeIntervalSince1970: 1_800_000_000)) -> Seemless_V1_Notification {
    .with {
        $0.id = id
        $0.appKey = notepadAUMID
        $0.appName = "Notepad"
        $0.title = title
        $0.body = body
        $0.programKey = notepadKey
        $0.iconID = 0xABCD
        $0.createdUnixMs = Int64((now.timeIntervalSince1970 - ageSeconds) * 1000)
    }
}

private let now = Date(timeIntervalSince1970: 1_800_000_000)

private func png(side: Int) -> Data {
    let image = AppHostIcon.render(size: side) { ctx, rect in
        ctx.setFillColor(CGColor(red: 0, green: 0, blue: 1, alpha: 1))
        ctx.fill(rect)
    }!
    let data = NSMutableData()
    let dest = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, image, nil)
    CGImageDestinationFinalize(dest)
    return data as Data
}

private func posted(_ changes: [GuestNotificationCenter.Change]) -> [UInt64] {
    changes.compactMap { if case .post(let n) = $0 { n.id } else { nil } }
}

private func withdrawn(_ changes: [GuestNotificationCenter.Change]) -> [UInt64] {
    changes.compactMap { if case .withdraw(let id) = $0 { id } else { nil } }
}

@Suite struct GuestNotificationsTests {
    @Test func validatesTextKeysAndTimes() throws {
        let n = try GuestNotifications.validate(toast(7, "  Saved\u{202E}txt.exe ", body: "line one\nline two"), now: now)
        #expect(n.title == "Savedtxt.exe")
        #expect(n.body == "line one\nline two")
        #expect(n.programName == "Notepad")
        #expect(n.programKey == notepadKey)
        #expect(abs(n.created.timeIntervalSince(now) + 1) < 0.01)

        #expect(throws: GuestNotificationError.noID) { try GuestNotifications.validate(toast(0), now: now) }
        #expect(throws: GuestNotificationError.noText) { try GuestNotifications.validate(toast(1, " ", body: "\u{200B}"), now: now) }
        #expect(throws: GuestNotificationError.badText("title")) { try GuestNotifications.validate(toast(1, "a\nb"), now: now) }
        #expect(throws: GuestNotificationError.badText("body")) { try GuestNotifications.validate(toast(1, body: "bell\u{07}"), now: now) }
        let long = String(repeating: "x", count: GuestNotifications.maxTitleBytes + 1)
        #expect(throws: GuestNotificationError.tooLong("title")) { try GuestNotifications.validate(toast(1, long), now: now) }
        var badKey = toast(1)
        badKey.programKey = "c:\\x\u{0}.exe"
        #expect(throws: GuestNotificationError.badText("program key")) { try GuestNotifications.validate(badKey, now: now) }

        // A time far in the future (or none) reads as now.
        let future = try GuestNotifications.validate(toast(2, ageSeconds: -3600), now: now)
        #expect(future.created == now)
        var noTime = toast(3)
        noTime.createdUnixMs = 0
        #expect(try GuestNotifications.validate(noTime, now: now).created == now)

        // Names: Windows' own, else the program's, else the AUMID's.
        var nameless = toast(4)
        nameless.appName = ""
        #expect(try GuestNotifications.validate(nameless, now: now).programName == "notepad.exe")
        nameless.programKey = ""
        #expect(try GuestNotifications.validate(nameless, now: now).programName == "WindowsNotepad")
    }

    @Test func logosMustBeSmallPNGs() throws {
        let small = png(side: 64)
        #expect(GuestNotifications.image(small) == small)
        #expect(GuestNotifications.image(png(side: 300)) == nil, "too many pixels")
        #expect(GuestNotifications.image(Data("GIF89a".utf8)) == nil)
        var truncated = small
        truncated.removeLast(small.count / 2)
        #expect(GuestNotifications.image(truncated) == nil, "does not decode")
        var big = small
        big.append(Data(count: GuestNotifications.maxImageBytes))
        #expect(GuestNotifications.image(big) == nil, "too many bytes")
        var t = toast(1)
        t.imagePng = Data("not a png".utf8)
        let n = try GuestNotifications.validate(t, now: now)
        #expect(n.imagePNG == nil, "a bad logo is dropped, the toast stays")
    }

    @Test func firstListPostsOnlyFreshToasts() {
        var c = GuestNotificationCenter()
        let watch = GuestNotifications.Watch(notifications: [toast(1, ageSeconds: 3600), toast(2, ageSeconds: 5), toast(0)])
        let changes = c.list(watch, now: now)
        #expect(posted(changes) == [2])
        #expect(c.live.keys.sorted() == [1, 2])
        #expect(c.rejected == 1)
        #expect(c.access == .allowed)
        // Listed again (the next short connection): nothing new.
        #expect(c.list(watch, now: now.addingTimeInterval(3)).isEmpty)
        // One left Windows, one arrived (even an old one is new now).
        let next = GuestNotifications.Watch(notifications: [toast(2, ageSeconds: 5), toast(3, "Other", ageSeconds: 900)])
        let changes2 = c.list(next, now: now.addingTimeInterval(6))
        #expect(withdrawn(changes2) == [1])
        #expect(posted(changes2) == [3])
    }

    @Test func eventsDeduplicateAndWithdraw() {
        var c = GuestNotificationCenter()
        _ = c.list(.init(notifications: []), now: now)
        #expect(posted(c.added(toast(5), now: now)) == [5])
        #expect(c.added(toast(5), now: now).isEmpty, "same id")
        // Same sender and text under a new id within 5 s: once.
        #expect(c.added(toast(6), now: now.addingTimeInterval(1)).isEmpty)
        #expect(c.duplicates == 1)
        #expect(posted(c.added(toast(7), now: now.addingTimeInterval(10))) == [7], "later it is a new toast")
        #expect(c.removed(5) == [.withdraw(5)])
        #expect(c.removed(5).isEmpty)
        c.handled(7)
        #expect(c.removed(7).isEmpty, "clicked on the Mac: nothing left to withdraw")
        // After an agent restart the guest lists them again: no reposts.
        c.reset()
        let again = c.list(.init(notifications: [toast(6), toast(8, "New")]), now: now.addingTimeInterval(20))
        #expect(posted(again) == [8])
    }

    @Test func rateLimitAndCount() {
        var limits = GuestNotificationCenter.Limits()
        limits.burst = 3
        limits.refillInterval = 2
        limits.maxLive = 10
        var c = GuestNotificationCenter(limits: limits)
        _ = c.list(.init(notifications: []), now: now)
        var ids: [UInt64] = []
        for i in 1...6 { ids += posted(c.added(toast(UInt64(i), "t\(i)"), now: now)) }
        #expect(ids == [1, 2, 3])
        #expect(c.rateLimited == 3)
        #expect(posted(c.added(toast(7, "t7"), now: now.addingTimeInterval(2))) == [7], "one token back after 2 s")
        for i in 8...12 { _ = c.added(toast(UInt64(i), "t\(i)"), now: now.addingTimeInterval(100)) }
        #expect(c.live.count == 10)
        #expect(c.rejected == 2, "over the live cap")
        // A list over the agent's 64 counts the rest as refused.
        var big = GuestNotificationCenter()
        _ = big.list(.init(notifications: (1...70).map { toast(UInt64($0), "t\($0)", ageSeconds: 3600) }), now: now)
        #expect(big.live.count == GuestNotifications.maxListed)
        #expect(big.rejected == 6)
    }

    @Test func deniedAccessIsReported() {
        var c = GuestNotificationCenter()
        _ = c.list(.init(notifications: [toast(1)]), now: now)
        let changes = c.list(.init(access: .denied, detail: "Windows denies notification access", notifications: []), now: now)
        #expect(withdrawn(changes) == [1])
        #expect(c.access == .denied)
        #expect(c.detail == "Windows denies notification access")
    }

    @Test func watchActivateAndDismissThroughTheAgent() async throws {
        var script = MockAgentScript()
        script.capabilities = ["core.v1", "notifications.v1"]
        let list = Seemless_V1_NotificationList.with {
            $0.access = .allowed
            $0.notifications = [toast(11, now: Date()), toast(0)]
        }
        script.replies["watchNotifications"] = try JSONDecoder().decode(
            JSONValue.self, from: Data(try Seemless_V1_Envelope.with { $0.notificationList = list }.jsonString().utf8))
        let dir = URL(filePath: "/tmp/sgn-\(UUID().uuidString.prefix(6))", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let socket = dir.appending(path: "agent.sock")
        let mock = MockAgent(script: script)
        let server = Task { try await mock.serve(socket: socket) }
        var opts = AgentClient.Options(capabilities: ["core.v1", "notifications.v1"])
        opts.helloTimeout = .seconds(5)
        let client = try await AgentClient.connect(socket: socket, options: opts, connectTimeout: .seconds(5))
        let watch = try await GuestNotifications.watch(client)
        #expect(watch.access == .allowed)
        var center = GuestNotificationCenter()
        let changes = center.list(watch)
        #expect(posted(changes) == [11])
        #expect(center.rejected == 1)
        try await GuestNotifications.activate(client, id: 11)
        try await GuestNotifications.dismiss(client, id: 11)
        try await GuestNotifications.unwatch(client)
        let names = await mock.messages.map(\.bodyName)
        #expect(names == ["watchNotifications", "activateNotification", "dismissNotification", "watchNotifications"])
        await client.close()
        _ = try? await server.value
    }

    // Owner's first real Play (2026-12-15): every Seemless drive raised
    // "SLFILE (D:) — Choose what to do with removable drive." in Windows.
    private func autoPlay(_ id: UInt64, _ title: String, ageSeconds: Double = 1) -> Seemless_V1_Notification {
        var t = toast(id, title, body: "Choose what to do with removable drive.", ageSeconds: ageSeconds)
        t.appKey = "Windows.SystemToast.AutoPlay"
        t.appName = "AutoPlay"
        t.programKey = ""
        return t
    }

    @Test func autoPlayForSeemlessDrivesIsRecognised() throws {
        func ours(_ raw: Seemless_V1_Notification) throws -> Bool {
            GuestNotifications.isSeemlessDriveAutoPlay(try GuestNotifications.validate(raw, now: now))
        }
        #expect(try ours(autoPlay(1, "SLFILE (D:)")))
        #expect(try ours(autoPlay(2, "SLRUN (E:)")))
        #expect(try ours(autoPlay(3, "SLGAME (F:)")))
        #expect(try ours(autoPlay(4, "slfile")))
        #expect(try !ours(autoPlay(5, "GAME (D:)")))          // someone else's drive
        #expect(try !ours(autoPlay(6, "USB Drive (D:)")))
        #expect(try !ours(autoPlay(7, "SLFILE (D:) extra")))
        #expect(try !ours(autoPlay(8, "SLFILE (DD:)")))
        #expect(try !ours(autoPlay(9, "XSLFILE (D:)")))
        #expect(try !ours(toast(10, "SLFILE (D:)")))           // not AutoPlay's toast
        #expect(GuestNotifications.seemlessDriveLabels == ["SLRUN", "SLFILE", "SLGAME"])
    }

    @Test func autoPlayForSeemlessDrivesIsDismissedNotPosted() {
        var center = GuestNotificationCenter()
        // First look: old ones of ours are dismissed too; others' old ones stay quiet.
        let first = center.list(GuestNotifications.Watch(notifications: [
            autoPlay(1, "SLFILE (D:)", ageSeconds: 3600), autoPlay(2, "USB Drive (E:)", ageSeconds: 3600), toast(3, ageSeconds: 2),
        ]), now: now)
        #expect(first.contains(.dismissInGuest(1)) && !first.contains(.dismissInGuest(2)))
        #expect(posted(first) == [3])
        #expect(center.live[1] == nil && center.live[2] != nil)
        // Live events: ours dismissed (once), others posted.
        #expect(center.added(autoPlay(4, "SLGAME (F:)"), now: now) == [.dismissInGuest(4)])
        #expect(posted(center.added(autoPlay(5, "USB Drive (G:)"), now: now)) == [5])
        // Still listed (the dismissal didn't take yet): asked again, never posted.
        let again = center.list(GuestNotifications.Watch(notifications: [autoPlay(4, "SLGAME (F:)"), autoPlay(5, "USB Drive (G:)")]), now: now)
        #expect(again.contains(.dismissInGuest(4)) && posted(again).isEmpty)
    }
}
