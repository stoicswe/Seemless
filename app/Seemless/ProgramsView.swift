import SeemlessKit
import SwiftUI

/// The VM page's Programs grid: the Windows programs installed in the guest
/// with their icons; a click starts one, in Zen as its own Mac app
/// (docs/05 "Programs view").
struct ProgramsSection: View {
    @Environment(AppModel.self) private var model
    var item: AppModel.Item
    @State private var query = ""

    private var name: String { item.id }
    private var running: Bool { item.status.state == .running }
    private var agentOff: Bool { item.config.allows(.agent) == false }

    var body: some View {
        let state = model.programsState(name)
        GlassSection("Programs", symbol: "square.grid.3x3.fill") {
            if running && !agentOff {
                HStack(spacing: 8) {
                    TextField("Search", text: $query, prompt: Text("Search programs"))
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 180)
                    Button("Reload", systemImage: "arrow.clockwise") { model.loadPrograms(name) }
                        .labelStyle(.iconOnly)
                        .disabled(state.phase == .loading)
                        .help("Read the program list from Windows again")
                }
            }
        } content: {
            VStack(alignment: .leading, spacing: 14) {
                if running && !agentOff { chips(state) }
                content(state)
            }
        }
        // Load when the VM is running; retry while the agent isn't there yet.
        .task(id: running) {
            guard running, !agentOff else { return }
            while !Task.isCancelled {
                let phase = model.programsState(name).phase
                if phase == .idle || (phase != .loaded && phase != .loading) { model.loadPrograms(name) }
                if model.programsState(name).phase == .loaded { return }
                try? await Task.sleep(for: .seconds(10))
            }
        }
    }

    // MARK: Chips (mode, counts, agent)

    @ViewBuilder private func chips(_ state: ProgramsState) -> some View {
        let zen = model.isInZen(name)
        let hosts = model.displayPreferences(name).zenAppHosts
        HStack(spacing: 8) {
            Chip(symbol: zen ? "macwindow.on.rectangle" : "display",
                 text: zen ? (hosts ? "Zen · separate Mac apps" : "Zen") : "Opens in Zen",
                 tint: zen ? .accentColor : nil)
                .help(zen ? "Programs open as their own Mac windows."
                          : "Opening a program switches this VM to Zen, where each program is its own Mac app.")
            if state.phase == .loaded {
                Chip(symbol: "square.grid.2x2", text: "\(state.programs.count) programs")
                let store = state.programs.filter(\.isStoreApp).count
                if store > 0 { Chip(symbol: "bag", text: "\(store) Store apps") }
            }
            if !state.agentVersion.isEmpty {
                Chip(symbol: "cpu", text: "Agent \(state.agentVersion)")
            }
            Spacer(minLength: 0)
        }
    }

    // MARK: States

    @ViewBuilder private func content(_ state: ProgramsState) -> some View {
        if agentOff {
            Placeholder(symbol: "lock.shield", title: "Guest agent is off",
                        message: "This VM is quarantined with its guest agent off. Turn it on in Settings ▸ Quarantine to list and open programs.")
        } else if !running {
            Placeholder(symbol: "power", title: "“\(item.config.name)” is not running",
                        message: "Start the VM to see its Windows programs. Opening one shows it as its own Mac app.") {
                if item.status.state == .stopped || item.status.state.crashReason != nil {
                    Button("Start", systemImage: "play.fill") { model.start(name) }
                        .buttonStyle(.glassProminent)
                }
            }
        } else {
            if state.programs.isEmpty && (state.phase == .idle || state.phase == .loading) {
                Placeholder(symbol: "hourglass", title: "Reading programs…",
                            message: "Asking Windows for its Start menu and Store apps.") {
                    ProgressView().controlSize(.small)
                }
            } else if case .failed(let why) = state.phase, state.programs.isEmpty {
                Placeholder(symbol: "exclamationmark.triangle", title: "Can’t list programs yet", message: why) {
                    Button("Try Again", systemImage: "arrow.clockwise") { model.loadPrograms(name) }
                        .buttonStyle(.glass)
                }
            } else {
                grid(state)
            }
        }
    }

    @ViewBuilder private func grid(_ state: ProgramsState) -> some View {
        let shown = GuestPrograms.filter(state.programs, query: query)
        if shown.isEmpty {
            Placeholder(symbol: "magnifyingglass", title: state.programs.isEmpty ? "No programs" : "No programs match “\(query)”",
                        message: state.programs.isEmpty ? "Windows reported no programs." : "Try another name.")
        } else {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 112, maximum: 140), spacing: 12, alignment: .top)],
                      alignment: .leading, spacing: 16) {
                ForEach(shown) { p in
                    ProgramTile(program: p, icon: state.icons[p.iconID],
                                launching: state.launching == p.key,
                                disabled: state.launching != nil) {
                        model.launchProgram(name, p)
                    }
                }
            }
        }
    }
}

/// One program: a large rounded icon with its name under it.
private struct ProgramTile: View {
    var program: GuestProgram
    var icon: NSImage?
    var launching: Bool
    var disabled: Bool
    var action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            VStack(spacing: 8) {
                ZStack {
                    if let icon {
                        Image(nsImage: icon)
                            .resizable()
                            .interpolation(.high)
                            .aspectRatio(contentMode: .fit)
                            .padding(6)
                    } else {
                        Text(program.name.first.map { String($0).uppercased() } ?? "?")
                            .font(.system(size: 30, weight: .semibold, design: .rounded))
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .background(Color.accentColor.gradient, in: .rect(cornerRadius: 16))
                            .padding(6)
                    }
                    if launching {
                        ProgressView().controlSize(.regular)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .background(.ultraThinMaterial, in: .rect(cornerRadius: 16))
                    }
                }
                .frame(width: 72, height: 72)
                .background(.quaternary.opacity(hovering ? 0.8 : 0.35), in: .rect(cornerRadius: 18))
                .shadow(color: .black.opacity(hovering ? 0.25 : 0.12), radius: hovering ? 8 : 4, y: 2)
                .scaleEffect(hovering && !disabled ? 1.05 : 1)
                Text(program.name)
                    .font(.callout.weight(.medium))
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity)
            }
            .padding(.vertical, 6)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .onHover { hovering = $0 }
        .animation(.smooth(duration: 0.15), value: hovering)
        .help(program.isStoreApp ? "\(program.name) (Store app)" : program.name)
        .accessibilityLabel("Open \(program.name)")
    }
}

/// A small capsule like the status badge: symbol and text.
private struct Chip: View {
    var symbol: String
    var text: String
    var tint: Color? = nil

    var body: some View {
        Label(text, systemImage: symbol)
            .font(.caption.weight(.medium))
            .lineLimit(1)
            .fixedSize()
            .foregroundStyle(tint ?? .secondary)
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .glassEffect(.regular.tint((tint ?? .clear).opacity(0.12)), in: .capsule)
    }
}

private struct Placeholder<Actions: View>: View {
    var symbol: String
    var title: String
    var message: String
    @ViewBuilder var actions: Actions

    init(symbol: String, title: String, message: String, @ViewBuilder actions: () -> Actions = { EmptyView() }) {
        self.symbol = symbol
        self.title = title
        self.message = message
        self.actions = actions()
    }

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: symbol)
                .font(.system(size: 28))
                .foregroundStyle(.secondary)
            Text(title).font(.headline)
            Text(message)
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 420)
            actions.padding(.top, 4)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 22)
    }
}
