import Foundation

/// How the host drives PowerShell over an interactive launch (shell.v1,
/// docs/06 "Session agent: interactive programs"). Each command goes over
/// as one line: its UTF-8 text in base64, run dot-sourced (variables and
/// `cd` persist), then a line that prints a prompt marker with the current
/// location. Base64 keeps every character and multi-line input intact
/// whatever Windows' console input code page is.
public enum ShellScript {
    public static let powershell = #"C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe"#
    public static let arguments = ["-NoLogo", "-NoProfile", "-NonInteractive", "-Command", "-"]
    /// Longest command, UTF-8 bytes.
    public static let maxCommand = 16 * 1024
    /// Starts a prompt marker line (`\u{1}SLP:<nonce>:<location>`).
    public static let markerPrefix = "\u{1}SLP:"

    /// A fresh nonce (16 hex digits) for one shell.
    public static func nonce() -> String {
        (0..<8).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
    }

    /// The statement that prints the prompt marker.
    public static func promptStatement(nonce: String) -> String {
        "[Console]::Out.Write([string][char]1 + 'SLP:\(nonce):' + (Get-Location).Path + [char]10); [Console]::Out.Flush()"
    }

    /// The first line: UTF-8 output, no progress bars, the user's home
    /// (a launch starts in the program's folder), the first prompt.
    public static func setup(nonce: String) -> String {
        "try { [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding $false } catch {}; $ProgressPreference = 'SilentlyContinue'; "
            + "try { Set-Location -LiteralPath $HOME } catch {}; "
            + promptStatement(nonce: nonce) + "\n"
    }

    /// The line for one command (any text, any lines).
    public static func line(for command: String, nonce: String) -> String {
        let b64 = Data(command.utf8).base64EncodedString()
        return "try { . ([ScriptBlock]::Create([Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('\(b64)')))) | Out-Default } "
            + "catch { Write-Error -ErrorRecord $_ }; " + promptStatement(nonce: nonce) + "\n"
    }

    /// The command inside a `line(for:)` (for the mock agent).
    public static func command(in line: String) -> String? {
        guard let start = line.range(of: "FromBase64String('"), let end = line[start.upperBound...].firstIndex(of: "'"),
              let data = Data(base64Encoded: String(line[start.upperBound..<end])) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    /// The nonce a line's prompt statement uses (for the mock agent).
    public static func nonce(in line: String) -> String? {
        guard let r = line.range(of: "'SLP:") else { return nil }
        let rest = line[r.upperBound...]
        guard let colon = rest.firstIndex(of: ":") else { return nil }
        let n = String(rest[..<colon])
        return n.allSatisfy(\.isHexDigit) && !n.isEmpty ? n : nil
    }
}

/// Splits PowerShell's stdout into text and prompt markers. A marker is a
/// whole line `\u{1}SLP:<nonce>:<location>`; a partial line that could
/// still become one is held until its line break (at most 4 KiB).
public struct ShellOutputSplitter: Sendable {
    public enum Piece: Sendable, Equatable {
        case text(Data)
        /// The shell is ready; its current location (cleaned).
        case prompt(String)
    }

    private let marker: [UInt8]
    private var held: [UInt8] = []
    static let maxHeld = 4096

    public init(nonce: String) {
        marker = Array((ShellScript.markerPrefix + nonce + ":").utf8)
    }

    public mutating func feed(_ data: Data) -> [Piece] {
        var out: [Piece] = []
        var bytes = held
        bytes.append(contentsOf: data)
        held = []
        var text: [UInt8] = []
        var start = 0
        while let nl = bytes[start...].firstIndex(of: 0x0A) {
            let line = Array(bytes[start..<nl])
            start = nl + 1
            if line.starts(with: marker) {
                if !text.isEmpty { out.append(.text(Data(text))); text = [] }
                var loc = Array(line[marker.count...])
                if loc.last == 0x0D { loc.removeLast() }
                out.append(.prompt(ConsoleText.clean(String(decoding: loc, as: UTF8.self), maxBytes: 512, lines: false)))
            } else {
                text.append(contentsOf: line)
                text.append(0x0A)
            }
        }
        let rest = Array(bytes[start...])
        // Could the rest still turn into a marker line?
        let n = min(rest.count, marker.count)
        if !rest.isEmpty, rest.count < Self.maxHeld, Array(rest.prefix(n)) == Array(marker.prefix(n)) {
            held = rest
        } else {
            text.append(contentsOf: rest)
        }
        if !text.isEmpty { out.append(.text(Data(text))) }
        return out
    }
}

/// An interactive PowerShell in the guest, unelevated in the user's session
/// (D20), over `process.v1` interactive launches. Output arrives as
/// filtered text; prompts say when a command has finished.
public actor GuestShell {
    public enum Event: Sendable, Equatable {
        case output(String, stderr: Bool)
        /// Ready for a command, at this location.
        case prompt(String)
        /// Output the agent dropped over its rate cap.
        case dropped(UInt64)
        /// The shell ended (exit code, or why it was lost).
        case ended(String)
    }

    public struct InvalidCommand: Error, CustomStringConvertible {
        public var description: String
    }

    private let processes: GuestProcesses
    private let nonce: String
    private var launchID: UInt64?
    private var sink: AsyncStream<Event>.Continuation?
    private var pump: Task<Void, Never>?
    public private(set) var busy = false
    public private(set) var location = ""

    public init(processes: GuestProcesses, nonce: String = ShellScript.nonce()) {
        self.processes = processes
        self.nonce = nonce
    }

    public var isRunning: Bool { launchID != nil }

    /// Starts PowerShell. The stream ends after `.ended`.
    public func start(workingDirectory: String = "") async throws -> AsyncStream<Event> {
        guard launchID == nil else { throw AgentError.remote(.invalid, "PowerShell is already running") }
        let launch = GuestProcesses.Launch(target: .path(ShellScript.powershell), args: ShellScript.arguments,
                                           workingDirectory: workingDirectory, waitTree: false, captureOutput: true, interactive: true)
        let (started, events) = try await processes.launch(launch)
        launchID = started.launchID
        let (stream, sink) = AsyncStream.makeStream(of: Event.self, bufferingPolicy: .bufferingNewest(8192))
        self.sink = sink
        busy = true
        let nonce = nonce
        pump = Task { [weak self] in
            var splitter = ShellOutputSplitter(nonce: nonce)
            var out = TerminalFilter()
            var err = TerminalFilter()
            for await e in events {
                switch e {
                case .output(let stderr, let data):
                    if stderr {
                        let t = err.feed(data)
                        if !t.isEmpty { await self?.emit(.output(t, stderr: true)) }
                        continue
                    }
                    for piece in splitter.feed(data) {
                        switch piece {
                        case .text(let d):
                            let t = out.feed(d)
                            if !t.isEmpty { await self?.emit(.output(t, stderr: false)) }
                        case .prompt(let loc):
                            await self?.prompted(loc)
                        }
                    }
                case .gap(_, let bytes):
                    await self?.emit(.dropped(bytes))
                case .exited(let code, let terminated, _, _):
                    await self?.finish(terminated ? "PowerShell was stopped" : "PowerShell exited with code \(Int32(bitPattern: code))")
                case .lost(let why):
                    await self?.finish("The connection to Windows ended (\(why))")
                }
            }
            await self?.finish("PowerShell ended")
        }
        try await processes.input(started.launchID, Data(ShellScript.setup(nonce: nonce).utf8))
        return stream
    }

    /// Runs a command (any text; empty shows a new prompt).
    public func run(_ command: String) async throws {
        guard let id = launchID else { throw AgentError.disconnected("PowerShell isn't running") }
        guard command.utf8.count <= ShellScript.maxCommand else {
            throw InvalidCommand(description: "commands are limited to \(ShellScript.maxCommand / 1024) KiB")
        }
        busy = true
        let line = command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? ShellScript.promptStatement(nonce: nonce) + "\n"
            : ShellScript.line(for: command, nonce: nonce)
        try await processes.input(id, Data(line.utf8))
    }

    /// Closes PowerShell's input: it exits when it has run what it has.
    public func closeInput() async throws {
        guard let id = launchID else { return }
        try await processes.input(id, Data(), close: true)
    }

    /// Ends PowerShell now.
    public func stop() async {
        guard let id = launchID else { return }
        try? await processes.terminate(id, force: true)
    }

    private func emit(_ e: Event) { sink?.yield(e) }

    private func prompted(_ loc: String) {
        busy = false
        location = loc
        sink?.yield(.prompt(loc))
    }

    private func finish(_ why: String) {
        guard let sink else { return }
        sink.yield(.ended(why))
        sink.finish()
        self.sink = nil
        launchID = nil
        busy = false
    }

    /// "PS C:\Users\me>" for a location.
    public static func prompt(_ location: String) -> String {
        location.isEmpty ? "PS>" : "PS \(location)>"
    }
}
