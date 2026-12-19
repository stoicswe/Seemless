import AppKit
import SeemlessKit
import SwiftUI

/// The VM page's Log/Terminal view (docs/05 "Log/Terminal page"): the
/// activity log on top (boot steps, Seemless's lines, Windows events;
/// severity filter, search, Follow, Copy, Clear) and a PowerShell terminal
/// below, in a split with a draggable divider. The console model lives in
/// `AppModel.consoles`; this view only draws it and passes on what the user
/// types (to PowerShell's input, never into Windows windows).
struct LogTerminalView: View {
    @Environment(AppModel.self) private var model
    var item: AppModel.Item

    var body: some View {
        let console = model.console(item.id)
        VSplitView {
            LogPane(console: console, name: item.id)
                .frame(minHeight: 150, idealHeight: 340)
            TerminalPane(console: console)
                .frame(minHeight: 150, idealHeight: 280)
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // Shown: the page may hold the agent channel (released when hidden).
        .task(id: item.id) {
            console.visible = true
            await model.tickConsoles()
            while !Task.isCancelled { try? await Task.sleep(for: .seconds(3600)) }
            console.visible = false
        }
    }
}

// MARK: - Log

private struct LogPane: View {
    @Environment(AppModel.self) private var model
    @Bindable var console: VMConsole
    var name: String

    var body: some View {
        let shown = console.shown
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Label("Log", systemImage: "list.bullet.rectangle")
                    .font(.headline)
                    .fixedSize()
                SeverityMenu(console: console, name: name)
                ChannelMenu(console: console, name: name)
                TextField("Search", text: $console.query)
                    .textFieldStyle(.roundedBorder)
                    .frame(minWidth: 90, maxWidth: 240)
                Spacer(minLength: 0)
                Toggle("Follow", isOn: $console.follow)
                    .toggleStyle(.checkbox)
                    .fixedSize()
                    .help("Keep the newest line in view")
                Button("Copy", systemImage: "doc.on.doc") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(VMActivityLog.text(shown), forType: .string)
                }
                .labelStyle(.iconOnly)
                .help("Copy the lines shown as text")
                Button("Clear Log", systemImage: "trash") { console.clearLog() }
                    .labelStyle(.iconOnly)
                    .help("Clear the log")
            }
            .labelStyle(.titleAndIcon)
            .controlSize(.small)
            if let note = console.windowsNote {
                Text(note)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        ForEach(shown) { LogRow(entry: $0).id($0.id) }
                    }
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .background(.background.opacity(0.6), in: .rect(cornerRadius: 8))
                .overlay {
                    if shown.isEmpty {
                        Text(console.log.entries.isEmpty ? "Nothing yet" : "No lines match")
                            .foregroundStyle(.secondary)
                    }
                }
                .onChange(of: shown.last?.id) { _, last in
                    guard console.follow, let last else { return }
                    proxy.scrollTo(last, anchor: .bottom)
                }
                .onAppear { if let last = shown.last?.id { proxy.scrollTo(last, anchor: .bottom) } }
            }
        }
        .padding(.top, 4)
        .padding(.bottom, 8)
    }
}

private struct SeverityMenu: View {
    @Environment(AppModel.self) private var model
    var console: VMConsole
    var name: String

    var body: some View {
        let counts = console.log.counts()
        Menu {
            ForEach(LogSeverity.allCases) { level in
                Toggle(isOn: Binding(get: { console.minimum == level },
                                     set: { if $0 { model.setConsoleSeverity(name, level) } })) {
                    Label("\(level.title) (\(counts[level] ?? 0))", systemImage: level.symbol)
                }
            }
        } label: {
            Label(console.minimum.title, systemImage: "line.3.horizontal.decrease.circle")
        }
        .fixedSize()
        .help("Lines at this severity or more severe")
        .accessibilityLabel("Severity: \(console.minimum.title)")
    }
}

private struct ChannelMenu: View {
    @Environment(AppModel.self) private var model
    var console: VMConsole
    var name: String

    var body: some View {
        Menu {
            ForEach(GuestEventLog.channels, id: \.self) { channel in
                Toggle(channel == "Seemless" ? "Seemless agent" : channel,
                       isOn: Binding(get: { console.channels.contains(channel) },
                                     set: { model.setConsoleChannel(name, channel, on: $0) }))
            }
        } label: {
            Label("Windows Logs", systemImage: "square.stack.3d.up")
        }
        .fixedSize()
        .help("Which Windows event logs to show (Security is never read)")
    }
}

private struct LogRow: View {
    var entry: LogEntry

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(entry.date, format: .dateTime.hour().minute().second())
                .foregroundStyle(.secondary)
                .frame(width: 70, alignment: .leading)
            Image(systemName: entry.severity.symbol)
                .foregroundStyle(entry.severity.color)
                .frame(width: 14)
                .accessibilityLabel(entry.severity.title)
            Text(entry.origin)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .frame(width: 190, alignment: .leading)
                .help(entry.origin)
            Text(entry.text)
                .foregroundStyle(entry.severity <= .error ? entry.severity.color : .primary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(.system(size: 11, design: .monospaced))
        .padding(.vertical, 1)
    }
}

extension LogSeverity {
    var color: Color {
        switch self {
        case .critical, .error: return .red
        case .warning: return .orange
        case .information: return .secondary
        case .verbose: return Color.secondary.opacity(0.6)
        }
    }
}

// MARK: - Terminal

private struct TerminalPane: View {
    @Bindable var console: VMConsole
    @State private var input = ""
    @State private var historyIndex: Int?
    @FocusState private var focused: Bool

    private var ready: Bool { console.shell == .ready }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Label("PowerShell", systemImage: "terminal")
                    .font(.headline)
                    .fixedSize()
                Text("unelevated, in the signed-in user's session")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if console.shell == .busy || console.shell == .starting {
                    ProgressView().controlSize(.small)
                }
                Spacer(minLength: 0)
                switch console.shell {
                case .ready, .busy, .starting:
                    Button("Stop", systemImage: "stop.circle") { console.stopShell() }
                        .help("End PowerShell (and what it is running)")
                case .off:
                    Button("Start PowerShell", systemImage: "play.circle") { console.restartShell() }
                case .unavailable:
                    EmptyView()
                }
                Button("Clear Terminal", systemImage: "trash") { console.clearTerminal() }
                    .labelStyle(.iconOnly)
                    .help("Clear the terminal")
            }
            .labelStyle(.titleAndIcon)
            .controlSize(.small)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(console.screen.lines) { TerminalRow(line: $0).id($0.id) }
                    }
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .background(Color.black.opacity(0.82), in: .rect(cornerRadius: 8))
                .overlay {
                    if console.screen.lines.isEmpty, case .unavailable(let why) = console.shell {
                        Text(why).foregroundStyle(.secondary)
                    }
                }
                .onChange(of: console.screen.revision) {
                    if let last = console.screen.lines.last?.id { proxy.scrollTo(last, anchor: .bottom) }
                }
            }
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(console.prompt)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.head)
                    // As wide as the prompt (12 pt monospaced ≈ 7.3 pt a character), at most 260.
                    .frame(width: min(260, CGFloat(console.prompt.count) * 7.3 + 4), alignment: .leading)
                TextField(placeholder, text: $input, axis: .vertical)
                    .font(.system(size: 12, design: .monospaced))
                    .textFieldStyle(.roundedBorder)
                    .lineLimit(1...6)
                    .focused($focused)
                    .disabled(!ready)
                    .onKeyPress(.return, phases: .down) { press in
                        if press.modifiers.contains(.shift) {
                            input += "\n"
                            return .handled
                        }
                        submit()
                        return .handled
                    }
                    .onKeyPress(.upArrow) { recall(-1) }
                    .onKeyPress(.downArrow) { recall(1) }
                    .accessibilityLabel("PowerShell command")
            }
        }
        .padding(.top, 8)
        .onChange(of: console.shell) { _, state in if state == .ready { focused = true } }
    }

    private var placeholder: String {
        switch console.shell {
        case .ready: return "Command (⇧↩ for a new line)"
        case .busy: return "Running…"
        case .starting: return "Starting PowerShell…"
        case .off(let why): return why.isEmpty ? "PowerShell isn't running" : why
        case .unavailable(let why): return why
        }
    }

    private func submit() {
        guard ready else { return }
        let command = input
        input = ""
        historyIndex = nil
        console.run(command)
    }

    /// ↑/↓ walk the history while the input is one line.
    private func recall(_ step: Int) -> KeyPress.Result {
        guard !input.contains("\n"), !console.history.isEmpty else { return .ignored }
        let count = console.history.count
        let next = (historyIndex ?? count) + step
        if next >= count {
            historyIndex = nil
            input = ""
        } else {
            historyIndex = max(0, next)
            input = console.history[historyIndex!]
        }
        return .handled
    }
}

private struct TerminalRow: View {
    var line: TerminalScreen.Line

    var body: some View {
        Group {
            switch line.kind {
            case .output:
                Text(line.text.isEmpty ? " " : line.text).foregroundStyle(Color(white: 0.92))
            case .error:
                Text(line.text.isEmpty ? " " : line.text).foregroundStyle(Color(red: 1, green: 0.45, blue: 0.42))
            case .command(let prompt):
                (Text(prompt + " ").foregroundStyle(Color(white: 0.6)) + Text(line.text).foregroundStyle(.white).bold())
            case .note:
                Text(line.text).foregroundStyle(Color(red: 0.55, green: 0.75, blue: 1)).italic()
            }
        }
        .font(.system(size: 12, design: .monospaced))
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
